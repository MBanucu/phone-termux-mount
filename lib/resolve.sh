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
adb_port="${PHONE_ADB_PORT:-@adbPort@}"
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
version="${PHONE_VERSION:-@version@}"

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
# Every probe's stderr, under a "### host" header. One file per attempt would
# lose the host that answered when a later route fails differently.
errors="$state_dir/last-errors"
tried=""
: >"$errors"

note() { echo "$*" >&2; }

# --- probing ---------------------------------------------------------------

probe() { # host [port]
  host="$1"
  target_port="${2:-$port}"
  : > "$last_err"
  case " $tried " in
    *" $host "*) ;;
    *) tried="$tried $host" ;;
  esac
  rc=0
  if [ "$host" = "$adb_host" ]; then
    "$ssh" -p "$target_port" -o BatchMode=yes -o ConnectTimeout=4 \
      -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      ${key:+-i "$key"} "$remote_user@$host" true 2>"$last_err" || rc=$?
  else
    "$ssh" -p "$target_port" -o BatchMode=yes -o ConnectTimeout=4 \
      -o HostKeyAlias=phone-termux \
      -o UserKnownHostsFile="$known_hosts" \
      -o StrictHostKeyChecking="$hkc" \
      ${key:+-i "$key"} "$remote_user@$host" true 2>"$last_err" || rc=$?
  fi
  # Keep what every host said, not only the last one: a refused sshd on Wi-Fi
  # must not be hidden by the adb forward timing out afterwards.
  if [ "$rc" -ne 0 ]; then
    {
      printf '### %s\n' "$host"
      cat "$last_err"
    } >>"$errors"
  fi
  return "$rc"
}

found() { # host port route
  printf '%s %s %s\n' "$1" "$2" "$3" >"$route_file.tmp"
  mv "$route_file.tmp" "$route_file"
  echo "route: $3 via $1:$2"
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
  if [ "$adb_port" != "$port" ]; then
    # This module used to forward tcp:$port to tcp:$port. When a local SSH
    # proxy owns $port instead, a forward left behind by adb would collide
    # with the listener.
    "$adb" -s "$serial" forward --remove "tcp:$port" >/dev/null 2>&1 || true
  fi
  "$adb" -s "$serial" forward "tcp:$adb_port" "tcp:$port" >/dev/null 2>&1 || true
  if probe "$adb_host" "$adb_port"; then
    found "$adb_host" "$adb_port" adb
    return 0
  fi
  if [ "$start_sshd" = 1 ]; then
    note "adb: asking Termux to start sshd ($serial)"
    "$adb" -s "$serial" shell am start \
      -n com.termux.adbbridge/.Bridge --es cmd 'sshd' >/dev/null 2>&1 || true
    for _ in $(seq 1 10); do
      sleep 1
      if probe "$adb_host" "$adb_port"; then
        found "$adb_host" "$adb_port" adb
        return 0
      fi
    done
  fi
  return 1
}

# --- tether ----------------------------------------------------------------

# A USB tether is discovered rather than configured, because its address is
# handed out per connection. Two shapes exist: a point-to-point link where the
# phone is the `peer`, and Android's RNDIS tethering, which hands out an
# ordinary DHCP lease and makes the phone the neighbour that routes everything.
# Without the second shape a cabled, tethered phone is invisible to this route
# even though it answers on the port.
tether_ifaces() {
  "$ip" -o -4 addr show 2>/dev/null | awk '
    $3 == "inet" && $2 != "lo" && ($2 ~ /^(usb|rndis|enx)/ || $2 ~ /^en.*u[0-9]+$/) { print $2 }'
}

