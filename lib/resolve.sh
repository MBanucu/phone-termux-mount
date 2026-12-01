set -eu

# One place decides how sshfs reaches Termux. The pre-start, the mount and the
# watchdog all read the answer from $state_dir/route, so they cannot disagree
# about which link is up.
#
# Routes are tried in the configured order and a candidate only wins when SSH
# answers as $remoteUser with the mount's key. ICMP and an open TCP port are not
# evidence: a router that forwards port 22 to something else must not be picked.

export PATH="@path@:$PATH"

port="${PHONE_PORT:-@port@}"
remote_user="${PHONE_USER:-@remoteUser@}"
key="${PHONE_KEY:-@key@}"
adb_host="${PHONE_ADB_HOST:-@adbHost@}"
hkc="@hostKeyChecking@"
start_sshd="@startSshd@"
do_discovery="@discovery@"
workers="@workers@"
state_dir="${PHONE_STATE_DIR:-@stateDir@}"
known_hosts="${PHONE_KNOWN_HOSTS:-@known@}"
routes="${PHONE_ROUTES:-@routes@}"
wifi_hosts="${PHONE_WIFI_HOSTS:-@wifiHosts@}"

ssh="@ssh@"
adb="@adb@"
ip="@ip@"
avahi="@avahi@"
timeout="@timeout@"

if [ -z "$known_hosts" ]; then
  known_hosts="${HOME:-/root}/.ssh/known_hosts_phone"
fi
# The option spells the intent; OpenSSH spells the value.
case "$hkc" in
  strict) hkc=yes ;;
  off) hkc=no ;;
  accept-new | yes | no | ask) ;;
  *) hkc=accept-new ;;
esac

mkdir -p "$state_dir"
case "$known_hosts" in
  */*) mkdir -p "${known_hosts%/*}" ;;
esac
route_file="$state_dir/route"
last_err="$state_dir/last-error"
tried=""

note() { echo "$*" >&2; }

# --- probing ---------------------------------------------------------------

probe() { # host
  : > "$last_err"
  case " $tried " in
    *" $1 "*) ;;
    *) tried="$tried $1" ;;
  esac
  if [ "$1" = "$adb_host" ]; then
    "$ssh" -p "$port" -o BatchMode=yes -o ConnectTimeout=4 \
      -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      ${key:+-i "$key"} "$remote_user@$1" true 2>"$last_err"
  else
    "$ssh" -p "$port" -o BatchMode=yes -o ConnectTimeout=4 \
      -o HostKeyAlias=phone-termux \
      -o UserKnownHostsFile="$known_hosts" \
      -o StrictHostKeyChecking="$hkc" \
      ${key:+-i "$key"} "$remote_user@$1" true 2>"$last_err"
  fi
}

found() { # host route
  printf '%s %s %s\n' "$1" "$port" "$2" >"$route_file.tmp"
  mv "$route_file.tmp" "$route_file"
  echo "route: $2 via $1:$port"
}

# --- adb -------------------------------------------------------------------

pick_adb() {
  "$adb" devices 2>/dev/null | awk 'NR>1 && $2 == "device" { print $1; exit }'
}

try_adb() {
  serial=$(pick_adb || true)
  if [ -z "$serial" ]; then
    note "adb: no device attached"
    return 1
  fi
  "$adb" -s "$serial" forward "tcp:$port" "tcp:$port" >/dev/null 2>&1 || true
  if probe "$adb_host"; then
    found "$adb_host" adb
    return 0
  fi
  if [ "$start_sshd" = 1 ]; then
    note "adb: asking Termux to start sshd ($serial)"
    "$adb" -s "$serial" shell am start \
      -n com.termux.adbbridge/.Bridge --es cmd 'sshd' >/dev/null 2>&1 || true
    for _ in $(seq 1 10); do
      sleep 1
      if probe "$adb_host"; then
        found "$adb_host" adb
        return 0
      fi
    done
  fi
  return 1
}

# --- tether ----------------------------------------------------------------

# A USB tether is a point-to-point link: the phone is the peer, and its address
# is assigned per connection, so it is discovered rather than configured.
tether_hosts() {
  "$ip" -o -4 addr show 2>/dev/null | awk '
    { for (i = 1; i <= NF; i++) if ($i == "peer") { p = $(i + 1); sub(/\/.*$/, "", p); print p } }'
}

try_tether() {
  for candidate in $(tether_hosts); do
    if probe "$candidate"; then
      found "$candidate" tether
      return 0
    fi
    note "tether: $candidate did not answer"
  done
  return 1
}

# --- wifi ------------------------------------------------------------------

wifi_iface() {
  "$ip" -o -4 addr show 2>/dev/null | awk '$2 ~ /^wl/ { print $2; exit }'
}

neighbours() { # iface
  "$ip" neigh show dev "$1" 2>/dev/null | awk '$1 ~ /^[0-9]+\./ { print $1 }'
}

# Termux's sshd does not advertise itself by default, so this is usually empty.
# When something does advertise `_ssh._tcp` (or Android's wireless-debugging
# `_adb-tls-connect._tcp`) on the expected port it is a better candidate than the
# scan. Absence is normal and never an error.
mdns_hosts() {
  for service in _ssh._tcp _adb-tls-connect._tcp; do
    "$avahi" -t -r -p "$service" 2>/dev/null |
      awk -F';' -v p="$port" '$1 == "=" && $9 == p { print $8 }' || true
  done
}

port_open() { # ip port
  "$timeout" 1 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null
}
export -f port_open

# A bounded /24 sweep of the Wi-Fi link, only when nothing configured or seen in
# the neighbour table answers. It looks for the SSH port, not liveness: ICMP is
# often filtered. The port is passed through the environment because the worker
# runs in a child bash.
sweep() { # iface
  iface="$1"
  cidr=$("$ip" -o -4 addr show dev "$iface" 2>/dev/null | awk '
    { for (i = 1; i <= NF; i++) if ($i == "inet") { print $(i + 1); exit } }')
  [ -n "$cidr" ] || return 0
  base="${cidr%/*}"
  plen="${cidr#*/}"
  [ "$plen" = "24" ] || return 0
  prefix="${base%.*}"
  # Our own addresses and the default gateway are never the phone.
  skip=$(
    "$ip" -o -4 addr show 2>/dev/null | awk '
      { for (i = 1; i <= NF; i++) if ($i == "inet") { sub(/\/.*/, "", $(i + 1)); print $(i + 1) } }'
    "$ip" -4 route show default 2>/dev/null |
      awk '{ for (i = 1; i <= NF; i++) if ($i == "via") print $(i + 1) }'
  )
  list="$state_dir/sweep.list"
  : >"$list"
  i=1
  while [ "$i" -le 254 ]; do
    candidate="$prefix.$i"
    case " $skip $base " in
      *" $candidate "*) ;;
      *) echo "$candidate" >>"$list" ;;
    esac
    i=$((i + 1))
  done
  export SWEEP_PORT="$port"
  "$timeout" 45 xargs -P "$workers" -n 1 bash -c \
    'port_open "$1" "$SWEEP_PORT" && echo "$1"' _ <"$list" || true
}

