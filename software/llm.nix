{
  pkgs,
  unstable,
  config,
  ...
}:

let
  instructions = builtins.readFile ./code-agent-instructions.md;

  # procps with pkill/pgrep replaced by stubs that refuse. Agents' patterns tend to match
  # their own shell command line, so pgrep finds itself and pkill kills the agent.
  agentProcps = pkgs.symlinkJoin {
    name = "procps-agent";
    paths = [ pkgs.procps ];
    postBuild = ''
      for tool in pkill pgrep; do
        rm "$out/bin/$tool"
        cat >"$out/bin/$tool" <<EOF
      #!${pkgs.runtimeShell}
      echo "$tool is disabled for coding agents: its patterns match the agent's own command line." >&2
      echo "Find the PID with 'ps -eo pid,ppid,args' (or keep \\\$! when starting a background job) and use 'kill <pid>'." >&2
      exit 1
      EOF
        chmod +x "$out/bin/$tool"
      done
    '';
  };

  mkAgent =
    name: pkg:
    pkgs.writeShellScriptBin name ''
      export PATH=${agentProcps}/bin:$PATH
      ${config.resourceLimits.runPrefix} -- ${pkg}/bin/${name} "$@"
    '';
in
{
  home.file.".config/github-copilot/intellij/global-copilot-instructions.md".text = instructions;
  home.file.".claude/CLAUDE.md".text = instructions;
  home.file.".codex/AGENTS.md".text = instructions;

  home.packages = [
    # Its wrapper prepends procps to PATH, ahead of anything mkAgent adds
    (mkAgent "claude" (unstable.claude-code.override { procps = agentProcps; }))
    (mkAgent "codex" unstable.codex)
  ];
}
