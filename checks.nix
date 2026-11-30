# Exercises the self-heal scripts without a phone, a FUSE mount, systemd or
# root, which is what `nix flake check` can offer: the scripts take the
# commands they call as arguments, so the check points them at stubs that record
# what was called and are told whether to fail. What remains under test is the
# logic that actually breaks on a real machine — which condition triggers a
# restart, whether a stale mountpoint is cleared before sshfs sees it, and
# whether a busy unmount or a Wi-Fi-less phone with an adb cable is handled.
{ pkgs }:
let
  mountpoint = "/run/check-mountpoint";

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
      # Plain -u refused, -uz works: the fallback it has to take.
      zu-only) [ "$1" = -uz ] ;;
      fail) exit 1 ;;
    esac
    EOF

    cat > $out/ls <<'EOF'
    #!/bin/sh
    # FAKE_MOUNT_RC=1 is a dead endpoint: even a getattr fails.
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
    # Answer per transport: the target is the user@host argument, so the
    # Wi-Fi-down/adb-up case can be told apart from both links being down.
    host=""
    for arg in "$@"; do
      case "$arg" in
        *@*) host="''${arg#*@}" ;;
      esac
    done
    case "$host" in
      127.0.0.1) rc="''${FAKE_SSH_ADB_RC:-''${FAKE_SSH_RC:-0}}" ;;
      *) rc="''${FAKE_SSH_WIFI_RC:-''${FAKE_SSH_RC:-0}}" ;;
    esac
    echo "ssh $host" >> "''${FAKE_LOG:?}"
    exit "$rc"
    EOF

    cat > $out/adb <<'EOF'
    #!/bin/sh
    if [ "$1" = devices ]; then
      printf 'List of devices attached\nXPLO123\tdevice\n'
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

    cat > $out/runuser <<'EOF'
    #!/bin/sh
    # -u USER -- CMD: run CMD, or report the EACCES/ENOTCONN it would give.
    shift 3
    [ "''${FAKE_MOUNT_RC:-0}" = 0 ] || exit "''${FAKE_MOUNT_RC}"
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

  mount = import ./lib/mount.nix {
    inherit pkgs mountpoint;
    port = 8022;
    remoteUser = "u0_a1";
    remotePath = "/data/data/com.termux/files/home";
    identityFile = "/dev/null";
    mountOptions = "Port=8022,IdentityFile=/dev/null";
    connection = "auto";
    wifiHost = "192.0.2.1";
    adbHost = "127.0.0.1";
    ssh = "${stubs}/ssh";
    sshfs = "${stubs}/sshfs";
    findmnt = "${stubs}/findmnt";
  };

  ensureSshd = import ./lib/ensure-sshd.nix {
    inherit pkgs;
    host = "192.0.2.1";
    adbHost = "127.0.0.1";
    connection = "auto";
    remoteUser = "u0_a1";
    identityFile = "/dev/null";
    startSshd = true;
    ssh = "${stubs}/ssh";
    adb = "${stubs}/adb";
  };

  ensureSshdUsb = import ./lib/ensure-sshd.nix {
    inherit pkgs;
    host = "192.0.2.1";
    adbHost = "127.0.0.1";
    connection = "usb";
    remoteUser = "u0_a1";
    identityFile = "/dev/null";
    startSshd = false;
    ssh = "${stubs}/ssh";
    adb = "${stubs}/adb";
  };

  watchdog = import ./lib/watchdog.nix {
    inherit pkgs mountpoint;
    unit = "phone-termux-mount.service";
    user = "test";
    systemdPackage = pkgs.systemd;
    systemctl = "${stubs}/systemctl";
    ssh = "${stubs}/ssh";
    runuser = "${stubs}/runuser";
    host = "127.0.0.1";
    wifiHost = "192.0.2.1";
    connection = "auto";
    remoteUser = "u0_a1";
    identityFile = "/dev/null";
  };
