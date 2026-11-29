# Phase 1 runbook: a locked box that says hello

Follow this from top to bottom. Each step says what to do and what success looks like. Steps marked **(you)** cannot be scripted: they are accounts, dashboards and keys that only you should touch.

Words used here:

- **the product repo**: this repo, `hostit`
- **the instance repo**: your private repo with the `instance/` folder
- **your PC**: the machine you administer from
- **the server**: the VPS

Addresses in examples: `203.0.113.10` stands for the server's public address, `10.77.0.1` for its WireGuard address, `admin` for your admin user, `example.test` for your domain.

Expect about three hours of hands-on time, plus waiting for the nameserver change.

## Before you start

On your PC you need:

| Tool | For | Get it |
| --- | --- | --- |
| git and an SSH client | Everything | Already there on Linux. On Windows, Git for Windows and the built-in OpenSSH client |
| WireGuard | The private link | <https://www.wireguard.com/install/> |
| age | Encrypting the tunnel token | Linux: `sudo apt install age`. Windows: `winget install --id FiloSottile.age --exact` |
| nmap, curl, dig | The outside checks | Linux or WSL: `sudo apt install nmap curl dnsutils` |

The outside checks are a bash script. Run them from Linux or from WSL on Windows.

## 1. Record the baseline (you)

This saves the nameservers of the domains this work must not touch, so the last step can prove they are unchanged. Do it before anything else.

`HOSTIT_UNTOUCHED_DOMAINS` in `instance/instance.conf` lists the domains. From a clone of the product repo:

```sh
verify/verify.sh --record-baseline /path/to/instance-repo/instance/instance.conf
```

Success: one `.ns` file per domain appears in `instance/baseline/`. Commit it later with the rest.

## 2. Lock down the accounts (you)

- Turn on the strongest two-factor option at your hosting provider, at Cloudflare and at GitHub. The hosting panel is root access to the server.
- Save each account's recovery codes for the recovery kit.
- Turn on the registrar lock for your domain.

## 3. Move the domain's nameservers to Cloudflare (you)

Add the domain to Cloudflare and change its nameservers at your registrar. Cloudflare's guide: <https://developers.cloudflare.com/dns/zone-setups/full-setup/setup/>

Do this early. The change can take up to a day to spread, and everything from step 12 on waits for it.

Only this one domain moves. Do not touch any other domain's records.

Success: Cloudflare shows the domain as active.

## 4. Make your keys (you)

All of these are made on your own devices. The private halves never leave them.

**An SSH key to log in with:**

```sh
ssh-keygen -t ed25519 -C "hostit admin" -f ~/.ssh/hostit_admin
```

**An SSH key to sign commits with.** Give it a passphrase. A hardware key is better if you have one.

```sh
ssh-keygen -t ed25519 -C "hostit signing" -f ~/.ssh/hostit_signing
git config --global gpg.format ssh
git config --global user.signingkey ~/.ssh/hostit_signing.pub
git config --global commit.gpgsign true
```

GitHub's guide to signing: <https://docs.github.com/en/authentication/managing-commit-signature-verification/telling-git-about-your-signing-key>

**A WireGuard key pair on each device** you will administer from, for example your PC and your phone. Create a new, empty tunnel in the WireGuard app on each. The app makes the key pair and shows you the public key. Leave the tunnel unfinished for now.

**An age key** for reading secrets:

```sh
age-keygen -o hostit-owner-age.txt
```

It prints the public key. Put the file in your password manager, then delete it from the disk.

## 5. Sign and merge the work (you)

The server runs only commits signed by your key. A merge button on GitHub signs with GitHub's key, not yours, so merge on your PC instead. For each of the two repos:

```sh
git fetch origin
git checkout main
git merge --no-ff origin/BRANCH-TO-MERGE
git log --show-signature -1     # your key should be named here
git push origin main
```

Read what you are merging first. Your signature is what tells the server to trust it.

## 6. Fill in the instance settings (you)

In the instance repo, edit `instance/instance.conf`. It holds no secrets. Fill in:

- `HOSTIT_VPS_PUBLIC_IP`: from the hosting panel
- `HOSTIT_ADMIN_USER`: the admin account to create, not `root`
- `HOSTIT_ADMIN_SSH_PUBKEY`: the contents of `~/.ssh/hostit_admin.pub`
- `HOSTIT_SIGNING_PUBKEY`: the contents of `~/.ssh/hostit_signing.pub`
- `HOSTIT_WG_PEERS`: one `name,address,public-key` entry per device, separated by spaces

