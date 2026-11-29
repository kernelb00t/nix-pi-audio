# Updates from the "prod" branch of the repository (moved by the ci workflow only
# when everything builds and is in the Cachix cache).
#  - Default "path" mode (settings.autoUpgradeMode): the Pi does not evaluate
#    the flake. It reads deploy/<hostName>.path on the prod branch (the store
#    path of its system, built and pushed to the cache by the ci workflow),
#    downloads that closure (substitution only, never a local build) and
#    switches to it. A few tens of MB of RAM.
#  - "flake" mode: nixos-rebuild --flake github:...prod#<hostName> (evaluates
#    the flake on the Pi: hundreds of MB, needs swap on a 1 GB Pi). Manual
#    fallback: pi-update --flake [branch].
#  - pi-update: command to run over SSH, updates this Pi now.
#  - nightly automatic update: settings.autoUpgrade.
# Failures, a system missing from the cache and pending reboots are reported on
# Discord if DISCORD_WEBHOOK is set in soloist.env (see sd-config.nix). See
# README.md and spec/06.
{
  config,
  lib,
  pkgs,
  settings,
  ...
}:
let
  repo = "kernelb00t/nix-pi-audio";
  cacheUrl = "https://kernelb00t.cachix.org";
  pathMode = settings.autoUpgradeMode == "path";
  webhookFile = "/run/soloist-secrets/discord-webhook";
  notifiedFile = "/run/autoupgrade-reboot-notified";

  # notify-discord <message>: posts to the webhook, if configured. The URL is
  # a secret: it is read from the file, given to curl through a config file
  # descriptor (not on the command line) and redacted from any error output.
  notify = pkgs.writeShellApplication {
    name = "notify-discord";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      jq
    ];
    text = ''
      [ -s ${webhookFile} ] || exit 0
      url=$(cat ${webhookFile})
      if [[ ! "$url" =~ ^https://discord\.com/api/webhooks/[0-9]+/[A-Za-z0-9_-]+$ ]]; then
        echo "Discord webhook file invalid: no notification" >&2
        exit 0
      fi
      msg="[${settings.hostName}] $1"
      payload=$(jq -cn --arg c "''${msg:0:1900}" '{content: $c, allowed_mentions: {parse: []}}')
      if ! out=$(curl --silent --show-error --fail --max-time 20 \
        -H 'Content-Type: application/json' --data-binary "$payload" \
        --config <(printf 'url = "%s"\n' "$url") 2>&1); then
        echo "Discord notification failed: ''${out//"$url"/<webhook>}" >&2
      fi
    '';
  };

  notifyFailure = pkgs.writeShellScript "autoupgrade-notify-failure" ''
    tail=$(${pkgs.systemd}/bin/journalctl -u nixos-upgrade.service -n 6 --no-pager -o cat 2>/dev/null | tail -c 900)
    ${lib.getExe notify} "Automatic update failed. Last log lines:
$tail"
  '';

  # Kernel, initrd, kernel modules or firmware differ from the running system:
  # a reboot is needed to use the new generation.
  rebootCheck = pkgs.writeShellScript "autoupgrade-reboot-check" ''
    for f in kernel initrd kernel-modules firmware; do
      booted=$(${pkgs.coreutils}/bin/readlink -f /run/booted-system/$f || true)
      current=$(${pkgs.coreutils}/bin/readlink -f /run/current-system/$f || true)
      if [ "$booted" != "$current" ]; then
        current_system=$(${pkgs.coreutils}/bin/readlink -f /run/current-system)
        # One message per generation (the marker is in /run: gone at reboot).
        if [ "$(cat ${notifiedFile} 2>/dev/null || true)" != "$current_system" ]; then
          ${lib.getExe notify} "Update applied, but the kernel or firmware changed: reboot the Pi to use it." \
            && echo "$current_system" > ${notifiedFile}
        fi
        exit 0
      fi
    done
    rm -f ${notifiedFile}
  '';
  # pi-upgrade-path [--service]: path mode (run as root). Reads the store path
  # of this host's system on the prod branch, checks it, downloads its closure
  # from the binary caches only (max-jobs 0: never a local build) and switches
  # to it. Nothing to do if the system is already that path. Exit 0 without
  # changing anything if the cache does not have it (logged, and reported on
  # Discord once per path). --service: nightly service (reboot policy below).
  pathUpgrade = pkgs.writeShellApplication {
    name = "pi-upgrade-path";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      config.nix.package.out
      config.systemd.package
    ];
    text = ''
      host=${settings.hostName}
      service=false
      [ "''${1:-}" = "--service" ] && service=true
      url="https://raw.githubusercontent.com/${repo}/prod/deploy/$host.path"

      # 1. Store path published by the ci workflow.
      if ! path=$(curl --silent --show-error --fail --location --max-time 30 \
        --retry 3 --retry-all-errors "$url"); then
        echo "Cannot read $url" >&2
        exit 1
      fi
      path=$(printf '%s\n' "$path" | head -n 1)
      if [[ ! "$path" =~ ^/nix/store/[0-9a-df-np-sv-z]{32}-nixos-system-$host-[A-Za-z0-9._+-]+$ ]]; then
        echo "Invalid content in deploy/$host.path: ''${path:0:200}" >&2
        exit 1
      fi
      echo "prod system for $host: $path"

      # 2. Already there: nothing to do.
      if [ "$(readlink -f /nix/var/nix/profiles/system)" = "$path" ] \
        && [ "$(readlink -f /run/current-system)" = "$path" ]; then
        echo "Already on this system: nothing to do."
        exit 0
      fi

      # 3. In the cache? (the narinfo of the system path; already valid
      # locally needs no download).
      if ! nix-store --check-validity "$path" 2>/dev/null; then
        hash=$(basename "$path" | cut -c1-32)
        code=$(curl --silent --output /dev/null --write-out '%{http_code}' \
          --max-time 30 --retry 3 "${cacheUrl}/$hash.narinfo" || true)
        case "$code" in
          200) ;;
          404)
            echo "$path is not in ${cacheUrl}: nothing changed." >&2
            marker=/run/pi-upgrade-path-missing
            if [ "$service" = true ] && [ "$(cat "$marker" 2>/dev/null || true)" != "$path" ]; then
              ${lib.getExe notify} "Automatic update skipped: $path (prod) is not in the binary cache." \
                && echo "$path" > "$marker"
            fi
            exit 0
            ;;
          *)
            echo "Cannot query ${cacheUrl} (HTTP $code)" >&2
            exit 1
            ;;
        esac
      fi

      # 4. Download (substitution only, a missing path fails instead of
      # building), then the same steps as nixos-rebuild switch.
      echo "Downloading the closure..."
      nix-store --realise "$path" --option max-jobs 0 --option builders "" > /dev/null
      action=switch
      reboot=false
      ${lib.optionalString settings.autoUpgradeReboot ''
        # Reboot policy (settings.autoUpgradeReboot): kernel, initrd or modules
        # changed and between 04:00 and 05:30: boot generation, then reboot.
        if [ "$service" = true ]; then
          for f in kernel initrd kernel-modules; do
            if [ "$(readlink -f /run/booted-system/$f || true)" != "$(readlink -f "$path/$f" || true)" ]; then
              now=$(date +%H:%M)
              if [[ "$now" > "04:00" && "$now" < "05:30" ]]; then
                action=boot
                reboot=true
              fi
              break
            fi
          done
        fi
      ''}
      nix-env -p /nix/var/nix/profiles/system --set "$path"
      # In a transient unit, like nixos-rebuild: the switch is not killed if
      # it restarts the unit or the SSH session that started it.
      systemd-run -E LOCALE_ARCHIVE -E NIXOS_INSTALL_BOOTLOADER --collect \
        --no-ask-password --pipe --quiet --service-type=exec \
        --unit=nixos-rebuild-switch-to-configuration \
        "$path/bin/switch-to-configuration" "$action"
      echo "Done: $path"
      if [ "$reboot" = true ]; then
        shutdown -r +1
      fi
    '';
  };

  # pi-update: switch this Pi to the system published on prod (path mode).
  # pi-update --flake [branch]: manual fallback, nixos-rebuild from the flake
  # (default branch prod; evaluates on the Pi: add swap on a 1 GB Pi).
  # To run over SSH as the admin user.
  piUpdate = pkgs.writeShellApplication {
    name = "pi-update";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      # The setuid sudo of NixOS (pkgs.sudo is not setuid).
      as_root() {
        if [ "$(id -u)" = 0 ]; then "$@"; else /run/wrappers/bin/sudo "$@"; fi
      }
      case "''${1:-}" in
        "")
          echo "Updating ${settings.hostName} to the system published on prod..."
          as_root ${lib.getExe pathUpgrade}
          ;;
        --flake)
          branch="''${2:-prod}"
          echo "Updating ${settings.hostName} from the flake, branch $branch..."
          as_root ${config.system.build.nixos-rebuild}/bin/nixos-rebuild switch --refresh \
            --flake "github:${repo}/$branch#${settings.hostName}"
          ;;
        *)
          echo "Usage: pi-update             (system published on prod)" >&2
          echo "       pi-update --flake [branch]   (evaluate the flake on the Pi)" >&2
          exit 2
          ;;
      esac
      for f in kernel initrd kernel-modules firmware; do
        if [ "$(readlink -f /run/booted-system/$f || true)" != "$(readlink -f /run/current-system/$f || true)" ]; then
          echo
          echo "The kernel or firmware changed: reboot the Pi to use it (sudo reboot)."
          exit 0
        fi
      done
      echo "No reboot needed."
    '';
  };
