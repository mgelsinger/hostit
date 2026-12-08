# hostit: instructions for coding agents

hostit is a small platform for running a household's own web apps on one server, behind a login, with no open web ports. This repo is the product: the scripts, the edge stack and the checks. An installation's own settings live in a separate private repo (the instance repo).

Read `README.md` for the shape of it, `docs/STATUS.md` for where the work stands, and `docs/DECISIONS.md` before changing a design choice.

## Rules from the owner

1. **You write files. The owner runs things.** Do not connect to the server. Do not start, stop or restart anything on the owner's machines, and do not change settings at the hosting provider, Cloudflare or GitHub, unless the owner asks for that step in the current conversation.
2. **Never read, print or write a secret value.** Secrets exist only as age-encrypted files in the instance repo, or on the server. Tunnel tokens, private keys and passwords never go in a file, a commit, an issue or a chat.
3. **Nothing instance-specific in this repo.** No real domains, addresses, user names or keys. Examples use `example.test`, `203.0.113.x` and `10.77.0.x`.
4. **Writing style.** No em dashes and no emojis, anywhere: code comments, docs, commit messages. Plain words and sentence case.
5. **Commit and push only when asked.** The server only runs commits the owner has signed, so your commits change nothing until the owner merges them with a signed commit on their own machine. Do not try to get around that.
6. **Ask before adding a tool or dependency.** Everything the server installs comes from a signed apt repository. A new download needs a reason in `docs/DECISIONS.md`.
7. **If a step looks wrong or unsafe, stop and say so.** Do not work around it.

## The safety properties to keep

Break any of these and a check in `verify/` should fail. If it does not, add the check.

- No container publishes a port. Traffic reaches apps only through the tunnel and Caddy.
- No container mounts the Docker socket, runs as root, or has a writable root filesystem.
- Every container runs an image named by digest, and a signed commit is the only thing that can change which one.
- Each app sits on a network of its own, shared only with Caddy. No app can reach another.
- Caddy listens only on loopback and on its address in the tunnel-side network. Nothing on an app's network can send it a request.
- `home/pin.sh` trusts only the signing certificate of a build record, never the record's own text, and wants the owner's signature on the source commit and on the workflow's commit.
- An app is open to everyone only if its `app.conf` says so. A public app holds no data, secrets or settings and has no way out, its route removes the identity header, and check `48-app-logins` fails when any other app answers without the login.
- `hostit deploy` checks everything before it changes anything, and a refused commit changes nothing.
- An `app.conf` is parsed, never executed, and can set only app settings.
- The firewall lives in its own nftables table. Nothing ever runs `flush ruleset`, which would wipe Docker's rules.
- Containers cannot reach the WireGuard interface.
- The server checks out a commit only if it is signed by a key in `/etc/hostit/allowed_signers`. That file is never written from a repo after first setup.
- `bootstrap.sh` and `lockdown.sh` are safe to run again, and `--check` reports no changes on a finished server.
- The server holds only public keys for backups and cannot read a set it made. `backup/recipients.txt` never lists the server's own key. The server never connects to the vault: the vault pulls.
- Every argument to `hostit backup` is matched against its pattern before a path is built from it, and `send` reads nothing but a file of a set.
- The home scripts trust nothing a server sends. Every name passes a pattern before it is used, shown or stored, and the pull takes in no set older than the newest one the vault holds.
- An app that a backup or a restore stopped is started again, whatever ended the work. The marker under `stopped/` is written before the stop and removed after the start.
- A restore checks the whole archive before it stops the app, unpacks only inside the app's own folder, and never deletes the data it replaces. Nothing in hostit deletes a data folder.
- An app may keep data that matters only after a backup set was pulled to the vault and opened there, and check `47-backups` fails when the newest set or the vault's copy grows old.

## Commands

```sh
test/unit.sh                  # fast, touches only a temporary folder
test/integration/run.sh       # needs Docker; builds a throwaway server and a throwaway home machine
shellcheck -x -P bootstrap -P verify -P stacks/app -P stacks/backup bootstrap/*.sh bootstrap/lib/*.sh bootstrap/files/hostit bootstrap/files/hostit-secrets verify/*.sh verify/checks/*/*.sh stacks/edge/edge.sh stacks/app/*.sh stacks/backup/*.sh home/*.sh test/unit.sh test/integration/run.sh
```

Run the unit tests and shellcheck before calling a change done. Run the integration test when a change touches bootstrap, lockdown, the firewall rules, a server check, deploy, backups or the edge stack.

## Where things are

| Path | Role |
| --- | --- |
| `bootstrap/bootstrap.sh` | Stage 1: the base system. Idempotent, with `--check` |
| `bootstrap/lockdown.sh` | Stage 2: the firewall, with two guards against lockout |
| `bootstrap/lib/common.sh` | Settings parsing, validation, change tracking |
| `bootstrap/files/` | Config templates, units and the helper commands installed on the server |
| `stacks/edge/` | cloudflared, Caddy and the hello page |
| `stacks/app/lib.sh` | App settings: parsing, validation, the rules between apps, the rendered Compose file |
| `stacks/app/deploy.sh` | `hostit deploy`: fetch, check everything, then start, update and stop apps |
| `stacks/app/app.sh` | `hostit app status` and `hostit app logs` |
| `stacks/backup/` | `hostit backup`: the nightly copy of each app's data folder, what the vault pulls with, and restore. `lib.sh` holds the manifest, the archive check, the lock and the stopped markers |
| `home/` | Commands for the owner's own machine: `new-app.sh` and `pin.sh`, and `backup-pull.sh` and `backup-restore.sh` for the backup vault |
| `.github/workflows/` | Reusable workflows that app repos call to build their images |
| `verify/verify.sh` | Runs the checks. One file per check under `verify/checks/` |
| `instance.example/` | Starting point for an instance folder |
| `docs/` | Runbooks, the apps and backups designs, recovery kit, threat model, decisions, status |

## Changing how apps run

`docs/apps.md` is the design and `docs/runbook-apps.md` is how the owner uses it. Keep both true when the code changes.

- A new app setting is a new key in `APP_KEYS` in `stacks/app/lib.sh`, a rule in `app_validate`, a unit test, and a line in the sample `app.conf` in `docs/apps.md`. Add keys, do not rename them: instance repos depend on the names.
- Every value that reaches the rendered Compose file must have passed a strict pattern first. That is what keeps a setting from breaking out of its place in the file.
- The workflows pin every action to a commit. When you update one, look the commit up, do not guess it.

## Changing backups

`docs/backups.md` is the design and `docs/runbook-backups.md` is how the owner uses it. Keep both true when the code changes. The runbook quotes messages word for word, so a reworded message is a change to the runbook too.

- The manifest, the set and file name patterns, and the output of `list` and `status --line` are read by the home scripts, and a server and a vault may run different commits. Treat them as an interface: add, do not change.
- `stacks/backup/lib.sh` is loaded by the home scripts too, in Git Bash on Windows as well as on Linux.

## Adding a check

One file under `verify/checks/server/` or `verify/checks/outside/`, named with a number for order. It defines `run_check` and ends by calling `pass`, `fail`, `skip` or `finish`. State what the gate is in the comment at the top. Then break the thing on purpose in the integration test and confirm the check fails.

## Recording work

- `docs/STATUS.md`: what is verified, what is not, what comes next. Update it at the end of a session.
- `docs/DECISIONS.md`: one dated line per decision, with the reason and the alternative that lost.
