# Home Assistant OS as a libvirt/KVM VM.
#
# HAOS updates itself (OS, core and apps) through its Supervisor; Nix only provides the
# first-install image and keeps the VM/network definitions in sync. Tailscale access is the
# official Tailscale app (formerly "add-on") inside HA.
#
# Networking: the host is on WiFi, and a WiFi client can only send frames from its own MAC,
# so the VM cannot be bridged onto the LAN. It sits behind NAT instead, with mDNS reflected
# by avahi and selected ports forwarded from the LAN. Once the host is wired, switch the
# domain's <interface> to a bridge on the wired NIC and drop the NAT/forward/reflector/IPv6
# proxy parts.
#
# IPv6 (needed for Matter) is routed, not NATed: the VM gets an address inside the LAN's /64
# (radvd on the bridge, prefix not on-link, so the VM sends everything via the host), the
# host routes that /128 to the bridge, and ndppd answers neighbor solicitations for it on
# the LAN so other devices see the VM as on-link.
#
# Changes to the XML below update libvirt's persistent definition on rebuild, but only take
# effect when the VM is cold-started (`virsh shutdown homeassistant && virsh start homeassistant`).
# A rebuild never restarts HA by itself. Edit here, not in virt-manager.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  vmName = "homeassistant";
  networkName = "homeassistant";
  bridgeName = "virbr-ha";

  # Only used to create the disk the first time; HAOS updates itself afterwards.
  haosVersion = "18.4";
  haosImage = pkgs.fetchurl {
    url = "https://github.com/home-assistant/operating-system/releases/download/${haosVersion}/haos_ova-${haosVersion}.qcow2.xz";
    hash = "sha256-dW7EhbGxUwmcpT6Ipe69Y6gB1Wt5Gv5cbWPvlKNdwC0=";
  };

  memoryGiB = 16;
  vcpus = 4;
  diskSize = "128G";
  diskPath = "/var/lib/libvirt/images/${vmName}.qcow2";

  # Fixed identities so `virsh define` / `net-define` update the existing objects in place.
  domainUuid = "f9ded420-8579-431d-9230-b009ebea287a";
  networkUuid = "19c66e79-bc75-478a-a670-d55453636748";
  vmMac = "52:54:00:a1:38:5e";

  hostIp = "192.168.150.1";
  vmIp = "192.168.150.10";

  lanInterface = "wlp3s0";
  # The host's LAN address (DHCP reservation in the router). ha.zlepper.dk resolves here.
  hostLanIp = "192.168.0.131";

  # The LAN's IPv6 /64. The router does no IPv6; this ULA prefix is advertised by the IKEA
  # DIRIGERA hub (Thread border router). If the hub is reset or the router starts doing
  # IPv6, update it from `ip -6 route show dev wlp3s0`.
  lanIpv6Prefix = "fdc3:afcb:35d0:1138";
  # EUI-64 address derived from vmMac. HAOS must use `ipv6 addr_gen_mode eui64` and
  # `ip6_privacy disabled` (set with `ha network update enp1s0 ...`) so it picks exactly this.
  vmIpv6 = "${lanIpv6Prefix}:5054:ff:fea1:385e";

  # Wake-on-LAN relay (see below): HA sends to hostIp:wolPort, the host re-broadcasts here.
  lanBroadcast = "192.168.0.255";
  wolPort = 9;
  # TCP ports forwarded from the host's LAN address to HA.
  # 80: HA serves its UI on port 80 in this VM (not the usual 8123).
  # 1400: Sonos speakers push events back to HA here. HA must advertise the host's LAN address
  #       for this (`sonos: media_player: advertise_addr:` in HA's configuration.yaml).
  # 9000: OCPP central system (the "ocpp" integration); the Autel car charger connects here.
  lanForwardPorts = [
    80
    1400
    9000
  ];
  # LAN 443 (https://ha.zlepper.dk) goes to the "NGINX Home Assistant SSL proxy" app, which
  # publishes on 8443 inside the VM: Docker publishes app ports on every VM address, and the
  # Tailscale app already serves the ts.net URL on 443 of HA's tailnet IP.
  haHttpsVmPort = 8443;

  # USB radios (Zigbee/Z-Wave/Thread) to pass through, e.g. { vendor = "0x10c4"; product = "0xea60"; }.
  # Find the IDs with `nix-shell -p usbutils --run lsusb`. The VM still boots if a device is missing,
  # but a device plugged in after the VM started is only attached on the VM's next cold start.
  usbDevices = [ ];

  usbHostdevXml = lib.concatMapStrings (dev: ''
    <hostdev mode='subsystem' type='usb' managed='yes'>
      <source startupPolicy='optional'>
        <vendor id='${dev.vendor}'/>
        <product id='${dev.product}'/>
      </source>
    </hostdev>
  '') usbDevices;

  # forward mode 'open': libvirt adds no firewall rules (its NAT mode would reject the inbound
  # port forwards). NAT, forwarding and the firewall are handled by NixOS below.
  networkXml = pkgs.writeText "${networkName}-network.xml" ''
    <network>
      <name>${networkName}</name>
      <uuid>${networkUuid}</uuid>
      <forward mode='open'/>
      <bridge name='${bridgeName}' stp='on' delay='0'/>
      <ip address='${hostIp}' netmask='255.255.255.0'>
        <dhcp>
          <range start='192.168.150.100' end='192.168.150.200'/>
          <host mac='${vmMac}' name='${vmName}' ip='${vmIp}'/>
        </dhcp>
      </ip>
    </network>
  '';

  domainXml = pkgs.writeText "${vmName}-domain.xml" ''
    <domain type='kvm'>
      <name>${vmName}</name>
      <uuid>${domainUuid}</uuid>
      <description>Home Assistant OS. Managed by NixOS (software/home-assistant-vm.nix).</description>
      <memory unit='GiB'>${toString memoryGiB}</memory>
      <currentMemory unit='GiB'>${toString memoryGiB}</currentMemory>
      <vcpu placement='static'>${toString vcpus}</vcpu>
      <os firmware='efi'>
        <type arch='x86_64' machine='q35'>hvm</type>
        <firmware>
          <feature enabled='no' name='secure-boot'/>
          <feature enabled='no' name='enrolled-keys'/>
        </firmware>
        <boot dev='hd'/>
      </os>
      <features>
        <acpi/>
        <apic/>
      </features>
      <cpu mode='host-passthrough' check='none' migratable='on'/>
      <clock offset='utc'>
        <timer name='rtc' tickpolicy='catchup'/>
        <timer name='pit' tickpolicy='delay'/>
        <timer name='hpet' present='no'/>
      </clock>
      <on_poweroff>destroy</on_poweroff>
      <on_reboot>restart</on_reboot>
      <on_crash>restart</on_crash>
      <pm>
        <suspend-to-mem enabled='no'/>
        <suspend-to-disk enabled='no'/>
      </pm>
      <devices>
        <disk type='file' device='disk'>
          <driver name='qemu' type='qcow2' discard='unmap'/>
          <source file='${diskPath}'/>
          <target dev='vda' bus='virtio'/>
        </disk>
        <controller type='usb' model='qemu-xhci' ports='15'/>
        <interface type='network'>
          <source network='${networkName}'/>
          <mac address='${vmMac}'/>
          <model type='virtio'/>
        </interface>
        <serial type='pty'>
          <target type='isa-serial' port='0'>
            <model name='isa-serial'/>
          </target>
        </serial>
        <console type='pty'>
          <target type='serial' port='0'/>
        </console>
        <channel type='unix'>
          <target type='virtio' name='org.qemu.guest_agent.0'/>
        </channel>
        <graphics type='spice' autoport='yes'>
          <listen type='address' address='127.0.0.1'/>
        </graphics>
        <video>
          <model type='virtio' heads='1' primary='yes'/>
        </video>
        <memballoon model='virtio'/>
        <rng model='virtio'>
          <backend model='random'>/dev/urandom</backend>
        </rng>
        ${usbHostdevXml}
      </devices>
    </domain>
  '';

  # libvirt disables IPv6 on bridges whose network has no IPv6 address, and the /128 route
  # disappears with the bridge, so this runs whenever the network starts (libvirt hook) and
  # once after provisioning (homeassistant-vm-ipv6). Idempotent.
  ipv6BridgeSetup = pkgs.writeShellScript "homeassistant-ipv6-bridge-setup" ''
    set -euo pipefail
    PATH=${
      lib.makeBinPath [
        pkgs.iproute2
        pkgs.procps
        config.systemd.package
      ]
    }
    sysctl -q -w net.ipv6.conf.${bridgeName}.disable_ipv6=0 \
                 net.ipv6.conf.${bridgeName}.accept_ra=0 \
                 net.ipv6.conf.${bridgeName}.autoconf=0
    ip -6 route replace ${vmIpv6}/128 dev ${bridgeName}
    # radvd only starts advertising once the bridge has a link-local address.
    systemctl --no-block try-restart radvd.service
  '';

  virshPath = [ config.virtualisation.libvirtd.package ];

  # Shared shell helpers for the units below.
  virshPrelude = ''
    set -euo pipefail
    virsh() { command virsh --connect qemu:///system "$@"; }
    domstate() { virsh domstate ${vmName} 2>/dev/null || echo missing; }
    start_vm() {
      if [ "$(domstate)" = "shut off" ]; then
        # libvirtd's own autostart may win the race; that's fine.
        virsh start ${vmName} || [ "$(domstate)" = running ]
      fi
    }
  '';
in
{
  # Shut HAOS down cleanly (instead of suspending it) when the host shuts down.
  virtualisation.libvirtd.onShutdown = "shutdown";

  systemd.services.homeassistant-vm = {
    description = "Provision and start the Home Assistant OS VM";
    wantedBy = [ "multi-user.target" ];
    requires = [ "libvirtd.service" ];
    after = [ "libvirtd.service" ];
    path = virshPath ++ [
      config.virtualisation.libvirtd.qemu.package
      pkgs.xz
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = virshPrelude + ''
      if [ ! -e ${diskPath} ]; then
        echo "Creating ${diskPath} from HAOS ${haosVersion}"
        mkdir -p "$(dirname ${diskPath})"
        tmp=${diskPath}.tmp
        rm -f "$tmp"
        xz -dc ${haosImage} > "$tmp"
        qemu-img resize -f qcow2 "$tmp" ${diskSize}
        mv "$tmp" ${diskPath}
      fi

      virsh net-define ${networkXml}
      virsh net-autostart ${networkName}
      if ! virsh net-list --name | grep -x ${networkName} >/dev/null; then
        virsh net-start ${networkName}
      fi

      virsh define ${domainXml}
      virsh autostart ${vmName}
      start_vm
    '';
  };

  # Hibernation (the low-battery failsafe in hardware/always-on.nix) first shuts HA down
  # gracefully, so the guest is consistent on disk even if the host's resume fails.
  systemd.services.homeassistant-vm-pre-hibernate = {
    description = "Shut down the Home Assistant VM before hibernation";
    wantedBy = [ "hibernate.target" ];
    before = [ "systemd-hibernate.service" ];
    path = virshPath;
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "10min";
    };
    script = virshPrelude + ''
      state=$(domstate)
      case "$state" in
        running) ;;
        paused)
          virsh managedsave ${vmName}
          exit 0
          ;;
        *) exit 0 ;;
      esac

      virsh shutdown ${vmName}
      for _ in $(seq 180); do
        if [ "$(domstate)" = "shut off" ]; then
          exit 0
        fi
        sleep 1
      done

      echo "HAOS did not shut down within 3 minutes; saving its state to disk instead" >&2
      virsh managedsave ${vmName}
    '';
  };

  systemd.services.homeassistant-vm-post-resume = {
    description = "Start the Home Assistant VM after resuming from hibernation";
    wantedBy = [ "hibernate.target" ];
    after = [ "systemd-hibernate.service" ];
    path = virshPath;
    serviceConfig.Type = "oneshot";
    script = virshPrelude + ''
      start_vm
    '';
  };

  networking.nat = {
    enable = true;
    internalInterfaces = [ bridgeName ];
    externalInterface = lanInterface;
    forwardPorts =
      map (port: {
        sourcePort = port;
        proto = "tcp";
        destination = "${vmIp}:${toString port}";
      }) lanForwardPorts
      ++ [
        {
          sourcePort = 443;
          proto = "tcp";
          destination = "${vmIp}:${toString haHttpsVmPort}";
        }
      ];
    # Hairpin for https://ha.zlepper.dk (HA's internal_url) from the host itself and from the VM,
    # which forwardPorts doesn't cover (it only matches traffic arriving on lanInterface). Not
    # loopbackIPs: with internalInterfaces set, its iptables backend emits `-i` in POSTROUTING.
    # The nixos-nat-* chains are flushed when the NAT setup stops, so no extraStopCommands.
    extraCommands = ''
      iptables -w -t nat -A nixos-nat-out -d ${hostLanIp} -p tcp --dport 443 \
        -j DNAT --to-destination ${vmIp}:${toString haHttpsVmPort}
      iptables -w -t nat -A nixos-nat-pre -i ${bridgeName} -d ${hostLanIp} -p tcp --dport 443 \
        -j DNAT --to-destination ${vmIp}:${toString haHttpsVmPort}
      # The VM reaching itself through the host: masquerade so replies come back via the host.
      iptables -w -t nat -A nixos-nat-post -s ${vmIp} -d ${vmIp} -p tcp --dport ${toString haHttpsVmPort} \
        -j MASQUERADE
    '';
  };

  # DHCP and DNS from libvirt's dnsmasq for the VM, and the Wake-on-LAN relay.
  networking.firewall.interfaces.${bridgeName} = {
    allowedUDPPorts = [
      53
      67
      wolPort
    ];
    allowedTCPPorts = [ 53 ];
  };

  # --- IPv6 (see the header comment) ---
  boot.kernel.sysctl."net.ipv6.conf.all.forwarding" = 1;

  virtualisation.libvirtd.hooks.network."homeassistant-ipv6" =
    pkgs.writeShellScript "homeassistant-ipv6-hook" ''
      # Args: <network> <operation> <sub-operation> <extra>
      if [ "$1" = ${networkName} ] && [ "$2" = started ]; then
        exec ${ipv6BridgeSetup}
      fi
    '';

  systemd.services.homeassistant-vm-ipv6 = {
    description = "Route IPv6 to the Home Assistant VM";
    wantedBy = [ "multi-user.target" ];
    requires = [ "homeassistant-vm.service" ];
    after = [ "homeassistant-vm.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = ipv6BridgeSetup;
    };
  };

  services.radvd = {
    enable = true;
    config = ''
      interface ${bridgeName} {
        IgnoreIfMissing on;
        AdvSendAdvert on;
        MaxRtrAdvInterval 100;
        # Not on-link: the VM sends all IPv6 traffic, including to LAN devices, via the host.
        prefix ${lanIpv6Prefix}::/64 {
          AdvOnLink off;
          AdvAutonomous on;
        };
      };
    '';
  };

  services.ndppd = {
    enable = true;
    proxies.${lanInterface}.rules."${vmIpv6}/128".method = "static";
  };

  # --- Wake-on-LAN relay ---
  # A broadcast from the VM never leaves the NAT network. HA sends magic packets to the host's
  # bridge address instead (wake_on_lan broadcast_address = hostIp, port = wolPort), and this
  # re-broadcasts each one on the LAN. Bound to hostIp, so its own LAN broadcast can't loop back.
  systemd.services.homeassistant-wol-relay = {
    description = "Relay Wake-on-LAN packets from the Home Assistant VM to the LAN";
    wantedBy = [ "multi-user.target" ];
    # hostIp only exists once libvirt has started the network.
    requires = [ "homeassistant-vm.service" ];
    after = [ "homeassistant-vm.service" ];
    serviceConfig = {
      ExecStart = "${pkgs.socat}/bin/socat -u UDP4-RECV:${toString wolPort},bind=${hostIp} UDP4-DATAGRAM:${lanBroadcast}:${toString wolPort},broadcast";
      Restart = "always";
      RestartSec = 5;
      DynamicUser = true;
      AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
      CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
    };
  };

  # Reflect mDNS so HA's zeroconf discovery sees devices on the LAN.
  services.avahi = {
    enable = true;
    settings.reflector.enable-reflector = true;
    settings.server.allow-interfaces = [
      lanInterface
      bridgeName
    ];
    openFirewall = true;
  };
}
