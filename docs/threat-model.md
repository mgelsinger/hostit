# Threat model

"As safe as possible" means the controls below, sized to these threats and no further. If a threat is not in the table, hostit does not claim to stop it.

## What is defended

| Threat | Control | Checked by |
| --- | --- | --- |
| Internet scanners and bots | No open TCP ports. Login happens at Cloudflare before traffic reaches the server | `outside/10-open-ports`, `outside/40-access-guards-hello` |
| A hostname added without a login in front | A wildcard Access application that admits only the owner, created before the tunnel carries anything | `outside/50-access-guards-unknown-hosts` |
| A stolen GitHub login | The server checks out only commits signed by a key that never sits at GitHub | `server/70-signed-checkouts` |
| A compromised app container | No published ports, no Docker socket, non-root, read-only root, no capabilities, memory and process limits | `server/40-containers` |
| A compromised container reaching admin devices or the backup vault | The firewall drops anything routed into or out of the WireGuard interface | `server/50-container-fence` |
| A port published by mistake | The firewall drops traffic to published container ports as well | `server/30-firewall` |
| Password guessing on SSH | SSH is not reachable from the internet at all, and accepts keys only | `outside/20-ssh-public-closed`, `server/20-sshd-settings` |
| A compromised server reaching the home network | Home devices dial out to the server. The server has no route to the home LAN | Design, plus the fence |
| A lost or dead server | Two scripts rebuild it. Phase 2 adds backups and a timed restore | Rebuild proof in the runbook |
| A secret leaking from a repo | Secrets are age-encrypted in the instance repo and decrypted only into memory on the server | `server/90-key-permissions` |

## What is accepted, not defended

- Cloudflare can read family traffic, and a Cloudflare outage takes the apps offline.
- The hosting provider can read the server's disk and memory.
- A family member whose email account is taken over exposes their own data on the platform. Remove them from the access list and revoke their sessions.
- Anyone with root on the server can read the decrypted secrets and the server's own age key.
- The owner's signing key is the root of trust. If it is stolen, the thief can deploy. Keep it on a hardware key when you can.

That is acceptable for watch lists, hobby trackers and podcasts. Revisit it before hosting photos, documents or anything more sensitive.

## Trust anchors

| Anchor | Where it lives | Changed by |
| --- | --- | --- |
| Signer list | `/etc/hostit/allowed_signers` on the server | A person, by hand, on the server. Never from a repo after first setup |
| Server age key | `/etc/hostit/age.key`, root only | Generated on the server. Never leaves it |
| Owner age key | The owner's password manager | The owner |
| GitHub host key | `/etc/hostit/known_hosts`, from this repo | A signed commit to this repo |
| Docker apt key fingerprint | `bootstrap/bootstrap.sh` | A signed commit to this repo |
