# Apps: from a repo to a name under the domain

Status: built, and in use on a real server since 2026-12-04. `docs/STATUS.md` says what has and has not been through it. The section "What was built, and what was not" near the end says where the code differs from the first design. `docs/runbook-apps.md` has the steps.

Phase 1 ends at the edge stack and a hello page. This is the step after it, called Phase 1.5 here, and how it fits with Phase 2 (backups, in `docs/backups.md`) and Phase 3 (image updates).

The goal is that adding an app is one signed commit to the instance repo and one command on the server. No DNS change, no tunnel change, no Cloudflare change, no new key.

## What already makes this cheap

Phase 1 set up three wildcards, and they are why an app needs no outside change:

- The tunnel carries every name under the domain to Caddy.
- The Access application covers every name under the domain, so a new name has a login in front of it before it exists.
- Caddy answers 404 for any name without a site file.

So an app appears when Caddy gets a site file and a container to send it to. Everything below is about doing that safely and the same way every time.

## The contract an app must meet

An app is one container image. hostit will run it only if all of this holds. Each line maps to a safety property or to an existing check.

| The image must | Why |
| --- | --- |
| Be built for `linux/amd64` and be named by digest | The pin in a signed commit is what decides which code runs |
| Run as a non-root user, and accept the user ID hostit gives it | One user ID per app keeps data and secrets apart on the server |
| Work with a read-only root filesystem | Check `server/40-containers` |
| Keep everything it must not lose under one folder | That folder is the whole backup set for the app |
| Listen for plain HTTP on one port, on every address in the container | Caddy is the only thing that reaches it, over an internal network |
| Answer a health path with no login | Deploy waits for it, and the dashboard will use it later |
| Read secrets from files, not from environment variables | Environment values are written to disk in Docker's container config |
| Take plain settings from environment variables | They live in the instance repo, in the clear |
| Not depend on the host name it is served under, or take that from a setting | The name is chosen by the instance, not the app |
| Make no outbound connection unless the instance says it may | The default network has no way out |

An app that cannot meet the contract does not run on hostit. There is no exceptions list. A third-party image is held to the same contract as one of the owner's own.

The image needs no shell, no `curl`, no health check of its own and no handling of stop signals: hostit gives every app a small first process that passes signals on, so an app that ignores them still stops at once. hostit asks the health path from the Caddy container, the one thing that can reach the app. The request carries the Host a visitor's request would, `NAME.example.test` or the bare domain for a public app, so an app that answers only to its own name is asked by that name.

Two things an app may rely on:

- **The login has already happened.** Every request has passed Cloudflare Access. Caddy passes the signed-in person's email to the app in one header, `X-Hostit-User`, and replaces any copy of that header a client sent. An app with no accounts of its own can ignore it. An app with per-person data should use it instead of keeping passwords. The value comes from the header Cloudflare Access adds. An app that guards something serious should also check the signed token Access sends in `Cf-Access-Jwt-Assertion`.
- **Nothing else can reach it.** Not another app, not the internet, not the admin side. That includes asking Caddy: Caddy sits on every app's network to pass requests on, but it listens only on its address in the tunnel-side network, so an app that sends Caddy a request gets no answer.

## What an app is, in the instance repo

Everything for one app sits in four places, all keyed by the app's name. The name is also its address: `notes` is served at `notes.example.test`.

```
apps/notes/app.conf            what hostit needs to run it
apps/notes/env                 plain settings for the app itself (optional)
caddy/sites/notes.caddy        the route
secrets/notes/*.age            its secrets, plus their lines in secrets/manifest.conf
```

`app.conf` uses the same format as `instance.conf`: one `NAME="value"` per line, parsed and validated, never executed. Only the keys below are accepted. A misspelt key is an error, and an `app.conf` cannot set anything that belongs to the instance.

