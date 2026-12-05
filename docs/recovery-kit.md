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
- [ ] **The age identity that opens backups, and where the vault is.** The identity is the private half of a key listed in `backup/recipients.txt`. Write down the vault's address and how to sign in to the machine or share it is on. Add a copy of `docs/runbook-backups.md`.

### The key that opens backups

`backup/recipients.txt` in the instance repo says which keys can open a backup. It may hold your existing age key, a separate key, or both:

- **Your existing age key.** It is already the first item of this kit, so there is nothing new to keep. It should not sit on a disk, so no machine can use it to prove each night that the new set opens.
- **A separate key,** kept as a file on the machine that pulls. That machine can then open every new set every night. The file has no passphrase, so whoever takes that machine and can read the vault can read the old backups.
- **Both.** The nightly proof, and a key in the kit that still opens everything when the machine that pulls is lost.

At least one listed key must be in this kit. If you use a separate key alone, put a copy of its file here. A vault with no key that opens it is noise. `docs/runbook-backups.md` goes through the choice.

The server's own age key is never on that list, and is never in this kit.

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

`backup/recipients.txt` does not change. It never listed the server, so the sets in the vault open with the same keys as before. The rebuilt server has a new SSH host key as well, which your own machine asks about at the first connection.

The apps' data comes back from the vault, in the order "Rebuilding an empty server" in `docs/runbook-backups.md` gives. The order matters: a new server accepts an app with data only after one of its own backup sets has been pulled and opened.

## Check the kit

A kit you have never used is a guess. The rebuild proof at the end of the runbook is the test: do it once using only the kit and the repos, and write down how long it took.

For backups the test is the drill in `docs/runbook-backups.md`, done with the key from this kit and not with the one on the machine that pulls:

1. `backup-restore.sh --check NAME` opens an app's backup from the vault and counts what is in it. It changes nothing.
2. One real restore of one app.
3. Write down how long the two took.

Do it once after the first app with data is live, and again whenever the keys or the vault change.
