#!/usr/bin/env bash
# Converts home-laptop-2 from one btrfs subvolume (@, with /nix and /home inside it) to
# @ / @nix / @home / @swap, without copying data: @ is snapshotted (O(1), all extents shared) and
# the wanted directory is renamed to the root of each snapshot. The rest of each snapshot is
# moved into .old-root and deleted later, online.
#
# Usage: sudo bash ~/nixos-config/home-laptop-2-btrfs.sh <command>
#   prep     online. Creates @swap with a 36G swapfile and prints resume_offset for the config.
#   switch   on a TTY with KDE logged out (the downtime). Builds the new system, points the system
#            profile at it, snapshots and converts, and only then installs the boot entry. On any
#            failure or Ctrl-C it restores the profile and boot menu and deletes the partial
#            snapshots, so the machine keeps booting the old layout.
#   verify   after the reboot. Checks mounts, swap, zswap, hibernation and timers.
#   cleanup  point of no return. Deletes .old-root and the shadowed originals in @.
#   compress optional, after cleanup. Recompresses existing /nix/store and /home with zstd.
#
# Rollback until cleanup: pick the previous generation in the boot menu. It mounts only @,
# where /nix and /home are untouched. Writes made after the switch reboot are lost, and the
# default entry stays the new layout, so pick the old one on every boot while rolled back.
# The rollback entry lives only as long as the pre-switch generation: the weekly nix GC deletes
# generations older than 7 days (counted from when that generation was built, not from the
# switch), and the next nixos-rebuild after that drops its boot entry. So don't nixos-rebuild
# until you're happy with the new layout, and run cleanup soon after.
set -euo pipefail

ROOT_UUID=d2c22457-4be7-4642-9405-dc533fe009b7
ROOT_DEV=/dev/disk/by-uuid/$ROOT_UUID
TOP=/mnt/top
REPO=/home/rasmus/nixos-config
FLAKE=$REPO#home-laptop-2
USER_NAME=rasmus
SWAP_SIZE=36g
SWAP_BYTES=$((36 * 1024 * 1024 * 1024))
SYS=/nix/var/nix/profiles/system
# Anchored to the executable so that e.g. an editor or grep mentioning these names does not match.
KDE_PROCS='^/[^ ]*/(kwin_wayland|plasmashell)( |$)'
PODMAN_PROCS='^(podman|/[^ ]*/(conmon|podman|pasta|aardvark-dns))( |$)'

die() { echo "ERROR: $*" >&2; exit 1; }
ok() { echo "OK:    $*"; }
confirm() {
  local answer
  read -r -p "$1 " answer
  [[ $answer == "$2" ]] || die "aborted"
}
need_root() { [[ $EUID -eq 0 ]] || die "run as root: sudo bash $0 $CMD"; }
start_log() { exec > >(tee -a "/root/home-laptop-2-btrfs-$CMD.log") 2>&1; echo "=== $CMD $(date -Is)"; }

mount_top() {
  mkdir -p "$TOP"
  if ! mountpoint -q "$TOP"; then
    mount -o subvolid=5 "$ROOT_DEV" "$TOP"
  fi
  [[ $(findmnt -no UUID "$TOP") == "$ROOT_UUID" ]] || die "$TOP is not the laptop's btrfs ($ROOT_UUID)"
  [[ $(findmnt -no FSROOT "$TOP") == / ]] || die "$TOP is mounted, but not as the top-level subvolume"
  [[ -d $TOP/@ ]] || die "$TOP/@ missing; wrong filesystem?"
}

# chattr/lsattr are not installed system-wide on NixOS; borrow them from nixpkgs when needed.
ensure_e2fsprogs() {
  command -v chattr >/dev/null && command -v lsattr >/dev/null && return
  local bin
  bin=$(nix-shell -p e2fsprogs --run 'dirname "$(command -v chattr)"') || die "could not get e2fsprogs"
  PATH=$bin:$PATH
}

swap_offset() { btrfs inspect-internal map-swapfile -r "$TOP/@swap/swapfile"; }

# Fails if any subvolume is nested under @/home or @/nix (a snapshot would not include it).
check_no_nested() {
  local list n
  list=$(btrfs subvolume list "$TOP")
  echo "$list"
  n=$(subvol_paths <<<"$list" | grep -Ec '^@/(home|nix)(/|$)' || true)
  (( n == 0 )) || die "subvolume nested under /home or /nix; handle it first"
  ok "nothing nested under /home or /nix"
}

