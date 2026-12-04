# Decisions

One dated line per decision, with the reason and the alternative that lost. Newest first.

| Date | Decision | Why | Alternative that lost |
| --- | --- | --- | --- |
| 2026-12-04 | App images are built by CI in each app's repo, and the server pulls them by the digest a signed commit names | Every image arrives the same way, the server gains no build tools, digest pinning holds for apps, and a rebuild is a pull. A pin command checks where an image came from before the owner signs. Details in `docs/apps.md` | Building on the server from signed source: the strongest link from signature to running code, but it makes the production server a build machine, leaves no digest to pin, and makes a rebuild slow |
| 2026-11-27 | The firewall also drops traffic to published container ports | Published ports bypass the input rules. This makes "no `ports:` lines" hold even after a mistake | Relying on the Compose rule and the check alone |
| 2026-11-27 | Secrets are plain age files, decrypted into `/run` by a unit that runs before Docker | age is in Ubuntu's signed apt repository. A token passed as an environment variable is written to disk in Docker's container config | SOPS with age: SOPS is not packaged for Ubuntu 24.04, so it would mean a root-run binary fetched from a release page |
| 2026-11-27 | The settings file is `instance.conf`, not `instance.env` | It holds no secrets, and tools and agent rules commonly treat `.env` files as secret and refuse to read them | `instance.env` |
| 2026-11-27 | The edge stack uses two networks: one with a way out for cloudflared, one internal for Caddy and the apps | Caddy and the apps need no internet access, so they get none | One shared network |
| 2026-11-27 | Lockdown waits for a typed confirmation after a new connection is proven, and removes the rules on its own otherwise | An open session survives any firewall change, so it proves nothing. A new connection does | Applying the rules and trusting the pre-flight checks |
| 2026-11-27 | Lockdown finds the session's source address by walking the process tree | sudo drops `SSH_CONNECTION`, and the login record is not reliable everywhere | Asking the owner to preserve the variable through sudo |
| 2026-11-27 | The firewall is one nftables table of its own, loaded by its own unit; the stock `nftables.service` is masked | The stock config begins with `flush ruleset`, which would wipe Docker's rules | ufw, or editing `/etc/nftables.conf` |
| 2026-11-27 | The server reboots for updates only in a weekly window, through its own timer | unattended-upgrades can reboot at a time of day but not on a chosen day | `Unattended-Upgrade::Automatic-Reboot` |
| 2026-11-27 | The outside check compares nameservers only for domains that must stay untouched | Address records behind a CDN change on their own and would fail the check falsely | Comparing address records as well |
| 2026-11-27 | The WireGuard private key stays out of `wg0.conf` and is loaded by `PostUp` | The rendered config then holds no secret and can be compared and rewritten safely | A `PrivateKey` line in the config |
| 2026-11-27 | The admin user has passwordless sudo | The account has no password, SSH is key-only and reachable only through WireGuard | A sudo password to manage and store |
| 2026-11-27 | The server pulls with read-only deploy keys and checks out only signed commits | Nothing outside holds a key to the server, and a stolen GitHub login cannot ship code | A CI job that connects in to deploy |
| 2026-11-27 | Plain WireGuard for the private side | No account and no outside service | Tailscale |
| 2026-11-27 | Cloudflare Tunnel and Access for the public side | No open web ports, and login happens before traffic reaches the server | Caddy with its own certificates and a self-hosted login |
| 2026-11-29 | One public page at the bare domain, static files only, served by its own read-only container | Guests need something to see without an account, and the wildcard Access application still covers every other name | Making an app public, or a second Access policy that bypasses login for chosen names |
