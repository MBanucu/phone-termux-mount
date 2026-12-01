# Mounts the route the resolver chose, instead of deciding again. The file
# written by resolve.nix is the only place the address is selected; this script
# re-probes that one host (so it never mounts a dead link) and then execs sshfs.
#
# Host-key verification differs by transport: the adb forward is loopback over a
# cable, the network routes are not.
{
  pkgs,
  port ? 8022,
  remoteUser,
  remotePath,
  mountpoint,
  identityFile,
  mountOptions,
  adbHost ? "127.0.0.1",
  stateDir ? "/run/phone-termux",
  knownHostsFile ? "",
  hostKeyChecking ? "accept-new",
  # Only replaced to exercise this without a phone or a FUSE mount; see checks.nix.
  ssh ? "${pkgs.openssh}/bin/ssh",
  sshfs ? "${pkgs.sshfs}/bin/sshfs",
  findmnt ? "${pkgs.util-linux}/bin/findmnt",
  sleep ? "${pkgs.coreutils}/bin/sleep",
}:
pkgs.writeShellScript "phone-termux-mount" ''
  set -eu

  export PATH=${
    pkgs.lib.makeBinPath [
      pkgs.openssh
      pkgs.sshfs
      pkgs.coreutils
      pkgs.util-linux
    ]
  }:$PATH

  mp="''${PHONE_MOUNTPOINT:-${mountpoint}}"
  state_dir="''${PHONE_STATE_DIR:-${stateDir}}"
  route_file="$state_dir/route"
  remote_user=${pkgs.lib.escapeShellArg remoteUser}
  adb_host=${pkgs.lib.escapeShellArg adbHost}
  known="''${PHONE_KNOWN_HOSTS:-${knownHostsFile}}"
  hkc="''${PHONE_HOST_KEY_CHECKING:-${hostKeyChecking}}"
  case "$hkc" in
    strict) hkc=yes ;;
    off) hkc=no ;;
    accept-new | yes | no | ask) ;;
    *) hkc=accept-new ;;
  esac
  key=${pkgs.lib.escapeShellArg (toString identityFile)}

  # The previous mount is still in use and could not be detached lazily. It
  # answers, so keep serving it rather than stacking sshfs on top of it.
  if [ "$(${findmnt} -n -T "$mp" -o TARGET 2>/dev/null || true)" = "$mp" ]; then
    echo "keeping the existing mount on $mp; it is still busy and stacking sshfs on it would fail"
    exec ${sleep} infinity
  fi

  if [ -n "''${PHONE_HOST:-}" ]; then
    host="$PHONE_HOST"
    rport="''${PHONE_PORT:-${toString port}}"
    route="''${PHONE_ROUTE:-wifi}"
  elif [ -r "$route_file" ]; then
    read -r host rport route <"$route_file"
  else
    echo "error: no resolved route in $route_file" >&2
    echo "  run the resolver first (phone-termux-resolve), or set PHONE_HOST" >&2
    exit 1
  fi

  probe() {
    if [ "$host" = "$adb_host" ]; then
      ${ssh} -p "$rport" -o BatchMode=yes -o ConnectTimeout=5 \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -i "$key" "$remote_user@$host" true 2>/dev/null
    else
      ${ssh} -p "$rport" -o BatchMode=yes -o ConnectTimeout=5 \
        -o HostKeyAlias=phone-termux -o UserKnownHostsFile="$known" \
        -o StrictHostKeyChecking="$hkc" \
        -i "$key" "$remote_user@$host" true 2>/dev/null
    fi
  }

  if ! probe; then
    echo "error: sshd does not answer on $host:$rport (route: $route)" >&2
    echo "  the resolver will pick again on the next start" >&2
    exit 1
  fi

  hostkey_opts=()
  if [ "$host" = "$adb_host" ]; then
    hostkey_opts+=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null)
  else
    hostkey_opts+=(-o HostKeyAlias=phone-termux -o UserKnownHostsFile="$known" -o StrictHostKeyChecking="$hkc")
  fi

  echo "mounting $remote_user@$host:$rport (${remotePath}) over $route on $mp"
  exec ${sshfs} "$remote_user@$host:${remotePath}" "$mp" \
    -o ${pkgs.lib.escapeShellArg mountOptions} \
    -p "$rport" \
    "''${hostkey_opts[@]}" \
    -f
''
