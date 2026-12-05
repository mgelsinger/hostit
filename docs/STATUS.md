# Status

Last updated: 2026-12-05, after the second app went through on the real server.

## Where things stand

Phase 1 runs on a real server. The owner worked through `docs/runbook-phase-1.md` on 2026-12-01 to 2026-12-04, on a VPS with Ubuntu 24.04 and a domain on Cloudflare. `verify.sh --on-server` passed 10 of 10 and `verify.sh --from-outside` passed 7 of 7, including the full port scan. The owner signed in through the Access login with an emailed code and reached the hello page.

The rebuild proof (step 15) was not done. The owner chose to skip it because it needs the hosting panel, the root password, new deploy keys and the tunnel token again. Recovery time is therefore unmeasured.

Phase 1.5, apps, is built: `hostit deploy`, `hostit app`, two new server checks, the two commands for the owner's machine under `home/`, and two reusable image workflows. It passes the tests below. On 2026-12-04 the real server was upgraded to it with the "Once per server" steps in `docs/runbook-apps.md`: only Caddy was remade, `hostit deploy --check` reported no apps and no problems, and `verify.sh --on-server` passed 10 with the two app checks skipped. The same day the first real app, a public static site, went through `docs/runbook-apps.md` from its first release tag to a path under the bare domain, with no step failing. On 2026-12-05 the fixes that run called for were made, and a second app went through: one with a Dockerfile, behind the login, with settings and a way out. No step failed. No app with secrets or data has been through yet. `docs/apps.md` says what was built and how it differs from the first design.

## Verified

By `test/unit.sh` (137 checks) and `test/integration/run.sh` (95 checks), the second of which builds a real systemd Ubuntu 24.04 "server" and "home machine" in Docker and starts from nothing:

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
- An app with no route is refused before anything changes: a public app when the bare domain's site file does not import the public files, and any app whose site file sends requests to another port.
- Adding apps starts Caddy once, not twice. A change to the routes alone restarts it once.
- An app that answers only to its own name is found healthy, because the health request carries that name.
- Every app has a small first process that passes stop signals on.

The Phase 1.5 code was also read by independent reviewers before its first commit, in two rounds, with a second reader trying to refute each finding. Round one: 28 findings, 26 confirmed (some of them twice), all fixed. Round two, on the fixes: 5 findings, 4 confirmed (one of them twice), all fixed. The ones that mattered most: an app could reach other apps through Caddy and name any signed-in person, `pin.sh` took the source commit from a part of the build record that a build can write, and an older server would have been left with a Caddy that could not start again.

On the real server, 2026-12-04:

- The Cloudflare side: cloudflared connects and turns healthy, the bare domain serves the public page with no login, and the hello hostname, `www` and a made-up hostname all go to the Access login.
- Kernel WireGuard, the swap file and time sync (all inside `60-system-baseline`).
- The clone over SSH with real read-only deploy keys, with signature checks on both repos.
- Lockdown's rollback: an unconfirmed run removed its rules after three minutes, as designed. A second run was confirmed and kept.
- The tunnel and SSH over WireGuard come back after a reboot.
- `verify.sh --from-outside` from WSL on Windows, run as root in an Ubuntu 24.04 distribution with `nmap`, `curl` and `dnsutils`.
- The untouched-domain check: the other domain's nameservers matched the recorded baseline.

Phase 1.5 on the real server, 2026-12-04, with one public static app:

- The upgrade of a Phase 1 server by the "Once per server" steps. Only Caddy was remade.
- `static-image.yml`, called from a public app repo on a signed tag: it built, pushed and attached the build record on its first run, in about half a minute. The package came out public, as the repo is.
- `pin.sh` against the real registry and a real build record, run in Git Bash on Windows: the digest lookup, the two commits read from the record's certificate, the owner's signature on both, and the tag.
- `hostit deploy` end to end: it fetched the signed instance commit, made the app's network, remade Caddy to join it, pulled the image by digest with no credential, started the app and found it healthy. All 12 server checks passed, including the two app checks. A second deploy changed nothing.
- From outside: the app's path answers under the bare domain, the path without its closing slash redirects to it, a path that only starts with the same letters does not reach the app, and the public page and the login in front of every other name are as before.

Phase 1.5 on the real server, 2026-12-05, with a second app behind the login:

