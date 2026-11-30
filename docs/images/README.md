# Images

The pictures the README shows, where they came from and how to make them again.
House rules: [MBanucu/phone-link-proxy#141](https://github.com/MBanucu/phone-link-proxy/issues/141).

| file | alt text | provenance |
|---|---|---|
| `phone-termux-mount.png` | A host terminal: `systemctl status phone-termux-mount` reporting `active`, `mount \| grep sshfs` showing `u0_a514@<phone>` mounted at `/home/michi/phone-termux` as `fuse.sshfs`, and `ls` of the mounted `screenshot-demo` directory listing `alpha.txt`, `beta.txt` and `notes.md` | Host terminal still of a real run on 2026-11-30, NixOS, unit `phone-termux-mount.service` active since 21:50, from a checkout at `7df3d08`. Phone: Blackview XPLORE 2, Android 15 (DokeOS 4.2). The phone's address is replaced with `<phone>` by the `sed` the picture shows; the serial does not appear. `screenshot-demo/` was created through the mount itself. 720x304, 56 KB. |

## How the hero was made

The three commands are the ones the picture shows; the only edit is the address,
made in the pipeline rather than painted on the image:

```console
$ systemctl status phone-termux-mount -n 0 | head -3
● phone-termux-mount.service - Termux home from the phone (sshfs over Wi-Fi)
     Loaded: loaded (/etc/systemd/system/phone-termux-mount.service; enabled; preset: ignored)
     Active: active (running) since Mon 2026-11-30 21:50:19 CET; 19min ago
$ mount | grep sshfs | sed 's/192\.168\.77\.232/<phone>/'
u0_a514@<phone>:/data/data/com.termux/files/home on /home/michi/phone-termux type fuse.sshfs (rw,nosuid,nodev,relatime,user_id=1000,group_id=100)
$ ls ~/phone-termux/screenshot-demo
alpha.txt  beta.txt  notes.md
```

`head -3` keeps the status header (the unit's process tree follows it) and the
72-column terminal wraps the long lines rather than hiding them.

## Not pictured

The `adb forward` → Termux `sshd` → `sshfs` diagram and the troubleshooting still
are left for a follow-up: the diagram should be drawn from `module.nix` itself,
not from memory, and the failure still needs a dropped transport to happen.