tether_hosts() {
  peers=$("$ip" -o -4 addr show 2>/dev/null | awk '
    { for (i = 1; i <= NF; i++) if ($i == "peer") { p = $(i + 1); sub(/\/.*$/, "", p); print p } }')
  if [ -n "$peers" ]; then
    printf '%s\n' "$peers"
    return 0
  fi
  for iface in $(tether_ifaces); do
    "$ip" neigh show dev "$iface" 2>/dev/null | awk '$1 ~ /^[0-9]+\./ { print $1 }'
    "$ip" -4 route show dev "$iface" 2>/dev/null |
      awk '{ for (i = 1; i <= NF; i++) if ($i == "via") print $(i + 1) }'
  done
}

try_tether() {
  for candidate in $(tether_hosts); do
    if probe "$candidate"; then
      found "$candidate" "$port" tether
      return 0
    fi
    note "tether: $candidate did not answer"
  done
  return 1
}

# --- wifi ------------------------------------------------------------------

# The link to discover on is this machine's LAN interface, not specifically a
# wireless one: a wired laptop is an expected place to sit, and the phone's
# address moves there too. Wireless wins when both are up, then the usual
# Ethernet names, then anything else that carries an IPv4 address. A
# point-to-point interface is skipped because the tether route owns its peer.
lan_iface() {
  "$ip" -o -4 addr show 2>/dev/null | awk '
    $3 == "inet" && $2 != "lo" {
      point = 0
      for (i = 1; i <= NF; i++) if ($i == "peer") point = 1
      if (point) next
      # A container or tunnel interface is not the link the phone is on, and it
      # is often enumerated first: docker0 must not outrank br0 or bond0.
      if ($2 ~ /^(docker|br-|veth|virbr|podman|cni|tailscale|tun|tap|wg)/) next
      rank = 4
      if ($2 ~ /^wl/) rank = 1
      else if ($2 ~ /^(en|eth)/) rank = 2
      if (best == "" || rank < best_rank) { best = $2; best_rank = rank }
    }
    END { if (best != "") print best }'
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
  # One bounded /24 at most: on a wider LAN that is the /24 this machine sits
  # in, never a sweep of the whole /16. On a narrower link the neighbours and
  # mDNS have already been tried.
  [ "$plen" -le 24 ] || return 0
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
  iface=$(lan_iface || true)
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
      note "wifi: looking for port $port on $iface (bounded /24 scan)"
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
      found "$candidate" "$port" wifi
      return 0
    fi
    note "wifi: $candidate did not answer"
  done
  return 1
}

# --- diagnostics -----------------------------------------------------------

# Any prefix length, not just /24: on a /16 the answer decides between "the
# router drops us" and "we are on a different network", and calling an on-link
# address remote sends the reader after the wrong problem.
subnet_of() { # ip -> the local CIDR containing it, if any
  "$ip" -o -4 addr show 2>/dev/null | awk -v want="$1" '
    function atoi(a) { split(a, o, "."); return ((o[1] * 256 + o[2]) * 256 + o[3]) * 256 + o[4] }
    function block(a, plen) { return int(atoi(a) / 2 ^ (32 - plen)) }
    $3 == "inet" {
      cidr = $4
      plen = cidr; sub(/.*\//, "", plen); plen += 0
      base = cidr; sub(/\/.*/, "", base)
      if (plen >= 1 && plen <= 32 && block(base, plen) == block(want, plen)) {
        print cidr
        found = 1
        exit
      }
    }
    END { exit(found ? 0 : 1) }'
}

has_neigh() {
  "$ip" neigh show "$1" 2>/dev/null | grep -qiE 'REACHABLE|STALE|DELAY|PROBE|PERMANENT'
}

diagnose() {
  if [ -z "$tried" ]; then
    note "no route could be attempted (routes: $routes)"
    return
  fi

  saw() { grep -qi -- "$1" "$errors" 2>/dev/null; }

  # What one host said back. A refusal, an unauthorized key and a changed host
  # key all prove something answered on that port, so the ARP/isolation lines
  # for that host would contradict the real cause.
  answered() { # stderr
    printf '%s\n' "$1" |
      grep -qiE 'Connection refused|Permission denied|Host key verification failed'
  }

  err_of() { # host -> that host's stderr, out of the shared file
    awk -v h="$1" '/^### / { show = ($2 == h); next } show' "$errors" 2>/dev/null || true
  }

  for host in $tried; do
    [ "$host" = "$adb_host" ] && continue
    if answered "$(err_of "$host")"; then
      continue
    fi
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

  if saw 'No route to host'; then
    note "No route to host means ARP never resolved: the phone is not on this L2, or its lease moved before discovery caught up"
  fi

  if saw 'Connection refused'; then
    note "sshd is not listening on port $port (connection refused)"
  elif saw 'Permission denied'; then
    note "the key is not authorized in Termux's ~/.ssh/authorized_keys"
  elif saw 'Host key verification failed'; then
    note "the phone's host key does not match $known_hosts; it was replaced or another device answers on that address"
    for host in $tried; do
      [ "$host" = "$adb_host" ] && continue
      # Name the host whose key actually failed, not simply the first tried.
      err_of "$host" | grep -qi 'Host key verification failed' || continue
      # Entries are keyed by HostKeyAlias, so the scanned address has to be
      # rewritten to the alias or the next probe will not find it.
      note "  re-pin it: ssh-keyscan -p $port $host 2>/dev/null | sed \"s/^\\[$host\\]:$port/[phone-termux]:$port/\" >> $known_hosts"
      break
    done
  fi
  note "  - Termux must be running, with sshd started (Termux:Boot or the adb bridge)"
}

# --- main ------------------------------------------------------------------

note "resolver $version: probing $routes"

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
