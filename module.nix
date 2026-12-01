{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.phoneTermuxMount;

  username = cfg.user;

  # Transport-independent sshfs options. Host-key options are added at runtime
  # by mount.nix: the adb forward is loopback over a cable, the network routes
  # are not, and a lease change must not invalidate a pinned key.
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
    ]
    ++ cfg.extraOptions
  );

  wifiHosts = lib.filter (host: host != "") ([ cfg.wifi.host ] ++ cfg.wifi.hosts);

  # `routes` wins. Without it, the old options keep their old meaning:
  # connection pins one route, and a plain adb setup does not start scanning
  # the Wi-Fi link unless it asked for Wi-Fi.
  defaultRoutes =
    if cfg.connection == "usb" then
      [ "adb" ]
    else if cfg.connection == "wifi" then
      [ "wifi" ]
    else if cfg.transport == "direct" then
      [
        "wifi"
        "tether"
      ]
    else if cfg.wifi.enable then
      [
        "wifi"
        "tether"
        "adb"
      ]
    else
      [ "adb" ];

  routes = if cfg.routes != null then cfg.routes else defaultRoutes;

  resolveScript = import ./lib/resolve.nix {
    inherit pkgs;
    inherit (cfg)
      port
      remoteUser
      identityFile
      startSshd
      stateDir
      knownHostsFile
      hostKeyChecking
      ;
    discovery = cfg.discovery.enable;
    discoveryWorkers = cfg.discovery.workers;
    routes = routes;
    wifiHosts = wifiHosts;
    adbHost = cfg.sshHost;
  };

  mountScript = import ./lib/mount.nix {
    inherit pkgs;
    inherit (cfg)
      port
      remoteUser
      remotePath
      mountpoint
      identityFile
      stateDir
      knownHostsFile
      hostKeyChecking
      ;
    inherit mountOptions;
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
    inherit (cfg)
      port
      remoteUser
      identityFile
      mountpoint
      user
      stateDir
      knownHostsFile
      hostKeyChecking
      ;
    adbHost = cfg.sshHost;
    resolver = resolveScript;
    unit = "phone-termux-mount.service";
    systemdPackage = config.systemd.package;
  };
in
{
  options.services.phoneTermuxMount = {
    enable = lib.mkEnableOption ''
      mounting a Termux home directory from an Android phone over sshfs,
      with the route and sshd kept alive by systemd'';

    user = lib.mkOption {
      type = lib.types.str;
      description = "Local account that owns the mount and runs both sshfs and the route resolver.";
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
        If sshd does not answer over adb, ask the `com.termux.adbbridge` helper
        app to start it, instead of failing immediately. Set to false if that
        app is not installed.
      '';
    };

    extraOptions = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Extra comma-separated options passed to sshfs.";
      example = [ "cache=yes" ];
    };

    routes = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.listOf (
          lib.types.enum [
            "wifi"
            "tether"
            "adb"
          ]
        )
      );
      default = null;
      description = ''
        Routes to try, in order, until one answers SSH as `remoteUser` with
        `identityFile`.

        `wifi` is the phone's address on a LAN (configured or discovered),
        `tether` is the peer address of a USB-tethering interface, `adb` is the
        `adb forward` on `sshHost`.

        When null, the route list is derived from the older `connection`,
        `transport` and `wifi.enable` options.
      '';
      example = [
        "wifi"
        "tether"
      ];
    };

    connection = lib.mkOption {
      type = lib.types.enum [
        "auto"
        "wifi"
        "usb"
      ];
      default = "auto";
      description = ''
        Deprecated: use `routes`. Pins one route: `usb` is only the adb
        forward, `wifi` only the LAN, `auto` follows `transport`.
      '';
    };

    transport = lib.mkOption {
      type = lib.types.enum [
        "adb"
        "direct"
      ];
      default = "adb";
      description = ''
        Deprecated: use `routes`. `direct` means the default route list does not
        use an adb forward; `adb` keeps the forward available.
      '';
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/run/phone-termux";
      description = "Where the resolver writes the chosen route and its diagnostics.";
    };

    knownHostsFile = lib.mkOption {
      type = lib.types.str;
      default = "/home/${cfg.user}/.ssh/known_hosts_phone";
      description = ''
        known_hosts used for the network routes. Entries are keyed by
        `HostKeyAlias=phone-termux`, not by address, so a DHCP lease change does
        not invalidate them. The adb loopback route does not verify the host key.
      '';
    };

    hostKeyChecking = lib.mkOption {
      type = lib.types.enum [
        "accept-new"
        "strict"
        "off"
      ];
      default = "accept-new";
      description = ''
        OpenSSH StrictHostKeyChecking for the `wifi` and `tether` routes.
        `accept-new` pins the key on first use and fails on a later change;
        `strict` requires the key to be pinned in advance; `off` disables
        verification (not recommended on a shared network).
      '';
    };

    discovery = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          When no configured Wi-Fi address answers, look for the phone on the
          link: the neighbour table first, then a bounded /24 scan for the SSH
          port. Only a host that answers SSH with the mount's key is accepted.
        '';
      };

      workers = lib.mkOption {
        type = lib.types.int;
        default = 32;
        description = "Parallel connections during the discovery scan.";
      };
    };

    watchdog = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Periodically check that the resolved route still answers and that the
          mountpoint itself is readable, and restart the mount when either fails.
        '';
      };

      interval = lib.mkOption {
        type = lib.types.str;
        default = "2min";
        description = "How often to probe the route and the mountpoint.";
      };
    };

    wifi = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Deprecated: add `wifi` to `routes` instead. Kept so an old
          configuration that enabled adb over Wi-Fi still gets a Wi-Fi route.
        '';
      };

      host = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = ''
          One address of the phone on the network, as seen from this machine.
          A single-element alias of the first `wifi.hosts` entry.
        '';
        example = "192.168.1.23";
      };

      hosts = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = ''
          Candidate addresses of the phone on the network, tried in order before
          discovery. Use this when a DHCP reservation is not available.
        '';
        example = [
          "192.168.1.23"
          "192.168.1.24"
        ];
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = 5555;
        description = ''
          Port adbd listens on in TCP mode, used by the `phone-connect` helper.
          Not used by the sshfs routes.
        '';
      };

      bootstrapUsb = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          If nothing listens on the TCP port yet but the phone is on USB, run
          `adb tcpip` to switch adbd into TCP mode. adbd returns to USB-only
          after a reboot. Never used by the `tether` route.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = routes != [ ];
        message = "services.phoneTermuxMount.routes must name at least one route.";
      }
      {
        assertion = !(builtins.elem "wifi" routes) || wifiHosts != [ ] || cfg.discovery.enable;
        message = "The wifi route needs services.phoneTermuxMount.wifi.hosts (or wifi.host), or discovery.enable = true.";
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
      "d ${cfg.stateDir} 0755 ${username} - -"
    ];

    # One unit, run as the user: the pre-start clears a stale mountpoint, then
    # resolves a route, then sshfs mounts. The resolver runs on every restart,
    # so a replugged or rebooted phone heals without manual action.
    systemd.services.phone-termux-mount = {
      description = "Termux home from the phone (sshfs over ${lib.concatStringsSep "/" routes})";
      wantedBy = [ "multi-user.target" ];
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = {
        Type = "simple";
        User = username;
        ExecStartPre = [
          prepareMountpoint
          resolveScript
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
    # healthy while being dead. Probe the resolved route and the mountpoint.
    systemd.services.phone-termux-mount-watchdog = lib.mkIf cfg.watchdog.enable {
      description = "Restart the Termux mount when its route stops answering";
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
