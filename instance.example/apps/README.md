# Apps

One folder per app. The folder's name is the app's name and its address: `notes/` is served at `notes.<your domain>`.

```
apps/notes/app.conf    what hostit needs to run it (required)
apps/notes/env         plain settings for the app itself, NAME=value per line (optional)
```

Each app also has one file under `caddy/sites/`, and its secrets, if any, under `secrets/notes/` with their lines in `secrets/manifest.conf`.

Do not write these by hand. From a clone of the product repo, in this instance folder:

```sh
/path/to/hostit/home/new-app.sh --image ghcr.io/OWNER/notes --source OWNER/notes notes
/path/to/hostit/home/pin.sh --source-dir /path/to/notes notes v1.0.0
```

Then commit, sign and push, and run `sudo hostit deploy` on the server. `docs/runbook-apps.md` in the product repo has every step, and `docs/apps.md` explains each setting.

No secrets in `app.conf` or `env`. Both are committed in the clear.
