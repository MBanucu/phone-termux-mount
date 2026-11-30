{ config, lib, pkgs, ... }:

let
  cfg = config.services.phoneTermuxMount;

  username = cfg.user;

  # No uid=/gid= here on purpose: NixOS assigns normal-user ids at activation,
  # so config.users.users.<name>.uid may be null at eval time. Running sshfs as
  # the user gets correct ownership from idmap=user without needing the number.
  mountOptions = lib.concatStringsSep "," (
    [
      "reconnect"
      "ServerAliveInterval=15"
      "ServerAliveCountMax=3"
      "follow_symlinks"
      "idmap=user"
      "Port=${toString cfg.port}"
      "IdentityFile=${cfg.identityFile}"
      "IdentitiesOnly=yes"
      "Compression=no"
      # Over the adb forward this checks nothing but that 127.0.0.1 is
      # 127.0.0.1; in direct mode the phone's key is not managed by this
      # module, so the same setting applies. Pin a known_hosts file via
      # extraOptions if you want verification.
      "StrictHostKeyChecking=no"
      "UserKnownHostsFile=/dev/null"
    ]
    ++ cfg.extraOptions
  );

  wifiSerial = if cfg.wifi.enable then "${cfg.wifi.host}:${toString cfg.wifi.port}" else null;

  # Only built when Wi-Fi is on, so wifi.host stays unevaluated otherwise.
  connectScript =
    if cfg.wifi.enable then
      import ./lib/connect.nix {
        inherit pkgs;
        inherit (cfg.wifi) host port;
        bootstrapUsb = cfg.wifi.bootstrapUsb;
      }
    else
      null;

  linkScript = import ./lib/ensure-link.nix {
    inherit pkgs;
    inherit (cfg) port remoteUser identityFile startSshd;
    host = cfg.sshHost;
    inherit wifiSerial connectScript;
  };

  # Where ssh actually lives, which is what the probe has to test. `auto`
  # prefers the Wi-Fi address when one is configured and keeps the adb forward
  # as the fallback, so a phone with Wi-Fi off but the cable in still mounts.
  primaryHost =
    if cfg.connection == "usb" then
      cfg.sshHost
    else if cfg.wifi.host != "" then
      cfg.wifi.host
    else
      cfg.sshHost;

  ensureSshd = import ./lib/ensure-sshd.nix {
    inherit pkgs;
    inherit (cfg) port remoteUser identityFile startSshd connection;
    host = primaryHost;
    adbHost = cfg.sshHost;
  };

  mountScript = import ./lib/mount.nix {
    inherit pkgs;
    inherit (cfg) port remoteUser remotePath mountpoint identityFile connection;
    mountOptions = lib.concatStringsSep "," mountOptions;
    wifiHost = cfg.wifi.host;
    adbHost = cfg.sshHost;
  };

  unmount = import ./lib/unmount-mountpoint.nix {
    inherit pkgs;
    inherit (cfg) mountpoint;
    fusermount = "${config.security.wrapperDir}/fusermount3";
  };

  # A sshfs that died without unmounting leaves a dead FUSE endpoint, and sshfs
  # then refuses to mount over it. Since the failing command is ExecStart,
  # ExecStop never runs and the unit would retry forever without this.
  prepareMountpoint = import ./lib/prepare-mountpoint.nix {
    inherit pkgs;
    inherit (cfg) mountpoint;
    fusermount = "${config.security.wrapperDir}/fusermount3";
  };

  watchdog = import ./lib/watchdog.nix {
    inherit pkgs;
    inherit (cfg) port remoteUser identityFile mountpoint user connection;
    host = cfg.sshHost;
    wifiHost = cfg.wifi.host;
    unit = "phone-termux-mount.service";
    systemdPackage = config.systemd.package;
  };
