# Status

Last updated: 2026-12-07, when a public app got the choice of a name of its own. Phase 2, backups, was built on 2026-12-05. The second app went through on the real server the same day. Backups have not been on it yet.

## Where things stand

Phase 1 runs on a real server. The owner worked through `docs/runbook-phase-1.md` on 2026-12-01 to 2026-12-04, on a VPS with Ubuntu 24.04 and a domain on Cloudflare. `verify.sh --on-server` passed 10 of 10 and `verify.sh --from-outside` passed 7 of 7, including the full port scan. The owner signed in through the Access login with an emailed code and reached the hello page.

The rebuild proof (step 15) was not done. The owner chose to skip it because it needs the hosting panel, the root password, new deploy keys and the tunnel token again. Recovery time is therefore unmeasured.

Phase 1.5, apps, is built: `hostit deploy`, `hostit app`, two new server checks, the two commands for the owner's machine under `home/`, and two reusable image workflows. It passes the tests below. On 2026-12-04 the real server was upgraded to it with the "Once per server" steps in `docs/runbook-apps.md`: only Caddy was remade, `hostit deploy --check` reported no apps and no problems, and `verify.sh --on-server` passed 10 with the two app checks skipped. The same day the first real app, a public static site, went through `docs/runbook-apps.md` from its first release tag to a path under the bare domain, with no step failing. On 2026-12-05 the fixes that run called for were made, and a second app went through: one with a Dockerfile, behind the login, with settings and a way out. No step failed. No app with secrets or data has been through yet. `docs/apps.md` says what was built and how it differs from the first design.

Phase 2, backups, is built and tested off the server only. It has not run on a real server, no real vault has pulled from one, and nobody has restored real data with it. What exists: `hostit backup` with its nightly timer, the unit that starts apps again at boot, the data gate that now asks for a set that was pulled and opened, check `47-backups`, and `backup-pull.sh` and `backup-restore.sh` for the owner's machine. The owner has not yet chosen the keys, made a vault or worked through `docs/runbook-backups.md`. `docs/backups.md` says what was built and how it differs from the first design.

Public apps at a name of their own are built and tested off the server only, on 2026-12-07: `HOSTIT_APP_PUBLIC_NAME`, the `hostit_open` route, `new-app.sh --public-name` and the outside check `48-app-logins`. None of it has been on the real server, and no Access application with a Bypass policy has been made at Cloudflare. `docs/runbook-apps.md`, "A public app at its own name", has the steps.

## Verified

By `test/unit.sh` (504 checks) and `test/integration/run.sh` (235 checks), the second of which builds a real systemd Ubuntu 24.04 "server" and "home machine" in Docker and starts from nothing:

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
- A public app at a name of its own passes the plan only with the public route. It is refused with data, secrets, a settings file, a way out, both kinds of public at once, the route for apps behind the login, or a `reverse_proxy` line of its own. The public route on an app that `app.conf` keeps behind the login is refused too.
- On the test server an app moves from a path under the bare domain to a name of its own in one signed commit: it answers at the name, the path is gone, and the public page is still there. The public route passes on no identity header, whether the client sends the header itself or the one the login would set, and an app behind the login is still told who signed in.
- Check `48-app-logins`, with a stand-in for `curl`: it passes when the public apps answer and the rest land on the login. It fails for an app that answers with no login and is not marked public, a public app that still asks for the login, one that does not answer 200, a redirect to anywhere but the login, an app that does not answer and an `app.conf` that does not load.

Phase 2, by `test/unit.sh` (335 of its 504 checks), run as root, with stand-ins for `docker`, `systemctl` and `ssh` and real `age` and `tar`. Run as another user, the parts that need root skip:

