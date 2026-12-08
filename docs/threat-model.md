# Threat model

"As safe as possible" means the controls below, sized to these threats and no further. If a threat is not in the table, hostit does not claim to stop it.

## What is defended

| Threat | Control | Checked by |
| --- | --- | --- |
| Internet scanners and bots | No open TCP ports. Login happens at Cloudflare before traffic reaches the server | `outside/10-open-ports`, `outside/40-access-guards-hello` |
| A hostname added without a login in front | A wildcard Access application that admits only the owner, created before the tunnel carries anything | `outside/50-access-guards-unknown-hosts` |
| The login switched off for the wrong app | An app is public only if its `app.conf` says so, and then it may hold no data, secrets or settings and has no way out. Its route removes the identity header. At Cloudflare the login is off only for the exact names of those apps | `outside/48-app-logins`, which fails when any other app answers without the login |
| A stolen GitHub login | The server checks out only commits signed by a key that never sits at GitHub | `server/70-signed-checkouts` |
| A compromised app container | No published ports, no Docker socket, non-root, read-only root, no capabilities, memory and process limits | `server/40-containers` |
| One compromised app reaching another app | One internal network per app, shared only with Caddy. Caddy listens only on the tunnel side, so an app cannot ask Caddy for another app either | `server/42-app-networks` |
| An app being told the wrong person is signed in | Caddy sets the identity header from what Cloudflare Access reports and replaces any copy the client sent. Only Caddy can reach an app, and only the tunnel can reach Caddy | `server/42-app-networks`, and the integration test |
| A stolen GitHub login publishing a bad image | The server runs only the digest a signed commit names. Before the owner signs, `home/pin.sh` checks an image's build record and the owner's signature on both the source commit and the workflow's commit, read from the part of the record a build cannot write | `server/40-containers`, `server/46-apps` |
| An app filling the server's memory | A limit on every container, and deploy refuses a set of apps that asks for more than three quarters of the server's memory | `server/40-containers` |
| An app's data lost with the server | Every night each app's data folder is copied into an encrypted set, and a vault at home pulls it. Deploy refuses an app whose data is not marked disposable until one set has been pulled to the vault and opened there | `server/46-apps`, `server/47-backups` |
| Backups that stop without anyone noticing | The check fails when the newest set is older than 30 hours, when an app with data is missing from it, when the newest set in the vault is older than 54 hours, or when the last run failed. The daily pull at home ends with a failure and one sentence for the same reasons, on a machine the owner uses | `server/47-backups`, and the pull's own exit status |
| A backup that will not open on the day it is needed | Every set holds a small canary file made to be opened. No app may keep data until a set was opened with a key at home, and the pull can open every file of every new set each night | `server/47-backups` |
| A compromised server reading or destroying old backups | Sets are encrypted to public keys whose private halves are never on the server, and the list may not name the server's own key. The vault pulls: the server holds no address or key for it and cannot change what is in it | `test/unit.sh`, plus the fence |
| A compromised server pushing good history out of the vault | The pull takes in a set only if its name is a real date, newer than the newest one the vault holds and not more than an hour ahead, and no more than eight sets in one run. It thins the vault by days, from set names alone, and keeps every set of a kept day, so a new set never costs an older one of the same day | `test/unit.sh` |
| A server that lies to the pull | Every name, list and manifest the server sends must pass a strict pattern before it is used, shown or stored. When a command fails, up to three short lines of what ssh or the server wrote as an error are shown, cut down to printable ASCII. Lists and manifests are capped at 64 KiB, every file is cut off at the size its manifest states, and a set that would leave less than 1 GiB free in the vault is refused | `test/unit.sh` |
| An archive that writes outside an app's folder when restored | The restore command lists the archive first and refuses any entry outside the app's folder, any `..` in a path, devices, hard links that point outside, and an archive larger than the free space. A named pipe is let through, because the nightly copy stores one as it finds it. It unpacks without the archive's owners and never deletes the data it replaces | `test/unit.sh` |
| One bad site file taking every app offline | Deploy loads the site files with the same Caddy image before it touches anything, and refuses the commit if they do not load | The integration test |
| A compromised container reaching admin devices or the backup vault | The firewall drops anything routed into or out of the WireGuard interface | `server/50-container-fence` |
| A port published by mistake | The firewall drops traffic to published container ports as well | `server/30-firewall` |
| Password guessing on SSH | SSH is not reachable from the internet at all, and accepts keys only | `outside/20-ssh-public-closed`, `server/20-sshd-settings` |
| A compromised server reaching the home network | Home devices dial out to the server. The server has no route to the home LAN. Backups keep that shape: the vault pulls, and the server never connects to it | Design, plus the fence |
| A lost or dead server | Two scripts rebuild it, and each app's data comes back from the vault with `home/backup-restore.sh` | The rebuild proof in the runbook and the restore drill in `docs/runbook-backups.md`. Neither has been done yet |
| A secret leaking from a repo | Secrets are age-encrypted in the instance repo and decrypted only into memory on the server | `server/90-key-permissions` |