in
{
  assertions = [
    {
      assertion = builtins.elem settings.autoUpgradeMode [
        "path"
        "flake"
      ];
      message = "settings.autoUpgradeMode must be \"path\" or \"flake\".";
    }
  ];

  environment.systemPackages = [ piUpdate ];

  # Timer (04:30, random delay) and unit come from system.autoUpgrade; in path
  # mode its script is replaced below.
  system.autoUpgrade = {
    enable = settings.autoUpgrade;
    flake = "github:kernelb00t/nix-pi-audio/prod#${settings.hostName}";
    operation = "switch";
    dates = "04:30";
    randomizedDelaySec = "20min";
    allowReboot = settings.autoUpgradeReboot && !pathMode;
    rebootWindow = lib.mkIf (settings.autoUpgradeReboot && !pathMode) {
      lower = "04:00";
      upper = "05:30";
    };
  };

  # Kernel and AirPlay 2 build come from the Cachix cache (public, read-only
  # on the Pi): nothing is compiled on the Pi.
  nix.settings = {
    substituters = [ "https://kernelb00t.cachix.org" ];
    trusted-public-keys = [ "kernelb00t.cachix.org-1:8IJNajMb8SDKZVtPIfDZrbm8XPAEmOmZANZ8E+Ps6V0=" ];
  };

  systemd.services.nixos-upgrade = lib.mkIf settings.autoUpgrade {
    onFailure = [ "nixos-upgrade-notify-failure.service" ];
    script = lib.mkIf pathMode (lib.mkForce "${lib.getExe pathUpgrade} --service");
    # Only runs after a successful update ("-": never makes the update fail).
    serviceConfig.ExecStartPost = lib.mkIf (!settings.autoUpgradeReboot) [ "-${rebootCheck}" ];
  };

  systemd.services.nixos-upgrade-notify-failure = {
    description = "Report a failed automatic update on Discord";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = notifyFailure;
    };
  };
}
