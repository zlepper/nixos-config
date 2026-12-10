{
  lib,
  pkgs,
  config,
  ...
}:

let
  cfg = config.resourceLimits;
  properties = [
    "Delegate=yes"
    "CPUWeight=10"
    "IOWeight=10"
  ]
  ++ lib.optional (cfg.memoryHigh != null) "MemoryHigh=${cfg.memoryHigh}"
  ++ lib.optional (cfg.memoryMax != null) "MemoryMax=${cfg.memoryMax}"
  ++ lib.optional (cfg.cpuCores != null) "CPUQuota=${toString (cfg.cpuCores * 100)}%";
  lowPriorityCommand = pkgs.writeShellScriptBin "lowprio" ''
    ${cfg.runPrefix} -- "$@"
  '';

  # Podman's split cgroup mode (/etc/containers/lowprio.conf) moves every process of the
  # caller's cgroup into a `runtime` child on each container start. Called repeatedly from
  # one scope, it nests the whole scope one level deeper every time, and concurrent calls
  # race. So the scope's command runs in the leaf `main`, and every podman/docker call first
  # moves into a leaf of its own beside it, which is all that split mode then moves.
  # crun enables the cgroup controllers along the way itself.
  ownCgroup = ''
    read -r cgroup </proc/self/cgroup
    cgroup=/sys/fs/cgroup''${cgroup#0::}
  '';
  enterScope = pkgs.writeShellScript "lowprio-enter" ''
    [[ ''${1-} == -- ]] && shift
    ${ownCgroup}
    mkdir "$cgroup/main" 2>/dev/null && echo $$ >"$cgroup/main/cgroup.procs" 2>/dev/null
    export PATH=${containerWrappers}/bin:$PATH
    exec "$@"
  '';
  containerWrappers = pkgs.symlinkJoin {
    name = "lowprio-container-wrappers";
    paths = map (name:
      pkgs.writeShellScriptBin name ''
        ${ownCgroup}
        if [[ $cgroup == *.scope/main ]]; then
          scope=''${cgroup%/main}
          # Leaves of finished calls; busy ones refuse rmdir
          rmdir "$scope"/podman-*/runtime "$scope"/podman-* 2>/dev/null
          mkdir -p "$scope/podman-$$" && echo $$ >"$scope/podman-$$/cgroup.procs" 2>/dev/null
        fi
        exec /run/current-system/sw/bin/${name} "$@"
      '') [ "podman" "docker" ];
  };
in
{
  options.resourceLimits = with lib; {
    memoryHigh = mkOption {
      type = types.nullOr types.str;
      default = "30G";
      description = "MemoryHigh for low-priority scopes (lowprio, claude, codex). null disables it.";
    };
    memoryMax = mkOption {
      type = types.nullOr types.str;
      default = "32G";
      description = "MemoryMax for low-priority scopes. null disables it.";
    };
    cpuCores = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      description = "Number of cores' worth of CPU time (CPUQuota) the whole scope may use. null means unlimited.";
    };
    runPrefix = mkOption {
      type = types.str;
      readOnly = true;
      internal = true;
      description = "Shell snippet that runs the rest of the line in a low-priority scope; append `-- <command>`. The command runs in the scope's leaf cgroup `main`.";
    };
  };

  config = {
    resourceLimits.runPrefix = ''
      export CONTAINERS_CONF_OVERRIDE=/etc/containers/lowprio.conf
      ${lib.optionalString (cfg.cpuCores != null) ''
        # .NET only reads the CPU quota of its own cgroup, so pin it for nested cgroups too
        export DOTNET_PROCESSOR_COUNT=${toString cfg.cpuCores}
      ''}
      # Private MSBuild node / compiler server pool per invocation, so builds neither use
      # workers outside this scope nor share them with other low-priority instances
      export MSBUILDNODEHANDSHAKESALT="lowprio-$$"
      export SharedCompilationId="lowprio-$$"
      # No exec: Konsole moves the terminal's foreground process group leader into its tab
      # cgroup, so the leader must stay outside the scope or the scope gets emptied
      ${pkgs.systemd}/bin/systemd-run --user --scope --quiet ${
        lib.escapeShellArgs (
          lib.concatMap (p: [
            "-p"
            p
          ]) properties
        )
      } -- ${enterScope}'';

    home.packages = [ lowPriorityCommand ];
  };
}