in
{
  options.services.phoneTermuxMount = {
    enable = lib.mkEnableOption ''
      mounting a Termux home directory from an adb-connected Android phone over sshfs,
      with the adb forward and sshd kept alive by systemd'';

    user = lib.mkOption {
      type = lib.types.str;
      description = "Local account that owns the mount and runs both sshfs and the adb forward.";
      example = "michi";
    };

    remoteUser = lib.mkOption {
      type = lib.types.str;
      description = ''
        Termux's Linux user name on the phone. Find it by opening Termux and
        running `whoami`.
      '';
      example = "u0_a514";
    };

    sshHost = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Host the adb forward listens on. Loopback is the normal case over USB.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8022;
      description = "Port for the adb forward and Termux's sshd (both sides use the same number).";
    };

    remotePath = lib.mkOption {
      type = lib.types.str;
      default = "/data/data/com.termux/files/home";
      description = "Directory on the phone to mount.";
    };

    mountpoint = lib.mkOption {
      type = lib.types.str;
      default = "/home/${cfg.user}/phone-termux";
      description = "Local mountpoint. Created automatically, owned by `user`.";
    };

    identityFile = lib.mkOption {
      type = lib.types.path;
      default = "/home/${cfg.user}/.ssh/id_ed25519_phone";
      description = ''
        Private key authorized in Termux's ~/.ssh/authorized_keys. Read by the
        mounting user, so a passphrase-free key is required for unattended mounts.
      '';
    };

    startSshd = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        If sshd does not answer, ask the `com.termux.adbbridge` helper app to start
        it, instead of failing immediately. Set to false if that app is not installed.
      '';
    };

    extraOptions = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Extra comma-separated options passed to sshfs.";
      example = [ "cache=yes" ];
    };

    watchdog = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Periodically check that the phone's sshd answers and that the mountpoint
          itself is readable, and restart the mount when either fails, instead of
          leaving a dead sshfs mount behind.
        '';
      };

      interval = lib.mkOption {
        type = lib.types.str;
        default = "2min";
        description = "How often to probe sshd over each transport and the mountpoint.";
      };
    };

    transport = lib.mkOption {
      type = lib.types.enum [
        "adb"
        "direct"
      ];
      default = "adb";
      description = ''
        How sshfs reaches the phone.

        `adb` goes through an adb forward on 127.0.0.1, so it works over USB and,
        with `wifi.enable`, over the network as well.

        `direct` connects straight to the phone's sshd on its network address
        (`wifi.host`), without keeping an adb forward alive. Requires sshd to run
        on the phone, e.g. started at boot by Termux:Boot. With `connection =
        "auto"` it still falls back to an adb forward when Wi-Fi is down, so the
        mount survives a Wi-Fi drop while the cable is attached.
      '';
    };

    connection = lib.mkOption {
      type = lib.types.enum [
        "auto"
        "wifi"
        "usb"
      ];
      default = "auto";
      description = ''
        Which route the mount and the watchdog use to reach sshd.

        `auto` tries `wifi.host` first and falls back to the adb forward when the
        phone is attached over USB, so losing Wi-Fi does not take the mount down
        with it. `wifi` refuses the adb fallback, and `usb` only ever uses the
        adb forward (127.0.0.1). The adb forward is established by the unit's
        pre-start step, including for `transport = "direct"` when the Wi-Fi
        address does not answer.
      '';
    };

    wifi = {
      enable = lib.mkEnableOption ''
        using adb over Wi-Fi instead of the USB cable: the transport is brought up
        before mounting and preferred over USB when it is available'';

      host = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = ''
          The phone's address on the network, as seen from this machine — the
          hotspot address when it shares one, e.g. 10.223.158.226.
        '';
        example = "10.223.158.226";
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = 5555;
        description = ''
          Port adbd listens on in TCP mode. Classic `adb tcpip` mode, not the
          randomised port of Android's Wireless-debugging toggle.
        '';
      };

      bootstrapUsb = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          If nothing listens on the TCP port yet but the phone is on USB, run
          `adb tcpip` to switch adbd into TCP mode. adbd returns to USB-only after
          the phone reboots.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.wifi.enable -> cfg.wifi.host != "";
        message = "services.phoneTermuxMount.wifi.host must be the phone's network address when wifi.enable is on.";
      }
      {
        assertion = cfg.transport != "direct" || cfg.connection == "usb" || cfg.wifi.host != "";
        message = "services.phoneTermuxMount.wifi.host must be set when transport = \"direct\" and connection is not \"usb\".";
      }
      {
        assertion = cfg.connection != "wifi" || cfg.wifi.host != "";
        message = "services.phoneTermuxMount.wifi.host must be set when connection = \"wifi\".";
      }
    ];

    # `programs.adb` was removed in NixOS 26.05 (systemd 258 ships the uaccess
    # rule itself), so adb only needs to be on PATH, which this does.
    environment.systemPackages = [
      pkgs.android-tools
      pkgs.openssh
      pkgs.sshfs
    ];

    systemd.tmpfiles.rules = [
      "d ${cfg.mountpoint} 0755 ${username} - -"
    ];

    # One unit, run as the user: the pre-start step establishes the adb forward
    # (using the user's adb server, so no root adb race for the USB device), then
    # sshfs mounts. Because the pre-start runs on every restart, a replugged or
    # rebooted phone heals without manual action.
    systemd.services.phone-termux-mount = {
      description =
        if cfg.transport == "direct" then
          "Termux home from the phone (sshfs over Wi-Fi)"
        else
          "Termux home from the phone (sshfs over adb)";
      wantedBy = [ "multi-user.target" ];
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = {
        Type = "simple";
        User = username;
        # Always clear a stale mountpoint first, then establish the transport:
        # adb mode has a forward to create, direct mode only needs sshd to be
        # up, and it gets started through the bridge when it is not. A Wi-Fi-
        # only route uses ensure-sshd even in adb mode, since no forward is
        # needed to reach it.
        ExecStartPre = [
          prepareMountpoint
          (if cfg.transport == "direct" || cfg.connection == "wifi" then ensureSshd else linkScript)
        ];
        ExecStart = mountScript;
        # Prefixed with "-": a mount that is still busy is a degraded stop, not
        # a failed one, so a restart keeps retrying instead of leaving the unit
        # failed with the old mount still in place.
        ExecStop = "-${unmount}";
        Restart = "always";
        RestartSec = "30s";
      };
    };

    # sshfs stays alive when the remote sshd disappears, so the mount can look
    # healthy while being dead. Probe it and resync when it stops answering.
    systemd.services.phone-termux-mount-watchdog = lib.mkIf cfg.watchdog.enable {
      description = "Restart the Termux mount if sshd stops answering";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = watchdog;
      };
    };

    systemd.timers.phone-termux-mount-watchdog = lib.mkIf cfg.watchdog.enable {
      description = "Periodic health check for the Termux mount";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        Unit = "phone-termux-mount-watchdog.service";
        OnBootSec = "2min";
        OnUnitActiveSec = cfg.watchdog.interval;
      };
    };
  };
}
