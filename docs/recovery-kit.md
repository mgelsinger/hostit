# Recovery kit

One offline bundle holds everything a rebuild needs. Keep it in your password manager, and keep a second copy on a disk that stays unplugged.

If the server vanished tonight, this kit plus the two repos is what gets you back. Anything not listed here is rebuilt by the scripts.

## What goes in

- [ ] **Your age key file.** It decrypts every secret in the instance repo. Without it, the secrets are gone and each one has to be issued again.
- [ ] **Your WireGuard configs** for each device, or at least each device's private key.
- [ ] **Your SSH admin key**, private half, with its passphrase.
- [ ] **Your commit-signing key**: the public key, and a note of where the private key lives (a hardware key, or a file and its passphrase).
- [ ] **Recovery codes** for the hosting provider, Cloudflare and GitHub.
- [ ] **A copy of `docs/runbook-phase-1.md`**, so the steps are readable with no server and no internet.

From Phase 2 the kit also holds the backup repository password.

## What does not go in

- The server's own keys (its age key, WireGuard key and deploy keys). A rebuild makes new ones. That is deliberate: a rebuilt server is a new machine and old keys should stop working.
- The tunnel token. It is stored encrypted in the instance repo, and Cloudflare can issue a new one.

## After a rebuild, three things change

A rebuilt server prints new public values. Each needs one edit on your side:

| New value | Where it goes |
| --- | --- |
| WireGuard server public key | Each device's WireGuard config |
| Server age public key | `secrets/recipients.txt` in the instance repo, then re-encrypt each secret |
| Two deploy keys | Each repo's deploy keys on GitHub. Delete the old ones |

## Check the kit

A kit you have never used is a guess. The rebuild proof at the end of the runbook is the test: do it once using only the kit and the repos, and write down how long it took.
