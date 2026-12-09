# AirPlay 2 receiver: shairport-sync built with AirPlay 2 and the nqptp clock.
# The device appears under settings.deviceName. It plays through PipeWire
# (system-wide), like Soloist. Play state (shairport-sync's active state) is
# reported to the arbiter through a file (see arbiter.nix), which also
# disconnects it by restarting the service.
{
  config,
  lib,
  pkgs,
  settings,
  ...
}:
let
  stateFile = "/run/audio-arbiter/airplay";
  hook = state: pkgs.writeShellScript "airplay-${state}" (
    if state == "start" then "touch ${stateFile}" else "rm -f ${stateFile}"
  );
in
{
  # AirPlay 2 needs a PTP clock: nqptp, on UDP ports 319 and 320.
  systemd.services.nqptp = {
    description = "Network Precision Time Protocol for shairport-sync (AirPlay 2)";
    wantedBy = [ "multi-user.target" ];
    before = [ "shairport-sync.service" ];
    # Restarted with shairport-sync (upgrades, arbiter takeovers): a stuck nqptp
    # left AirPlay connected but silent (no fresh PTP timing).
    partOf = [ "shairport-sync.service" ];
    after = [ "network.target" ];
    serviceConfig = {
      ExecStart = "${pkgs.nqptp}/bin/nqptp";
      Restart = "always";
      RestartSec = 5;
      AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
      CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
      DynamicUser = true;
      ProtectSystem = "strict";
      ProtectHome = true;
    };
  };

  # mDNS announcement (AirPlay and Bluetooth names are the Spotify name).
  services.avahi = {
    enable = true;
    settings.publish.disable-user-service-publishing = false;
  };

  services.shairport-sync = {
    enable = true;
    package = pkgs.shairport-sync-airplay2;
    openFirewall = false; # the LAN interfaces are trusted (default.nix)
    settings = {
      general = {
        name = settings.deviceName;
        output_backend = "pipewire";
        # A new AirPlay client takes over: one source at a time.
        allow_session_interruption = "yes";
      };
      sessioncontrol = {
        # "Playing" = shairport-sync's active state, which follows the sender's
        # play/pause (AirPlay 2 SETRATEANCHORI), not the whole session: a pause
        # releases the arbiter (and the Shelly plug after OFF_DELAY) like a
        # Spotify pause. The 2 s absorb the inactive blip between the buffered
        # stream SETUP and the first SETRATEANCHORI. Must be a float.
        run_this_before_entering_active_state = "${hook "start"}";
        run_this_after_exiting_active_state = "${hook "stop"}";
        active_state_timeout = 2.0;
        wait_for_completion = "no";
        # RTSP keepalive, AirPlay 2 included; values below 60 are rejected.
        # A phone that leaves the Wi-Fi is released faster by the arbiter
        # (AIRPLAY_LOST_AFTER, 15 s).
        session_timeout = 60;
      };
    };
  };
  systemd.services.shairport-sync = {
    wants = [ "nqptp.service" "avahi-daemon.service" "pipewire.service" ];
    # shairport-sync reads nqptp's clock through shared memory: if nqptp is
    # restarted alone (upgrade that changes its unit), shairport-sync keeps the
    # old clock and AirPlay connects but stays silent (2026-11-25). Restart it
    # whenever the nqptp unit changes. The reverse (restart shairport-sync ->
    # restart nqptp) is the partOf on nqptp above.
    # The NixOS module does not restart shairport-sync when its configuration
    # (/etc/shairport-sync.conf) changes: an upgrade left the old settings
    # running (2026-11-30). Restart it on a configuration change too.
    restartTriggers = [
      config.systemd.units."nqptp.service".unit
      config.environment.etc."shairport-sync.conf".source
    ];
    after = [ "nqptp.service" "avahi-daemon.service" "pipewire.service" "wireplumber.service" ];
    # Restarted with PipeWire (which also restarts nqptp, partOf above):
    # shairport-sync logged "stream disconnected unexpectedly -- will reconnect
    # on next configure()" after `systemctl restart pipewire` and stayed silent
    # until restarted (2026-12-09).
    partOf = [ "pipewire.service" ];
    environment = {
      PIPEWIRE_RUNTIME_DIR = "/run/pipewire";
      PIPEWIRE_CONFIG_DIR = "${pkgs.pipewire}/share/pipewire";
    };
  };
  users.users.${config.services.shairport-sync.user}.extraGroups = [
    "pipewire"
    "audio"
  ];
}
