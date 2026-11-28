# Keep the machine running as a server: never suspend, ignore the lid. The one exception is
# a low-battery failsafe that hibernates, so a long power cut doesn't end in a hard power-off.
{ ... }:

{
  services.logind.settings.Login = {
    HandleLidSwitch = "ignore";
    HandleLidSwitchExternalPower = "ignore";
    HandleLidSwitchDocked = "ignore";
  };

  # logind reports CanSuspend=no, so Plasma's idle suspend can't fire. Hibernation stays
  # available for the failsafe below.
  systemd.sleep.settings.Sleep = {
    AllowSuspend = "no";
    AllowHybridSleep = "no";
    AllowSuspendThenHibernate = "no";
    AllowHibernation = "yes";
  };

  # UPower only acts while discharging. At 20% on battery the host hibernates; units hooked
  # into hibernate.target (e.g. the Home Assistant VM) shut down cleanly first.
  services.upower = {
    enable = true;
    usePercentageForPolicy = true;
    percentageLow = 30;
    percentageCritical = 25;
    percentageAction = 20;
    criticalPowerAction = "Hibernate";
  };
}
