{ cf-nix-cache, ... }:

# Private binary cache on Cloudflare (https://github.com/zlepper/cf-nix-cache).
# Each host authenticates with its own key, generated at
# /var/lib/cf-nix-cache/ssh_host_ed25519_key on the first switch. Enroll it once, from a
# machine with your GitHub SSH key in the agent:
#
#   cf-nix-cache keys add --role push --name <host> "$(sudo cat /var/lib/cf-nix-cache/ssh_host_ed25519_key.pub)"
#   sudo systemctl start cf-nix-cache-login
{
  imports = [ cf-nix-cache.nixosModules.default ];

  services.cf-nix-cache = {
    enable = true;
    url = "https://cf-nix-cache.zlepper.workers.dev";
    publicKey = "cf-nix-cache-zlepper-1:jLx/XLsAoplveTJERvTMKiJOY5manU4uvBngrf7C+s4=";
    # Push the closure of each activated system (switch and boot), not every build (e.g. `nix develop`),
    # with the host key (never through the 1Password agent).
    autoPush.enable = true;
  };
}
