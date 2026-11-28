# Secrets

Every file in this folder that ends in `.age` is encrypted with [age](https://github.com/FiloSottile/age). Nothing here is readable without one of the private keys behind `recipients.txt`. It is safe to commit.

The server decrypts the files listed in `manifest.conf` into `/run/hostit/secrets`, which is memory only. A decrypted secret never touches the server's disk.

## Add or replace a secret

Never put the secret on a command line, where it lands in shell history. Take it from the clipboard, or type it into age directly.

From the clipboard, in PowerShell on Windows:

```powershell
Get-Clipboard | age -R secrets\recipients.txt -o secrets\edge\tunnel-token.age
```

From the clipboard, on Linux with Wayland:

```sh
wl-paste | age -R secrets/recipients.txt -o secrets/edge/tunnel-token.age
```

Typed in (paste, press Enter, then Ctrl-D on Linux or Ctrl-Z and Enter on Windows):

```sh
age -R secrets/recipients.txt -o secrets/edge/tunnel-token.age
```

Then commit, sign and push. On the server, `sudo hostit bootstrap --skip-upgrade` fetches the commit and `sudo hostit edge up` puts the new secret to use.

## Check that you can read one

```sh
age -d -i path/to/your-age-key.txt secrets/edge/tunnel-token.age
```

Do this somewhere nobody is looking over your shoulder. It prints the secret.

## When the list of recipients changes

A rebuilt server has a new age key. Put its public key in `recipients.txt`, remove the old one, and encrypt each secret again. Old copies in Git history stay readable by the old key, so if a key was stolen rather than lost, also replace the secrets themselves.