```
# apps/notes/app.conf
HOSTIT_APP_IMAGE="ghcr.io/example/notes:1.4.0@sha256:0000000000000000000000000000000000000000000000000000000000000000"
# The GitHub repo the image is built from. The pin command checks it.
HOSTIT_APP_SOURCE="example/notes"
HOSTIT_APP_PORT="8080"
HOSTIT_APP_HEALTH="/healthz"
# One user ID and one group ID per app, between 10100 and 59999, never shared.
HOSTIT_APP_USER="10101:10101"
HOSTIT_APP_MEMORY="256m"
# Scratch folders, kept in memory. The default is /tmp.
HOSTIT_APP_TMPFS="/tmp"
# Where the image keeps its data. Empty means the app holds nothing.
HOSTIT_APP_DATA="/data"
# "yes" only for data that can be thrown away, such as a cache.
HOSTIT_APP_DATA_DISPOSABLE="no"
# "yes" gives the app a second network with a way out to the internet.
HOSTIT_APP_EGRESS="no"
# For a public static app only, one of the two: its path under the bare
# domain, or "yes" to serve it at its own name with no login.
# HOSTIT_APP_PUBLIC_PATH="/walk"
# HOSTIT_APP_PUBLIC_NAME="yes"
```

The site file stays hand-readable, one per app, as it is today:

```
# caddy/sites/notes.caddy
http://notes.{$HOSTIT_DOMAIN} {
	import hostit_app notes 8080
}
```

`hostit_app` is a snippet in the product's Caddyfile. It holds the `reverse_proxy` line and the identity header handling, so that part is written once and every app gets it. A site file must not set `bind`: where Caddy listens is decided once, in the product's Caddyfile, and deploy refuses a site file that tries.

A few names cannot be used for an app, because they already mean something on the networks Caddy sits on: `app`, `caddy`, `cloudflared`, `hello`, `site`, `localhost`, anything starting with `hostit`, and anything ending in `-out`. The `hostit` rule also keeps an app's name clear of the one file every backup set holds for itself.

Removing an app is deleting those files in one signed commit. The deploy command stops the container. It never deletes a data folder: it moves the folder aside with the date in its name and says so.

## How an app runs on the server

The code in `stacks/app/` runs every app the same way. From the validated values in `app.conf` it renders one small Compose file per app: the edge stack's hardened base (read-only, no capabilities, no new privileges, process limit, memory limit, non-root), plus a data folder, secrets and a way out only when `app.conf` asks. Every value has passed a strict pattern before it is written into that file.

- **One network per app.** Each app gets its own internal network, and Caddy joins each one. Apps cannot reach each other. This matters because apps trust the identity header, and a shared network would let one compromised app forge it to the next. The deploy command writes one small override file that lists the app networks for Caddy.
- **Caddy listens on the tunnel side only.** Being on an app's network would otherwise let that app send Caddy a request for another app's name, with a made-up login header. So Caddy binds its sites to its one address in the network it shares with cloudflared, and nothing listens on the app networks at all. Check `server/42-app-networks` looks at what Caddy actually listens on.
- **A way out is opt-in.** An app with `HOSTIT_APP_EGRESS="yes"` also joins a network of its own that can reach the internet. The firewall's fence still keeps it off the WireGuard side.
- **Data** is one folder per app under the server's data root, owned by the app's user ID and mounted at the path in `HOSTIT_APP_DATA`.
- **Secrets** are decrypted into memory by the existing `hostit-secrets` unit, into the app's own folder, and mounted read-only.
- **Memory is budgeted.** Every app states a limit. Deploy adds the limits up and refuses a commit that promises more than three quarters of the server's memory.

An app is one container. An app that needs a second one (its own database, say) is not supported yet. The plan for that is a Compose file of its own in `apps/NAME/`, held to the same checks, and it is left until an app needs it.

### One command

```sh
sudo hostit deploy
```

It does, in order:

1. Fetch both repos and move to the newest commits, only if they are signed by a listed key. This is the existing `sync_repo`.
2. Check everything before changing anything: the settings files, every `app.conf`, the rules between apps (no shared user or group ID, the memory budget, the data gate, every listed secret present), and the site files, which are loaded by the same Caddy image that will serve them. Every app must be the target of a route in what was loaded, so an app whose file nothing imports, or whose site file names the wrong port, is refused. If any check fails, or a commit is refused, deploy says why, puts the instance checkout back on the commit it had before, and stops.
3. Decrypt secrets.
4. Join Caddy to the network of each app. When an app was added or removed this remakes Caddy, and the new Caddy reads the site files as it starts. When only a site file changed, restart Caddy. Either one pauses every name once, for a few seconds. A deploy that changes neither leaves Caddy alone.
5. Stop apps whose folder is gone.
6. For each folder under `apps/`: make the data folder, pull the image by its digest, start or update the container, and wait for its health path to answer.
7. Run `hostit verify --on-server` and print one line per app.

It is safe to run again, and it changes nothing when nothing changed. From step 3 on it holds the lock that a backup and a restore also take, so a deploy that meets one of those says so and changes nothing. `hostit deploy --check` does step 2 alone. `hostit app status` and `hostit app logs NAME` cover the rest.

The owner runs it over SSH through WireGuard after pushing. A timer that polls for new signed commits is left for Phase 3, with the rest of the automation.

## How an image gets built and reaches the server

This was the open question. Three ways were compared, and the owner chose the recommended one on 2026-12-04.

| | A. Build on the server | B. Build in CI, pull by digest | C. Build at home, pull by digest |
| --- | --- | --- | --- |
| How | The server clones the app's repo at a signed commit and runs `docker build` | A workflow in the app's repo builds on every tag and pushes to a registry. The instance pins the digest | The owner builds from their own checkout and pushes to the same registry. The instance pins the digest |
| What the signature covers | The source commit | The digest. The link from digest to source is the build record | The digest, built from source the owner had in hand |
| Load on the server | Compilers and package downloads run next to live apps. A front-end build can take more memory than the app ever will | A pull | A pull |
| New trust | Every package registry the build reaches, from the production server, at build time | The CI service and the registry | The registry |
| New keys | One more deploy key per private app repo | A read-only pull credential, only if an image is private | The same |
| Digest pinning | Not possible. A local build has no registry digest, so the "digests pinned" check cannot hold for apps | Yes | Yes |
| Rebuild after losing the server | Every app must build again before anything serves | Pull and start | Pull and start |
| Needs the owner's machine | No | No | Yes, for every release |

**Chosen: the server only ever pulls by digest (B and C share that), and CI is the default builder.**

- The rule the server follows stays the one it has today: run exactly the image a signed commit names. Apps, the edge images and third-party images all arrive the same way, so there is one path to check and one to automate in Phase 3.
- Nothing outside gains a key to the server, and the server gains no build tools.
- Rolling back is reverting one line.

The weak point of B is that the owner signs a digest, not source. Someone with the GitHub login could publish an image that does not match the repo. They still cannot make the server run it, because that takes a signed commit. To keep the owner from pinning such an image by mistake, pinning is a command, not a copy and paste:

```sh
# on the home machine, in the instance folder
/path/to/hostit/home/pin.sh --source-dir ~/src/notes notes v1.4.0
```

It resolves the tag to a digest and checks the image's build record. Then it checks two signatures against the key in `instance.conf`, on the owner's own clones: the one on the source commit the image was built from, and the one on the hostit commit the image workflow ran from. It also checks that the record is for this tag, and that the tag in the owner's own clone points at that same source commit, so a registry tag moved onto an older build does not pass as the new release. Only then does it rewrite the `HOSTIT_APP_IMAGE` line.

A build record has two kinds of content, and only one can be trusted. The signing certificate says which repo and commit started the run and which workflow at which commit ran. GitHub writes those, and the build cannot change them. The rest of the record is text the build itself supplies. So the pin command takes both commits from the certificate and nothing from the text, and it rests on the owner's signatures, not on what GitHub says about a commit. Someone with the GitHub login can push a tag or add a workflow, but cannot sign either, so the pin command refuses what they build.