Edit `instance/secrets/recipients.txt` and add your age public key. The server's key is added in step 9.

Commit and push. The commit is signed because of step 4.

## 7. Reinstall the server (you)

In the hosting panel:

1. Reinstall Ubuntu 24.04 LTS, so the server starts clean.
2. Open the panel's VNC console and log in as root there. This console is the way back in if anything in this runbook locks you out. Know that it works before you need it.

## 8. Run bootstrap, first pass

Copy the bootstrap folder and your settings to the server, then run it. From your PC, inside your clone of the product repo:

```sh
scp -r bootstrap root@203.0.113.10:/root/hostit-bootstrap
scp /path/to/instance-repo/instance/instance.conf root@203.0.113.10:/root/instance.conf
ssh root@203.0.113.10
```

On the server:

```sh
bash /root/hostit-bootstrap/bootstrap.sh /root/instance.conf
```

It takes a few minutes. Success looks like this at the end:

- `bootstrap finished: N change(s) made`
- a block of public values: the WireGuard server public key, the endpoint, the server age public key
- two deploy keys, with a note that the repos are not cloned yet

Keep that output. Then, **before closing the root session**, open a second terminal and confirm the admin login works:

```sh
ssh -i ~/.ssh/hostit_admin admin@203.0.113.10
```

Root and password logins over SSH are off from this point. If the admin login fails, fix it from the root session you still have open, or from the VNC console.

## 9. Let the server read the two repos (you)

1. On GitHub, add each printed deploy key to its repo as a deploy key **without** write access. Guide: <https://docs.github.com/en/authentication/connecting-to-github-with-ssh/managing-deploy-keys>
2. In the instance repo, add the server's age public key to `instance/secrets/recipients.txt`. Commit and push.
3. On the server, as the admin user, run bootstrap again:

```sh
sudo bash /root/hostit-bootstrap/bootstrap.sh /root/instance.conf
```

Success: two lines saying each repo `is now at ... (signature verified)`.

If it says a commit was refused, the newest commit on `main` is not signed by your key. Go back to step 5.

From now on the server uses its own verified copies. The folder in `/root` is no longer needed:

```sh
sudo hostit bootstrap --check
```

Success: `check finished: 0 change(s) needed`.

## 10. Connect WireGuard (you)

Finish the tunnel on each device with the values bootstrap printed. For the first device:

```ini
[Interface]
PrivateKey = (already filled in by the app)
Address = 10.77.0.2/32

[Peer]
PublicKey = (the WireGuard server public key)
Endpoint = 203.0.113.10:51820
AllowedIPs = 10.77.0.0/24
PersistentKeepalive = 25
```

Each device uses its own address from `HOSTIT_WG_PEERS`. Activate the tunnel, then:

```sh
ssh -i ~/.ssh/hostit_admin admin@10.77.0.1
```

Success: you are logged in through the tunnel. Try it from the phone as well if you set one up.

## 11. Lock the firewall

Over the tunnel session from step 10:

```sh
sudo hostit lockdown
```

It applies the rules, then waits. As it tells you: open **another** terminal, connect with `ssh admin@10.77.0.1` again, and only if that works, go back and type `KEEP`.

If you do not confirm within three minutes, the rules are removed on their own and nothing is permanent. That is the safety net, not an error.

Then, in the hosting panel's firewall **(you)**: allow UDP on your WireGuard port inbound, and drop all other inbound traffic. This is a second layer in front of the server's own firewall.

Success: `lockdown finished`, and `ssh admin@203.0.113.10` on the public address no longer connects.

## 12. Cloudflare: the login, then the tunnel (you)

Order matters. The login goes in first, so no hostname is ever public.

