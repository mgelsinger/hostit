# hostit

hostit runs a household's own web apps on one small server, behind a login, with no open web ports. It is a set of plain scripts and files, not a control panel.

Phase 1 is a locked-down server that serves one hello page behind Cloudflare Access, built by two scripts and proven by a verify command. Phase 1.5 adds apps: one signed commit and one command put an app at a name under your domain. Phase 2 adds backups: every night the server copies each app's data into an encrypted set that it cannot read itself, and a vault at home pulls the set over WireGuard. Phase 2 is built and tested, but has not run on a real server yet: `docs/STATUS.md` says where each phase stands. Image updates and the dashboard come in later phases.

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
- Backups are pulled from home. The server never connects to the vault and holds no key that opens a backup.

## Two repos

| Repo | Holds |
| --- | --- |
| This one, the product | Scripts, the edge stack, the checks, docs. Nothing private |
| Your instance repo, private | Your domain, public keys, image versions, your apps, site files, encrypted secrets and the list of keys that can open backups |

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

## Adding an app

An app is one container image that meets a short contract: non-root, read-only, one data folder, one port. In the instance repo it is one small settings file and one Caddy file. `docs/runbook-apps.md` has the steps.

```sh
# on your own machine, in the instance folder:
path/to/hostit/home/new-app.sh --image ghcr.io/OWNER/notes --source OWNER/notes notes
path/to/hostit/home/pin.sh --source-dir path/to/notes notes v1.0.0   # looks up the digest, checks where the image came from
git add -A && git commit -S -m "Add notes" && git push

# on the server:
sudo hostit deploy                           # checks everything first, then starts it
```

The login is already in front of the new name. There is no DNS, tunnel or Cloudflare change.

## Backups

An app may keep data that matters only once backups work end to end: a set was made on the server, pulled to the vault and opened there with a key. From then on a timer makes a set every night, and a daily job at home pulls it. `docs/runbook-backups.md` has the steps, and `docs/backups.md` the reasons.

```sh
# on the server:
sudo hostit backup run                       # make a set now. The timer does this every night
sudo hostit backup status                    # the last run, the newest set, what the vault holds

# on your own machine, with WireGuard connected:
path/to/hostit/home/backup-pull.sh --server admin@10.77.0.1 --vault path/to/vault
path/to/hostit/home/backup-restore.sh --server admin@10.77.0.1 --vault path/to/vault --key path/to/key.txt notes
```

A restore keeps the data it replaces. Nothing in hostit deletes a data folder.

## What the scripts install

Everything comes from Ubuntu's or Docker's signed apt repositories: WireGuard tools, nftables, Docker Engine with Compose, age, git, unattended-upgrades. Docker's apt key is checked against its published fingerprint before use. Nothing is piped from the internet into a shell.

## Requirements

- A fresh Ubuntu 24.04 LTS server with root access and a public IPv4 address
- A domain on Cloudflare (the free plan is enough)
- On your own machine: git, an SSH client, WireGuard and age. The outside checks need Linux or WSL with nmap, curl and dig

## Tests

```sh
test/unit.sh              # settings, rendering, signed checkouts, secrets, backups
test/integration/run.sh   # a throwaway server and home machine in Docker
```

## More

- `docs/apps.md`: how apps run here, and why
- `docs/runbook-apps.md`: adding an app, step by step
- `docs/backups.md`: how backups work here, and why
- `docs/runbook-backups.md`: setting backups up, the nightly pull, a restore, a rebuild
- `docs/threat-model.md`: what this defends against and what it accepts
- `docs/recovery-kit.md`: what to keep offline so you can rebuild
- `docs/DECISIONS.md`: why things are the way they are
- `AGENTS.md`: rules for coding agents working in this repo