- Every name that becomes a path is matched first. A set name, a file name in a set and an app name that climb out, carry a colon or a capital, or start with `hostit`, are refused. `send` and `restore` end with status 2 for such an argument, and `send` and `ack` with status 3 for a set that is not there.
- The manifest is written last and read strictly: one for another set, one with no `end`, with a line after the end, a file listed twice, a bad file name, a size that is not a plain number or is beyond the limit, a hash that is not 64 hex characters, no canary, or more than 64 KiB, is refused. One with Windows line ends reads the same. A set with a file missing or of the wrong size is not complete.
- The archive check before a restore accepts an app's folder, names like `a..b` and a named pipe included, and refuses another app's archive, a link as the top entry, a device, a `..` in a path, an entry outside the folder, a hard link that points outside, an archive cut short and a file that is no archive.
- Ages are worked out from set names. The vault's retention keeps every set of the newest days and the newest set of each of the newest months, from names alone, and a later set never costs an earlier one of the same day. A set name that is not a real date, such as a 31st of November, fails the date test the home scripts make.
- On the server side: the state folder is for root alone, only complete sets are listed, pruning keeps the newest sets and the newest ack marker of each kind, and a `since` marker is written once.
- Stopping and starting an app around its copy, and recovery after a run that was killed: the app is started and the half-made set removed. An app is not stopped when its marker cannot be written, and not taken to have no container while Docker does not answer. An app with a stop still on its way is restarted, not started, and runs once that stop is done. An app whose data folder is missing is not started, keeps its marker, and recovery names the folder.
- The gate, both ways: no file, no key, a line that is not a key and the server's own key all keep it shut, and deploy's plan refuses the last two whatever the apps hold. A set the vault holds but never opened does not open it. One that was opened does.
- Check 47, run the way verify runs it: it skips with no backups and no data that matters, passes on a fresh set that the vault opened, excuses an app newer than the newest set, and fails for each of its limits: backups off with data that matters, a bad recipients file, the timer off, an app still marked as stopped, a state folder others can read, a failed run, no set, a set 31 hours old, an app missing from the newest set, no set in the vault, a vault 55 hours behind, and a vault that never opened a set.
- `hostit backup` from start to finish in a world of temporary folders: `run` stops and starts each app whose data matters and no other, the canary opens with the vault's key and names its set, the server's own key opens nothing, `list`, `send`, `ack` and `status --line` give what the home scripts read, an `opened` ack is never taken back, and four sets are kept.
- One app that cannot be stopped is written into the manifest as missed, the other app is still in the set, and the record of the run says failed and names the app.
- A restore puts the data from the backup back, hands the folder to the app's user, keeps the folder from before, and leaves nothing temporary. It refuses a bad archive, an empty stream, and an app with no container, and changes nothing.
- The lock: a run that never got it leaves no record, and a restore says to try again. A Docker that does not answer is put on record.
- A data folder that holds a named pipe is copied, and the restore takes the archive and puts the pipe back.
- An app whose copy fails after it was stopped is started again and named as missed, and no half-written archive is left.
- A run and a restore ended by a signal while an app is being stopped, against a stand-in docker whose stop goes on after the command is gone: the app runs again, no marker is left, the half-made set is removed and the run is on record as failed. A second signal during the run's exit path does not cut it short.
- A restore whose first move fails changes nothing and starts the app again. One cut short between its two moves leaves the app stopped and marked, `recover` and the next restore refuse to go on, and after the folder is moved back by hand `recover` starts the app.
- The free-space rules, with the margin set by the test switch and no disk filled: a run with no room for any copy removes the oldest set, stops no app and names each app as missed. A restore is refused for too little free space, for an archive larger than the room, and for one that unpacks to more than the room. The pull refuses a set that would not leave the margin free.
- `backup-pull.sh` against a stand-in server: it refuses a folder that was never made a vault, fetches the newest set first, checks sizes and hashes, tells the server what it holds and whether it opened, writes the report file and `last-pull`, fetches nothing the second time, and tells the server again when its word did not get through. A run that ends early leaves a sentence in the report file, not the `ok` of the day before. A set that cannot be moved into `sets/` is not acknowledged to the server.
- The pull against a server that lies: 25 sets dated into the vault's past and 25 dated ahead are refused and counted, a line that is not a set is counted and never shown, and the one honest set still comes home. A file longer than its manifest says, one that does not match its hash, a manifest with a bad file name or of another set, and a set that does not open with the key are refused, and the vault holds what it held. Sets named after dates that do not exist are refused and never asked for, and of ten new sets the newest eight come home and the run fails.
- The pull as reporter: one sentence when the server's nightly run failed or its newest set is older than 30 hours. A lock left behind is taken over. Thinning by days and months removes what it should, keeps a day's earlier set, and leaves other folders alone. When the list of sets to keep comes out empty, nothing is removed and the run fails.
- The rebuild order at the vault: a pull of a new server's canary-only set into a vault that holds thirty days of sets, the last from the same day, removes none of them, and `backup-restore.sh --check --set` still opens the set from that morning. A set name that is no real date is refused by `--set` with its own message, even when the vault holds a whole set under that name.
- `backup-restore.sh`: `--check` with and without a server and with `--set`, and a restore that hands the server the plain archive byte for byte.

