# Defaults shared by every Soloist Pi. Each device overrides what differs in
# devices/<name>.nix (see README.md). flake.nix merges the two.
{
  # Hostname, also the machine name on Tailscale.
  hostName = "soloist-pi";

  # Name shown in the Spotify device picker (also used for AirPlay and Bluetooth).
  deviceName = "Soloist Pi";

  # Audio output: "jack" (onboard 3.5 mm jack), "hifiberry-amp2", or "hifiberry-digi".
  audioOutput = "jack";

  # Swap the left and right channels of every source (speakers wired the other
  # way round). Done at the output of the EQ filter-chain (equalizer.nix), so it
  # needs equalizer.enable = true.
  swapChannels = false;

  # Onkyo AV receiver integration over eISCP (onkyo.nix).
  onkyo = {
    enable = false;
    input = "03";          # 03 = AUX in hex
    managedVolume = 60;    # Volume on the receiver while streaming
    restoreMax = 40;       # Max volume restored after session
    silenceDelay = 20;     # Silence seconds before going to standby
    rampDelay = 3;         # Seconds after power-on before starting volume ramp
    rampFrom = 25;         # First volume step of the ramp
    rampTime = 3;          # Duration of the volume ramp in seconds
  };

  # Soloist playback cache, kept in RAM (tmpfs), so the SD card is not written.
  # The tmpfs takes cacheRamPercent of the RAM of the Pi it runs on; Soloist is
  # given cacheFillPercent of that tmpfs (computed at start, at least 100 MB).
  cacheRamPercent = 30;
  cacheFillPercent = 85;

  # Local port of Soloist's WebSocket API (127.0.0.1 only, no authentication):
  # the arbiter reads the playback state from it.
  soloistWsPort = 8765;

  # Speakers' Shelly plug: its address is SHELLY_HOST in soloist.env (optional).
  # Switched on when a source plays, off after this many seconds of silence.
  shellyOffDelaySec = 20;

  # The Raspberry Pi kernel is not in the NixOS binary cache. true: cross-compile
  # it from x86_64-linux (fast, for any x86_64 Linux builder);
  # false: build it natively on aarch64 (the Pi itself, an aarch64 builder).
  crossCompileKernel = true;

  # Automatic nightly update from the prod branch (autoupgrade.nix).
  # Can also be triggered on-demand via systemctl start nixos-upgrade.service.
  autoUpgrade = true;

  # How the Pi updates (nightly service and pi-update): "path" downloads the
  # system published by the ci workflow in deploy/<hostName>.path on prod, no
  # flake evaluation on the Pi (a few tens of MB of RAM); "flake" runs
  # nixos-rebuild --flake (hundreds of MB, swap needed on a 1 GB Pi).
  autoUpgradeMode = "path";

  # When the nightly update is on, autoUpgradeReboot false: the
  # new generation is activated without reboot (a Discord message says when a
  # reboot is needed, if DISCORD_WEBHOOK is set). true: the Pi reboots by
  # itself between 04:00 and 05:30 when the kernel or firmware changed.
  autoUpgradeReboot = false;
}
