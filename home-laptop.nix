{ unstable, ... }:

{
  imports = [
    ./hardware/home-laptop.nix
    ./configuration.nix
    ./gaming.nix
    ./hardware/virtualization.nix
    ./hardware/always-on.nix
    ./software/home-assistant-vm.nix
  ];

  networking.hostName = "home-laptop";

  use-home-manager.enable = true;

  environment.systemPackages = [
    unstable.claude-code
  ];

  # This value determines the NixOS release from which the default
  # settings for stateful data, like file locations and database versions
  # on your system were taken. It‘s perfectly fine and recommended to leave
  # this value at the release version of the first install of this system.
  # Before changing this value read the documentation for this option
  # (e.g. man configuration.nix or on https://nixos.org/nixos/options.html).
  system.stateVersion = "23.11"; # Did you read the comment?
}