Phase 2, by `test/integration/run.sh` (130 of its 235 checks), on the two test machines, over WireGuard and with the real Docker:

- Bootstrap installs the nightly timer, set to the time the instance names, and both units, and check 80 still finds nothing left to change. With no key listed, a run does nothing, the unit ends well and check 47 is skipped.
- Deploy refuses a key list that names the server's own key or holds a line that is not a key. While such a commit is checked out, check 47 fails and a run refuses to encrypt. Data that matters is refused with no key listed, and with a key but no set that was pulled and opened.
- The first set holds the canary alone, and the server's own key does not open it. The pull refuses a folder that was never made a vault. With a key that does not open the set it takes nothing and tells the server nothing. With the right key the vault's copy is the server's byte for byte, and the server has the set on record as opened.
- Only then does an app with data deploy, and check 47 excuses it until the next set. The nightly unit, started by hand, stops the app, copies its folder and starts it again. A second pull fetches only the new set, and `backup-restore.sh --check` opens the app's backup at home and has the server note that.
- `status`, `list` and `status --line` show what was made. `send` ends with status 2 for a file name that climbs out of the set and with 3 for a set that is not there.
- Check 47 fails for each thing broken on purpose and passes when it is put back: an app left stopped with its marker, which `hostit backup recover` then starts, the timer turned off, an app missing from the newest set, a set 31 hours old, a vault 55 hours behind, a vault that never opened a set, a failed run, and a state folder others can look into.
- A restore from the vault, sent over WireGuard: the content of the backup is back, what came after it is gone, the folder belongs to the app's user, the running app sees it, the folder from before is kept, and the server checks pass as before.
- A restore refuses an archive with a `..` in a path, one with an entry beside the app's folder, and input that is no archive. The app is never stopped and nothing is changed.
- The nightly unit stopped while `docker stop` waits on an app that takes ten seconds to stop: the run's exit path starts the app again once its stop has run its course, no marker is left, the half-made set is removed, the run is on record as failed, and check 47 says so until the next good run.
- The lock: while it is held, deploy refuses and changes nothing, a run does not start and leaves no record, and a restore refuses. A run told to wait gets its turn.
- The vault keeps all three sets of the test, and a pull told to keep fewer days removes the one set from an older day and no set of a kept day.
- After a reboot the timer is still enabled, and the unit that runs at boot dealt with the marker of an app whose container was gone. A run then copies the data of an app that has no container and marks nothing, and a restore refuses such an app and names the order to work in.

The first run of this test found a fault that the stand-in docker of the unit test had hidden: the real Docker prints an empty line for a container that is not there before it fails. The state of a container is now taken from what was printed, and the stand-in prints the line too.

The Phase 2 design was read by reviewers from three sides, security, failure and fit, before the code was written, and `docs/backups.md` lists what changed because of it. The Phase 2 code was read by five independent reviewers before its first commit as well, with a second reader trying to refute each finding. 26 findings were confirmed and all 26 were fixed: 25 in the code, the tests or the documents, and the last in the commit itself: the new scripts need the executable bit in Git, a commit made on Windows does not set it by itself, and it was set by hand. The ones that mattered most: a later set of the same day made the vault remove the earlier one, which on the day of a rebuild or a break-in is the last good set. A server could list sets under dates that do not exist and so empty the vault in one pull. A stop cut short by a signal let `docker start` report success for an app that then went down and stayed down, with no marker left. A named pipe in a data folder gave backups that every check passed and the restore refused. Both tests passed with the fixes in place, with the counts given above, and the stop cut short by a signal is now shown against the real Docker as well as the stand-in. The fixes were then read by two checkers, one for the code and one for the documents and tests. They found one test that would have passed without its fix, one test that could hang, and two runbook rows that were wrong. All four were fixed before the tests were run for the last time.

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
- A public app at a name of its own on the real server, and check `48-app-logins` against the real Cloudflare: an Access application for one exact name with a Bypass policy winning over the wildcard, and the check telling the two kinds of app apart from outside. The check has only met a stand-in for `curl`.
- What Cloudflare does with an identity header that a stranger sends to a name with a Bypass policy. The public route removes it either way.

