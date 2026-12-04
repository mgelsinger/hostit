# Status

Last updated: 2026-12-04, after the first real install and the apps design proposal.

## Where things stand

Phase 1 runs on a real server. The owner worked through `docs/runbook-phase-1.md` on 2026-12-01 to 2026-12-04, on a VPS with Ubuntu 24.04 and a domain on Cloudflare. `verify.sh --on-server` passed 10 of 10 and `verify.sh --from-outside` passed 7 of 7, including the full port scan. The owner signed in through the Access login with an emailed code and reached the hello page.

The rebuild proof (step 15) was not done. The owner chose to skip it because it needs the hosting panel, the root password, new deploy keys and the tunnel token again. Recovery time is therefore unmeasured.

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

On the real server, 2026-12-04:

- The Cloudflare side: cloudflared connects and turns healthy, the bare domain serves the public page with no login, and the hello hostname, `www` and a made-up hostname all go to the Access login.
- Kernel WireGuard, the swap file and time sync (all inside `60-system-baseline`).
- The clone over SSH with real read-only deploy keys, with signature checks on both repos.
- Lockdown's rollback: an unconfirmed run removed its rules after three minutes, as designed. A second run was confirmed and kept.
- The tunnel and SSH over WireGuard come back after a reboot.
- `verify.sh --from-outside` from WSL on Windows, run as root in an Ubuntu 24.04 distribution with `nmap`, `curl` and `dnsutils`.
- The untouched-domain check: the other domain's nameservers matched the recorded baseline.

## Not verified yet

- The rebuild proof, and with it the recovery kit used in anger.
- The hosting panel's own firewall. The provider used has none, so that second layer is absent.
- The firewall surviving a reboot on the real server. Lockdown ran after the only reboot so far.
- An address off the Access list receiving no code. The policy lists one address only.

## Lessons from the first install

These are gaps in the runbook, not in the scripts:

- **age 1.4 makes post-quantum keys by default.** Ubuntu 24.04's age cannot use them, so the owner's key must be made with `age-keygen -pq=false`. Step 4 should say so.
- **Git for Windows signs with its own `ssh-keygen`, which rejected a correct passphrase** in the desktop terminal. Setting `gpg.ssh.program` to the Windows OpenSSH `ssh-keygen.exe` fixed it. Step 4 should set it on Windows.
- **Signing needs an allowed-signers file** for `git log --show-signature` to name the key. Step 4 should create it.
- **Cloudflare's Zero Trust Free plan asks for a payment method at sign-up**, and picks a random team name. Step 12 should warn about both.
- **The tunnel dashboard now has Routes, then Published application,** and creates the proxied CNAMEs itself. Step 12's manual DNS records are no longer needed.
- **A first SSH connection can time out at the host key question** if it waits longer than the server's login grace time. Retrying works.
- **A Windows ssh-agent holding the admin key** made the later steps much smoother, for the owner and for agents. Worth suggesting in step 4. The signing key should stay out of it.

## Known limits

- Updating an image means editing a digest in `images.conf` by hand. Automation is Phase 3.
- A change to the settings file takes effect when `hostit bootstrap` is run again. Nothing watches for it.
- `hostit bootstrap` updates the product checkout, so a change to bootstrap itself takes effect on the run after the one that fetched it.

## Next

1. Fold the lessons above into `docs/runbook-phase-1.md`.
2. Phase 1.5: apps. `docs/apps.md` is the design for how an app goes from a repo to a name under the domain: the contract an image must meet, one folder per app in the instance repo, `hostit deploy`, and images built in CI and pulled by digest. The owner accepted the image route on 2026-12-04. Nothing in it is built: the work list is at the end of that document. Until Phase 2 is done it would run only apps that hold no data worth keeping.
3. Phase 2: the backup vault on the NAS, the nightly job, the recovery kit check and the first restore drill. Its backup set is the per-app data folders that Phase 1.5 defines.
4. In parallel: the Watch It accounts change request.