in
pkgs.runCommand "phone-termux-self-heal-check" { } ''
  set -eu
  export FAKE_LOG=$TMPDIR/calls
  mp=$TMPDIR/mnt

  fail() {
    echo "FAIL: $*" >&2
    exit 1
  }

  prep() {
    FAKE_MOUNT_TARGET=$1 FAKE_FUSERMOUNT=$2 PHONE_MOUNTPOINT=$mp ${prepare}
  }

  # A unit that is not active is left to its own Restart= loop, so the probes
  # below are only reached while the unit claims to be active.
  wd() {
    FAKE_UNIT_STATE=$1 FAKE_SSH_RC=$2 FAKE_MOUNT_RC=$3 PHONE_MOUNTPOINT=$mp ${watchdog}
  }

  restarts() {
    grep -c '^systemctl restart' "$FAKE_LOG" || true
  }

  echo "--- preparer: nothing mounted ---"
  : > "$FAKE_LOG"
  prep / ok
  [ -d "$mp" ] || fail "did not create $mp"
  [ ! -s "$FAKE_LOG" ] || fail "unmounted although nothing was mounted: $(cat "$FAKE_LOG")"

  echo "--- preparer: a mount left behind is cleared first ---"
  : > "$FAKE_LOG"
  prep "$mp" ok
  grep -qxF "fusermount -u $mp" "$FAKE_LOG" || fail "did not clear $mp: $(cat "$FAKE_LOG")"

  echo "--- preparer: falls back to -uz ---"
  : > "$FAKE_LOG"
  prep "$mp" zu-only
  grep -qxF "fusermount -uz $mp" "$FAKE_LOG" || fail "no fallback: $(cat "$FAKE_LOG")"

  echo "--- preparer: busy but readable is degraded, not a failed start ---"
  : > "$FAKE_LOG"
  msg=$(FAKE_MOUNT_TARGET="$mp" FAKE_FUSERMOUNT=fail FAKE_MOUNT_RC=0 \
    PHONE_MOUNTPOINT=$mp ${prepare} 2>&1) || {
    fail "failed the start although the existing mount still answers: $msg"
  }
  case "$msg" in
    *"degraded"*"lazy unmount"*"keeping the existing mount"*) ;;
    *) fail "did not report the busy mount as degraded: $msg" ;;
  esac

  echo "--- preparer: a dead endpoint that cannot be detached still stops the start ---"
  : > "$FAKE_LOG"
  if msg=$(FAKE_MOUNT_TARGET="$mp" FAKE_FUSERMOUNT=fail FAKE_MOUNT_RC=1 \
    PHONE_MOUNTPOINT=$mp ${prepare} 2>&1); then
    fail "let sshfs start on a dead mountpoint it could not clear"
  fi
  case "$msg" in
    *"dead mountpoint"*"-uz"*) ;;
    *) fail "gave no way out: $msg" ;;
  esac

  echo "--- unmount: nothing mounted is a silent no-op ---"
  : > "$FAKE_LOG"
  FAKE_MOUNT_TARGET=/ PHONE_MOUNTPOINT=$mp ${unmount}
  [ ! -s "$FAKE_LOG" ] || fail "unmounted something that was not mounted: $(cat "$FAKE_LOG")"

  echo "--- unmount: a busy mount is detached lazily ---"
  : > "$FAKE_LOG"
  FAKE_MOUNT_TARGET=$mp FAKE_FUSERMOUNT=zu-only PHONE_MOUNTPOINT=$mp ${unmount}
  grep -qxF "fusermount -u $mp" "$FAKE_LOG" || fail "did not try a plain unmount: $(cat "$FAKE_LOG")"
  grep -qxF "fusermount -uz $mp" "$FAKE_LOG" || fail "did not fall back to -uz: $(cat "$FAKE_LOG")"

  echo "--- unmount: still busy is reported as degraded, not fatal on stop ---"
  if msg=$(FAKE_MOUNT_TARGET=$mp FAKE_FUSERMOUNT=fail \
    PHONE_MOUNTPOINT=$mp ${unmount} 2>&1); then
    fail "reported success although the mount stayed busy"
  fi
  case "$msg" in
    *"could not unmount"*"degraded state"*) ;;
    *) fail "did not explain the degraded stop: $msg" ;;
  esac

  echo "--- ensure-sshd: Wi-Fi down, the adb forward saves the start ---"
  : > "$FAKE_LOG"
  msg=$(FAKE_SSH_WIFI_RC=1 FAKE_SSH_ADB_RC=0 ${ensureSshd} 2>&1) || {
    fail "gave up although the adb forward answered: $msg"
  }
  case "$msg" in
    *"sshd answered over the adb forward"*) ;;
    *) fail "did not use the adb forward: $msg" ;;
  esac
  grep -qF 'adb -s XPLO123 forward tcp:8022 tcp:8022' "$FAKE_LOG" \
    || fail "did not create the forward: $(cat "$FAKE_LOG")"

  echo "--- ensure-sshd: startSshd=false still creates the forward ---"
  : > "$FAKE_LOG"
  msg=$(FAKE_SSH_ADB_RC=0 ${ensureSshdUsb} 2>&1) || {
    fail "gave up on a usb-only route because startSshd was off: $msg"
  }
  grep -qF 'adb -s XPLO123 forward tcp:8022 tcp:8022' "$FAKE_LOG" \
    || fail "startSshd=false skipped the forward: $(cat "$FAKE_LOG")"
  grep -qxF 'ssh 127.0.0.1' "$FAKE_LOG" \
    || fail "did not probe the adb address: $(cat "$FAKE_LOG")"

  echo "--- mount: falls back to 127.0.0.1 when Wi-Fi is down ---"
  : > "$FAKE_LOG"
  FAKE_MOUNT_TARGET=/ FAKE_SSH_WIFI_RC=1 FAKE_SSH_ADB_RC=0 \
    PHONE_MOUNTPOINT=$mp ${mount}
  grep -qF 'u0_a1@127.0.0.1:/data/data/com.termux/files/home' "$FAKE_LOG" \
    || fail "did not mount through the adb forward: $(cat "$FAKE_LOG")"

  echo "--- watchdog: healthy mount is left alone ---"
  : > "$FAKE_LOG"
  wd active 0 0
  [ "$(restarts)" = 0 ] || fail "restarted a healthy mount"

  echo "--- watchdog: Wi-Fi down but adb forwarding is healthy ---"
  : > "$FAKE_LOG"
  FAKE_UNIT_STATE=active FAKE_MOUNT_RC=0 \
    FAKE_SSH_WIFI_RC=1 FAKE_SSH_ADB_RC=0 PHONE_MOUNTPOINT=$mp ${watchdog}
  [ "$(restarts)" = 0 ] || fail "restarted a phone that answers over adb"

  echo "--- watchdog: a unit already retrying is left alone ---"
  : > "$FAKE_LOG"
  msg=$(wd activating 0 0 2>&1)
  [ "$(restarts)" = 0 ] || fail "restarted a unit that is already retrying"
  case "$msg" in
    *"leaving it to its own retries"*) ;;
    *) fail "unexpected output: $msg" ;;
  esac

  echo "--- watchdog: sshd gone restarts ---"
  : > "$FAKE_LOG"
  msg=$(wd active 1 0)
  [ "$(restarts)" = 1 ] || fail "did not restart when sshd stopped answering"
  case "$msg" in
    *"cwd under it"*) ;;
    *) fail "did not warn that the restart disturbs work under the mount: $msg" ;;
  esac

  echo "--- watchdog: a dead mount restarts even though sshd answers ---"
  : > "$FAKE_LOG"
  wd active 0 1
  [ "$(restarts)" = 1 ] || fail "did not restart when only the mount was dead"

  # Never name a variable `out`: the builder's $out is where this has to write.
  touch "$out"
''
