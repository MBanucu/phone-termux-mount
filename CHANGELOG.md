# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Entries describe what was wrong and what it is now, not a diff summary. Until
`1.0.0`, a minor version may include a breaking change; it is called out under
`Changed` or `Removed`.

## [Unreleased]

Nothing yet.

## [0.2.0] - 2026-12-01

### Added

- `version` is an output of the flake, read from `version` at the repository
  root, and a check fails when `CHANGELOG.md` announces another number.
- Discovery follows the machine's LAN link instead of only an interface named
  `wl*`: Wi-Fi first, then Ethernet, so a wired laptop finds a phone whose
  lease moved, and `phone-connect` scans the link it is actually on.

### Fixed

- The diagnosis read only the last probe's stderr, so a phone that refused on
  Wi-Fi (`sshd` stopped) was reported as an adb timeout, and the re-pin command
  named the first host tried instead of the one whose key changed. Every
  probe's answer is now kept per host and the messages describe all of them.
- A host that answered SSH was still described as silent or isolated. A refused
  port, an unauthorized key and a changed host key are proof that something
  answered, so those lines no longer contradict the cause, and `No route to
  host` gets a line of its own.
- `subnet_of()` assumed a `/24`, so on a `/16`, `/23` or `/30` LAN an on-link
  address was reported as "outside every local subnet" and pointed at the wrong
  fix. Any prefix length is compared now, and a LAN wider than `/24` gets the
  bounded local `/24` scan instead of no discovery at all.

## [0.1.0] - 2026-12-01

### Added

- A single resolver picks the route once and writes it to
  `/run/phone-termux/route`; the pre-start, the mount and the watchdog read that
  file instead of probing independently and disagreeing.
- `routes` names the links in order (`wifi`, `tether`, `adb`). The old
  `connection` and `transport` options are deprecated aliases and still evaluate.
- USB tethering as a route: the phone is discovered as the peer of a
  point-to-point interface, so it is reachable with no adb and no `adb tcpip`,
  and the subnet may change on every connect.
- Wi-Fi discovery: configured addresses first, then the neighbour table, mDNS
  (`_ssh._tcp`, `_adb-tls-connect._tcp`), then a bounded `/24` scan for port
  8022. A lease change no longer needs a rebuild.
- Diagnostics that classify the failure — client isolation, wrong subnet/SSID,
  refused sshd, unauthorized key, changed host key — and print the fix, exposed
  as `nix run .#phone-termux-probe`.
- The watchdog re-runs the resolver when the chosen route stops answering, so a
  phone that moved is followed instead of restarting into the old address.
- Host-key verification on the `wifi` and `tether` routes, pinned once under the
  stable alias `[phone-termux]:8022`; a changed key stops the mount with the
  exact `ssh-keyscan` command to re-pin it.
- `CHANGELOG.md`, a `version` in `flake.nix`, and conventional-commit checks in
  CI on pull-request titles and commit ranges.

### Changed

- The mount no longer decides its own address; it re-probes only the host the
  resolver wrote.
- `transport = "direct"` now means "no adb forward", not "create a forward for
  the fallback".
- The watchdog probes the resolved route and the mountpoint, and reports a route
  move by name.

### Deprecated

- `connection` (`auto`/`wifi`/`usb`) and `transport` (`adb`/`direct`). Use
  `routes` instead; `connection = "usb"` still means the adb forward.
- `wifi.enable` as a way to get a Wi-Fi route. Add `wifi` to `routes`.

### Removed

- `lib/ensure-link.nix` and `lib/ensure-sshd.nix`, whose probe order is now in
  `lib/resolve.nix`.

### Fixed

- A busy mount is detached lazily; a stop that still cannot detach is degraded
  rather than fatal, and the next start keeps the working mount instead of
  stacking sshfs on it.
- A dead FUSE endpoint left by a killed sshfs is cleared before mounting, since
  `ExecStop` never runs when `ExecStart` is what failed.
- `No route to host` is no longer reported as "is Termux running?"; it is
  identified as an ARP/L2 or isolation problem.

### Security

- The `wifi` and `tether` routes verify the phone's host key instead of relying
  on `/dev/null`-grade trust. The loopback adb route keeps verification off
  because its transport is the cable.

[Unreleased]: https://github.com/MBanucu/phone-termux-mount/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/MBanucu/phone-termux-mount/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/MBanucu/phone-termux-mount/releases/tag/v0.1.0
