# sshfs with `reconnect` does not exit when the remote sshd goes away: it waits,
# so the unit stays "active" with a dead mount. This probe notices that and
# restarts the unit, which re-runs its own checks and resyncs the mount.
#
# It probes the route the resolver chose (the same file mount.nix reads). When
# that route stops answering it re-runs the resolver once, so a phone that moved
# to a new lease or a new link is followed instead of only being restarted into
# the same dead address.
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
  # The same resolver ExecStartPre runs; the watchdog re-runs it as `user` so
  # the route file stays writable by the mount.
  resolver,
  port ? 8022,
  remoteUser,
  identityFile,
  adbHost ? "127.0.0.1",
  stateDir ? "/run/phone-termux",
  knownHostsFile ? "",
  hostKeyChecking ? "accept-new",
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

  restart() {
    echo "$1"
    echo "note: restarting ${unit} unmounts $mp; processes with their cwd under it (shells, editors, agents) are disturbed"
    ${systemctl} restart ${unit}
  }

  host=""
  rport=${toString port}
  route=""
  if [ -r "$route_file" ]; then
    read -r host rport route <"$route_file"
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

  state=$(${systemctl} is-active ${unit} || true)
  if [ "$state" != "active" ]; then
    echo "${unit} is '$state' — leaving it to its own retries"
    exit 0
  fi

  resolve_as_user() {
    ${runuser} -u ${pkgs.lib.escapeShellArg user} -- ${resolver}
  }

  if [ -z "$host" ]; then
    echo "no resolved route yet; asking the resolver"
    if ! resolve_as_user; then
      restart "no route answers"
      exit 0
    fi
    read -r host rport route <"$route_file"
  fi

  if ! probe; then
    echo "route $route via $host:$rport stopped answering; re-resolving"
    if ! resolve_as_user; then
      restart "no route answers: $route via $host:$rport"
      exit 0
    fi
    newhost=""
    newport=""
    newroute=""
    read -r newhost newport newroute <"$route_file"
    if [ "$newhost" != "$host" ]; then
      restart "route moved from $host to $newhost ($newroute)"
      exit 0
    fi
    host="$newhost"
    rport="$newport"
    route="$newroute"
    if ! probe; then
      restart "route $route via $host:$rport stopped answering"
      exit 0
    fi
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