- `app-image.yml`, called from a public app repo on a signed tag: it built the Dockerfile, pushed and attached the build record on its first run, in under a minute.
- `pin.sh` accepting an image built by that workflow.
- One `hostit deploy` that fetched a new product commit and a new instance commit together and started again from the fetched copy. It made both networks for the app, remade Caddy once and did not restart it, pulled the image, wrote the settings file into the container's environment, and found the app healthy by asking for it under its own name. The app answers only to that name.
- The same deploy remade the first app under the init process, and all 12 server checks passed with two apps.
- The app's way out: from inside its container, the outside services it needs answer.
- From outside: the new name goes to the Access login, as every name but the bare domain does. Through Caddy on the server, the name reaches the app.

## Not verified yet

- The rebuild proof, and with it the recovery kit used in anger.
- The hosting panel's own firewall. The provider used has none, so that second layer is absent.
- The firewall surviving a reboot on the real server. Lockdown ran after the only reboot so far.
- An address off the Access list receiving no code. The policy lists one address only.

For Phase 1.5:

- A person signing in through the login and using an app behind it. The owner has to do that. The identity header reaching an app on the real server goes with it: the one app behind the login does not read it.
- An app with secrets on the real server.
- The edge check noticing a Caddy made from the older Compose file. The test server never has one, and the real server was upgraded in the right order.
- `pin.sh` refusing a real image. Every refusal is tested with stand-ins for `docker` and `gh`. Only the accepting path has met the real ones.
- The step back in `hostit deploy` to the previous commit, after a refusal or a settings file that does not load. The fetch itself has worked once on the real server. The test deploys a checkout that is already in place.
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

## Lessons from the first app

- **On Windows, run `new-app.sh` and `pin.sh` in Git Bash,** with paths written as `/d/...` or `D:/...`. A bare `bash` in PowerShell starts WSL, which has no `gh`.
- **The tagged commit in the app's repo must be signed before the tag is pushed.** An unsigned one builds without complaint and is refused later, at the pin step, and the way out is a new signed commit and a new tag.
- **The first bootstrap of the upgrade ends with success even when its fetch failed.** Look for the line that names the new commit before running `edge up`.
- **Pushing the workflow file to the app's main branch runs that repo's other workflows too.** Only the tag runs the image build.

## Lessons from the second app

- **An app that checks the Host header needs its address in its settings, exactly.** The app that went through refuses to start if the address has a capital letter, a closing slash or a port. Copy the domain from `instance.conf`.
- **`new-app.sh` assumes port 8080 and no way out.** Pass `--port`, and set `HOSTIT_APP_EGRESS` by hand.
- **An app's own checks can fail on the push that adds the workflow file,** for reasons that have nothing to do with it, such as a dependency audit that has found something new since the last push. The image build does not wait for them. Read which step failed.
- **The app's own health path may be of no use.** One that answers only from inside the container cannot be asked from Caddy. Use a page that needs no sign-in.

## Known limits

- Updating an image means editing a digest in `images.conf` by hand. Automation is Phase 3.
- A change to the settings file takes effect when `hostit bootstrap` is run again. Nothing watches for it.
- `hostit bootstrap` updates the product checkout, so a change to bootstrap itself takes effect on the run after the one that fetched it.
- `hostit bootstrap` reads the instance settings before it fetches. If a signed commit with a settings file that does not load reaches the checkout that way, later runs stop before they can fetch the fix, and the checkout has to be moved by hand. `hostit deploy` does not leave such a commit on disk.
- An app is one container. An app that needs a database server beside it does not fit yet.
- Until backups exist, deploy refuses any app whose data is not marked disposable.
- Nothing deploys on its own. The owner runs `hostit deploy` after pushing.
- Each deploy waits for the edge stack to report healthy before it starts apps, which adds a few minutes when the tunnel cannot connect. With a working tunnel it is seconds.
- Adding or removing an app pauses every name once, for a few seconds, while Caddy is remade to join or leave the app's network.
- The route check looks for the app's name and port among the places Caddy sends requests. It does not prove the route sits under the right name or path.
- The health request follows redirects, because the tool in the Caddy image always does. An app could answer its health path with a redirect and so make the Caddy container send one request, whose answer nobody sees, to another app. The request carries no identity header.

## Next

1. Fold the lessons above into `docs/runbook-phase-1.md`.
2. Have the owner sign in and use the second app, and add the family to the Access policy. Then an app with a secret and a private image.
3. Phase 2: the backup vault on the NAS, the nightly job, the recovery kit check and the first restore drill. Its backup set is the per-app data folders that Phase 1.5 defines.
4. In parallel: the Watch It accounts change request.
