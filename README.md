# phone-termux-mount

[![nix flake check](https://github.com/MBanucu/phone-termux-mount/actions/workflows/ci.yml/badge.svg)](https://github.com/MBanucu/phone-termux-mount/actions/workflows/ci.yml)

![A host terminal: systemctl status phone-termux-mount reporting active, mount | grep sshfs showing u0_a514@<phone> mounted at /home/michi/phone-termux as fuse.sshfs, and ls of the mounted screenshot-demo directory listing alpha.txt, beta.txt and notes.md](docs/images/phone-termux-mount.png)

NixOS module that mounts a Termux home directory from an Android phone over sshfs.
It reaches the phone over whichever link is up — an adb forward, USB tethering, or
Wi-Fi — and keeps the route, Termux's `sshd` and the mount alive with systemd.

```console
$ ls ~/phone-termux
android-sdk  go  projects      # Termux' own home, as a normal directory
```

No root on the phone, no debuggable Termux, no Samba: it is plain SSH over a link
you would otherwise set up by hand.

## What it sets up

| Piece | Purpose |
|---|---|
| `phone-termux-mount.service` | runs as **your user**, sshfs mounting `/data/data/com.termux/files/home` in the foreground. Its `ExecStartPre` first clears a stale mountpoint (see [Troubleshooting](#troubleshooting)), then runs the resolver, which probes the configured routes in order and writes the winner to `/run/phone-termux/route`. The mount re-probes only that host before `exec sshfs`. `ExecStop` unmounts with a lazy fallback, and a mount that stays busy is a degraded stop rather than a failed one |
| `phone-termux-mount-watchdog.timer` | every 2 min, re-probes the route the resolver wrote and the mountpoint itself; when the route moved it re-runs the resolver once, and when a mount that claims to be `active` no longer answers it restarts the mount unit so it resyncs instead of sitting there dead |
| `phone-termux-ssh-proxy.service` | when `sshProxy.enable` is on, listens on `sshProxy.host`:`sshProxy.port` (default `127.0.0.1:8022`) and forwards each connection to the route currently in `/run/phone-termux/route`; the listener stays put when the link moves, and adb moves to `adbForwardPort` so it cannot collide |

The mount is started at boot and restarted every 30 s while the phone is unreachable, so
replugging or rebooting the phone heals on its own. Because sshfs runs as your user,
files come back owned by you (`idmap=user`) with no `uid=`/`gid=` guesswork — which
matters, since NixOS assigns normal-user ids at activation and they are `null` while the
configuration is evaluated.

## Which link is in use

The phone can be on five different links. They need different preparation, hand out
different addresses and fail in different ways, so know which one you are on before the
error text means anything. A candidate only wins when SSH answers as `remoteUser` with
the mount's key; ICMP and an open port are not accepted as proof.

| Link | Needs | Address | Usual failure |
|---|---|---|---|
| adb over USB | authorized adb, cable | `127.0.0.1:8022` (forward) | cable or adb authorization |
| adb over TCP | `adb tcpip 5555` once, same L2 | `host:5555` | a reboot returns adbd to USB-only |
| USB tether | tethering on, **no adb** | per-boot peer address, discovered | address changes on every connect |
| laptop AP (PhoneLink) | the AP up, DHCP reservation | `192.168.77.232` | AP not up |
| home router | same L2, no client isolation | router DHCP, discovered | isolation, wrong subnet, lease change |

Only the adb links can start `sshd` remotely (through the
[`termux-adb-bridge`](https://github.com/MBanucu/termux-adb-bridge) app). The Wi-Fi and
tether links need Termux already running, so use [Termux:Boot](#sshd-at-boot) for those.
`adb tcpip` restarts adbd and drops USB tethering for a few seconds; the resolver never
runs it on the `tether` route.

## Requirements

On the phone, once:

1. Termux installed, with `sshd` available: `pkg install openssh`.
2. An SSH key from this machine in `~/.ssh/authorized_keys` (chmod 600).
   If you use the mount only, a key without a passphrase is what you want, since the
   mount happens in the background.
3. Optional but recommended: [`com.termux.adbbridge`](https://github.com/MBanucu/termux-adb-bridge)
   installed and granted, so `startSshd` can restart `sshd` without you touching the phone.
4. For the `wifi` and `tether` routes, `sshd` must start on its own after a reboot —
   see [sshd at boot](#sshd-at-boot).

On the NixOS machine: for the `adb` route, `adb devices` must show the phone as `device`
(that authorizes USB access; adb's udev rules are enabled by this module). The `tether`
and `wifi` routes do not need adb at all.

## Install

`flake.nix`:

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    phone-termux-mount = {
      url = "github:MBanucu/phone-termux-mount";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { nixpkgs, phone-termux-mount, ... }: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      modules = [
        phone-termux-mount.nixosModules.default
        {
          services.phoneTermuxMount = {
            enable = true;
            user = "michi";
            remoteUser = "u0_a514";      # `whoami` inside Termux
          };
        }
      ];
    };
  };
}
```

Then `sudo nixos-rebuild switch --flake .#myhost`.

Without flakes, the module is a single self-contained file:

```nix
imports = [ "${builtins.fetchTarball "https://github.com/MBanucu/phone-termux-mount/archive/main.tar.gz"}/module.nix" ];
```

## Options

| Option | Default | Meaning |
|---|---|---|
| `enable` | `false` | turn the module on |
| `routes` | derived | routes to try, in order: `wifi`, `tether`, `adb`. `null` derives it from the deprecated options below |
| `user` | — | local account owning the mountpoint and running the mount |
| `remoteUser` | — | Termux's Linux user (`whoami` in Termux, e.g. `u0_a514`) |
| `sshHost` | `"127.0.0.1"` | host of the adb forward |
| `port` | `8022` | Termux's sshd port (also the local adb forward port unless `sshProxy` is on) |
| `adbForwardPort` | `port` (`port + 1` with `sshProxy`) | local loopback port adb forwards from |
| `remotePath` | `/data/data/com.termux/files/home` | directory to mount |
| `mountpoint` | `/home/<user>/phone-termux` | where it appears locally |
| `identityFile` | `/home/<user>/.ssh/id_ed25519_phone` | key authorized in Termux |
| `startSshd` | `true` | on the adb route, ask the bridge app to start sshd when it does not answer |
| `extraOptions` | `[]` | extra sshfs options, e.g. `[ "cache=yes" ]` |
| `stateDir` | `/run/phone-termux` | where the resolver writes the chosen route and its diagnostics |
| `knownHostsFile` | `/home/<user>/.ssh/known_hosts_phone` | pinned host key for the `wifi` and `tether` routes |
| `hostKeyChecking` | `"accept-new"` | OpenSSH checking on `wifi`/`tether`: `accept-new`, `strict` or `off` |
| `discovery.enable` | `true` | scan the Wi-Fi link when no configured address answers |
| `discovery.workers` | `32` | parallel connections during that scan |
| `watchdog.enable` | `true` | restart the mount when its route or mountpoint stops answering |
| `watchdog.interval` | `"2min"` | how often the watchdog probes |
| `sshProxy.enable` | `false` | run a stable local TCP endpoint that follows the resolved route |
| `sshProxy.host` | `"127.0.0.1"` | address that endpoint listens on |
| `sshProxy.port` | `port` | port that endpoint listens on |
| `wifi.host` | — | one phone address on the LAN; alias of the first `wifi.hosts` entry |
| `wifi.hosts` | `[]` | ordered LAN candidates, tried before discovery |
| `wifi.port` | `5555` | port adbd listens on in TCP mode, used by `phone-connect` |
| `wifi.bootstrapUsb` | `true` | `phone-connect` may run `adb tcpip` once when the phone is on USB |
| `connection` | `"auto"` | **deprecated**: `auto` → default order, `wifi` → `[ "wifi" ]`, `usb` → `[ "adb" ]` |
| `transport` | `"adb"` | **deprecated**: `direct` → `[ "wifi" "tether" ]`, `adb` → keeps the forward available |

### Migrating from `transport` / `connection`

The old options still evaluate unchanged. `connection = "usb"` keeps meaning the adb
forward, and `transport = "direct"` now expands to `[ "wifi" "tether" ]` — no forward is
created behind your back. To be explicit, name the routes instead:

```nix
services.phoneTermuxMount = {
  enable = true;
  user = "michi";
  remoteUser = "u0_a514";
  routes = [ "wifi" "tether" "adb" ];   # try Wi-Fi, then USB tethering, then adb
  wifi.hosts = [ "192.168.77.232" ];    # optional pin; discovery is the fallback
};
```

### A cabled phone with tethering on

USB tethering hands this machine an ordinary DHCP lease, so the phone is the neighbour
that routes everything rather than a point-to-point `peer`. Name the fallbacks instead of
pinning one address:

```nix
routes = [ "tether" "wifi" "adb" ];
```

Two configurations that look reasonable and still leave a cabled phone unreachable:

- A `wifi.host` pin is only ever useful while that address is on the link this machine is
  on. When the AP or its subnet changes, the pin becomes a dead address that is still
  probed first, and the journal names it while the phone sits on the cable. Discovery is
  what finds the phone, so leave `discovery.enable` on.
- `transport = "direct"` expands to `[ "wifi" "tether" ]` with no `adb`, so the forward
  that already works over the cable is never tried.

## Using it

```console
$ ls ~/phone-termux                       # the mounted home
$ systemctl status phone-termux-mount     # mount state
$ journalctl -u phone-termux-mount -e     # its log, including the route it chose
$ systemctl restart phone-termux-mount    # re-resolve and mount
$ cat /run/phone-termux/route             # host port route the resolver picked
```

## Routes

The resolver tries the routes in order. Each candidate is probed with the mount's key
as `remoteUser`; the first success is written atomically to
`/run/phone-termux/route` and printed in the journal, and the mount and watchdog use
that file rather than deciding again.

- **`wifi`** — the phone's LAN address. Configured addresses (`wifi.hosts` /
  `wifi.host`) are tried first, then neighbours from `ip neigh`, then hosts advertising
  `_ssh._tcp` or `_adb-tls-connect._tcp`, then a bounded `/24` scan of the interface for
  port 8022. The interface is this machine's LAN link, preferring Wi-Fi over Ethernet, so
  a wired laptop discovers the phone too; on a LAN wider than `/24` the scan walks only
  the local `/24`. The scan is capped in parallelism, per-connection timeout and total
  runtime.
- **`tether`** — the peer address of a point-to-point USB-tethering interface, or, on
  Android's RNDIS tethering (which has no `peer` and hands out an ordinary lease), the
  neighbour and gateway of the USB interface. It is discovered from `ip -4 addr` and
  `ip neigh`, so a subnet change on every connect is expected. No adb, no `adb tcpip`,
  and the phone's Wi-Fi may be off.
- **`adb`** — `adb forward tcp:8022 tcp:8022` on `sshHost` (`tcp:<adbForwardPort>` to
  `tcp:<port>` when `sshProxy` is enabled). This is the only route that can start `sshd`
  remotely, through the bridge app.

A DHCP lease change heals on the next resolver run (mount restart or watchdog interval)
without a rebuild: the route is keyed by `HostKeyAlias`, not by address, so a new lease
does not look like a changed host key.

### A stable local endpoint (port 8022)

`sshProxy` keeps one fixed local TCP address alive for tools that expect it — `ssh phone`,
a saved Herdr machine, or a script with `~/.ssh/config` pinned to `127.0.0.1:8022` —
without deciding which phone link has to be up:

```nix
services.phoneTermuxMount.sshProxy.enable = true;
```

That starts `phone-termux-ssh-proxy.service` on `127.0.0.1:8022` (change it with
`sshProxy.host` and `sshProxy.port`). Every accepted connection reads
`/run/phone-termux/route` and forwards to that route's host and port, so:

- on `wifi` or `tether` the proxy connects straight to the phone's sshd;
- on `adb` it connects to the internal forward on `adbForwardPort` (8023 by default),
  which the resolver creates as `adb -s <serial> forward tcp:8023 tcp:8022`; the old
  `tcp:8022` forward is removed when that separate port is in use;
- a link change needs no proxy restart, because the next connection reads the new route
  file.

The mount watchdog and resolver still do the healing: when the current route stops
answering, the watchdog re-resolves, updates `/run/phone-termux/route` and restarts the
mount if needed. The proxy follows that file. If an adb server restart drops the forward,
the next resolver run (the watchdog interval or the mount's retry) recreates it.

With `sshProxy` off (the default), `adbForwardPort` equals `port` and the module behaves
exactly as before.

```console
$ systemctl status phone-termux-ssh-proxy
$ journalctl -u phone-termux-ssh-proxy -e
$ ssh -p 8022 u0_a514@127.0.0.1 true    # whichever route is currently resolved
```

### Cable-free ADB (the `phone-connect` helper)

Classic `adb tcpip` mode still exists, but it is separate from the sshfs routes: the
module talks to Termux's `sshd` over Wi-Fi directly, so it does not need `adb connect`.
Use `phone-connect` only when you want an adb transport over the network for other
purposes:

```console
$ nix run github:MBanucu/phone-termux-mount#phone-connect
$ PHONE_HOST=192.168.77.232 nix run .#phone-connect
```

It connects to `host:5555`, falls back to ARP neighbours, and may run `adb tcpip 5555`
once when the phone is on USB. TCP mode does **not** survive a reboot, because adbd comes
back USB-only.
## sshd at boot

The `wifi` and `tether` routes talk to the phone's own `sshd`, so nothing needs keeping
alive — but `sshd` has to be running after a reboot, and Termux only starts it when
someone asks. The supported way is the official [Termux:Boot](https://github.com/termux/termux-boot)
add-on plus a script in `~/.termux/boot/`.

1. Install Termux:Boot **from the same source as Termux**. It shares Termux's UID
   (`sharedUser=com.termux`) and runs the scripts itself, so a different signing key means
   it is a different app and cannot see `~/.termux/boot` at all:

   | Termux came from | Install from |
   |---|---|
   | F-Droid (`installerPackageName=org.fdroid.fdroid`) | <https://f-droid.org/packages/com.termux.boot/> |
   | GitHub releases | <https://github.com/termux/termux-boot/releases> |

   Then two ROM rules apply, and both have to be satisfied or the boot job silently never
   runs:

   - **Allow auto-start.** On Blackview (and Xiaomi, ColorOS, …) the boot receiver of an
     app is blocked until it is enabled in the vendor's auto-start list — on this phone
     `Settings → App Management → Auto Start Management`, i.e.
     `com.blackview.systemmanager/.autoboot.AutoStartMainActivity`. Termux **and**
     Termux:Boot have to be switched on there.
   - **Launch it once like a user.** These ROMs also keep apps in Android's *stopped*
     state, and a stopped package receives no `BOOT_COMPLETED` at all. Launching it with
     `adb shell am start` clears the flag only until the next reboot; tapping the icon in
     the launcher is what makes it stick. Verify with
     `adb shell dumpsys package com.termux.boot | grep stopped=` — it must read `false`
     after a reboot, and `dumpsys jobscheduler` should show
     `com.termux.boot/.BootJobService` having started.

   Also make sure Termux is exempt from battery optimisation, or the boot job never runs.

2. Create the script. Termux:Boot executes everything in `~/.termux/boot/` (mode 700):

   ```sh
   mkdir -p ~/.termux/boot
   cat > ~/.termux/boot/start-sshd <<'EOF'
   #!/data/data/com.termux/files/usr/bin/sh
   # Run by Termux:Boot at boot: keep sshd up so the sshfs mount reconnects.
   /data/data/com.termux/files/usr/bin/sshd
   EOF
   chmod 700 ~/.termux/boot/start-sshd
   ```

3. Test it without rebooting — the script is what matters, and it can be run directly:

   ```console
   $ pkill sshd                       # the mount drops
   $ sh ~/.termux/boot/start-sshd     # or let Termux:Boot run it
   $ ssh … 'pgrep -c sshd'            # back to serving
   ```

   The mount's `Restart=always` brings the sshfs tunnel back within its 30 s retry window,
   so no action is needed on this machine.

Once Termux:Boot is in place, a reboot needs no intervention: the phone rejoins the
network, `sshd` starts, and the mount reconnects. What is *not* covered is `Termux` being
force-stopped or its data cleared.

## Troubleshooting

**`ssh phone` on `127.0.0.1:8022` is refused.** Without `sshProxy.enable`, that local
port exists only while the resolver is using the `adb` route; if Wi-Fi or tether won, no
forward is created, and adb can also drop a forward after a reconnect. Turn on
`sshProxy.enable` to own `127.0.0.1:8022` and follow whichever route is resolved, then
check:

```console
$ systemctl status phone-termux-ssh-proxy
$ cat /run/phone-termux/route
$ journalctl -u phone-termux-ssh-proxy -n 20
```

**`~/phone-termux` is empty or `ls` hangs.** Read the resolver's diagnosis first — the
journal, the last SSH error, and the same probe run by hand:

```console
$ journalctl -u phone-termux-mount -e | tail -20
$ cat /run/phone-termux/last-error
$ sudo nix run .#phone-termux-probe    # or: nix run github:MBanucu/phone-termux-mount#phone-termux-probe
```

The message names the cause; the first case to rule out on a normal router is **client
isolation**:

| Message | Cause | Fix |
|---|---|---|
| "is on this link but port 8022 is not reachable … isolating clients" | ARP resolved, TCP is dropped | disable AP/client isolation or the guest network; move both to the same SSID; try a wired laptop |
| "no ARP reply … Wi-Fi off, or the router isolates clients" | the address is on-link but silent | check the phone's Wi-Fi; then the same isolation fix |
| "outside every local subnet … another SSID/VLAN, or its lease moved" | wrong network or a stale lease | go back to the same SSID/VLAN, or wait for discovery; the next resolver run picks the new lease |
| "sshd is not listening on port 8022 (connection refused)" | host is there, sshd is not | start sshd, install Termux:Boot, or use the adb bridge |
| "the key is not authorized" | wrong key in Termux | put the mount's public key in `~/.ssh/authorized_keys` |
| "host key does not match … re-pin it" | the phone's key changed or another device answers | run the printed `ssh-keyscan` command, then restart the mount |

`No route to host` (`EHOSTUNREACH`) is not a dead sshd — it means ARP never resolved, so
the phone is not on this L2 or the router is isolating it. A dead sshd is
`Connection refused`; a silent drop is `Connection timed out`.

The diagnosis is built from every route that was tried, not just the last one, so a
phone that refused on Wi-Fi is still named when the adb forward times out afterwards.
The last SSH error of each attempt is kept in `/run/phone-termux/last-error` (the last
try) and `/run/phone-termux/last-errors` (all of them, under a `### host` header).

**The phone moved (new router, new SSID, a lease change).** No rebuild: the resolver
reads `wifi.hosts`, the neighbour table, mDNS and a bounded scan, then writes the new
address to `/run/phone-termux/route`. The watchdog re-runs it when the old route stops
answering, and a DHCP change does not trigger a host-key mismatch because entries are
keyed by `HostKeyAlias`, not by IP. If discovery is disabled, add the new address to
`wifi.hosts` or turn `discovery.enable` back on.

**Worked, then hung after replugging the phone.** The unit notices the sshfs process
dying when the link goes away and restarts, re-running the resolver first. If it does
not recover, `sudo systemctl restart phone-termux-mount`.

**Both USB and Wi-Fi are attached.** The resolver probes the configured routes in order
and stops at the first that answers as `remoteUser`; the mount and watchdog use that one
file, so they cannot disagree. `adb` itself is only asked for the `adb` route, and the
helper picks the only attached device rather than letting bare adb fail with
`more than one device/emulator`.

**A sshfs died and left the mountpoint dead.** `~/phone-termux` says `Transport endpoint
is not connected` and every mount attempt fails with `fuse: failed to access mountpoint`.
A sshfs that was killed (SIGKILL, OOM, the machine suspending) leaves a dead FUSE endpoint
behind, and because the failing command is `ExecStart`, systemd never runs `ExecStop` — the
only step that would unmount — so the unit used to retry forever.

`ExecStartPre` now clears it on every attempt, which is also what makes the watchdog's
restart work. It checks the mount table with `findmnt` rather than `mountpoint`, because
`mountpoint` stats the path and reports a dead endpoint as *not* a mountpoint. To do it by
hand:

```console
$ /run/wrappers/bin/fusermount3 -u ~/phone-termux     # or -uz if that refuses
$ sudo systemctl restart phone-termux-mount
```

**A restart fails with `Device or resource busy`.** Someone — a shell, an editor, an
agent session — has its cwd inside `~/phone-termux`, which is the normal reason this
module exists. A plain `fusermount3 -u` refuses that, so `ExecStop` now falls back to a
lazy detach (`-uz`): the old tree stays visible to the processes already using it until
they exit, and sshfs mounts a fresh one at the same path. If even the lazy detach is
refused, the stop is logged as degraded instead of failing the unit, and the next start
keeps the working mount rather than stacking a second sshfs on it. The restart still
tears down the old mount, so those processes *will* notice; that is a consequence of
recovering, not a new bug.

To do the same by hand:

```console
$ /run/wrappers/bin/fusermount3 -u ~/phone-termux     # then -uz if it refuses
$ sudo systemctl restart phone-termux-mount
```

**Slow directory listing.** Termux' home often holds huge trees (an Android SDK, for
example). Browse targeted paths; do not `du -sh` the mount.

**Unmounting by hand** (as your user, if you mounted it yourself) needs the setuid
helper on NixOS, because the store copy of `fusermount3` cannot unmount:

```console
$ /run/wrappers/bin/fusermount3 -u ~/phone-termux
```

## When the phone goes away

sshfs is started with `reconnect`, which is what makes a short network hiccup
survivable — but it also means sshfs does **not** exit when sshd dies or the phone drops
off the network. The unit keeps saying `active` while the mount answers nothing.

The watchdog closes that gap. Every `watchdog.interval` it first probes the one route the
resolver wrote (the same `/run/phone-termux/route` the mount used), as root with the
mount's key. When that route stops answering it re-runs the resolver once, so a new DHCP
lease or a switch from Wi-Fi to tether is followed instead of restarting into the same
dead address:

```console
$ cat /run/phone-termux/route       # e.g. 192.168.77.232 8022 wifi
$ ssh -p 8022 -i … u0_a514@192.168.77.232 true
```

If the resolver still finds nothing it restarts the unit. Otherwise it probes the mount
itself — one `stat` of the mountpoint, run as the mounting user because the mount is not
`allow_other` and even root gets `EACCES` on a healthy one:

```console
runuser -u michi -- timeout 10 stat -c %d /home/michi/phone-termux
```

A getattr on a dead endpoint hangs until the timeout, and on a stale one fails at once;
either way it restarts `phone-termux-mount.service`. That matters because sshd can answer
perfectly while the mountpoint is dead, which is exactly what a leftover sshfs looks like.

A restart re-runs `ExecStartPre`, which clears a stale mountpoint, starts sshd over the
bridge if adb can reach the phone, then mounts again over whichever route answered. A
unit that is already failing and retrying (`activating`) is left alone, so a phone that
stays off does not cause a restart every two minutes.

When it does restart, the watchdog says so in the journal: unmounting tears the mount
out from under any shell, editor or agent whose cwd is inside it, so a killed session is
a consequence of the recovery rather than a separate failure.

The consequence: a dead mount heals within one interval instead of waiting for some
unrelated access to trip over it. Check it with:

```console
$ systemctl list-timers phone-termux-mount-watchdog
$ journalctl -u phone-termux-mount-watchdog -n 20
```

## Security notes

- On the `wifi` and `tether` routes the phone's host key is checked: the first use pins
  it into `knownHostsFile` (default `~/.ssh/known_hosts_phone`) under the stable alias
  `[phone-termux]:8022`, `accept-new` is the default, and `strict` is available once the
  key is pre-pinned. A changed key stops the mount and prints the exact `ssh-keyscan`
  command to re-pin it; nothing falls back silently. A DHCP lease change is not a key
  change because the entry is keyed by the alias, not the address. The loopback `adb`
  route keeps `StrictHostKeyChecking=no` and `UserKnownHostsFile=/dev/null`: its transport
  is the cable.
- `hostKeyChecking = "off"` exists for a throwaway network and is not recommended: the
  address can be reassigned or spoofed, and the host key is the only thing identifying
  the phone.
- `sshProxy.host` defaults to loopback, so only local clients can reach the proxy. If
  you change it to a LAN or wildcard address, Termux's sshd becomes reachable from that
  network; SSH key authentication and host-key checks still apply, and you should
  restrict the port with the firewall if it is not meant to be shared.
- The local proxy is a raw TCP forward; it adds no authentication of its own and relies
  on Termux's sshd for SSH authentication and host-key verification.
- Everything with access to the local adb server can do the same thing by hand. This
  module automates it, it does not widen access.
- `identityFile` must be readable by the mounting user and have no passphrase, since the mount happens unattended. Use a key dedicated to this mount.

## Checks

`nix flake check` exercises the resolver and the self-heal scripts — the pre-mount clear,
the unmount fallback, route selection (`wifi`, `tether`, `adb`), the USB-tether peer
discovery, the watchdog's decision and every diagnostic row — with stubbed `findmnt`,
`fusermount3`, `ssh`, `adb`, `sshfs`, `ip`, `avahi-browse`, `runuser`, `socat` and
`systemctl`. No phone, FUSE mount, systemd or root is involved; the stubs record what was
called and are told whether to fail. It asserts that the mount and watchdog use the host
the resolver wrote, that a moving route is followed, that a dead mount is restarted, that
the tether path never runs `adb tcpip`, that the proxy follows a changed route file and
refuses a missing one, that a separate adb port clears the old local forward, and that
each failure prints its own message (isolation, wrong subnet, refused port, unauthorized
key, changed host key). The module check also evaluates the options and the generated
units, including the proxy service and its separate adb port:

```console
$ nix build -L .#checks.x86_64-linux.self-heal
$ nix build -L .#checks.x86_64-linux.module
$ nix eval .#version               # e.g. "0.2.0", the same number CHANGELOG.md announces
```

## Standalone helper

The resolver is exposed as a package for debugging. It prints the route it picked or the
reason none answered:

```console
$ nix run github:MBanucu/phone-termux-mount#phone-termux-probe
$ PHONE_PORT=8022 PHONE_USER=u0_a514 PHONE_STATE_DIR=/tmp/probe nix run .#phone-termux-probe

$ nix run github:MBanucu/phone-termux-mount#phone-connect
```

## License

phone-termux-mount is licensed under **GPL-3.0-or-later**. See
[LICENSE](LICENSE) for the full text of the GNU General Public License version 3.
