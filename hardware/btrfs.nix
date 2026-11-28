# Shared settings for hosts whose system disk is btrfs.
{ ... }:

{
  # Mount options for every btrfs subvolume mount: `options = [ "subvol=@x" ] ++ btrfsOpts;`
  # Compression is effectively filesystem-wide, so all mounts of one filesystem should agree.
  _module.args.btrfsOpts = [
    "compress=zstd:1"
    "noatime"
  ];

  # Monthly scrub. The module's default picks one mount point per btrfs device, so subvolume mounts
  # of the same filesystem are scrubbed once.
  services.btrfs.autoScrub.enable = true;

  # Compressed RAM cache in front of the disk swap. The lowprio/claude/codex scopes are memory-capped
  # (resourceLimits) and spill into swap, so most swap-ins are served from RAM. The shrinker writes
  # cold pages back to the device instead of letting the pool fill up.
  boot.kernelParams = [
    "zswap.enabled=1"
    "zswap.compressor=zstd"
    "zswap.shrinker_enabled=1"
  ];
}
