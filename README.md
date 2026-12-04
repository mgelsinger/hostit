# hostit

hostit runs a household's own web apps on one small server, behind a login, with no open web ports. It is a set of plain scripts and files, not a control panel.

This is Phase 1: a locked-down server that serves one hello page behind Cloudflare Access, built by two scripts and proven by a verify command. Deploys, backups and the dashboard come in later phases.

## How it fits together

```
family browser -> Cloudflare (login) -> tunnel -> Caddy -> app
your devices   -> WireGuard          -> SSH on the server
```

- The server dials out to Cloudflare. Nothing dials in except WireGuard on one UDP port.
- Family signs in at Cloudflare Access before any request reaches the server.
- SSH answers only through WireGuard.
- The server runs only commits you have signed. A stolen GitHub login cannot ship code.
- Containers cannot reach the WireGuard side, and a published container port stays closed at the firewall.

## Two repos

| Repo | Holds |
| --- | --- |
| This one, the product | Scripts, the edge stack, the checks, docs. Nothing private |
| Your instance repo, private | Your domain, public keys, image versions, site files and encrypted secrets |

`instance.example/` is the starting point for the instance folder.

## Start here

Follow `docs/runbook-phase-1.md` from top to bottom. It gives the order, the commands and what success looks like at each step.

The short version:

```sh
# on the server, as root, from a copy of bootstrap/
./bootstrap.sh ./instance.conf        # stage 1: base system
# connect WireGuard, then over the tunnel:
sudo hostit lockdown                  # stage 2: firewall, with a rollback guard
sudo hostit edge up                   # tunnel, Caddy, hello page
sudo hostit verify --on-server        # every gate as a check

# on your own machine, with WireGuard connected:
verify/verify.sh --from-outside path/to/instance/instance.conf
```

## What the scripts install

Everything comes from Ubuntu's or Docker's signed apt repositories: WireGuard tools, nftables, Docker Engine with Compose, age, git, unattended-upgrades. Docker's apt key is checked against its published fingerprint before use. Nothing is piped from the internet into a shell.

## Requirements

- A fresh Ubuntu 24.04 LTS server with root access and a public IPv4 address
- A domain on Cloudflare (the free plan is enough)
- On your own machine: git, an SSH client, WireGuard and age. The outside checks need Linux or WSL with nmap, curl and dig

## Tests

```sh
test/unit.sh              # settings, rendering, signed checkouts, secrets
test/integration/run.sh   # a throwaway server and home machine in Docker
```

## More

- `docs/apps.md`: the proposed design for adding apps, not built yet
- `docs/threat-model.md`: what this defends against and what it accepts
- `docs/recovery-kit.md`: what to keep offline so you can rebuild
- `docs/DECISIONS.md`: why things are the way they are
- `AGENTS.md`: rules for coding agents working in this repo