# Paths (relative to the top level) from `btrfs subvolume list` output; they may contain spaces.
subvol_paths() { sed -n 's/^ID .* path //p'; }

# The installer left an empty, never-mounted top-level @home. Delete such empty leftovers.
remove_empty_leftovers() {
  local s d answer
  for s in @home @nix; do
    d=$TOP/$s
    [[ -e $d ]] || continue
    [[ $(stat -c %i "$d") == 256 ]] || die "$d exists and is not a subvolume"
    [[ -z $(find "$d" -mindepth 1 -maxdepth 1 -print -quit) ]] || die "$d exists and is not empty; look at it first"
    read -r -p "Delete the empty leftover subvolume $d (from the install)? [y/N] " answer
    [[ $answer == [yY]* ]] || die "aborted"
    btrfs subvolume delete "$d"
  done
}

# Subvolumes nested under /home or /nix would not be part of the snapshots. Offer to delete them,
# deepest first (a child's path is always longer than its parent's).
remove_nested() {
  local paths=() p
  mapfile -t paths < <(btrfs subvolume list "$TOP" | subvol_paths | grep -E '^@/(home|nix)/' \
    | awk '{ print length, $0 }' | sort -rn | cut -d' ' -f2- || true)
  (( ${#paths[@]} > 0 )) || return 0
  echo "Subvolumes nested under /home or /nix (the snapshots would not include them):"
  printf '  %s\n' "${paths[@]}"
  confirm "Delete these and all data in them? Type DELETE:" DELETE
  for p in "${paths[@]}"; do btrfs subvolume delete "$TOP/$p"; done
}

# True if the user still has a graphical session that is not on its way out, or KDE is running.
# No `| grep -q` here: with pipefail, grep's early exit makes the pipeline fail (SIGPIPE).
graphical_session_active() {
  local s class type state
  for s in $(loginctl list-sessions --no-legend | awk '{print $1}'); do
    class=$(loginctl show-session "$s" -p Class --value 2>/dev/null || true)
    type=$(loginctl show-session "$s" -p Type --value 2>/dev/null || true)
    state=$(loginctl show-session "$s" -p State --value 2>/dev/null || true)
    if [[ $class == user && ($type == wayland || $type == x11) && $state != closing ]]; then
      return 0
    fi
  done
  # NixOS wraps binaries (.kwin_wayland-wrapped), so match the command line, not the name.
  pgrep -u "$USER_NAME" -f "$KDE_PROCS" >/dev/null
}

# Moves everything at the root of snapshot $1 into $1/.old-root, then moves the contents of
# .old-root/$2 back up to the root. All renames within one subvolume, so instant.
extract() {
  local snap=$1 sub=$2
  shopt -s dotglob nullglob
  mkdir "$snap/.old-root"
  local entries=()
  for e in "$snap"/*; do [[ $e == "$snap/.old-root" ]] || entries+=("$e"); done
  mv -- "${entries[@]}" "$snap/.old-root/"
  local wanted=("$snap/.old-root/$sub"/*)
  (( ${#wanted[@]} > 0 )) || die "$snap/.old-root/$sub is empty"
  mv -- "${wanted[@]}" "$snap/"
  shopt -u dotglob nullglob
}

# Exactly the expected entries (plus .old-root) at the root of a snapshot.
expect_entries() {
  local snap=$1; shift
  local actual expected
  actual=$(cd "$snap" && find . -mindepth 1 -maxdepth 1 -printf '%f\n' | sort)
  expected=$(printf '%s\n' .old-root "$@" | sort)
  [[ $actual == "$expected" ]] || die "$snap contains: $(echo "$actual" | tr '\n' ' ') expected: $(echo "$expected" | tr '\n' ' ')"
  ok "$snap = $(echo "$actual" | tr '\n' ' ')"
}

cmd_prep() {
  need_root; start_log; ensure_e2fsprogs
  mount_top
  remove_empty_leftovers
  remove_nested
  echo "--- subvolumes:"
  check_no_nested
  for s in @home @nix; do [[ ! -e $TOP/$s ]] || die "$TOP/$s already exists"; done

  if [[ -d $TOP/@swap ]]; then ok "@swap exists"; else btrfs subvolume create "$TOP/@swap"; fi
  local f=$TOP/@swap/swapfile
  if [[ -e $f ]]; then
    # Reuse only a complete, nocow file (an interrupted mkswapfile could leave a partial one).
    if [[ $(stat -c %s "$f") != "$SWAP_BYTES" || $(lsattr "$f" | cut -d' ' -f1) != *C* ]]; then
      die "$f exists but is not a complete nocow $SWAP_SIZE file; delete it and re-run prep"
    fi
    ok "swapfile exists ($SWAP_SIZE, nocow)"
  else
    btrfs filesystem mkswapfile --size "$SWAP_SIZE" --uuid clear "$f" || { rm -f "$f"; die "mkswapfile failed"; }
  fi
  echo
  echo "Put this into hardware/home-laptop-2.nix (resumeOffset):"
  echo "    resume_offset=$(swap_offset)"
  echo "Don't run a btrfs balance between now and switch; it can move the swapfile."
}

# --- switch: state for the failure trap
SW_BEFORE=""         # system profile link before the switch, e.g. system-34-link
SW_DAEMON_STOPPED=0
NEW_LINK=/root/home-laptop-2-new-system   # GC root for the built system until it is in the profile


switch_restore() {
  local rc=$? failed=0
  # Finish the restore even if Ctrl-C is pressed again.
  trap - EXIT
  trap '' INT TERM HUP
  echo
  echo "!!! switch failed or was interrupted (exit $rc). Restoring the previous state."
  local s
  # Both were proven absent before the trap was armed, so whatever exists now is from this run.
  for s in @home @nix; do
    [[ -e $TOP/$s ]] || continue
    if btrfs subvolume delete "$TOP/$s"; then echo "deleted partial $s"; else echo "COULD NOT DELETE $TOP/$s"; failed=1; fi
  done
  local cur; cur=$(readlink "$SYS")
  if [[ -n $SW_BEFORE && $cur != "$SW_BEFORE" ]]; then
    local gen=${SW_BEFORE#system-}; gen=${gen%-link}
    local newgen=${cur#system-}; newgen=${newgen%-link}
    if nix-env -p "$SYS" --switch-generation "$gen" && nix-env -p "$SYS" --delete-generations "$newgen" \
      && "$SYS/bin/switch-to-configuration" boot; then
      echo "system profile and boot menu restored to $SW_BEFORE"
    else
      failed=1
      echo "COULD NOT restore the boot default. Pick $SW_BEFORE in the boot menu, then run:"
      echo "  sudo nix-env -p $SYS --switch-generation $gen && sudo $SYS/bin/switch-to-configuration boot"
    fi
  fi
  if (( SW_DAEMON_STOPPED )); then systemctl start nix-daemon.socket || true; fi
  if (( failed )); then
    echo "Restore was INCOMPLETE, see the messages above. Log: /root/home-laptop-2-btrfs-switch.log"
  else
    echo "Nothing was converted; the machine still boots the old layout. Log: /root/home-laptop-2-btrfs-switch.log"
  fi
  exit "$rc"
}

cmd_switch() {
  need_root
  [[ -n ${BASH_VERSION:-} ]] || die "run with bash"
  start_log
  cd /

  if graphical_session_active; then
    die "a graphical KDE session is still active; log out of KDE first"
  fi
  ok "no graphical session"

  mount_top
  check_no_nested
  for s in @home @nix; do [[ ! -e $TOP/$s ]] || die "$TOP/$s already exists (from an earlier run?)"; done
  [[ -f $TOP/@swap/swapfile ]] || die "no swapfile; run prep first"
  local offset; offset=$(swap_offset)
  grep -q "resumeOffset = \"$offset\";" "$REPO/hardware/home-laptop-2.nix" \
    || die "resumeOffset in hardware/home-laptop-2.nix is not $offset"
  ok "resume_offset=$offset is in the config"
  # The restore on failure returns to the current default, so that must be an old-layout generation.
  if grep -q 'subvol=@home' "$SYS/etc/fstab"; then
    die "the boot default $(readlink "$SYS") already uses the new layout; make an old-layout generation the default first"
  fi
  ok "boot default $(readlink "$SYS") is the old layout"

  echo "--- building the new system (changes nothing yet)"
  nix build "$REPO#nixosConfigurations.home-laptop-2.config.system.build.toplevel" --out-link "$NEW_LINK"
  local new; new=$(readlink -f "$NEW_LINK")
  grep -q 'subvol=@home' "$new/etc/fstab" || die "new system's fstab has no subvol=@home"
  grep -q "resume_offset=$offset" "$new/kernel-params" || die "new system lacks resume_offset=$offset"
  ok "built $new"

  confirm "Convert now? Type yes:" yes

  # Stop everything of the user's that could write to /home after the snapshot. The TTY login
  # shell, sudo and this script live in the session scope, not in user@.service, and survive.
  local uid; uid=$(id -u "$USER_NAME")
  if [[ -d /run/user/$uid ]]; then
    runuser -u "$USER_NAME" -- env XDG_RUNTIME_DIR="/run/user/$uid" podman stop -a || true
  fi
  systemctl stop "user@$uid.service" || true
  if pgrep -u "$USER_NAME" -f "$PODMAN_PROCS" >/dev/null; then
    die "podman processes still running for $USER_NAME: $(pgrep -u "$USER_NAME" -af "$PODMAN_PROCS" | tr '\n' ';')"
  fi
  ok "user services and containers stopped"

  # Order: profile -> snapshot -> boot entry. The boot menu only changes in the very last step, so
  # a crash or power loss before that still boots the old layout.
  SW_BEFORE=$(readlink "$SYS")
  trap switch_restore EXIT
  trap 'exit 130' INT TERM HUP

  systemctl stop nix-daemon.socket nix-daemon.service
  SW_DAEMON_STOPPED=1
  nix-env -p "$SYS" --set "$new"
  [[ $(readlink -f "$SYS") == "$new" ]] || die "system profile did not switch to $new"
  ok "system profile: $(readlink "$SYS") (was $SW_BEFORE); boot menu unchanged so far"
  sync

  btrfs subvolume snapshot "$TOP/@" "$TOP/@home"
  btrfs subvolume snapshot "$TOP/@" "$TOP/@nix"
  extract "$TOP/@home" home
  extract "$TOP/@nix" nix
  expect_entries "$TOP/@home" "$USER_NAME"
  expect_entries "$TOP/@nix" store var
  [[ $(readlink "$TOP/@nix/var/nix/profiles/system") == "$(readlink "$SYS")" ]] \
    || die "@nix has a different system profile than the running /nix"
  ok "@nix system profile matches"
  sync

  echo "--- installing the boot entry (last step)"
  "$SYS/bin/switch-to-configuration" boot
  sync

  # Success: from here on the conversion stands.
  trap - EXIT INT TERM HUP
  rm -f "$NEW_LINK"
  echo
  echo "Converted. The new layout is the boot default. Don't use the machine until it has rebooted"
  echo "(anything written to /home now ends up in the old copy). After the reboot run:"
  echo "  sudo bash $0 verify"
  local answer
  read -r -p "Reboot now? [Y/n] " answer
  if [[ $answer == [nN]* ]]; then
    echo "Not rebooting. Reboot soon: systemctl reboot"
  else
    systemctl reboot
  fi
}

cmd_verify() {
  local fail=0
  check() { if eval "$2"; then ok "$1"; else echo "FAIL:  $1"; fail=1; fi; }
  for m in / /nix /home /swap; do
    local sub=@${m#/}; [[ $m == / ]] && sub=@
    check "$m is [/$sub]" "[[ \$(findmnt -no FSROOT -M $m) == /$sub && \$(findmnt -no UUID -M $m) == $ROOT_UUID ]]"
  done
  for m in / /nix /home; do
    check "$m has compress=zstd:1,noatime" "findmnt -no OPTIONS -M $m | tr , '\\n' | grep -cxE 'noatime|compress=zstd:1' | grep -qx 2"
  done
  check "swap is /swap/swapfile" "swapon --show=NAME --noheadings | grep -qx /swap/swapfile"
  check "zswap enabled" "[[ \$(cat /sys/module/zswap/parameters/enabled) == Y ]]"
  local want; want=$(grep -o 'resume_offset=[0-9]*' /proc/cmdline | cut -d= -f2 || true)
  if [[ $EUID -eq 0 ]]; then
    local actual; actual=$(btrfs inspect-internal map-swapfile -r /swap/swapfile 2>/dev/null || true)
    check "resume_offset on cmdline ($want) matches the swapfile ($actual)" "[[ -n '$want' && '$want' == '$actual' ]]"
  else
    echo "SKIP:  resume_offset vs swapfile (needs sudo)"
  fi
  check "hibernate available" "grep -qw disk /sys/power/state"
  check "nix-gc.timer active" "systemctl is-active -q nix-gc.timer"
  check "btrfs scrub timer active" "systemctl list-timers --all --no-legend | grep -c btrfs-scrub | grep -qv '^0$'"
  check "no failed units" "[[ -z \$(systemctl --failed --no-legend) ]]"
  if (( fail == 0 )); then
    echo "All checks passed. Next: test 'systemctl hibernate'. Avoid nixos-rebuild until you have run cleanup"
    echo "(GC plus a rebuild removes the boot entry you would roll back to)."
  else
    echo "Some checks failed."
    return 1
  fi
}

cmd_cleanup() {
  need_root; start_log; ensure_e2fsprogs
  for m in / /nix /home; do
    local sub=@${m#/}; [[ $m == / ]] && sub=@
    [[ $(findmnt -no FSROOT -M "$m") == "/$sub" ]] || die "$m is not mounted from $sub; not on the new layout"
  done
  mount_top
  local marker=$TOP/@home/.old-root
  local targets=("$TOP/@home/.old-root" "$TOP/@nix/.old-root" "$TOP/@/home" "$TOP/@/nix")
  for t in "${targets[@]}"; do
    [[ -d $t ]] || die "$t missing"
    ! mountpoint -q "$t" || die "$t is a mount point"
  done

  # Work done while booted into the old generation after the switch lives only in @/home.
  local newer
  newer=$(find "$TOP/@/home" "$TOP/@/nix/var" -newer "$marker" -print 2>/dev/null | head -20 || true)
  if [[ -n $newer ]]; then
    echo "WARNING: these files in the OLD copy changed after the switch (were you rolled back?):"
    echo "$newer"
    echo "Copy anything you need from $TOP/@/home first."
    confirm "Type DELETE-ANYWAY to delete them too:" DELETE-ANYWAY
  fi

  echo "Will delete:"
  echo "  $TOP/@home/.old-root and $TOP/@nix/.old-root  (snapshot leftovers)"
  echo "  everything inside $TOP/@/home: $(find "$TOP/@/home" -mindepth 1 -maxdepth 1 -printf '%f ')"
  echo "  everything inside $TOP/@/nix:  $(find "$TOP/@/nix" -mindepth 1 -maxdepth 1 -printf '%f ')"
  echo "After this, older generations (single-@ layout) can no longer boot."
  confirm "Type DELETE to continue:" DELETE

  # /var/empty is chattr +i on NixOS and the snapshots kept the flag.
  local e
  for e in "$TOP/@home/.old-root/var/empty" "$TOP/@nix/.old-root/var/empty"; do
    [[ -e $e ]] && chattr -i "$e"
  done
  rm -rf --one-file-system -- "$TOP/@home/.old-root" "$TOP/@nix/.old-root"
  find "$TOP/@/home" "$TOP/@/nix" -mindepth 1 -maxdepth 1 -exec rm -rf --one-file-system -- {} +
  sync
  ok "deleted"
  btrfs filesystem usage -h /
  echo "Also delete the old generations: sudo nix-collect-garbage --delete-older-than 1d && sudo nixos-rebuild boot --flake $FLAKE"
}

cmd_compress() {
  need_root; start_log
  mount_top
  [[ ! -e $TOP/@home/.old-root && ! -e $TOP/@nix/.old-root ]] \
    || die "run cleanup first; defragmenting now would unshare extents and use extra space"
  # Through the top-level mount: /nix/store itself is a read-only bind mount.
  local dirs=("$TOP/@nix/store" "$TOP/@home")
  echo "--- before"; nix-shell -p compsize --run "compsize -x ${dirs[*]}" || true
  for d in "${dirs[@]}"; do
    echo "--- recompressing $d (online, takes a while)"
    btrfs filesystem defragment -r -czstd "$d" || echo "some files were skipped (e.g. in use)"
  done
  echo "--- after"; nix-shell -p compsize --run "compsize -x ${dirs[*]}" || true
}

CMD=${1:-}
case $CMD in
  prep | switch | verify | cleanup | compress) "cmd_$CMD" ;;
  *) die "usage: sudo bash $0 prep|switch|verify|cleanup|compress" ;;
esac
