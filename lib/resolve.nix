# The route decision, shared by the pre-start, the mount and the watchdog.
#
# It writes "$stateDir/route" (`host port route`) only after SSH answered as
# remoteUser with the mount's key, so a router that forwards the port somewhere
# else cannot win. See resolve.sh for the probe order and the diagnostics.
{
  pkgs,
  port ? 8022,
  # Local port the adb forward listens on. Usually equal to port; differs when
  # a local proxy owns port instead of adb.
  adbPort ? port,
  remoteUser ? "u0_a514",
  identityFile ? null,
  routes ? [
    "wifi"
    "tether"
    "adb"
  ],
  wifiHosts ? [ ],
  adbHost ? "127.0.0.1",
  startSshd ? true,
  discovery ? true,
  discoveryWorkers ? 32,
  stateDir ? "/run/phone-termux",
  knownHostsFile ? null,
  hostKeyChecking ? "accept-new",
  # Printed before probing, so a journal or a probe run says which module built
  # the resolver it is looking at.
  version ? "unknown",
  # Only replaced to exercise this without a phone; see checks.nix.
  ssh ? "${pkgs.openssh}/bin/ssh",
  adb ? "${pkgs.android-tools}/bin/adb",
  ip ? "${pkgs.iproute2}/bin/ip",
  avahiBrowse ? "${pkgs.avahi}/bin/avahi-browse",
  timeout ? "${pkgs.coreutils}/bin/timeout",
}:
let
  flag = b: if b then "1" else "0";
in
pkgs.writeShellScript "phone-termux-resolve" (
  builtins.readFile (
    pkgs.replaceVars ./resolve.sh {
      port = toString port;
      adbPort = toString adbPort;
      inherit
        remoteUser
        adbHost
        hostKeyChecking
        version
        ;
      key = if identityFile == null then "" else toString identityFile;
      known = if knownHostsFile == null then "" else toString knownHostsFile;
      routes = builtins.concatStringsSep " " routes;
      wifiHosts = builtins.concatStringsSep " " wifiHosts;
      startSshd = flag startSshd;
      discovery = flag discovery;
      workers = toString discoveryWorkers;
      stateDir = toString stateDir;
      inherit
        ssh
        adb
        ip
        timeout
        ;
      avahi = avahiBrowse;
      path = pkgs.lib.makeBinPath [
        pkgs.openssh
        pkgs.android-tools
        pkgs.iproute2
        pkgs.coreutils
        pkgs.gnugrep
        pkgs.gawk
        pkgs.findutils
        pkgs.bash
        pkgs.avahi
      ];
    }
  )
)
