# Runbook: adding an app

How an app goes from a repo to `NAME.example.test`. Read `docs/apps.md` first for why it works this way.

Steps marked (you) happen on your own machine. The server only ever does one thing: `sudo hostit deploy`.

## Once per server

The `deploy` and `app` commands arrive with the product repo. On a server that was set up before they existed, run bootstrap twice: the first run fetches the new commit, the second installs the command that knows about them. Run `edge up` straight after the first one, and do not skip it.

```sh
sudo hostit bootstrap --skip-upgrade
sudo hostit edge up
sudo hostit bootstrap --skip-upgrade
sudo hostit deploy --check
```

Success: `check finished: 0 app(s) in the instance, no problems`.

The first bootstrap ends with success even when its fetch failed. Before `edge up`, look in its output for `the product repo is now at` followed by the new commit. If the line is missing, run that bootstrap again.

Why `edge up` matters: the new Caddyfile makes Caddy listen on a name that only a Caddy container made from the new Compose file has. The first bootstrap puts the new Caddyfile on disk, and the Caddy that is already running keeps working with the old one in memory, but it could not start again. `edge up` remakes it, with a pause of a few seconds for every name. `hostit verify --on-server` says so if this step was missed.

If you plan to serve public static apps, add one line to `caddy/sites/site.caddy` in your instance folder, inside the block for the bare domain and above its `reverse_proxy` line:

```
import /etc/caddy/sites/*.public
```

`instance.example/caddy/sites/site.caddy` shows it in place. Without that line `hostit deploy` refuses a public app, because nothing would send requests to it.

On Windows, run the scripts under `home/` in Git Bash, with paths written as `/d/...` or `D:/...`. A bare `bash` in PowerShell starts WSL.

## 1. Make the image meet the contract (you, once per app)

The contract is the table at the top of `docs/apps.md`. Prove it on your own machine before anything else, with the same flags the server uses:

```sh
docker build -t notes:try .
docker run --rm --read-only --cap-drop ALL --security-opt no-new-privileges \
  --user 10101:10101 --memory 256m --tmpfs /tmp \
  -v notes-try:/data -p 127.0.0.1:8080:8080 notes:try
```

Then open `http://127.0.0.1:8080` and the health path. If it runs here, it runs on the server. The usual failures:

| Symptom | Cause |
| --- | --- |
| "Read-only file system" | The app writes somewhere other than its data folder or `/tmp`. Point it at the data folder, or list the path in `HOSTIT_APP_TMPFS` if it is scratch space |
| "Permission denied" on the data folder | The image expects one fixed user. Make it work as any user: it should only need to write to the data folder |
| It reads a secret from an environment variable | Add a way to read it from a file, such as a `NAME_FILE` setting. hostit mounts an app's secrets at `/run/secrets` |

## 2. Add the image workflow (you, once per app)

One file in the app's repo, `.github/workflows/image.yml`. Replace `OWNER` with the owner of your copy of hostit, and `COMMIT` with the full ID of a commit in it that you have signed. Pin to a commit, not to a branch.

For an app with a Dockerfile:

```yaml
name: image
on:
  push:
    tags: ["v*"]
permissions:
  contents: read
  packages: write
  id-token: write
  attestations: write
jobs:
  image:
    uses: OWNER/hostit/.github/workflows/app-image.yml@COMMIT
```

For a static site or browser demo, with no Dockerfile at all:

```yaml
name: image
on:
  push:
    tags: ["v*"]
permissions:
  contents: read
  packages: write
  id-token: write
  attestations: write
jobs:
  image:
    uses: OWNER/hostit/.github/workflows/static-image.yml@COMMIT
    with:
      node-version: "22"
      build: npm ci && npm run build
      dir: dist
```

A site that is served under a path must work under a path: relative links to its own files, not ones that start with `/`.

GitHub does not offer provenance records for every kind of repo on every plan. If the record step fails for a private repo, add `provenance: false` under `with:` and read the note on `--no-provenance` in step 5.

## 3. Release (you, every release)

```sh
git tag -s v1.4.0 -m "1.4.0"
git push origin v1.4.0
```

The tag must point at a commit you signed, or step 5 refuses the image. Check before you push the tag: `git log -1 --format=%G?` prints `G` for a signed commit. If an unsigned commit was already tagged and built, leave that tag alone, make a signed commit and release the next version.

The workflow pushes `ghcr.io/OWNER/REPO:v1.4.0`. The first time, the package is private if the repo is private. A private image needs the pull credential in "Private images" below.

## 4. Add the app to the instance (you, once per app)

In the instance folder, from a clone of the product repo:

```sh
/path/to/hostit/home/new-app.sh --image ghcr.io/OWNER/notes --source OWNER/notes --port 8080 notes
```

That writes `apps/notes/app.conf` and `caddy/sites/notes.caddy`. Open `app.conf` and set what applies:

