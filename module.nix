{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.rclone-nix;
  rcloneConfigProxyPkg = pkgs.callPackage ./proxy.nix { };
  mkOverlayFile =
    name: mountCfg: pkgs.writers.writeJSON "rclone-overlay-${name}.json" mountCfg.settings;
  mkMountUnit = name: mountCfg: {
    description = "rclone mount (${name}) via rclone-config-proxy";
    after = [
      "network-online.target"
      "rclone-config-proxy.service"
    ];
    wants = [ "network-online.target" ];
    requires = [ "rclone-config-proxy.service" ];
    wantedBy = lib.mkIf mountCfg.autoStart [ "multi-user.target" ];

    # /run/wrappers provides the setuid fusermount3
    path = [
      "/run/wrappers"
      pkgs.rclone
      cfg.package
    ];
    environment.RCLONE_PROXY_SOCK = "${cfg.runtimeDir}/proxy.sock";

    script = ''
      set -euo pipefail
      mkdir -p ${lib.escapeShellArg mountCfg.mountPoint}
      conf_path="$(rclone-config-proxy create ${lib.escapeShellArg name} ${mkOverlayFile name mountCfg})"
      exec rclone mount ${lib.escapeShellArg mountCfg.remote} ${lib.escapeShellArg mountCfg.mountPoint} \
        --config "$conf_path" \
        ${lib.escapeShellArgs mountCfg.extraFlags}
    '';

    serviceConfig = {
      Type = "notify";
      User = cfg.user;
      Group = cfg.group;
      ExecStopPost = "${cfg.package}/bin/rclone-config-proxy remove ${lib.escapeShellArg name}";
      Restart = "on-failure";
      RestartSec = 5;
    };
  };
  mkConfigScript =
    name: mountCfg:
    pkgs.writeShellApplication {
      name = "rclone-${name}-config";
      runtimeInputs = [
        cfg.package
        pkgs.rclone
        pkgs.coreutils
      ];
      text = ''
        # the socket and secrets belong to the service user
        if [ "$(id -un)" != ${lib.escapeShellArg cfg.user} ]; then
          exec /run/wrappers/bin/sudo -u ${lib.escapeShellArg cfg.user} "$0" "$@"
        fi

        export RCLONE_PROXY_SOCK=${lib.escapeShellArg "${cfg.runtimeDir}/proxy.sock"}
        session=${lib.escapeShellArg "${name}-edit"}
        trap 'rclone-config-proxy remove "$session"' EXIT

        conf="$(rclone-config-proxy create "$session" ${mkOverlayFile name mountCfg})"
        rclone config --config "$conf" "$@"

        # save back, then strip the overlaid keys
        install -m 600 "$conf" ${lib.escapeShellArg cfg.mutableConfigPath}
        rclone-config-proxy sync
      '';
    };
in
{
  options.services.rclone-nix = {
    enable = lib.mkEnableOption "rclone-config-proxy daemon and mounts";

    package = lib.mkOption {
      type = lib.types.package;
      default = rcloneConfigProxyPkg;
      description = "Package providing the rclone-config-proxy binary.";
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "rclone";
      description = "System user running the proxy daemon and mounts.";
    };

    group = lib.mkOption {
      type = lib.types.str;
      default = "rclone";
      description = "System group running the proxy daemon and mounts.";
    };

    mutableConfigPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/rclone-config-proxy/rclone-mutable.conf";
      description = "Path to the mutable rclone config file.";
    };

    runtimeDir = lib.mkOption {
      type = lib.types.str;
      default = "/run/rclone-config-proxy";
      description = "tmpfs directory for the Unix socket and materialized configs.";
    };

    mounts = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            remote = lib.mkOption {
              type = lib.types.str;
              example = "myremote:";
              description = "rclone remote spec to mount.";
            };
            mountPoint = lib.mkOption {
              type = lib.types.str;
              example = "/mnt/myremote";
              description = "Local mount target directory.";
            };
            settings = lib.mkOption {
              type = lib.types.attrsOf (lib.types.attrsOf lib.types.str);
              default = { };
              example = {
                myremote = {
                  type = "s3";
                  region = "us-east-1";
                };
              };
              description = "Section/key/value overlay merged on top of the mutable config.";
            };
            extraFlags = lib.mkOption {
              type = lib.types.either (lib.types.listOf lib.types.str) (lib.types.attrsOf lib.types.anything);
              default = [ ];
              apply =
                attr:
                if lib.isList attr then
                  attr
                else
                  lib.mapAttrsToList (
                    name: value:
                    if builtins.isString value || builtins.isPath value || lib.isDerivation value then
                      "--${name}=${toString value}"
                    else
                      "--${name}=${builtins.toJSON value}"
                  ) attr;
              example = {
                vfs-cache-mode = "writes";
                transfers = 4;
              };
              description = "Additional flags passed to rclone mount, as a list of strings or an attrset converted to --key=value flags.";
            };
            autoStart = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = "Whether to start this mount with multi-user.target.";
            };
          };
        }
      );
      default = { };
      description = "Declarative rclone mounts backed by immutable JSON overlays.";
    };
  };

  config = lib.mkIf cfg.enable {
    programs.fuse = {
      enable = true;
      userAllowOther = true;
    };

    users.users.${cfg.user} = lib.mkIf (cfg.user == "rclone") {
      isSystemUser = true;
      group = cfg.group;
      home = "/var/lib/rclone-config-proxy";
    };

    users.groups.${cfg.group} = lib.mkIf (cfg.group == "rclone") { };

    environment.systemPackages = [
      cfg.package
      pkgs.rclone
    ]
    ++ lib.mapAttrsToList mkConfigScript cfg.mounts;

    systemd.tmpfiles.rules = [
      "d /var/lib/rclone-config-proxy 0700 ${cfg.user} ${cfg.group} -"
      "d ${cfg.runtimeDir} 0700 ${cfg.user} ${cfg.group} -"
    ];

    systemd.services =
      let
        mounts = lib.mapAttrs' (
          name: mountCfg: lib.nameValuePair "rclone-mount-${name}" (mkMountUnit name mountCfg)
        ) cfg.mounts;
      in
      lib.recursiveUpdate mounts {
        rclone-config-proxy = {
          description = "rclone config proxy daemon";
          after = [ "network.target" ];
          wantedBy = [ "multi-user.target" ];

          environment = {
            RCLONE_PROXY_SOCK = "${cfg.runtimeDir}/proxy.sock";
            RCLONE_PROXY_MUTABLE = cfg.mutableConfigPath;
            RCLONE_PROXY_RUNTIME_DIR = cfg.runtimeDir;
          };

          serviceConfig = {
            Type = "simple";
            User = cfg.user;
            Group = cfg.group;
            RuntimeDirectory = lib.removePrefix "/run/" cfg.runtimeDir;
            StateDirectory = "rclone-config-proxy";
            ExecStart = "${cfg.package}/bin/rclone-config-proxy serve";
            ExecStopPost = "${cfg.package}/bin/rclone-config-proxy sync";
            Restart = "on-failure";
            RestartSec = 3;

            # Hardening
            CapabilityBoundingSet = "";
            NoNewPrivileges = true;
            ProtectHome = true;
            ProtectClock = true;
            ProtectKernelLogs = true;
            PrivateTmp = true;
            PrivateDevices = true;
            PrivateUsers = true;
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectControlGroups = true;
            RestrictSUIDSGID = true;
            RemoveIPC = true;
            UMask = "0022";
            ProtectHostname = true;
            ProtectProc = "invisible";
            RestrictAddressFamilies = [
              "AF_INET"
              "AF_INET6"
              "AF_UNIX"
            ];
            RestrictNamespaces = true;
            RestrictRealtime = true;
            LockPersonality = true;
            SystemCallArchitectures = "native";
            SystemCallFilter = [
              "@system-service"
              "~@privileged"
              "~@debug"
              "~@mount"
              "@chown"
            ];
          };
        };
      };
  };
}