Build records are not offered for every kind of repo on every plan. Where there is none, `pin` says so and the owner chooses between accepting that for the app or building it at home (C). Either way the delivery path is the same.

A is not chosen. It gives the strongest link from signature to running code, but it turns the production server into a build machine, breaks digest pinning, and makes a rebuild slow.

To keep the per-repo setup small, the product carries two reusable workflows that an app's repo calls in a few lines:

- `app-image`: build the repo's Dockerfile for `linux/amd64` on a version tag, push it, attach the provenance record, and print the digest.
- `static-image`: the same for a folder of built files, wrapped in the pinned Caddy image as a file server. For sites and browser demos that have no server side.

Private images need the server to hold a read-only pull credential. It is one more age secret, decrypted into memory and used only for the pull. Public images need nothing.

## Public pieces

Every app is behind the login unless its `app.conf` says it is public. A public app is a browser demo or a small static site that should be open to anyone. There are two ways to serve one, and the same rules hold for both.

A path under the bare domain:

```
https://example.test/walk/
```

It is built by `static-image`, runs like any other app, sets `HOSTIT_APP_PUBLIC_PATH="/walk"` in `app.conf`, and has `caddy/sites/walk.public` in place of a site file. The bare domain's site block imports every `.public` file. Nothing changes at Cloudflare, because the bare domain has no login.

A name of its own:

```
https://walk.example.test/
```

It sets `HOSTIT_APP_PUBLIC_NAME="yes"` and has an ordinary site file, `caddy/sites/walk.caddy`, that uses the `hostit_open` snippet where an app behind the login uses `hostit_app`. Two things make the name public, and each has something that checks it:

- On the server, the route. `hostit_open` removes the identity header, so a public app is never told that someone signed in, whatever a stranger sends. Deploy refuses a public app whose site file uses the route for apps behind the login or a `reverse_proxy` line of its own, and refuses the public route on an app that `app.conf` keeps behind the login.
- At Cloudflare, one Access application for that exact name with a Bypass policy for everyone. A more exact name wins over the wildcard application, which goes on covering every other name. hostit cannot set this, so the outside check `48-app-logins` compares the two sides: every app marked public must answer without a login, and every other app must land on the login. A login switched off for the wrong name fails that check, and so does a public app that still asks for one.

hostit cannot see inside an image to prove it is static, so it enforces what it can: a public app may have no data folder, no secrets, no settings file and no way out. Anything with a server side stays behind the login. A site that is already published somewhere else can simply be linked from the public page, which costs nothing.

## Adding an app, start to finish

Once per app repo:

1. Make the Dockerfile meet the contract. Run it locally with the read-only and non-root flags to prove it.
2. Add the workflow file that calls `app-image`.

Per release:

3. Tag the release. CI pushes the image.

In the instance repo:

4. `/path/to/hostit/home/new-app.sh --image ghcr.io/example/notes --source example/notes notes` writes the starting files. First time only.
5. `/path/to/hostit/home/pin.sh --source-dir /path/to/notes notes v1.4.0` writes the digest.
6. Encrypt any secrets with age and list them in the manifest. First time only.
7. Commit, sign, push.

On the server:

8. `sudo hostit deploy`.

Then open `https://notes.example.test`. An update is steps 3, 5, 7 and 8. `docs/runbook-apps.md` has each step in full.

## How this fits with the other phases

**Phase 1.5, apps, came before Phase 2, and was limited by it.** Backups need something to back up, and this design decides what that is: one data folder per app, declared in `app.conf`. So the app framework was built first, with a gate: `hostit deploy` refused any app that set `HOSTIT_APP_DATA` without `HOSTIT_APP_DATA_DISPOSABLE="yes"`. Apps that hold nothing, or only a cache, could go live. Apps that hold a household's data waited.

