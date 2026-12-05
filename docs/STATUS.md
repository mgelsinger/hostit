# Status

Last updated: 2026-12-04, after Phase 1.5 (apps) was built and tested off the server.

## Where things stand

Phase 1 runs on a real server. The owner worked through `docs/runbook-phase-1.md` on 2026-12-01 to 2026-12-04, on a VPS with Ubuntu 24.04 and a domain on Cloudflare. `verify.sh --on-server` passed 10 of 10 and `verify.sh --from-outside` passed 7 of 7, including the full port scan. The owner signed in through the Access login with an emailed code and reached the hello page.

The rebuild proof (step 15) was not done. The owner chose to skip it because it needs the hosting panel, the root password, new deploy keys and the tunnel token again. Recovery time is therefore unmeasured.

Phase 1.5, apps, is built: `hostit deploy`, `hostit app`, two new server checks, the two commands for the owner's machine under `home/`, and two reusable image workflows. It passes the tests below. It has not run on a real server, no real app has gone through it, and the workflows have never run. `docs/apps.md` says what was built and how it differs from the first design.

## Verified

By `test/unit.sh` (134 checks) and `test/integration/run.sh` (82 checks), the second of which builds a real systemd Ubuntu 24.04 "server" and "home machine" in Docker and starts from nothing:

- `bootstrap.sh` finishes in one pass on a fresh system, and `--check` then reports no changes.
- sshd uses the hostit settings even when a provider drop-in allows passwords. Root and password logins are refused.
- WireGuard comes up, and the admin user logs in through it with sudo.
- `lockdown.sh` refuses a session that did not arrive over WireGuard, including an SSH session over the public address, rolls back when nobody confirms, and applies when confirmed.
- After lockdown: SSH is closed on the public address, a full scan of all 65535 TCP ports finds nothing open, and a container port published by mistake is not reachable.
- The firewall, the tunnel and the decrypted secrets come back after a reboot, with secrets ready before Docker starts.
- The server checks out only commits signed by the listed key. Unsigned commits and commits signed by another key are refused, and the `hostit` command will not run from an unsigned checkout.
- The edge stack: Caddy routes the hello hostname and the bare domain's public page, answers 404 for others including www, the internal network has no way out, and all four containers run non-root, read-only, with no capabilities.
- Every server check fails when the thing it guards is broken on purpose, and passes again when it is put back.

Phase 1.5, by the same two tests:

- An `app.conf` is parsed and never executed. A line that is not a setting, or that sets anything but an app setting, is refused.
- The rules between apps: no shared user ID, group ID or public path, a site file for every app, every listed secret present and given to the app's own user, the memory budget, the data gate, and a public app with data, secrets, settings or a way out is refused.
- Names that would clash on Caddy's networks are refused, and a scratch folder with a `*` in it is refused as written, not expanded.
- The rendered Compose file for an app is accepted by `docker compose config`, and holds the digest, the user, the read-only root, the dropped capabilities and the limits.
- One signed commit with three apps and one `hostit deploy`: each app starts, answers its health path, and is reached by name through Caddy. A public app is served as a path under the bare domain, and the public page is still there.
- An app is told who signed in through `X-Hostit-User`, and a copy of that header sent by the client is thrown away.
- One app cannot reach another, by name or by address, and cannot ask Caddy for another app: Caddy does not answer on an app's network. An app has no way out unless its settings ask for one.
- `hostit deploy --check` starts nothing, and a second deploy of the same commit changes nothing.
- A bad commit is refused before anything changes, and the running apps keep running: an image with no digest, data not marked disposable, a site file Caddy cannot load.
- The two new checks fail when broken on purpose: an app joined to another app's network, Caddy made to listen on the app networks, and a stopped app.
- Removing an app from the instance stops it, removes its network and its route, and moves its data aside instead of deleting it.
- `new-app.sh` writes files that deploy refuses until `pin.sh` has pinned the image, and will not overwrite an app or a site file.
- `pin.sh` changes nothing when the tag is missing, when there is no build record from the named repo and tag, when the record names two runs or no commits, when the source commit or the workflow's commit is unsigned or missing from the owner's clone, or when the source commit is signed but is not the one the owner's own tag points at. This was tested with stand-ins for `docker` and `gh`, not against a real registry.
- A commit with a good OpenPGP signature from a key in the local keyring is refused. Only the listed SSH key counts, on the server and in `pin.sh`.

The Phase 1.5 code was also read by independent reviewers before its first commit, in two rounds, with a second reader trying to refute each finding. Round one: 28 findings, 26 confirmed (some of them twice), all fixed. Round two, on the fixes: 5 findings, 4 confirmed (one of them twice), all fixed. The ones that mattered most: an app could reach other apps through Caddy and name any signed-in person, `pin.sh` took the source commit from a part of the build record that a build can write, and an older server would have been left with a Caddy that could not start again.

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

For Phase 1.5:

- Anything on a real server. The server needs the "Once per server" steps in `docs/runbook-apps.md` before `hostit deploy` exists there: bootstrap, `hostit edge up`, bootstrap again. The `edge up` in the middle must not be skipped, or Caddy cannot start after its next restart.
- The edge check noticing a Caddy made from the older Compose file. The test server never has one.
- The two image workflows. They have never run. The first real app will show whether they build, push and attest as written.
- `pin.sh` against a real registry and a real build record. The names of the two certificate fields it reads are taken from the GitHub CLI's documentation and are untested. If they are wrong it refuses to pin, it does not pin wrongly.
- The fetch at the start of `hostit deploy`, and its step back to the previous commit after a refusal or a settings file that does not load. The test deploys a checkout that is already in place.
- Deploy refusing a network of an app's name that hostit did not make, and check 42 noticing one.
- Deploy carrying on when one app's secret cannot be decrypted.
- Pulling a private image with the registry secret.
- Apps starting again after a real reboot. The test server keeps Docker's state in memory, so it cannot show this.
- Cloudflare replacing a login header the client sends. Caddy's own handling is tested. Cloudflare's is taken from its documentation.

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
- `hostit bootstrap` reads the instance settings before it fetches. If a signed commit with a settings file that does not load reaches the checkout that way, later runs stop before they can fetch the fix, and the checkout has to be moved by hand. `hostit deploy` does not leave such a commit on disk.
- An app is one container. An app that needs a database server beside it does not fit yet.
- Until backups exist, deploy refuses any app whose data is not marked disposable.
- Nothing deploys on its own. The owner runs `hostit deploy` after pushing.
- Each deploy waits for the edge stack to report healthy before it starts apps, which adds a few minutes when the tunnel cannot connect. With a working tunnel it is seconds.

## Next

1. Fold the lessons above into `docs/runbook-phase-1.md`.
2. Phase 1.5 on the real server: update the server's checkout, then take one small app with no data through `docs/runbook-apps.md` from its first release to its name under the domain. That run is the first proof of the workflows, `pin.sh` and the fetch in deploy. Fix what it shows before a second app.
3. Phase 2: the backup vault on the NAS, the nightly job, the recovery kit check and the first restore drill. Its backup set is the per-app data folders that Phase 1.5 defines.
4. In parallel: the Watch It accounts change request.
