# Apps: from a repo to a name under the domain

Status: design, written 2026-12-04. The owner accepted the image route (built in CI, pulled by digest) the same day. Nothing in this document is built yet. Phase 1 ends at the edge stack and a hello page. This is the plan for the step after it, called Phase 1.5 here, and how it fits with Phase 2 (backups) and Phase 3 (image updates).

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

Two things an app may rely on:

- **The login has already happened.** Every request has passed Cloudflare Access. Caddy passes the signed-in person's email to the app in one header, `X-Hostit-User`, and removes any copy of that header a client sent. An app with no accounts of its own can ignore it. An app with per-person data should use it instead of keeping passwords.
- **Nothing else can reach it.** Not another app, not the internet, not the admin side.

## What an app is, in the instance repo

Everything for one app sits in four places, all keyed by the app's name. The name is also its address: `notes` is served at `notes.example.test`.

```
apps/notes/app.conf            what hostit needs to run it
apps/notes/env                 plain settings for the app itself (optional)
caddy/sites/notes.caddy        the route
secrets/notes/*.age            its secrets, plus their lines in secrets/manifest.conf
```

`app.conf` uses the same format as `instance.conf`: one `NAME="value"` per line, parsed and validated, never executed.

```
# apps/notes/app.conf
HOSTIT_APP_IMAGE="ghcr.io/example/notes:1.4.0@sha256:0000000000000000000000000000000000000000000000000000000000000000"
HOSTIT_APP_PORT="8080"
HOSTIT_APP_USER="10101:10101"
HOSTIT_APP_MEMORY="256m"
HOSTIT_APP_HEALTH="/healthz"
# Where the image keeps its data. Empty means the app holds nothing.
HOSTIT_APP_DATA="/data"
# "yes" only for data that can be thrown away, such as a cache.
HOSTIT_APP_DATA_DISPOSABLE="no"
# "yes" gives the app a second network with a way out to the internet.
HOSTIT_APP_EGRESS="no"
```

The site file stays hand-readable, one per app, as it is today:

```
# caddy/sites/notes.caddy
http://notes.{$HOSTIT_DOMAIN} {
	import hostit_app notes 8080
}
```

`hostit_app` is a snippet in the product's Caddyfile. It holds the `reverse_proxy` line and the identity header handling, so that part is written once and every app gets it.

Removing an app is deleting those files in one signed commit. The deploy command stops the container. It never deletes a data folder: it moves the folder aside with the date in its name and says so.

## How an app runs on the server

One generic stack in the product, `stacks/app/`, runs every ordinary app. It is the edge stack's hardened base (read-only, no capabilities, no new privileges, process limit, memory limit, non-root) with the values from `app.conf` filled in, plus small overlay files that are added only when `app.conf` asks: one for a data folder, one for secrets, one for a way out.

- **One network per app.** Each app gets its own internal network, and Caddy joins each one. Apps cannot reach each other. This matters because apps trust the identity header, and a shared network would let one compromised app forge it to the next. The deploy command writes one small override file that lists the app networks for Caddy.
- **A way out is opt-in.** An app with `HOSTIT_APP_EGRESS="yes"` also joins a network of its own that can reach the internet. The firewall's fence still keeps it off the WireGuard side.
- **Data** is one folder per app under the server's data root, owned by the app's user ID and mounted at the path in `HOSTIT_APP_DATA`.
- **Secrets** are decrypted into memory by the existing `hostit-secrets` unit, into the app's own folder, and mounted read-only.
- **Memory is budgeted.** Every app states a limit. Deploy adds the limits up and refuses a commit that promises more than three quarters of the server's memory.

An app that needs more than one container (an app and its own database, say) may bring `apps/NAME/compose.yaml` instead of using the generic stack. The same checks apply to every container in it, and it may use only its own networks.

### One command

```sh
sudo hostit deploy
```

It does, in order:

1. Fetch both repos and move to the newest commits, only if they are signed by a listed key. This is the existing `sync_repo`.
2. Decrypt secrets.
3. For each folder under `apps/`: validate `app.conf`, make the data folder, pull the image by its digest, start or update the container, and wait for it to be healthy.
4. Stop apps whose folder is gone.
5. Recreate Caddy if a site file or the list of networks changed.
6. Run `hostit verify --on-server` and print one line per app.

