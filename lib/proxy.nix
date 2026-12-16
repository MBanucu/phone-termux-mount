# A stable local TCP endpoint in front of whichever route the resolver last
# chose. The listener never needs restarting when the link changes: every
# accepted connection reads "$stateDir/route" and opens a fresh connection to
# that host and port.
{
  pkgs,
  listenHost ? "127.0.0.1",
  listenPort ? 8022,
  stateDir ? "/run/phone-termux",
  # Only replaced to exercise this without sockets or a phone; see checks.nix.
  socat ? "${pkgs.socat}/bin/socat",
}:
let
  connect = pkgs.writeShellScript "phone-termux-ssh-proxy-connect" ''
    set -eu

    state_dir="''${PHONE_STATE_DIR:-${stateDir}}"
    route_file="$state_dir/route"

    if [ ! -r "$route_file" ]; then
      echo "phone-termux-ssh-proxy: no resolved route in $route_file" >&2
      exit 1
    fi

    host=""
    rport=""
    read -r host rport _ <"$route_file" || true
    if [ -z "$host" ] || [ -z "$rport" ]; then
      echo "phone-termux-ssh-proxy: $route_file is empty" >&2
      exit 1
    fi

    exec ${socat} - "TCP:$host:$rport"
  '';

  listener = pkgs.writeShellScript "phone-termux-ssh-proxy" ''
    set -eu

    exec ${socat} \
      ${pkgs.lib.escapeShellArg "TCP-LISTEN:${toString listenPort},bind=${listenHost},reuseaddr,fork"} \
      ${pkgs.lib.escapeShellArg "EXEC:${connect},nofork"}
  '';
in
{
  inherit connect listener;
}