- `HOSTIT_APP_HEALTH`: a path that answers without a login. hostit asks for it from the Caddy container with the app's own address as the Host, `notes.example.test` here, so an app that checks the Host header must be told that name in its settings.
- `HOSTIT_APP_MEMORY`: the most it may use.
- `HOSTIT_APP_DATA`: where the image keeps what it must not lose. hostit copies that folder into a backup every night, and stops the app for the length of the copy. It refuses an app with data until backups work on this server: set up, with one set pulled to your vault and opened there. `docs/runbook-backups.md` has those steps, and they come first. The other way in is `HOSTIT_APP_DATA_DISPOSABLE="yes"`, which is a promise that losing the data is fine, and keeps it out of the backups.
- `HOSTIT_APP_EGRESS`: `yes` only if the app must reach the internet.

Plain settings for the app itself go in `apps/notes/env`, one `NAME=value` per line. No secrets there.

For a static site, add `--static`. For one that is open to everyone at `example.test/walk/`, add `--public /walk`: that writes `caddy/sites/walk.public` in place of a site file. For one that is open to everyone at its own name, `walk.example.test`, add `--public-name`, and after the deploy do the one step under "A public app at its own name" below. A public app can have no data, no secrets, no settings and no way out.

Secrets, if the app has any: make the folder `secrets/notes`, encrypt each one as `secrets/notes/NAME.age` the way `secrets/README.md` describes, and list it in `secrets/manifest.conf` with the app's own user, the one in `HOSTIT_APP_USER`:

```
notes/api-key.age  10101:10101  0400
```

The app finds it at `/run/secrets/api-key`.

## 5. Pin the image (you, every release)

```sh
/path/to/hostit/home/pin.sh --source-dir /path/to/your/clone/of/notes notes v1.4.0
```

It looks up the digest and checks the image's build record: built from the repo in `HOSTIT_APP_SOURCE`, on a GitHub runner, by an image workflow in your hostit repo. Then it checks your signature twice: on the source commit, in the clone you named, and on the hostit commit the workflow ran from, in the hostit clone the script is part of. Then it rewrites one line of `app.conf`. If any check fails it changes nothing and says why.

It also checks that the record is for this tag, and that the same tag in your clone points at the commit the image was built from.

Both clones must have the commits, and the app's clone must have the tag. If the script says a commit is missing, run `git fetch` in that clone and try again.

`--no-source-check` skips your signature on the source commit and nothing else. The image is then only as trustworthy as the GitHub account, so use it only when you have no clone at hand and you pushed the tag yourself a moment ago.

`--no-provenance` skips the record and both signatures. That removes the protection against an image someone else pushed under your name, so use it only for an image you built and pushed yourself, from your own checkout.

The script needs `docker` with the buildx plugin, and `gh` signed in to GitHub.

## 6. Commit, sign, push (you)

```sh
git add apps/notes caddy/sites/notes.caddy secrets
git commit -S -m "Add notes"
git push
```

## 7. Deploy

On the server, over the tunnel:

```sh
sudo hostit deploy
```

It fetches, checks every app, and stops before changing anything if a check fails. Then it starts what is new, updates what changed, stops what was removed, and runs the server checks.

Success: one line per app ending in `healthy`, and the checks end with `0 failed`.

Then open `https://notes.example.test`. The Access login appears first, as it does for every name under the domain.

## A public app at its own name

Every name under the domain is behind the login until you say otherwise. This makes one static app open to everyone at its own name, `walk.example.test` here. Do the two halves in this order: the route on the server is what makes sure the app is never told that someone signed in.

1. **On the server.** The app's `app.conf` says `HOSTIT_APP_PUBLIC_NAME="yes"`, and its site file uses the public route:

   ```
   http://walk.{$HOSTIT_DOMAIN} {
   	import hostit_open walk 8080
   }
   ```

   `new-app.sh --public-name` writes both. For an app that is already running behind the login, change those two by hand. It must have no data folder, no secrets, no `env` file and no way out, and deploy refuses it otherwise. Commit, sign, push, and run `sudo hostit deploy`. The app is still behind the login at this point.

2. **At Cloudflare (you).** In Zero Trust, under Access controls, Applications, add a self-hosted application for the public hostname `walk.example.test`: the exact name, no wildcard. Give it one policy with the action Bypass and the rule Include, Everyone. Leave the wildcard application as it is. The more exact name wins for this one name, and the wildcard goes on covering every other. Cloudflare's page on the Bypass action: <https://developers.cloudflare.com/cloudflare-one/access-controls/policies/>

3. **Prove it.** From your PC, with WireGuard connected:

   ```sh
   verify/verify.sh --from-outside /path/to/instance-repo/instance/instance.conf
   ```

   Success: `48-app-logins` passes and says how many apps are public and how many are behind the login. Then open `https://walk.example.test` in a private browser window: the app appears with no login. Open another app's name in the same window: the login appears.

