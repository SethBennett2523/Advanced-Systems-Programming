# nix/module.nix
# services.fibrewatch: the uptime monitor as a long-running service. One process, one thread: a
# fiber per target plus the status page (HTML at /, JSON at /api/status) on `port`, every address.
#
# Runs as a throwaway user (DynamicUser) with a read-only system and no capabilities. systemd:
# targets still work: `systemctl show` only reads unit properties, which any user may do over the
# system D-Bus socket (AF_UNIX).
#
# x86_64-linux only: the context switch is x86-64 System V assembly (ct_lib/context.s).
self:
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.fibrewatch;
  targetsFile = pkgs.writeText "fibrewatch-targets.txt" (lib.concatLines cfg.targets);
  args = [
    "--targets"
    targetsFile
    "--interval"
    (toString cfg.interval)
    "--timeout"
    (toString cfg.timeout)
    "--port"
    (toString cfg.port)
    "--history"
    (toString cfg.history)
  ]
  ++ lib.optional cfg.insecure "--insecure"
  ++ cfg.extraArgs;
in
{
  options.services.fibrewatch = {
    enable = lib.mkEnableOption "fibrewatch, an uptime monitor for websites and systemd units with a status page";

    package = lib.mkOption {
      type = lib.types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
      defaultText = lib.literalExpression "fibrewatch.packages.\${system}.default";
      description = "The fibrewatch package (it provides bin/uptime).";
    };

    targets = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "github.com"
        "http://example.org:8080/health"
        "systemd:sshd"
      ];
      description = ''
        What to check, one per entry, in the targets-file format: a bare host (HTTPS on 443), a URL
        with scheme, port and path, or `systemd:UNIT` (`.service` is added when the unit has no
        suffix).
      '';
    };

    interval = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = "Seconds between two checks of the same target.";
    };

    timeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 10;
      description = "Seconds a single check may take before it counts as down.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8080;
      description = "Port of the status page, on every address.";
    };

    history = lib.mkOption {
      type = lib.types.ints.between 1 90;
      default = 90;
      description = "Samples shown per target in the status page's bar.";
    };

    insecure = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Skip TLS certificate chain verification.";
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Open `port` in the firewall.";
    };

    extraArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "More command-line arguments for `uptime`.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = pkgs.stdenv.hostPlatform.isx86_64;
        message = "services.fibrewatch: x86_64-linux only (its context switch is x86-64 assembly).";
      }
      {
        assertion = cfg.targets != [ ];
        message = "services.fibrewatch.targets is empty: fibrewatch refuses to start without a target.";
      }
    ];

    networking.firewall.allowedTCPPorts = lib.mkIf cfg.openFirewall [ cfg.port ];

    systemd.services.fibrewatch = {
      description = "fibrewatch uptime monitor";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      # For systemd: targets. fibrewatch also looks in /run/current-system/sw/bin itself.
      path = [ config.systemd.package ];

      serviceConfig = {
        ExecStart = "${lib.getExe' cfg.package "uptime"} ${lib.escapeShellArgs args}";
        Restart = "on-failure";
        RestartSec = 5;

        DynamicUser = true;
        # Read-only everything; the monitor keeps its history in memory and writes nothing.
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        AmbientCapabilities = "";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX" # the system D-Bus, for systemctl show
        ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectControlGroups = true;
        ProtectProc = "invisible";
        SystemCallArchitectures = "native";
        SystemCallFilter = [
          "@system-service"
          "~@privileged @resources"
        ];
        UMask = "0077";
      };
    };
  };
}