**Phase 2, backups, is what opens the gate.** It is built, and `docs/backups.md` is its design. Its backup set is exactly the list of data folders of apps whose data is not disposable, and nothing else, because everything else on the server is rebuilt from the two repos. The gate did not go away. It changed what it asks:

- `hostit deploy` refuses an app whose data is not disposable until backups are configured on this server and one backup set has been pulled to the vault at home and opened there with a key. On a server where that has happened, such an app deploys like any other.
- A consistent copy of a live database is made the simple way: stop the app, copy its folder, start it, once a night. A snapshot command per app was left out.
- A new check, `server/47-backups`, fails when an app with data is missing from last night's set, when the set is old, or when the vault has fallen behind. The gate asks only that backups have worked once. The check asks that they still do.

A rebuild has a fixed order because of the gate: empty server, two scripts, the edge stack, one backup run that the vault pulls and opens, `hostit deploy`, then a restore of each data folder. `docs/runbook-backups.md` has it step by step.

**Phase 3, image updates, gets smaller.** With every image pinned by digest in one line of one file, an update is a one-line change. Phase 3 becomes a job that notices a new tag, runs the same checks as `home/pin.sh`, and proposes the change for the owner to sign, plus the timer that makes the server deploy new signed commits by itself.

**Phase 5, the dashboard.** The health path and the app list in `apps/` are what a status page needs. Nothing more is designed here.

## What was built, and what was not

| Piece | Where |
| --- | --- |
| App settings: parsing, validation, the rules between apps, the rendered Compose file | `stacks/app/lib.sh` |
| `hostit deploy` | `stacks/app/deploy.sh` |
| `hostit app status` and `hostit app logs` | `stacks/app/app.sh` |
| The `hostit_app`, `hostit_public` and `hostit_open` snippets | `stacks/edge/Caddyfile` |
| Caddy joining each app's network | An override file that deploy writes and `stacks/edge/edge.sh` includes |
| Two new server checks | `verify/checks/server/42-app-networks.sh` and `46-apps.sh` |
| The outside check for which apps ask for the login | `verify/checks/outside/48-app-logins.sh` |
| The two reusable workflows | `.github/workflows/app-image.yml` and `static-image.yml` |
| The home commands | `home/new-app.sh` and `home/pin.sh` |
| The steps | `docs/runbook-apps.md` |

Where the code differs from the first design:

- **One rendered Compose file per app, not a stack with overlay files.** A list of scratch folders cannot be passed through one variable, and a rendered file is easier to test.
- **Health is asked from the Caddy container, not from inside the app.** Small images have no tool to ask with.
- **A public app's Caddy file is `caddy/sites/NAME.public`,** next to the site files, so the edge stack needs no second mount.
- **The home commands are scripts in `home/`,** not subcommands of `hostit`, which exists only on the server.
- **A public app can have a name of its own.** The first design kept every public piece under the bare domain, so that no name but that one was ever without a login. Every app now has an address of the same shape, and `HOSTIT_APP_PUBLIC_NAME` with check `48-app-logins` is what keeps "public" something the instance says and the check proves, not something set at Cloudflare alone.
- **No check proves a public app is static.** Deploy enforces what it can see: no data, no secrets, no settings, no way out.
- **Caddy binds to the tunnel side only.** The first build let Caddy listen on every network it was on. A review before the first commit showed that an app could then reach other apps through Caddy, so that was closed.
- **The pin command needs the app's clone,** and checks the owner's signature on the workflow's commit as well as the source commit. The first build read the source commit from a part of the build record that a build can write.

Not built:

- An app with more than one container.
- The timer that deploys new signed commits by itself. It belongs to Phase 3.

Backups were not part of this phase. They are Phase 2, in `stacks/backup/`, and `backups_ready` in `stacks/app/lib.sh` is where the two meet: it is the data gate, and it now asks whether a backup set has reached the vault and been opened there.

What the tests cover and what they do not is in `docs/STATUS.md`.
