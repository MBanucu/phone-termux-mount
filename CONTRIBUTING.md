# Contributing

## Commit messages

This project follows [Conventional Commits 1.0.0](https://www.conventionalcommits.org/en/v1.0.0/).
Every commit subject matches:

```
^(feat|fix|build|chore|ci|docs|style|refactor|perf|test)(\([^)]+\))?!?: .+
```

`main` is squash-merged, so the **pull request title** becomes the commit subject on
`main`; it is linted in CI together with every commit in the pull request range. A
subject such as `Fix the watchdog` fails. Use:

```
fix(watchdog): restart on a dead mount
feat(routes): follow a DHCP lease change
docs(readme): name the five links
```

### Types

| Type | Use for |
|---|---|
| `feat` | a new option, route or capability |
| `fix` | a bug in the module, scripts or checks |
| `build` | flake inputs, packaging, the version |
| `chore` | repository housekeeping, the licence |
| `ci` | workflows and branch rules |
| `docs` | README, CHANGELOG, comments that are documentation |
| `style` | formatting only, no behaviour |
| `refactor` | a change that neither fixes nor adds behaviour |
| `perf` | a change that only makes something faster |
| `test` | `checks.nix` and its stubs |

### Scopes

The scope is optional but useful. Use the area the change touches:

`resolver`, `mount`, `watchdog`, `prepare`, `unmount`, `options`, `routes`,
`diagnostics`, `hostkeys`, `checks`, `readme`, `changelog`, `ci`, `npm`.

### Breaking changes

Mark a breaking change in either of the two spec forms, and explain what a consumer
must change in the body or footer:

```
feat(options)!: require routes instead of connection
```

```
feat(options): replace connection with routes

BREAKING CHANGE: `connection` is a deprecated alias; set `routes` and
`wifi.hosts` instead.
```

Until `1.0.0`, a breaking change bumps the minor version.

## Merge policy

`main` is protected and **squash-only**:

- Pull requests are required; direct and force pushes to `main` are rejected.
- The `nix flake check` status check must pass before a pull request can merge.
- The pull request title is the squashed commit subject, so it must be conventional.
- Do not rewrite existing history; the rule applies to what lands after it.

## Checks

Run the same checks CI runs:

```console
$ nix flake check -L
$ nix fmt -- --check .
```

`checks.nix` is the executable proof of the routing and self-heal logic. It stubs every
command it can, so it needs no phone, FUSE mount, systemd or root. Add a case there for
every new failure path or route.