try_wifi() {
  iface=$(wifi_iface || true)
  candidates="$wifi_hosts"
  if [ -n "$iface" ]; then
    for neighbour in $(neighbours "$iface"); do
      case " $candidates " in
        *" $neighbour "*) ;;
        *) candidates="$candidates $neighbour" ;;
      esac
    done
    for advertised in $(mdns_hosts); do
      case " $candidates " in
        *" $advertised "*) ;;
        *) candidates="$candidates $advertised" ;;
      esac
    done
    if [ "$do_discovery" = 1 ]; then
      note "wifi: looking for port $port on $iface"
      for hit in $(sweep "$iface"); do
        case " $candidates " in
          *" $hit "*) ;;
          *) candidates="$candidates $hit" ;;
        esac
      done
    fi
  fi
  for candidate in $candidates; do
    if probe "$candidate"; then
      found "$candidate" wifi
      return 0
    fi
    note "wifi: $candidate did not answer"
  done
  return 1
}

# --- diagnostics -----------------------------------------------------------

subnet_of() { # ip -> the local CIDR containing it, if any
  for cidr in $("$ip" -o -4 addr show 2>/dev/null | awk '
    { for (i = 1; i <= NF; i++) if ($i == "inet") print $(i + 1) }'); do
    base="${cidr%/*}"
    plen="${cidr#*/}"
    case "$plen" in
      24) [ "${1%.*}" = "${base%.*}" ] && { echo "$cidr"; return 0; } ;;
    esac
  done
  return 1
}

has_neigh() {
  "$ip" neigh show "$1" 2>/dev/null | grep -qiE 'REACHABLE|STALE|DELAY|PROBE|PERMANENT'
}

diagnose() {
  if [ -z "$tried" ]; then
    note "no route could be attempted (routes: $routes)"
    return
  fi
  for host in $tried; do
    [ "$host" = "$adb_host" ] && continue
    if has_neigh "$host"; then
      if subnet_of "$host" >/dev/null; then
        note "$host is on this link but port $port is not reachable: the router is probably isolating clients (AP/client isolation, guest network) or a firewall drops it"
      else
        note "$host answered ARP but is outside this machine's subnets"
      fi
    elif subnet_of "$host" >/dev/null; then
      note "no ARP reply from $host: it is not on this link (Wi-Fi off, or the router isolates clients)"
    else
      note "$host is outside every local subnet: the phone is on another SSID/VLAN, or its lease moved and discovery has not caught up"
    fi
  done
  if grep -qi 'Connection refused' "$last_err" 2>/dev/null; then
    note "sshd is not listening on port $port (connection refused)"
  elif grep -qi 'Permission denied' "$last_err" 2>/dev/null; then
    note "the key is not authorized in Termux's ~/.ssh/authorized_keys"
  elif grep -qi 'Host key verification failed' "$last_err" 2>/dev/null; then
    note "the phone's host key does not match $known_hosts; it was replaced or another device answers on that address"
    for host in $tried; do
      [ "$host" = "$adb_host" ] && continue
      # Entries are keyed by HostKeyAlias, so the scanned address has to be
      # rewritten to the alias or the next probe will not find it.
      note "  re-pin it: ssh-keyscan -p $port $host 2>/dev/null | sed \"s/^\\[$host\\]:$port/[phone-termux]:$port/\" >> $known_hosts"
      break
    done
  fi
  note "  - Termux must be running, with sshd started (Termux:Boot or the adb bridge)"
}

# --- main ------------------------------------------------------------------

for route in $routes; do
  case "$route" in
    adb) try_adb && exit 0 ;;
    tether) try_tether && exit 0 ;;
    wifi) try_wifi && exit 0 ;;
    *) note "unknown route: $route" ;;
  esac
done

diagnose
exit 1
