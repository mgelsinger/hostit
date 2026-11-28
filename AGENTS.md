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
- The firewall lives in its own nftables table. Nothing ever runs `flush ruleset`, which would wipe Docker's rules.
- Containers cannot reach the WireGuard interface.
- The server checks out a commit only if it is signed by a key in `/etc/hostit/allowed_signers`. That file is never written from a repo after first setup.
- `bootstrap.sh` and `lockdown.sh` are safe to run again, and `--check` reports no changes on a finished server.

## Commands

```sh
test/unit.sh                  # fast, touches only a temporary folder
test/integration/run.sh       # needs Docker; builds a throwaway server and a throwaway home machine
shellcheck -x -P bootstrap -P verify bootstrap/*.sh bootstrap/lib/*.sh verify/*.sh verify/checks/*/*.sh stacks/edge/edge.sh
```

Run the unit tests and shellcheck before calling a change done. Run the integration test when a change touches bootstrap, lockdown, the firewall rules or a server check.

## Where things are

| Path | Role |
| --- | --- |
| `bootstrap/bootstrap.sh` | Stage 1: the base system. Idempotent, with `--check` |
| `bootstrap/lockdown.sh` | Stage 2: the firewall, with two guards against lockout |
| `bootstrap/lib/common.sh` | Settings parsing, validation, change tracking |
| `bootstrap/files/` | Config templates, units and the helper commands installed on the server |
| `stacks/edge/` | cloudflared, Caddy and the hello page |
| `verify/verify.sh` | Runs the checks. One file per check under `verify/checks/` |
| `instance.example/` | Starting point for an instance folder |
| `docs/` | Runbook, recovery kit, threat model, decisions, status |

## Adding a check

One file under `verify/checks/server/` or `verify/checks/outside/`, named with a number for order. It defines `run_check` and ends by calling `pass`, `fail`, `skip` or `finish`. State what the gate is in the comment at the top. Then break the thing on purpose in the integration test and confirm the check fails.

## Recording work

- `docs/STATUS.md`: what is verified, what is not, what comes next. Update it at the end of a session.
- `docs/DECISIONS.md`: one dated line per decision, with the reason and the alternative that lost.