It is safe to run again, and it changes nothing when nothing changed. `hostit app status` and `hostit app logs NAME` cover the rest.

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
hostit pin notes v1.4.0     # on the home machine, in the instance repo
```

It resolves the tag to a digest, checks the build's provenance record (which repo, which workflow, which commit), checks that the commit is one the owner signed, and only then rewrites the `HOSTIT_APP_IMAGE` line. Provenance records are not offered for every kind of repo on every plan. Where there is none, `pin` says so and the owner chooses between accepting that for the app or building it at home (C). Either way the delivery path is the same.

A is not chosen. It gives the strongest link from signature to running code, but it turns the production server into a build machine, breaks digest pinning, and makes a rebuild slow.

To keep the per-repo setup small, the product carries two reusable workflows that an app's repo calls in a few lines:

- `app-image`: build the repo's Dockerfile for `linux/amd64` on a version tag, push it, attach the provenance record, and print the digest.
- `static-image`: the same for a folder of built files, wrapped in the pinned Caddy image as a file server. For sites and browser demos that have no server side.

Private images need the server to hold a read-only pull credential. It is one more age secret, decrypted into memory and used only for the pull. Public images need nothing.

## Public pieces

The bare domain is the only name without a login, and it serves static files only. That decision stands. A browser demo or a small static site that should be open to anyone is served as a path under the bare domain, not as a name of its own:

```
https://example.test/walk/
```

It is built by `static-image`, runs like any other app, sets `HOSTIT_APP_PUBLIC_PATH="/walk"` in `app.conf`, and drops one file in `caddy/public/` that the bare domain's site block imports. Anything with a server side stays behind the login. A site that is already published somewhere else can simply be linked from the public page, which costs nothing.

## Adding an app, start to finish

Once per app repo:

1. Make the Dockerfile meet the contract. Run it locally with the read-only and non-root flags to prove it.
2. Add the workflow file that calls `app-image`.

Per release:

3. Tag the release. CI pushes the image.

In the instance repo:

4. `hostit new-app notes` copies the template files into place. First time only.
5. `hostit pin notes v1.4.0` writes the digest.
6. Encrypt any secrets with age and list them in the manifest. First time only.
7. Commit, sign, push.

On the server:

8. `sudo hostit deploy`.

Then open `https://notes.example.test`. An update is steps 3, 5, 7 and 8.

## How this fits with the other phases

**Phase 1.5, apps, comes before Phase 2, and is limited by it.** Backups need something to back up, and this design decides what that is: one data folder per app, declared in `app.conf`. So the app framework is built first, but it starts with a gate:

- Until Phase 2 is done, `hostit deploy` refuses any app that sets `HOSTIT_APP_DATA` without `HOSTIT_APP_DATA_DISPOSABLE="yes"`. Apps that hold nothing, or only a cache, can go live. Apps that hold a household's data wait.

**Phase 2, backups, lifts the gate.** Its backup set is exactly the list of data folders, plus nothing else, because everything else on the server is rebuilt from the two repos. Two things Phase 2 must settle that this design leaves open:

- How to get a consistent copy of a live database. The simple default is stop the app, copy, start it, inside the nightly window. An app may offer a snapshot command instead.
- A new check: every app with data appears in last night's backup. From then on that check replaces the gate.

A restore drill then has a clear shape: empty server, two scripts, `hostit deploy`, restore the data folders, and the apps are back.

**Phase 3, image updates, gets smaller.** With every image pinned by digest in one line of one file, an update is a one-line change. Phase 3 becomes a job that notices a new tag, runs the same checks as `hostit pin`, and proposes the change for the owner to sign, plus the timer that makes the server deploy new signed commits by itself.

**Phase 5, the dashboard.** The health path and the app list in `apps/` are what a status page needs. Nothing more is designed here.

## What has to be built

In the product repo, roughly in this order:

1. The `app.conf` parser and its validation, with unit tests, reusing `bootstrap/lib/common.sh`.
2. `stacks/app/`: the generic stack and its overlays.
3. `hostit deploy` and `hostit app`, including the Caddy network override and the `hostit_app` snippet.
4. The data gate and the memory budget.
5. New server checks: no two apps share a network; every app is healthy; every app with data is disposable or backed up; no app with a public path sits outside the static stack.
6. The integration test grows a sample app, and proves each new check fails when its guard is broken.
7. The two reusable workflows.
8. `hostit new-app` and `hostit pin` for the home machine.
9. A runbook for adding an app, and new rows in the threat model.

Each new tool the home machine needs (the GitHub CLI for the provenance check, for one) gets its line in `docs/DECISIONS.md` when it is added. The server needs nothing new.

## Threat model changes this would bring

To be added to `docs/threat-model.md` when the work is built, not before.

| Threat | Control |
| --- | --- |
| A stolen GitHub login publishes a bad image | The server runs only digests named in a signed commit, and `hostit pin` checks where an image came from before the owner signs |
| One compromised app reaches another | One internal network per app |
| An app forges who is signed in | Caddy sets the identity header and strips any copy from the request. Only Caddy can reach an app |
| An app fills the server's memory | Limits on every container and a budget checked at deploy |
| Data lost with the server | The data gate now, Phase 2 backups after |

Accepted, not defended:

- The registry and the CI service are trusted to the extent described above. If the registry is down, running apps keep running but nothing new deploys and a rebuild waits.
- An app with a way out can send what it holds anywhere. Give egress only to apps that need it.
- Everyone on the Access list can open every app, unless a narrower Access application is made for one name.
