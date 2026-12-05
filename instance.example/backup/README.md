# Backups

`recipients.txt` says who can open the backups of the apps' data: one age public key per line. The server encrypts every backup to these keys and cannot read the result. Nothing in this folder is a secret, and nothing here ever may be.

- Only age public keys, comments and blank lines. Any other line turns backups off, and `hostit deploy` refuses the commit.
- Never the server's own key. Do not copy `secrets/recipients.txt` here: that file lists the server.
- Keep the private half of at least one listed key in your recovery kit.
- A change applies to backups made from then on. Backups already made keep the readers they had.

While the file is missing, or lists no key, backups are off, and `hostit deploy` refuses any app whose data is not marked disposable.

The backups themselves are never in this repo. They are made on the server and pulled into a vault at home. `docs/runbook-backups.md` in the product repo has every step, and `docs/backups.md` explains the choices.
