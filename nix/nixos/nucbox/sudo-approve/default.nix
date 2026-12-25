# sudo を、操作中のデバイスの生体認証（Mac の Touch ID、iPhone の Face ID）で承認する。
# 仕組みと、デバイスの登録・APNs の鍵の置き方は doc/nucbox-sudo-approve.md にある。
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.sudo-approve;

  package = pkgs.buildGoModule {
    pname = "sudo-approve";
    version = "1";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.fileFilter (f: f.hasExt "go" || f.hasExt "mod") ./.;
    };
    vendorHash = null;
    env.CGO_ENABLED = 0;
    meta.mainProgram = "sudo-approve";
  };

  configFile = pkgs.writeText "sudo-approve.json" (
    builtins.toJSON {
      inherit (cfg)
        user
        devices
        timeoutSeconds
        apns
        ;
      host = config.networking.hostName;
      socket = "/run/sudo-approve/helper.sock";
      listen = ":${toString cfg.port}";
      stateDir = "/var/lib/sudo-approve";
      tailscaleSocket = "/run/tailscale/tailscaled.sock";
    }
  );
in
{
  options.services.sudo-approve = {
    enable = lib.mkEnableOption "生体認証による sudo の承認";
    user = lib.mkOption { type = lib.types.str; };
    port = lib.mkOption {
      type = lib.types.port;
      default = 7373;
    };
    timeoutSeconds = lib.mkOption {
      type = lib.types.ints.between 5 120;
      default = 45;
    };
    devices = lib.mkOption {
      default = [ ];
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            name = lib.mkOption { type = lib.types.strMatching "[a-z0-9-]+"; };
            tailscale = lib.mkOption {
              type = lib.types.str;
              description = "MagicDNS 名の先頭のラベル";
            };
            push = lib.mkOption {
              type = lib.types.bool;
              default = false;
            };
            publicKeys = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
            };
          };
        }
      );
    };
    apns = lib.genAttrs [ "keyId" "teamId" "topic" ] (
      _:
      lib.mkOption {
        type = lib.types.str;
        default = "";
      }
    );
  };

  config = lib.mkIf cfg.enable {
    systemd.services.sudo-approve = {
      description = "sudo の承認要求をデバイスに中継する";
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ];
      serviceConfig = {
        ExecStart = "${lib.getExe package} serve ${configFile}";
        Restart = "always";
        RestartSec = 2;
        # 認可の判断は root のヘルパーがするので、tailnet に面するこちらは何の権限も持たない。
        DynamicUser = true;
        RuntimeDirectory = "sudo-approve";
        RuntimeDirectoryMode = "0700";
        StateDirectory = "sudo-approve";
        StateDirectoryMode = "0700";
        # LoadCredential だと、鍵をまだ置いていないマシンでサービスごと起動に失敗する。
        ImportCredential = "sudo-approve.*";
        CapabilityBoundingSet = "";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectProc = "invisible";
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectControlGroups = true;
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
        ];
        SystemCallFilter = [ "@system-service" ];
        MemoryMax = "128M";
      };
    };

    systemd.tmpfiles.rules = [ "d /run/sudo-approve-helper 0700 root root -" ];

    security.pam.services.sudo.rules.auth.sudo-approve = {
      order = config.security.pam.services.sudo.rules.auth.unix.order - 10;
      # 承認されなかったときは、次の pam_unix（パスワード）に進む。
      control = "sufficient";
      modulePath = "${config.security.pam.package}/lib/security/pam_exec.so";
      args = [
        "seteuid"
        "quiet"
        "quiet_log"
        (lib.getExe package)
        "helper"
        "${configFile}"
      ];
    };
  };
}
