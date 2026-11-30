# Checks that the phone's sshd answers, and tries to start it through the
# termux-adb-bridge app when it does not. Used as ExecStartPre in direct mode so
# a mount attempt either succeeds or fails fast with a clear reason, instead of
# hanging on a dead sshd.
#
# It probes both transports: when the Wi-Fi address does not answer but the
# phone is on adb, a `adb forward tcp:8022` gives a working route to the same
# sshd over USB. Reporting "is Termux running?" after asking Termux over that
# very adb link (as the old probe did) pointed at the wrong suspect.
#
# Establishing that forward and asking the bridge to start sshd are separate:
# the forward is needed whenever this configuration may use adb, even with
# startSshd = false, while the bridge call only happens when startSshd is on.
# A Wi-Fi-only mount builds neither, so it does not pull in android-tools.
{
  pkgs,
  host,
  adbHost ? "127.0.0.1",
  connection ? "auto",
  port ? 8022,
  remoteUser,
  identityFile,
  startSshd ? true,
  # Only replaced to exercise this without a phone; see checks.nix.
  ssh ? "${pkgs.openssh}/bin/ssh",
  adb ? null,
}:
let
  useAdb = connection != "wifi";
  adbBin = if adb != null then adb else "${pkgs.android-tools}/bin/adb";
in
pkgs.writeShellScript "phone-termux-ensure-sshd" ''
  set -eu

  export PATH=${
    pkgs.lib.makeBinPath (
      [
        pkgs.openssh
        pkgs.coreutils
        pkgs.gawk
        pkgs.gnugrep
      ]
      ++ pkgs.lib.optional useAdb pkgs.android-tools
    )
  }:$PATH

  wifi_host="''${PHONE_HOST:-${host}}"
  adb_host="''${PHONE_ADB_HOST:-${adbHost}}"
  connection="''${PHONE_CONNECTION:-${connection}}"
  remote_user=${pkgs.lib.escapeShellArg remoteUser}

  probe() {
    ${ssh} -p ${toString port} \
      -o BatchMode=yes -o ConnectTimeout=5 \
      -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -i ${pkgs.lib.escapeShellArg (toString identityFile)} \
      "$remote_user@$1" true 2>/dev/null
  }

  if [ "$connection" != "usb" ] && probe "$wifi_host"; then
    exit 0
  fi

  echo "sshd is not answering on $wifi_host:${toString port}"
  ${
    pkgs.lib.optionalString useAdb ''
      serial=$(${adbBin} devices | awk 'NR>1 && $2 == "device" { print $1; exit }')
      if [ -n "$serial" ]; then
        # A USB-attached phone does not need adbd in TCP mode for a forward to
        # work, so this also covers the case the issue describes: Wi-Fi down,
        # cable in, sshd reachable at 127.0.0.1. Always create it, whether or
        # not startSshd is enabled: the mount probes this same address.
        echo "trying the adb forward on $adb_host:${toString port} ($serial)"
        ${adbBin} -s "$serial" forward "tcp:${toString port}" "tcp:${toString port}" >/dev/null 2>&1 || true
        if probe "$adb_host"; then
          echo "sshd answered over the adb forward"
          exit 0
        fi
        ${pkgs.lib.optionalString startSshd ''
          echo "asking Termux to start sshd over adb ($serial)"
          ${adbBin} -s "$serial" shell am start \
            -n com.termux.adbbridge/.Bridge --es cmd 'sshd' >/dev/null 2>&1 || true
          for _ in $(seq 1 10); do
            sleep 1
            # Re-probe whichever routes this configuration allows: the bridge
            # was reached over adb, but the mount may still prefer Wi-Fi.
            if probe "$adb_host"; then
              echo "sshd answered over the adb forward"
              exit 0
            fi
            if [ "$connection" != "usb" ] && probe "$wifi_host"; then
              echo "sshd answered after being started over adb"
              exit 0
            fi
          done
        ''}
      else
        echo "no adb device to fall back to" >&2
      fi
    ''
  }

  echo "error: cannot reach sshd at $remote_user@$wifi_host:${toString port}" >&2
  if [ "$connection" != "wifi" ] && [ "$adb_host" != "$wifi_host" ]; then
    echo "  - nor over the adb forward at $adb_host:${toString port} (is the cable attached?)" >&2
  fi
  echo "  - is Termux running (not force-stopped)?" >&2
  echo "  - is Termux:Boot installed, with ~/.termux/boot/start-sshd?" >&2
  exit 1
''