## What is accepted, not defended

- Cloudflare can read family traffic, and a Cloudflare outage takes the apps offline.
- The hosting provider can read the server's disk and memory.
- A family member whose email account is taken over exposes their own data on the platform. Remove them from the access list and revoke their sessions.
- Anyone with root on the server can read the decrypted secrets and the server's own age key.
- The owner's signing key is the root of trust. If it is stolen, the thief can deploy. Keep it on a hardware key when you can.
- The image registry and the CI service that builds images are trusted as far as the pin step can check them. Where a repo has no provenance records, an image is as trustworthy as the account that pushed it. If the registry is down, running apps keep running, but nothing new deploys and a rebuild waits.
- An app that was given a way out can send what it holds anywhere. Give one only to apps that need it.
- Everyone on the Access list can open every app, unless a narrower Access application is made for one name.
- Caddy replaces the one header `X-Hostit-User`. An app built on a stack that treats `X_Hostit_User` as the same header must read only the hyphen spelling, or drop the other itself.
- The identity header rests on Cloudflare Access setting its own header truthfully. An app that guards something serious should check the signed token as well.
- Whoever can write to the vault decides what a restore puts back. The files there are not signed, and anyone who has a listed public key can make an archive that decrypts. The restore command keeps such an archive inside the one app's data folder, and no further. Guard the vault as you guard the data.
- A compromised server can spoil every backup set made after the break-in, and can write a manifest that says all is well. The hash in a manifest proves the transfer, not the content. Sets already in the vault are out of its reach, so a restore after a break-in must name a set from before it, with `--set`.
- A compromised server can fill the vault's disk down to the 1 GiB the pull leaves free, with sets that claim any size, and can add sets to the vault, eight a pull at most. It cannot have a set inside the kept days removed.
- The vault keeps 30 days and 12 months of sets by default. A break-in that goes unnoticed for longer than that leaves only the monthly sets from before it.
- The machine that pulls backups holds admin access to the server, because there is no backup-only key yet. A key that opens backups, kept on that same machine, exposes no live data that the machine could not already read, but it does expose the old copies in the vault to whoever takes that machine.
- `hostit backup run` trusts the instance checkout that deploy last verified. It does not check the commit's signature again before it reads who can open backups.

That is acceptable for watch lists, hobby trackers and podcasts. Revisit it before hosting photos, documents or anything more sensitive.

## Trust anchors

| Anchor | Where it lives | Changed by |
| --- | --- | --- |
| Signer list | `/etc/hostit/allowed_signers` on the server | A person, by hand, on the server. Never from a repo after first setup |
| Server age key | `/etc/hostit/age.key`, root only | Generated on the server. Never leaves it |
| Owner age key | The owner's password manager | The owner |
| Who can open backups | `backup/recipients.txt` in the instance repo. Public keys only, never the server's | A signed commit to the instance repo. It applies to sets made from then on |
| The keys that open backups | The owner's password manager, and for a key used with `--verify-key`, a file on the machine that pulls | The owner |
| GitHub host key | `/etc/hostit/known_hosts`, from this repo | A signed commit to this repo |
| Docker apt key fingerprint | `bootstrap/bootstrap.sh` | A signed commit to this repo |
