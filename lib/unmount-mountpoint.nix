# Unmounts the mountpoint, falling back to a lazy detach. A plain unmount is
# refused with "Device or resource busy" whenever a process has its cwd inside
# the mount — which is the normal state of this module, since shells, editors
# and agents live under it. `-uz` detaches the tree from the namespace instead,
# so sshfs can mount a fresh one at the same path while the old users keep their
# (now detached) view until they exit.
#
# Used as ExecStop, prefixed with "-" in module.nix: a mount that stays busy is
# a degraded stop, not a failed one, so systemd does not throw away the unit and
# its restart state. prepare-mountpoint retries the same fallback on the next
# start.
{
  pkgs,
  mountpoint,
  # The store copy of fusermount3 cannot unmount; the setuid wrapper can.
  fusermount ? "${pkgs.fuse3}/bin/fusermount3",
  # Replaced to exercise this without a FUSE mount; see checks.nix.
  findmnt ? "${pkgs.util-linux}/bin/findmnt",
}:
pkgs.writeShellScript "phone-termux-unmount" ''
  set -eu

  export PATH=${pkgs.coreutils}/bin:${pkgs.util-linux}/bin:$PATH

  mp="''${PHONE_MOUNTPOINT:-${mountpoint}}"

  # findmnt, not mountpoint: a stale endpoint is still listed as a mount, and
  # nothing mounted at all should be a silent no-op, not a failed umount.
  if [ "$(${findmnt} -n -T "$mp" -o TARGET 2>/dev/null || true)" != "$mp" ]; then
    exit 0
  fi

  if ${fusermount} -u "$mp" 2>/dev/null; then
    echo "unmounted $mp"
    exit 0
  fi

  echo "$mp is busy; detaching it lazily (open files and cwds inside it keep working until they close)"
  if ${fusermount} -uz "$mp" 2>/dev/null; then
    exit 0
  fi

  echo "warning: could not unmount $mp even lazily; processes with a cwd under it keep it busy" >&2
  echo "  the mount stays in place until those processes exit; stopping continues in a degraded state" >&2
  exit 1
''
