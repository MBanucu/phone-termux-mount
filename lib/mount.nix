# Starts sshfs against whichever transport actually answers, instead of baking
# one address in at evaluation time. The probe and the mount have to agree:
# when the phone's Wi-Fi is down but adb is attached, `adb forward tcp:8022` is
# still a perfectly good route to Termux's sshd, and giving up because
# wifi.host does not answer is what left a dead mount behind.
#
# connection = "auto" tries the Wi-Fi address first and falls back to the adb
# forward; "wifi" and "usb" pin one route. The forward itself is established by
# the unit's ExecStartPre (ensure-link, or ensure-sshd's adb fallback).
#
# If the mountpoint is still a live mount when this starts, prepare-mountpoint
# could not detach it because something is using it. Stay active on that mount
# rather than stacking sshfs on top of it and failing the start.
{
  pkgs,
  port ? 8022,
  remoteUser,
  remotePath,
  mountpoint,
  identityFile,
  mountOptions,
  connection ? "auto",
  # Extra transport to try when the Wi-Fi address does not answer.
  wifiHost ? "",
  adbHost ? "127.0.0.1",
  # Only replaced to exercise this without a phone or a FUSE mount; see checks.nix.
  ssh ? "${pkgs.openssh}/bin/ssh",
  sshfs ? "${pkgs.sshfs}/bin/sshfs",
  findmnt ? "${pkgs.util-linux}/bin/findmnt",
  sleep ? "${pkgs.coreutils}/bin/sleep",
}:
pkgs.writeShellScript "phone-termux-mount" ''
  set -eu

  export PATH=${pkgs.lib.makeBinPath [
    pkgs.openssh
    pkgs.sshfs
    pkgs.coreutils
    pkgs.util-linux
  ]}:$PATH

  mp="''${PHONE_MOUNTPOINT:-${mountpoint}}"
  remote_user=${pkgs.lib.escapeShellArg remoteUser}
  wifi_host=${pkgs.lib.escapeShellArg wifiHost}
  adb_host=${pkgs.lib.escapeShellArg adbHost}
  connection=${pkgs.lib.escapeShellArg connection}

  # The previous mount is still in use and could not be detached lazily. It
  # answers, so keep serving it: exiting here would make systemd restart the
  # unit and fail the next mount over a busy path, which is the loop this is
  # meant to avoid.
  if [ "$(${findmnt} -n -T "$mp" -o TARGET 2>/dev/null || true)" = "$mp" ]; then
    echo "keeping the existing mount on $mp; it is still busy and stacking sshfs on it would fail"
    exec ${sleep} infinity
  fi

  probe() {
    ${ssh} -p ${toString port} \
      -o BatchMode=yes -o ConnectTimeout=5 \
      -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -i ${pkgs.lib.escapeShellArg (toString identityFile)} \
      "$remote_user@$1" true 2>/dev/null
  }

  if [ "$connection" != "usb" ] && [ -n "$wifi_host" ] && probe "$wifi_host"; then
    host="$wifi_host"
  elif [ "$connection" != "wifi" ] && probe "$adb_host"; then
    host="$adb_host"
  else
    echo "error: no ssh transport answers for $remote_user@${remotePath}" >&2
    echo "  tried the Wi-Fi address and the adb forward; check 'adb devices' and Termux" >&2
    exit 1
  fi

  echo "mounting $remote_user@$host:${remotePath} on $mp"
  exec ${sshfs} "$remote_user@$host:${remotePath}" "$mp" \
    -o ${pkgs.lib.escapeShellArg mountOptions} \
    -f
''