1. **Turn on one-time PIN login.** Guide: <https://developers.cloudflare.com/cloudflare-one/identity/one-time-pin/>
2. **Create the default-deny Access application.** A self-hosted application for the hostname `*.example.test`, with one Allow policy that admits only your own email address. Guides: <https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/self-hosted-public-app/> and, for the wildcard, <https://developers.cloudflare.com/cloudflare-one/access-controls/policies/app-paths/>
3. **Create the tunnel.** A remotely-managed tunnel with one public hostname: `*.example.test`, service `http://caddy:80`. Do not run the install command the dashboard offers. Copy only the token from it. Guide: <https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/get-started/create-remote-tunnel/>
4. **Add the wildcard DNS record.** A proxied CNAME named `*` that points at `TUNNEL-ID.cfargotunnel.com`. Guide: <https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/routing-to-tunnel/dns/>
5. **The public page, if your instance has `caddy/sites/site.caddy`.** Add a second public hostname to the tunnel: the bare domain `example.test`, service `http://caddy:80`, and a proxied CNAME named `@` to the same `TUNNEL-ID.cfargotunnel.com`. The wildcard Access application does not cover the bare domain, so this one name is public. That is the point: it serves static files from the instance's `site/` folder and nothing else. Do not add `www` or any other name outside the wildcard.
6. **Encrypt the token into the instance repo.** With the token on your clipboard, in the instance folder:

   PowerShell on Windows:

   ```powershell
   Get-Clipboard | age -R secrets\recipients.txt -o secrets\edge\tunnel-token.age
   ```

   Linux with Wayland:

   ```sh
   wl-paste | age -R secrets/recipients.txt -o secrets/edge/tunnel-token.age
   ```

   Then clear the clipboard, commit and push.

The token is a credential. Do not paste it into a file, a terminal command, a chat or an issue.

## 13. Start the edge

On the server, over the tunnel:

```sh
sudo hostit bootstrap --skip-upgrade    # fetches the commit with the token
sudo hostit edge up
```

Success: four containers, all `healthy`: cloudflared, caddy, hello and site. For cloudflared, healthy means it holds a live connection to Cloudflare.

If cloudflared does not turn healthy, `sudo hostit edge logs cloudflared` shows why. A wrong or stale token is the usual cause.

## 14. Verify

On the server:

```sh
sudo hostit verify --on-server
```

On your PC (Linux or WSL), with WireGuard connected, from a clone of the product repo:

```sh
verify/verify.sh --from-outside /path/to/instance-repo/instance/instance.conf
```

The full port scan takes several minutes. `--quick` is for a fast look, not for the gate.

Then three checks only a person can do:

- [ ] Open `https://hello.example.test` in a private browser window. You get the Access login. Enter your email, receive a code, and the hello page appears.
- [ ] Try the login with an email address that is not on the list. No code arrives.
- [ ] If you have a public page: open `https://example.test` in the same private window. It appears with no login.
- [ ] Log in on the panel's VNC console once more. It still works.

Success: both verify runs end with `0 failed`, and all three boxes are ticked.

## 15. Rebuild proof

This proves the scripts are the whole truth about the server, and tells you how long a real recovery takes. Start a timer.

1. Reinstall Ubuntu 24.04 LTS from the hosting panel.
2. Repeat steps 8 to 11 and steps 13 and 14.
3. A rebuilt server has new keys, so three things on your side change. `docs/recovery-kit.md` lists them: the WireGuard server public key in each device's tunnel, the server's age key in `recipients.txt` (then encrypt the token again), and the two deploy keys on GitHub.

Write the elapsed time here: ______

## 16. Start the recovery kit (you)

Work through `docs/recovery-kit.md`.

## Phase 1 is done when

- [ ] `verify --from-outside` and `verify --on-server` both end with `0 failed`
- [ ] Signing in with the emailed code shows the hello page
- [ ] An address off the list receives no code
- [ ] The VNC console login works
- [ ] The rebuild proof passed, and its time is written above
- [ ] The recovery kit exists

## If something goes wrong

| Symptom | What to do |
| --- | --- |
| Locked out of SSH | VNC console, log in as root. To remove the firewall: `nft delete table inet hostit && systemctl disable hostit-firewall.service` |
| bootstrap stops with an error | Read the last `ERROR` line. Fix the cause and run it again. It is safe to rerun |
| `settings: ...` errors | A value in `instance.conf` is missing or malformed. The message names it |
| A repo commit was refused | The newest commit on `main` is not signed by the key in the server's signer list. Merge and sign on your PC (step 5) |
| `hostit: the product checkout is not on a signed commit` | Same cause. Nothing runs from an unsigned checkout, by design |
| WireGuard connects but SSH does not | Wait half a minute after a server reboot for the tunnel to shake hands again, then retry |
| The hello page is reachable without a login | Stop the edge at once with `sudo hostit edge down`, then fix the Access application (step 12) |
