# Status

Last updated: 2026-11-27, end of the Phase 1 build session.

## Where things stand

Phase 1 is written and tested in containers. It has not yet run on the real server. The owner's steps in `docs/runbook-phase-1.md` are next.

## Verified

By `test/unit.sh` (39 checks) and `test/integration/run.sh` (40 checks), the second of which builds a real systemd Ubuntu 24.04 "server" and "home machine" in Docker and starts from nothing:

- `bootstrap.sh` finishes in one pass on a fresh system, and `--check` then reports no changes.
- sshd uses the hostit settings even when a provider drop-in allows passwords. Root and password logins are refused.
- WireGuard comes up, and the admin user logs in through it with sudo.
- `lockdown.sh` refuses a session that did not arrive over WireGuard, including an SSH session over the public address, rolls back when nobody confirms, and applies when confirmed.
- After lockdown: SSH is closed on the public address, a full scan of all 65535 TCP ports finds nothing open, and a container port published by mistake is not reachable.
- The firewall, the tunnel and the decrypted secrets come back after a reboot, with secrets ready before Docker starts.
- The server checks out only commits signed by the listed key. Unsigned commits and commits signed by another key are refused, and the `hostit` command will not run from an unsigned checkout.
- The edge stack: Caddy routes the hello hostname and the bare domain's public page, answers 404 for others including www, the internal network has no way out, and all four containers run non-root, read-only, with no capabilities.
- Every server check fails when the thing it guards is broken on purpose, and passes again when it is put back.

## Not verified yet

These need the real server and real accounts:

- The Cloudflare side: the tunnel connecting, the public page reachable at the bare domain, the Access login, the wildcard default-deny application, and the two outside checks that test them. In the test, cloudflared starts and reads its token but cannot reach Cloudflare.
- Kernel WireGuard. The test used the userspace implementation.
- The swap file and time sync. Containers allow neither, so the test skips both.
- The hosting panel's own firewall and VNC console.
- `verify.sh --from-outside` run from WSL on Windows.
- The clone over SSH with real deploy keys. The test puts signed checkouts in place by hand.

## Known limits

- Updating an image means editing a digest in `images.conf` by hand. Automation is Phase 3.
- A change to the settings file takes effect when `hostit bootstrap` is run again. Nothing watches for it.
- `hostit bootstrap` updates the product checkout, so a change to bootstrap itself takes effect on the run after the one that fetched it.

## Next

1. The owner works through the runbook, including the rebuild proof.
2. Phase 2: the backup vault on the NAS, the nightly job, the recovery kit check and the first restore drill.
3. In parallel: the Watch It accounts change request.