For Phase 2. On 2026-12-05 it met a real server for the first time, by the first-setup steps in `docs/runbook-backups.md`: bootstrap twice, the list of keys, the first set, a vault on a network share, a pull from Git Bash on Windows with the Windows ssh and its agent, the proof with a key, and check 47 passing. Then the first app with data: its set was pulled, the app's data was emptied on purpose, and `backup-restore.sh` put it back from the vault. The app's own checksum of its library matched the original, and the drill took 38 seconds for a 14 KB archive. The scheduled task from the runbook was registered and ran once, hidden, and ended `ok`. Still not verified:

- The timer firing by itself at night, and how long a larger app is stopped for its copy.
- The vault's free-space test on a network share.
- The box the scheduled task shows on a failure. So is the cron line.
- An identity file protected by a passphrase, which age must ask for from inside the restore script.
- A `--check` with a key kept off the machine that pulls. The drill used the key on that machine.
- A rebuild of an empty server in the order the runbook gives.
- Apps that a backup left stopped being started at a real boot. The test server keeps Docker's state in memory.
- A run that is cut off by the unit's two hour limit or by a real shutdown, and one cut off in the middle of a copy. With the real Docker, the integration test stops the nightly unit while an app is slow to stop, and nothing else. A run ended in the middle of a copy, and a restore ended by a signal, have met only the stand-in docker of the unit test.
- Free space on a real disk. The rules are tested with a margin made larger than the disk, never by filling one, and never in a vault on a network share.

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
- Deploy refuses any app whose data is not marked disposable until backups are set up on the server and one set has been pulled to the vault and opened there. That is by design, and it means the backup runbook comes before the first app with data.
- Backups are whole copies. Every night is one encrypted archive per app, with no deduplication, on the server and in the vault. Fine for tens or hundreds of megabytes per app.
- Stop, copy, start is the only way an app is backed up. Every app with data is down for the length of its copy, once a night.
- The pull uses the admin device's SSH access. There is no key that can only pull backups.
- `.replaced` and `.removed` under the data root are cleared by hand. hostit never deletes a data folder, and `hostit backup status` shows how much they hold.
- `hostit backup run` trusts the instance checkout that deploy last verified. It does not check the commit's signature again.
- The server keeps four sets after a run that missed nothing, and more while runs fail. The number is not a setting. The nightly unit is cut off after two hours.
- One pull takes in at most eight new sets. The vault keeps every set of a kept day, so a day with many sets takes that much more room.
- Nothing tells the owner about a failed backup except the pull at home and check 47. A machine at home that is off says nothing, and the server check fails only where someone looks at it.
- Nothing deploys on its own. The owner runs `hostit deploy` after pushing.
- Each deploy waits for the edge stack to report healthy before it starts apps, which adds a few minutes when the tunnel cannot connect. With a working tunnel it is seconds.
- Adding or removing an app pauses every name once, for a few seconds, while Caddy is remade to join or leave the app's network.
- The route check looks for the app's name and port among the places Caddy sends requests. It does not prove the route sits under the right name or path.
- The health request follows redirects, because the tool in the Caddy image always does. An app could answer its health path with a redirect and so make the Caddy container send one request, whose answer nobody sees, to another app. The request carries no identity header.

## Next

1. Fold the lessons above into `docs/runbook-phase-1.md`.
2. Make the first app public at its own name on the real server, by "A public app at its own name" in `docs/runbook-apps.md`, and see `48-app-logins` pass from outside.
3. Have the owner sign in and use the second app, and add the family to the Access policy. Then an app with a secret and a private image.
4. Phase 2 follow-ups on the real server: see one night's set arrive by itself, see the failure box of the pull job once, and open a backup with the key from the recovery kit.
5. Later hardening for backups: an SSH key that can only pull, and a snapshot command for apps that should not stop every night.
6. In parallel: the Watch It accounts change request.
