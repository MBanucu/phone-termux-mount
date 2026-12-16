# Exercises the routing scripts without a phone, a FUSE mount, systemd or root,
# which is what `nix flake check` can offer: the scripts take the commands they
# call as arguments, so the check points them at stubs that record what was
# called and are told whether to fail. What remains under test is the logic that
# breaks on a real machine — which route wins, whether the mount and watchdog
# use the route the resolver wrote, whether a moving lease is followed, and
# whether a failure names the right cause.
{ pkgs }:
let
  mountpoint = "/run/check-mountpoint";
  stateDir = "/run/check-state";

  stubs = pkgs.runCommand "phone-termux-fake-tools" { } ''
    mkdir -p $out

    cat > $out/findmnt <<'EOF'
    #!/bin/sh
    # -n -T <path> -o TARGET: FAKE_MOUNT_TARGET when mounted, / otherwise.
    printf '%s\n' "''${FAKE_MOUNT_TARGET:-/}"
    EOF

    cat > $out/fusermount <<'EOF'
    #!/bin/sh
    echo "fusermount $*" >> "''${FAKE_LOG:?}"
    case "''${FAKE_FUSERMOUNT:-ok}" in
      ok) exit 0 ;;
      zu-only) [ "$1" = -uz ] ;;
      fail) exit 1 ;;
    esac
    EOF

    cat > $out/ls <<'EOF'
    #!/bin/sh
    exit "''${FAKE_MOUNT_RC:-0}"
    EOF

    cat > $out/systemctl <<'EOF'
    #!/bin/sh
    if [ "$1" = restart ]; then
      echo "systemctl restart $2" >> "''${FAKE_LOG:?}"
      exit 0
    fi
    printf '%s\n' "''${FAKE_UNIT_STATE:-active}"
    EOF

    cat > $out/ssh <<'EOF'
    #!/bin/sh
    host=""
    port=""
    prev=""
    for arg in "$@"; do
      if [ "$prev" = "-p" ]; then port="$arg"; fi
      prev="$arg"
      case "$arg" in
        *@*) host="''${arg#*@}" ;;
      esac
    done
    echo "ssh $host:$port" >> "''${FAKE_LOG:?}"
    for bad in ''${FAKE_SSH_REFUSED_HOSTS:-}; do
      if [ "$bad" = "$host" ]; then
        printf 'Connection refused\n' >&2
        exit 1
      fi
    done
    for bad in ''${FAKE_SSH_TIMEOUT_HOSTS:-}; do
      if [ "$bad" = "$host" ]; then
        printf 'Connection timed out\n' >&2
        exit 1
      fi
    done
    for bad in ''${FAKE_SSH_FAIL_HOSTS:-}; do
      if [ "$bad" = "$host" ]; then
        printf '%s\n' "''${FAKE_SSH_ERR:-}" >&2
        exit 1
      fi
    done
    if [ "$host" = 127.0.0.1 ]; then
      rc="''${FAKE_SSH_ADB_RC:-''${FAKE_SSH_RC:-0}}"
    else
      rc="''${FAKE_SSH_RC:-0}"
    fi
    [ "$rc" = 0 ] || printf '%s\n' "''${FAKE_SSH_ERR:-}" >&2
    exit "$rc"
    EOF

    cat > $out/adb <<'EOF'
    #!/bin/sh
    if [ "$1" = devices ]; then
      printf 'List of devices attached\n'
      printf '%b' "''${FAKE_ADB_DEVICES:-XPLO123\tdevice\n}"
      exit 0
    fi
    echo "adb $*" >> "''${FAKE_LOG:?}"
    exit 0
    EOF

    cat > $out/sshfs <<'EOF'
    #!/bin/sh
    echo "sshfs $*" >> "''${FAKE_LOG:?}"
    exit 0
    EOF

    cat > $out/socat <<'EOF'
    #!/bin/sh
    echo "socat $*" >> "''${FAKE_LOG:?}"
    exit 0
    EOF

    cat > $out/ip <<'EOF'
    #!/bin/sh
    case " $* " in
      *" neigh "*) printf '%s\n' "''${FAKE_IP_NEIGH:-}" ;;
      *) printf '%s\n' "''${FAKE_IP_ADDR:-}" ;;
    esac
    EOF

    cat > $out/avahi-browse <<'EOF'
    #!/bin/sh
    printf '%s\n' "''${FAKE_AVAHI:-}"
    EOF

    cat > $out/resolver <<'EOF'
    #!/bin/sh
    echo "resolver" >> "''${FAKE_LOG:?}"
    [ -n "''${FAKE_RESOLVE_HOST:-}" ] || exit 1
    mkdir -p "$PHONE_STATE_DIR"
    printf '%s 8022 %s\n' "''${FAKE_RESOLVE_HOST}" "''${FAKE_RESOLVE_ROUTE:-wifi}" \
      > "$PHONE_STATE_DIR/route"
    EOF

    cat > $out/runuser <<'EOF'
    #!/bin/sh
    # -u USER -- CMD: run CMD, or report the EACCES/ENOTCONN it would give.
    case "$*" in
      *"stat -c %d"*) [ "''${FAKE_MOUNT_RC:-0}" = 0 ] || exit "''${FAKE_MOUNT_RC}" ;;
    esac
    shift 3
    exec "$@"
    EOF

    chmod +x $out/*
  '';

  prepare = import ./lib/prepare-mountpoint.nix {
    inherit pkgs mountpoint;
    fusermount = "${stubs}/fusermount";
    findmnt = "${stubs}/findmnt";
    ls = "${stubs}/ls";
  };

  unmount = import ./lib/unmount-mountpoint.nix {
    inherit pkgs mountpoint;
    fusermount = "${stubs}/fusermount";
    findmnt = "${stubs}/findmnt";
  };

  resolve = import ./lib/resolve.nix {
    inherit pkgs;
    port = 8022;
    remoteUser = "u0_a1";
    identityFile = "/dev/null";
    routes = [
      "wifi"
      "adb"
    ];
    wifiHosts = [ "192.0.2.1" ];
    adbHost = "127.0.0.1";
    startSshd = true;
    discovery = false;
    stateDir = stateDir;
    knownHostsFile = "/tmp/known";
    ssh = "${stubs}/ssh";
    adb = "${stubs}/adb";
    ip = "${stubs}/ip";
    avahiBrowse = "${stubs}/avahi-browse";
  };

  resolveProxy = import ./lib/resolve.nix {
    inherit pkgs;
    port = 8022;
    adbPort = 18022;
    remoteUser = "u0_a1";
    identityFile = "/dev/null";
    routes = [
      "wifi"
      "adb"
    ];
    wifiHosts = [ "192.0.2.1" ];
    adbHost = "127.0.0.1";
    startSshd = true;
    discovery = false;
    stateDir = stateDir;
    knownHostsFile = "/tmp/known";
    ssh = "${stubs}/ssh";
    adb = "${stubs}/adb";
    ip = "${stubs}/ip";
    avahiBrowse = "${stubs}/avahi-browse";
  };

  # No configured address and no scan: only what the link itself offers, which
  # is how a wired laptop has to find the phone.
  resolveLan = import ./lib/resolve.nix {
    inherit pkgs;
    port = 8022;
    remoteUser = "u0_a1";
    identityFile = "/dev/null";
    routes = [ "wifi" ];
    wifiHosts = [ ];
    discovery = false;
    stateDir = stateDir;
    knownHostsFile = "/tmp/known";
    ssh = "${stubs}/ssh";
    adb = "${stubs}/adb";
    ip = "${stubs}/ip";
    avahiBrowse = "${stubs}/avahi-browse";
  };

  resolveTether = import ./lib/resolve.nix {
    inherit pkgs;
    port = 8022;
    remoteUser = "u0_a1";
    identityFile = "/dev/null";
    routes = [ "tether" ];
    discovery = false;
    stateDir = stateDir;
    knownHostsFile = "/tmp/known";
    ssh = "${stubs}/ssh";
    adb = "${stubs}/adb";
    ip = "${stubs}/ip";
    avahiBrowse = "${stubs}/avahi-browse";
  };

  mount = import ./lib/mount.nix {
    inherit pkgs mountpoint stateDir;
    port = 8022;
    remoteUser = "u0_a1";
    remotePath = "/data/data/com.termux/files/home";
    identityFile = "/dev/null";
    mountOptions = "Port=8022,reconnect";
    adbHost = "127.0.0.1";
    knownHostsFile = "/tmp/known";
    ssh = "${stubs}/ssh";
    sshfs = "${stubs}/sshfs";
    findmnt = "${stubs}/findmnt";
  };

  watchdog = import ./lib/watchdog.nix {
    inherit pkgs mountpoint stateDir;
    unit = "phone-termux-mount.service";
    user = "test";
    systemdPackage = pkgs.systemd;
    resolver = "${stubs}/resolver";
    systemctl = "${stubs}/systemctl";
    ssh = "${stubs}/ssh";
    runuser = "${stubs}/runuser";
    port = 8022;
    remoteUser = "u0_a1";
    identityFile = "/dev/null";
    adbHost = "127.0.0.1";
    knownHostsFile = "/tmp/known";
  };

  proxy = import ./lib/proxy.nix {
    inherit pkgs stateDir;
    listenHost = "127.0.0.1";
    listenPort = 8022;
    socat = "${stubs}/socat";
  };
in
pkgs.runCommand "phone-termux-self-heal-check" { } ''
    set -eu
    export FAKE_LOG=$TMPDIR/calls
    export PHONE_STATE_DIR=$TMPDIR/state
    mp=$TMPDIR/mnt

    fail() {
      echo "FAIL: $*" >&2
      exit 1
    }

    reset() {
      : > "$FAKE_LOG"
      rm -rf "$PHONE_STATE_DIR"
      mkdir -p "$PHONE_STATE_DIR"
    }

    prep() {
      FAKE_MOUNT_TARGET=$1 FAKE_FUSERMOUNT=$2 PHONE_MOUNTPOINT=$mp ${prepare}
    }

    # wd <unit state> <mountpoint rc>
    wd() {
      FAKE_UNIT_STATE=$1 FAKE_MOUNT_RC=$2 PHONE_MOUNTPOINT=$mp ${watchdog}
    }

    restarts() {
      grep -c '^systemctl restart' "$FAKE_LOG" || true
    }

    echo "--- preparer: nothing mounted ---"
    reset
    prep / ok
    [ -d "$mp" ] || fail "did not create $mp"
    [ ! -s "$FAKE_LOG" ] || fail "unmounted although nothing was mounted: $(cat "$FAKE_LOG")"

    echo "--- preparer: a mount left behind is cleared first ---"
    reset
    prep "$mp" ok
    grep -qxF "fusermount -u $mp" "$FAKE_LOG" || fail "did not clear $mp: $(cat "$FAKE_LOG")"

    echo "--- preparer: falls back to -uz ---"
    reset
    prep "$mp" zu-only
    grep -qxF "fusermount -uz $mp" "$FAKE_LOG" || fail "no fallback: $(cat "$FAKE_LOG")"

    echo "--- preparer: busy but readable is degraded, not a failed start ---"
    reset
    msg=$(FAKE_MOUNT_TARGET="$mp" FAKE_FUSERMOUNT=fail FAKE_MOUNT_RC=0 \
      PHONE_MOUNTPOINT=$mp ${prepare} 2>&1) || {
      fail "failed the start although the existing mount still answers: $msg"
    }
    case "$msg" in
      *"degraded"*"lazy unmount"*"keeping the existing mount"*) ;;
      *) fail "did not report the busy mount as degraded: $msg" ;;
    esac

    echo "--- unmount: a busy mount is detached lazily ---"
    reset
    FAKE_MOUNT_TARGET=$mp FAKE_FUSERMOUNT=zu-only PHONE_MOUNTPOINT=$mp ${unmount}
    grep -qxF "fusermount -u $mp" "$FAKE_LOG" || fail "did not try a plain unmount: $(cat "$FAKE_LOG")"
    grep -qxF "fusermount -uz $mp" "$FAKE_LOG" || fail "did not fall back to -uz: $(cat "$FAKE_LOG")"

    echo "--- resolver: wifi wins when it answers ---"
    reset
    FAKE_SSH_RC=0 ${resolve}
    grep -qx '192.0.2.1 8022 wifi' "$PHONE_STATE_DIR/route" \
      || fail "did not write the wifi route: $(cat "$PHONE_STATE_DIR/route" 2>/dev/null)"
    if grep -q '^adb ' "$FAKE_LOG"; then
      fail "touched adb although wifi answered: $(cat "$FAKE_LOG")"
    fi

    echo "--- resolver: wifi down falls back to the adb forward ---"
    reset
    FAKE_SSH_FAIL_HOSTS=192.0.2.1 FAKE_SSH_ADB_RC=0 ${resolve}
    grep -qx '127.0.0.1 8022 adb' "$PHONE_STATE_DIR/route" \
      || fail "did not write the adb route: $(cat "$PHONE_STATE_DIR/route" 2>/dev/null)"
    grep -qF 'adb -s XPLO123 forward tcp:8022 tcp:8022' "$FAKE_LOG" \
      || fail "did not create the forward: $(cat "$FAKE_LOG")"

    echo "--- resolver: a separate adb port keeps the local proxy port free ---"
    reset
    FAKE_SSH_FAIL_HOSTS=192.0.2.1 FAKE_SSH_ADB_RC=0 ${resolveProxy}
    grep -qx '127.0.0.1 18022 adb' "$PHONE_STATE_DIR/route" \
      || fail "did not write the proxy adb route: $(cat "$PHONE_STATE_DIR/route" 2>/dev/null)"
    grep -qF 'adb -s XPLO123 forward --remove tcp:8022' "$FAKE_LOG" \
      || fail "did not clear the old local forward: $(cat "$FAKE_LOG")"
    grep -qF 'adb -s XPLO123 forward tcp:18022 tcp:8022' "$FAKE_LOG" \
      || fail "did not create the separate adb forward: $(cat "$FAKE_LOG")"
    grep -qxF 'ssh 127.0.0.1:18022' "$FAKE_LOG" \
      || fail "did not probe the separate adb port: $(cat "$FAKE_LOG")"

    echo "--- resolver: a USB tether peer is discovered, not configured ---"
    reset
    FAKE_IP_ADDR='3: usb0    inet 10.5.0.2 peer 10.5.0.1/32 scope global usb0' \
      FAKE_SSH_RC=0 ${resolveTether}
    grep -qx '10.5.0.1 8022 tether' "$PHONE_STATE_DIR/route" \
      || fail "did not use the tether peer: $(cat "$PHONE_STATE_DIR/route" 2>/dev/null)"
    if grep -q 'tcpip' "$FAKE_LOG"; then
      fail "ran adb tcpip on the tether route, which drops the gadget: $(cat "$FAKE_LOG")"
    fi

    echo "--- resolver: a wired link is discovered, not only wl*, and docker0 is skipped ---"
    reset
    FAKE_IP_ADDR='3: docker0    inet 172.17.0.1/16 brd 172.17.255.255 scope global docker0
  2: enp3s0    inet 192.0.2.10/24 brd 192.0.2.255 scope global enp3s0' \
      FAKE_IP_NEIGH='192.0.2.5 dev enp3s0 lladdr 02:00:00:00:00:05 STALE' \
      FAKE_SSH_RC=0 ${resolveLan}
    grep -qx '192.0.2.5 8022 wifi' "$PHONE_STATE_DIR/route" \
      || fail "did not discover the phone over a wired link: $(cat "$PHONE_STATE_DIR/route" 2>/dev/null)"

    echo "--- resolver: an RNDIS tether has no peer, so its neighbour is used ---"
    reset
    FAKE_IP_ADDR='20: enp55s0u2    inet 10.231.12.109/24 brd 10.231.12.255 scope global dynamic noprefixroute enp55s0u2' \
      FAKE_IP_NEIGH='10.231.12.182 dev enp55s0u2 lladdr 16:6c:e8:59:6f:1e REACHABLE' \
      FAKE_SSH_RC=0 ${resolveTether}
    grep -qx '10.231.12.182 8022 tether' "$PHONE_STATE_DIR/route" \
      || fail "did not find the RNDIS-tethered phone: $(cat "$PHONE_STATE_DIR/route" 2>/dev/null)"

    echo "--- resolver: no route writes nothing and does not guess ---"
    reset
    if msg=$(FAKE_ADB_DEVICES=none FAKE_SSH_FAIL_HOSTS=192.0.2.1 ${resolve} 2>&1); then
      fail "reported success with no answer"
    fi
    [ ! -e "$PHONE_STATE_DIR/route" ] || fail "wrote a route although nothing answered"
    case "$msg" in
      *"192.0.2.1"*) ;;
      *) fail "did not name the host it tried: $msg" ;;
    esac

    echo "--- resolver: an on-link host that is silent is reported as isolation ---"
    reset
    msg=$(FAKE_ADB_DEVICES=none FAKE_SSH_FAIL_HOSTS=192.0.2.1 \
      FAKE_IP_ADDR='2: eth0    inet 192.0.2.10/24 brd 192.0.2.255 scope global eth0' \
      FAKE_IP_NEIGH='192.0.2.1 dev eth0 lladdr 02:00:00:00:00:01 REACHABLE' \
      ${resolve} 2>&1) || true
    case "$msg" in
      *"isolating clients"*) ;;
      *) fail "did not diagnose isolation: $msg" ;;
    esac

    echo "--- resolver: a refused port is reported as sshd down ---"
    reset
    msg=$(FAKE_ADB_DEVICES=none FAKE_SSH_FAIL_HOSTS=192.0.2.1 FAKE_SSH_ERR='Connection refused' \
      FAKE_IP_ADDR='2: eth0    inet 192.0.2.10/24 brd 192.0.2.255 scope global eth0' \
      FAKE_IP_NEIGH='192.0.2.1 dev eth0 lladdr 02:00:00:00:00:01 REACHABLE' \
      ${resolve} 2>&1) || true
    case "$msg" in
      *"sshd is not listening"*) ;;
      *) fail "did not diagnose a refused connection: $msg" ;;
    esac
    case "$msg" in
      *"isolating clients"*) fail "blamed the router although the port answered: $msg" ;;
    esac

    echo "--- resolver: a refusal survives a later probe failing differently ---"
    reset
    msg=$(FAKE_SSH_REFUSED_HOSTS=192.0.2.1 FAKE_SSH_TIMEOUT_HOSTS=127.0.0.1 \
      FAKE_IP_ADDR='2: eth0    inet 192.0.2.10/24 brd 192.0.2.255 scope global eth0' \
      FAKE_IP_NEIGH='192.0.2.1 dev eth0 lladdr 02:00:00:00:00:01 REACHABLE' \
      ${resolve} 2>&1) || true
    case "$msg" in
      *"sshd is not listening"*) ;;
      *) fail "lost the refusal when the adb forward timed out after it: $msg" ;;
    esac
    case "$msg" in
      *"isolating clients"*) fail "blamed the router for a host that refused: $msg" ;;
    esac

    echo "--- resolver: an address outside every local subnet is reported as the wrong network ---"
    reset
    msg=$(FAKE_ADB_DEVICES=none FAKE_SSH_FAIL_HOSTS=192.0.2.1 \
      FAKE_IP_ADDR='2: eth0    inet 198.51.100.10/24 brd 198.51.100.255 scope global eth0' \
      ${resolve} 2>&1) || true
    case "$msg" in
      *"outside every local subnet"*) ;;
      *) fail "did not diagnose the wrong subnet: $msg" ;;
    esac

    echo "--- resolver: a LAN wider than a /24 is still this link ---"
    reset
    msg=$(FAKE_ADB_DEVICES=none FAKE_SSH_FAIL_HOSTS=192.0.2.1 FAKE_SSH_ERR='Connection timed out' \
      FAKE_IP_ADDR='2: eth0    inet 192.0.2.10/16 brd 192.0.255.255 scope global eth0' \
      FAKE_IP_NEIGH='192.0.2.1 dev eth0 lladdr 02:00:00:00:00:01 REACHABLE' \
      ${resolve} 2>&1) || true
    case "$msg" in
      *"isolating clients"*) ;;
      *) fail "did not treat a /16 address on this link as on-link: $msg" ;;
    esac
    case "$msg" in
      *"outside every local subnet"*) fail "called an on-link /16 address remote: $msg" ;;
    esac

    echo "--- resolver: an unauthorized key is reported as such ---"
    reset
    msg=$(FAKE_ADB_DEVICES=none FAKE_SSH_FAIL_HOSTS=192.0.2.1 \
      FAKE_SSH_ERR='Permission denied (publickey).' \
      FAKE_IP_ADDR='2: eth0    inet 192.0.2.10/24 brd 192.0.2.255 scope global eth0' \
      FAKE_IP_NEIGH='192.0.2.1 dev eth0 lladdr 02:00:00:00:00:01 REACHABLE' \
      ${resolve} 2>&1) || true
    case "$msg" in
      *"not authorized"*) ;;
      *) fail "did not diagnose a bad key: $msg" ;;
    esac

    echo "--- resolver: a changed host key prints the command to re-pin it ---"
    reset
    msg=$(FAKE_ADB_DEVICES=none FAKE_SSH_FAIL_HOSTS=192.0.2.1 \
      FAKE_SSH_ERR='Host key verification failed.' \
      FAKE_IP_ADDR='2: eth0    inet 192.0.2.10/24 brd 192.0.2.255 scope global eth0' \
      FAKE_IP_NEIGH='192.0.2.1 dev eth0 lladdr 02:00:00:00:00:01 REACHABLE' \
      ${resolve} 2>&1) || true
    case "$msg" in
      *"ssh-keyscan -p 8022 192.0.2.1"*"phone-termux"*) ;;
      *) fail "did not give a usable re-pin command: $msg" ;;
    esac

    echo "--- mount: uses the route the resolver wrote ---"
    reset
    printf '192.0.2.1 8022 wifi\n' >"$PHONE_STATE_DIR/route"
    FAKE_MOUNT_TARGET=/ FAKE_SSH_RC=0 PHONE_MOUNTPOINT=$mp ${mount}
    grep -qF 'u0_a1@192.0.2.1:/data/data/com.termux/files/home' "$FAKE_LOG" \
      || fail "did not mount the written host: $(cat "$FAKE_LOG")"

    echo "--- mount: refuses without a resolved route ---"
    reset
    if msg=$(FAKE_MOUNT_TARGET=/ PHONE_MOUNTPOINT=$mp ${mount} 2>&1); then
      fail "mounted without a route"
    fi
    case "$msg" in
      *"no resolved route"*) ;;
      *) fail "did not explain the missing route: $msg" ;;
    esac

    echo "--- proxy: every connection follows the written route ---"
    reset
    printf '192.0.2.1 8022 wifi\n' >"$PHONE_STATE_DIR/route"
    PHONE_STATE_DIR=$PHONE_STATE_DIR ${proxy.connect}
    grep -qxF 'socat - TCP:192.0.2.1:8022' "$FAKE_LOG" \
      || fail "did not forward to the wifi route: $(cat "$FAKE_LOG")"
    reset
    printf '127.0.0.1 18022 adb\n' >"$PHONE_STATE_DIR/route"
    PHONE_STATE_DIR=$PHONE_STATE_DIR ${proxy.connect}
    grep -qxF 'socat - TCP:127.0.0.1:18022' "$FAKE_LOG" \
      || fail "did not follow the route to the adb forward: $(cat "$FAKE_LOG")"

    echo "--- proxy: no route means the connection is refused ---"
    reset
    if msg=$(PHONE_STATE_DIR=$PHONE_STATE_DIR ${proxy.connect} 2>&1); then
      fail "tried to forward without a resolved route"
    fi
    [ ! -s "$FAKE_LOG" ] || fail "called socat without a route: $(cat "$FAKE_LOG")"
    case "$msg" in
      *"no resolved route"*) ;;
      *) fail "did not explain the missing route: $msg" ;;
    esac

    echo "--- proxy: the listener binds the configured local endpoint ---"
    reset
    ${proxy.listener}
    grep -qF 'socat TCP-LISTEN:8022,bind=127.0.0.1,reuseaddr,fork EXEC:' "$FAKE_LOG" \
      || fail "did not bind the local endpoint: $(cat "$FAKE_LOG")"

    echo "--- watchdog: healthy route and mount are left alone ---"
    reset
    printf '192.0.2.1 8022 wifi\n' >"$PHONE_STATE_DIR/route"
    wd active 0
    [ "$(restarts)" = 0 ] || fail "restarted a healthy mount"

    echo "--- watchdog: a unit already retrying is left alone ---"
    reset
    msg=$(wd activating 0 2>&1)
    [ "$(restarts)" = 0 ] || fail "restarted a unit that is already retrying"
    case "$msg" in
      *"leaving it to its own retries"*) ;;
      *) fail "unexpected output: $msg" ;;
    esac

    echo "--- watchdog: a route that moved is followed and the unit restarted ---"
    reset
    printf '192.0.2.1 8022 wifi\n' >"$PHONE_STATE_DIR/route"
    msg=$(FAKE_SSH_FAIL_HOSTS=192.0.2.1 FAKE_SSH_RC=0 FAKE_RESOLVE_HOST=192.0.2.2 \
      wd active 0 2>&1)
    [ "$(restarts)" = 1 ] || fail "did not restart after the route moved: $msg"
    case "$msg" in
      *"route moved from 192.0.2.1 to 192.0.2.2"*) ;;
      *) fail "did not explain the move: $msg" ;;
    esac

    echo "--- watchdog: no route left restarts instead of hanging ---"
    reset
    msg=$(FAKE_RESOLVE_HOST= wd active 0 2>&1)
    [ "$(restarts)" = 1 ] || fail "did not restart when no route answered: $msg"
    case "$msg" in
      *"no route answers"*) ;;
      *) fail "unexpected output: $msg" ;;
    esac

    echo "--- watchdog: sshd answers but the mount is dead ---"
    reset
    printf '192.0.2.1 8022 wifi\n' >"$PHONE_STATE_DIR/route"
    wd active 1
    [ "$(restarts)" = 1 ] || fail "did not restart when only the mount was dead"

    # Never name a variable `out`: the builder's $out is where this has to write.
    touch "$out"
''
