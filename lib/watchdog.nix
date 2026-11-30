# sshfs with `reconnect` does not exit when the remote sshd goes away: it waits,
# so the unit stays "active" with a dead mount. This probe notices that and
# restarts the unit, which re-runs its own checks and resyncs the mount.
#
# Two things can be dead while the unit claims to be active: the tunnel (sshd
# stopped answering) and the mount itself (sshfs died, or the kernel dropped the
# FUSE connection, leaving a "Transport endpoint is not connected" endpoint).
# The second case is why probing only sshd is not enough — sshd can answer
# perfectly while the mountpoint is dead, which is exactly what a stale mount
# from a previous sshfs looks like. The restart now clears that first.
#
# The tunnel is probed over every route the mount can use: the Wi-Fi address and
# the adb forward. A phone with Wi-Fi off but the cable in is not a dead phone —
# reprobing only wifi.host is what made the watchdog restart into a mount that
# could never come up.
#
# Only a unit that claims to be active is restarted; a unit already failing and
# retrying is left to its own Restart= loop, so an absent phone does not cause
# restart storms.
{
  pkgs,
  unit,
  mountpoint,
  # The mount belongs to this user, and FUSE without allow_other refuses even
  # root, so the mountpoint has to be probed as this user.
  user,
  systemdPackage,
  host,
  # Extra transport to probe when the Wi-Fi address does not answer.
  wifiHost ? "",
  connection ? "auto",
  port ? 8022,
  remoteUser,
  identityFile,
  # Only replaced to exercise this without systemd or a phone; see checks.nix.
  systemctl ? "${systemdPackage}/bin/systemctl",
  ssh ? "${pkgs.openssh}/bin/ssh",
  runuser ? "${pkgs.util-linux}/bin/runuser",
}:
pkgs.writeShellScript "phone-termux-watchdog" ''
  set -eu

  export PATH=${
    pkgs.lib.makeBinPath [
      pkgs.openssh
      pkgs.coreutils
      pkgs.util-linux
      pkgs.gawk
      pkgs.gnugrep
    ]
  }:$PATH

  mp="''${PHONE_MOUNTPOINT:-${mountpoint}}"
  adb_host=${pkgs.lib.escapeShellArg host}
  wifi_host=${pkgs.lib.escapeShellArg wifiHost}
  connection=${pkgs.lib.escapeShellArg connection}
  remote_user=${pkgs.lib.escapeShellArg remoteUser}

  restart() {
    echo "$1"
    echo "note: restarting ${unit} unmounts $mp; processes with their cwd under it (shells, editors, agents) are disturbed"
    ${systemctl} restart ${unit}
  }

  probe() {
    ${ssh} -p ${toString port} \
      -o BatchMode=yes -o ConnectTimeout=5 \
      -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -i ${pkgs.lib.escapeShellArg (toString identityFile)} \
      "$remote_user@$1" true 2>/dev/null
  }

  state=$(${systemctl} is-active ${unit} || true)
  if [ "$state" != "active" ]; then
    echo "${unit} is '$state' — leaving it to its own retries"
    exit 0
  fi

  # The tunnel first: if sshd is gone the mount check below would only hang
  # until its timeout and report the same thing. This tries the Wi-Fi address
  # and the adb forward, so a USB-attached phone with Wi-Fi down counts as up.
  tunnel=""
  tried=""
  if [ "$connection" != "usb" ] && [ -n "$wifi_host" ]; then
    tried="$wifi_host:${toString port} (Wi-Fi)"
    if probe "$wifi_host"; then
      tunnel="$wifi_host"
    fi
  fi
  if [ -z "$tunnel" ] && [ "$connection" != "wifi" ]; then
    if [ -n "$tried" ]; then
      tried="$tried or "
    fi
    tried="$tried$adb_host:${toString port} (adb forward)"
    if probe "$adb_host"; then
      tunnel="$adb_host"
    fi
  fi
  if [ -z "$tunnel" ]; then
    restart "no ssh transport answers: $tried"
    exit 0
  fi

  # sshd answers, so the tunnel is fine — but the mount can still be dead. A
  # single getattr on the mountpoint hangs when the FUSE connection is gone and
  # fails at once when it is a stale endpoint; either way it is not a mount we
  # can use. This runs as the mounting user: the mount is not allow_other, so
  # root gets EACCES on a perfectly healthy mount.
  if ! ${runuser} -u ${pkgs.lib.escapeShellArg user} -- \
      timeout 10 stat -c %d "$mp" >/dev/null 2>&1; then
    restart "sshfs on $mp is not answering (dead or stale mount)"
  fi
''