To take it back, delete that Access application. The wildcard covers the name again at once. Then set `app.conf` and the site file back and deploy.

## Afterwards

| To | Do |
| --- | --- |
| Update an app | Steps 3, 5, 6 and 7 |
| Roll back | `git revert` the commit that changed the pin, sign, push, deploy. The image changes back. The data does not |
| See what is running | `sudo hostit app status` |
| Read an app's output | `sudo hostit app logs notes` |
| Remove an app | Delete `apps/notes`, its site file, and its secrets and manifest lines. Commit, sign, push, deploy. Its data folder is moved to `/srv/hostit/data/.removed/`, never deleted. `docs/runbook-backups.md` says how to clear it by hand |
| Put an app's data back from a backup | `docs/runbook-backups.md`, "Restoring an app" |
| See what a deploy would do | `sudo hostit deploy --check` |

## Private images

The server needs a credential that can read your packages and nothing else.

1. On GitHub, make a classic personal access token with the single scope `read:packages`.
2. Build the file Docker expects, and encrypt it without the token touching a command line or a file in the clear. In PowerShell, with the token on the clipboard and `USER` replaced by your GitHub user name:

   ```powershell
   New-Item -ItemType Directory -Force secrets\registry | Out-Null; $t = Get-Clipboard; $a = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("USER:$t")); '{"auths":{"ghcr.io":{"auth":"' + $a + '"}}}' | age -R secrets\recipients.txt -o secrets\registry\config.json.age; Remove-Variable t, a
   ```

3. List it in `secrets/manifest.conf`:

   ```
   registry/config.json.age  0:0  0400
   ```

4. Commit, sign, push. `hostit deploy` uses it for pulls and for nothing else.

## If something goes wrong

| Symptom | What to do |
| --- | --- |
| `refused: NAME: ...` and "Nothing was changed" | The commit breaks a rule. The message names it. Fix it in the instance repo and deploy again. The server went back to the commit it had before |
| `refused: NAME: keeps data in ... and backups are not ready: ...` | The app keeps data that matters and this server has no proven backup yet. The words after `not ready:` say what is missing: no `backup/recipients.txt`, no key in it, or `no backup set has been pulled to the vault and opened there yet`. Work through "First setup" in `docs/runbook-backups.md`, then deploy again. If the data really can be lost, set `HOSTIT_APP_DATA_DISPOSABLE="yes"` instead |
| `refused: backups: backup/recipients.txt line N ...` | The list of keys that can open backups has a line that is not an age public key, or it lists the server's own key. Deploy refuses the commit for that whatever the apps hold. Fix the line |
| `a backup or restore is running, try again in a minute` | The nightly backup, or a restore, holds the lock. Nothing was changed. Deploy again when it is done |
| `refused: caddy: the site files do not load` | A site file has a mistake. Every app would have gone down with it, so nothing was touched |
| `refused: NAME: a public app's site file must use the public route: import hostit_open NAME PORT` | `app.conf` says `HOSTIT_APP_PUBLIC_NAME="yes"` but the site file still has `import hostit_app`. Change that line to `import hostit_open NAME PORT` |
| `refused: NAME: its site file uses hostit_open, the public route, but app.conf does not say HOSTIT_APP_PUBLIC_NAME="yes"` | The reverse. Decide which the app is, and make the two files agree |
| `48-app-logins` fails with `NAME is PUBLIC and its app.conf does not say so` | The login is off at Cloudflare for an app that should have one. In Zero Trust, find the Access application for that name with a Bypass policy and delete it |
| `48-app-logins` fails with `NAME is marked public but ... asks for the login` | The Access application with the Bypass policy is missing, or is for another name. See "A public app at its own name" |
| `refused: NAME: no route in the site files sends requests to NAME:PORT` | The app would have started with nothing leading to it. Make the name and the port in its site file match `app.conf`. For a public app, also check that the bare domain's site file has the `import /etc/caddy/sites/*.public` line from "Once per server" |
| `refused: caddy: the site files load, but their routes could not be listed` | Not a mistake in the commit. A throwaway container on the server did not run. Deploy again, and if it repeats, look at Docker on the server |
| `could not pull its image` | A private image without the credential above, a digest that was deleted from the registry, or an image not built for `linux/amd64` |
| `no answer on /healthz` | The app started but does not answer. `sudo hostit app logs NAME` shows why. Check the port and the health path in `app.conf`, and if the app checks the Host header, that its settings name the address it is served at |
| `did not start` | Usually the read-only filesystem or the user ID. Go back to step 1 and run it with the same flags |
| `the edge stack did not come up healthy` | The tunnel is down. `sudo hostit edge logs cloudflared`. The apps themselves may be fine |
