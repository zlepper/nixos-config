{
  pkgs,
  unstable,
  lib,
  ...
}:

let
  runtimeDeps = lib.makeLibraryPath [ pkgs.libpcap ];

  rr = unstable.jetbrains.rust-rover;

  rust-rover = pkgs.symlinkJoin {
    name = "rust-rover";
    paths = [ rr ];
    buildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram $out/bin/rust-rover \
        --suffix "LIBPCAP_LIBDIR" : "${runtimeDeps}" \
    '';
  };

  # nixpkgs' rustup patchelfs downloaded toolchains to the loader of the glibc it was
  # built against. That reference lives outside the store, so once a nixpkgs bump moves
  # rustup to a new glibc and the old one is GC'd, those toolchains fail with
  # "cannot execute: required file not found". Uninstall them up front instead;
  # rustup re-installs on demand (rust-toolchain.toml or the default toolchain).
  rustupLoader = pkgs.stdenv.cc.bintools.dynamicLinker;
in
{
  home.activation.purgeStaleRustupToolchains = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    for tc in "''${RUSTUP_HOME:-$HOME/.rustup}"/toolchains/*; do
      # Skip `rustup toolchain link`ed toolchains and anything without a rustc binary.
      [ -d "$tc" ] && [ ! -L "$tc" ] && [ -f "$tc/bin/rustc" ] || continue
      loader=$(${pkgs.patchelf}/bin/patchelf --print-interpreter "$tc/bin/rustc" 2>/dev/null) || continue
      if [ "$loader" != "${rustupLoader}" ]; then
        name="''${tc##*/}"
        echo "Purging rustup toolchain $name (patched for stale loader $loader)"
        run ${pkgs.rustup}/bin/rustup toolchain uninstall "$name" \
          || echo "warning: failed to uninstall rustup toolchain $name" >&2
      fi
    done
  '';

  home.packages = [
    rust-rover
    pkgs.rustup
    pkgs.clang
    pkgs.heaptrack
    pkgs.cargo-expand
    pkgs.gnumake
    pkgs.cargo-nextest
    pkgs.wasm-tools
    pkgs.wasmtime
    pkgs.wkg
  ];
}
