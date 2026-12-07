# Edit this configuration file to define what should be installed on
# your system.  Help is available in the configuration.nix(5) man page
# and in the NixOS manual (accessible by running ‘nixos-help’).

{ pkgs, username, ... }:

{
  imports = [
    ./gc.nix
    ./software/binary-cache.nix
    ./software/tailscale.nix
    ./software/fish.nix
    ./software/docker.nix
    ./locale.nix
  ];

  # Bootloader.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  # Enable networking
  networking.networkmanager.enable = true;

  # Enable the X11 windowing system.
  services.xserver.enable = true;

  # Enable the KDE Plasma Desktop Environment.
  services.displayManager.sddm.enable = true;
  # services.xserver.desktopManager.plasma5.enable = true;
  services.desktopManager.plasma6.enable = true;
  services.displayManager.sddm.wayland.enable = true;
  programs.xwayland.enable = true;

  # Enable CUPS to print documents.
  services.printing.enable = true;

  # Enable sound with pipewire.
  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
    # If you want to use JACK applications, uncomment this
    #jack.enable = true;

    # use the example session manager (no others are packaged yet so this is enabled by default,
    # no need to redefine it in your config for now)
    #media-session.enable = true;
  };

  # Enable touchpad support (enabled default in most desktopManager).
  # services.xserver.libinput.enable = true;

  # Define a user account. Don't forget to set a password with ‘passwd’.
  users.users.${username} = {
    isNormalUser = true;
    description = "Rasmus";
    extraGroups = [
      "networkmanager"
      "wheel"
      "video"
    ];
  };

  # Enable automatic login for the user.
  services.displayManager.autoLogin.enable = false;
  services.displayManager.autoLogin.user = username;

  # Allow unfree packages
  nixpkgs.config.allowUnfree = true;

  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  # List packages installed in system profile. To search, run:
  # $ nix search wget
  environment.systemPackages = with pkgs; [
    vim
    git
    speedcrunch
  ];

  # Permit every package nixpkgs marks as insecure (knownVulnerabilities).
  nixpkgs.config.allowInsecurePredicate = _: true;

  # Set vim as the default editor
  environment.variables.EDITOR = "vim";

  # Lets podman run inside the delegated scopes of the lowprio-wrapped claude/codex
  environment.etc."containers/lowprio.conf".text = ''
    [containers]
    cgroups = "split"
  '';

  # Automatically enable numlock on login
  services.displayManager.sddm.autoNumlock = true;

  programs._1password.enable = true;
  programs._1password-gui = {
    enable = true;
    # Certain features, including CLI integration and system authentication support,
    # require enabling PolKit integration on some desktop environments (e.g. Plasma).
    polkitPolicyOwners = [ username ];
  };

  programs.gnupg.agent.enable = true;

  # Enable the OpenSSH daemon.
  # services.openssh.enable = true;

  # Open ports in the firewall.
  networking.firewall.allowedTCPPorts = [ ];
  # networking.firewall.allowedUDPPorts = [ ... ];
  # Or disable the firewall altogether.
  # networking.firewall.enable = false;

  programs.nix-ld.enable = true;

  # Opt-in since 26.11; Plasma's kio-fuse, envfs and sshfs/rclone mounts need the fusermount wrapper.
  programs.fuse.enable = true;

  # Remove once https://github.com/NixOS/nixpkgs/issues/499166 is fixed
  documentation.doc.enable = false;

}
