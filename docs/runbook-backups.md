# Runbook: backups

How the apps' data gets from the server into a vault at home, how to prove a backup opens, and how to put data back. Read `docs/backups.md` first for why it works this way.

Steps marked (you) happen on your own machine, in the instance folder or in a clone of the product repo. The rest happen on the server, over the tunnel.

Addresses in examples: `admin@10.77.0.1` is how you reach the server over WireGuard, `notes` is an app, `//nas.example.test/backups/hostit` is the vault on a network share, and `20261206T080003Z` is a backup set. Sets are named after the second they were started, in UTC.

On Windows, run the scripts under `home/` in Git Bash, with paths written as `/d/...` or `D:/...`, and a share written with forward slashes. A bare `bash` in PowerShell starts WSL. Your machine needs `age`, the same one you use for secrets.

Also on Windows, in each Git Bash window, run this line before the first command that names `--server`:

```sh
export HOSTIT_SSH=C:/Windows/System32/OpenSSH/ssh.exe
```

The scripts reach the server with the program `HOSTIT_SSH` names, and never ask for a passphrase. Without the line they use the ssh inside Git Bash, which does not use the Windows ssh-agent, so with your admin key in that agent every pull, check and restore fails at its first step. The line lasts for that one window. Put it in `~/.bashrc` to have it in every Git Bash window.

## What you will end up with

- On the server, a timer that makes one encrypted set every night at 08:00 UTC and keeps the newest four, or more while a run keeps failing.
- At home, a vault folder that a daily job fills by pulling over WireGuard.
- A key that opens the backups, in your recovery kit.
- A server check, `47-backups`, that fails when any of this stops working, and a pull that tells you the same at home.

## First setup, on a server that is already running

Do these in order. Each step says what you will see if you run ahead.

### 1. Get the backup command and the timer onto the server

The command and the timer arrive with the product repo. Run bootstrap twice: the first run fetches the new commit, the second installs the `hostit` command that knows about backups, and the timer.

```sh
sudo hostit bootstrap --skip-upgrade
sudo hostit bootstrap --skip-upgrade
sudo hostit backup status
```

Success: the second run prints `change: enable the nightly backup timer`, and status begins with `backups       not configured: the instance has no backup/recipients.txt`.

What you see when a step was missed:

| You see | It means |
| --- | --- |
| `sudo hostit backup status` prints the usage text, with no `backup` line in it | The second bootstrap has not run. The old command is still installed |
| Check `80-nothing-left-to-change` fails with `bootstrap would change: ...`, in a verify or at the end of a deploy | The same. A deploy fetched the new commit, and bootstrap has not installed what came with it |
| The first bootstrap ended well but nothing changed on the second | Its fetch failed. Look for `the product repo is now at` in its output, and run it again |

From now on the timer runs every night. Until step 3 it says `backups are not configured` and does nothing.

### 2. Choose who can open backups (you)

Backups are encrypted to the age public keys in `backup/recipients.txt` in your instance folder. Whoever holds the private half of a listed key can open them. Nobody else can, the server included. There are three sensible lists:

| List | You get | You give up |
| --- | --- | --- |
| Your existing age key, the one that reads the instance secrets | Nothing new to keep safe. The key is already in your recovery kit | That key does not belong on a disk, so no machine can prove each night that the new set opens. You prove it by hand with `backup-restore.sh --check`, when you remember |
| A separate key, kept as a file on the machine that pulls | The pull opens every file of every new set, every night, and tells the server so | That file sits on that machine with no passphrase. Whoever takes the machine and can read the vault can read every old backup. The same machine already has admin access to the server, so no live data is newly exposed, but old copies are |
| Both | The nightly proof, and a second key that opens everything if the machine that pulls is lost | Two keys can open your backups, so two things to protect |

All three work. Whatever you choose, **at least one listed key must be in your recovery kit.** A backup with no key is noise.

To make a separate key:

```sh
age-keygen -o hostit-vault-key.txt
```

It prints the public key. With age 1.4 or newer, add `-pq=false`, as for your first key: the server's age cannot use the newer kind of key, and hostit accepts only keys that are `age1` followed by 58 letters and digits. Put a copy of the file in your password manager. Keep the file itself on the machine that pulls, outside the vault and outside every repo.

To read the public half of a key you already have: `age-keygen -y path/to/key.txt`.

### 3. Commit the list (you), then make the first set

Copy `instance.example/backup/recipients.txt` from the product repo to `backup/recipients.txt` in your instance folder and put your public keys in it, one per line:

```
# owner, in the recovery kit
age1...
# the machine that pulls
age1...
```

Do not copy `secrets/recipients.txt`. That file lists the server's own key, and hostit refuses a backup list that does.

```sh
git add backup/recipients.txt
git commit -S -m "Backups: who can open them"
git push
```

On the server:

```sh
sudo hostit deploy
sudo hostit backup run
```

The deploy fetches the commit. It ends with `deploy finished with problems`, and that is expected this once: check `47-backups` says `there is no complete backup set yet. Run: sudo hostit backup run, then pull from home`.

Success for the run: `backup set 20261206T101500Z is complete: 0 app(s)` and a size. No app keeps data yet, so the set holds only the canary, a tiny file that exists to be opened as proof.

### 4. Make the vault (you)

The vault is a folder. Put it somewhere that is not the machine's only disk: a share on a NAS, or a second disk. It holds only encrypted files, so a second copy somewhere else is a plain file copy.

Make the folder, then turn it into a vault:

```sh
/path/to/hostit/home/backup-pull.sh --vault //nas.example.test/backups/hostit --init
```

Success: `//nas.example.test/backups/hostit is ready to hold backups`. The folder now holds `sets/`, `partial/` and a marker file named `hostit-vault`. Every later run refuses a folder without the marker, which is how a share that is not connected gets noticed instead of quietly filled in somewhere else.

### 5. The first pull, and the proof (you)

With WireGuard connected. If you made a separate key:

```sh
/path/to/hostit/home/backup-pull.sh --server admin@10.77.0.1 \
  --vault //nas.example.test/backups/hostit --verify-key /path/to/hostit-vault-key.txt
```

Success:

```
[hostit] pulled 20261206T101500Z: 1 file(s), 312 bytes
[hostit] told the server that the vault holds 20261206T101500Z and opened it
[hostit] ok: the vault holds 20261206T101500Z and the server reports no trouble
```

If you listed only your own key, pull without `--verify-key`, then open the canary by hand. Take the key file out of your password manager for this, and remove it again afterwards:

```sh
/path/to/hostit/home/backup-pull.sh --server admin@10.77.0.1 --vault //nas.example.test/backups/hostit
/path/to/hostit/home/backup-restore.sh --server admin@10.77.0.1 \
  --vault //nas.example.test/backups/hostit --key /path/to/your-age-key.txt --check
```

Success: `it opens: the canary of set 20261206T101500Z decrypts with that key and names its set`, then `told the server that set 20261206T101500Z was opened with a key`.

If you listed both keys, do both: the pull with `--verify-key`, and one `--check` with the key from your kit. A key you have never opened a backup with is a guess.

### 6. See the checks pass

```sh
sudo hostit verify --on-server
```

Success: `0 failed`, with these two lines among the rest:

```
PASS  47-backups                   the newest set, 20261206T101500Z, holds 0 app(s); the vault holds 20261206T101500Z, 0 hour(s) old
PASS  80-nothing-left-to-change    a second run of bootstrap and lockdown would change nothing
```

What `47-backups` says when a step above was missed:

| It says | Do |
| --- | --- |
| `the vault has not said it holds any set. Pull from home with backup-pull.sh` | Step 5 |
| `no backup has been opened with a key yet. At home run: backup-restore.sh --check` | The pull ran without `--verify-key`. Run the `--check` in step 5, with `--server` |
| `the nightly backup timer is not enabled. Run: sudo hostit bootstrap --skip-upgrade` | Step 1 |

### 7. Only now, apps with data

From here on `hostit deploy` accepts an app that sets `HOSTIT_APP_DATA` without `HOSTIT_APP_DATA_DISPOSABLE="yes"`. An app you marked disposable only because backups did not exist yet can be changed to `"no"` in one signed commit.

A commit that adds such an app before step 5 is done is refused, and nothing changes:

```
refused: notes: keeps data in /data and backups are not ready: no backup set has been pulled to the vault and opened there yet. Until they are, only data marked HOSTIT_APP_DATA_DISPOSABLE="yes" is allowed. See docs/runbook-backups.md
```

A new app is in the backup from the next nightly set on, and the check excuses it until then. To have a copy the same day, run `sudo hostit backup run` after the deploy and pull.

### 8. Put the key and the vault in the recovery kit (you)

`docs/recovery-kit.md` has the line. Write down which key opens the backups and where the vault is.

## The nightly pull (you)

The server makes a set at 08:00 UTC. Pull once a day, between one and six hours after that. With the pull in that window, the server check allows one missed pull and fails on the second. A pull later in the day works too, but leaves no room for a missed one: the check fails 54 hours after the newest set in the vault was made, which is then some hours before the pull that follows a missed one. If no time in that window suits you, move the nightly run with `HOSTIT_BACKUP_ONCALENDAR` (see "Afterwards") so that your pull falls within six hours of it.

The pull is also what tells you when something is wrong: it ends with a failure and one sentence when it could not pull, when the server's own nightly run failed, or when the newest set on the server is more than 30 hours old.

### On Windows, with Task Scheduler

The job runs Git Bash with no window, in your own signed-in session, so it can use the keys in the Windows ssh-agent and your access to the share. It runs only while you are signed in.

Before you schedule anything:

- The Windows ssh-agent must hold your admin key. In PowerShell, `ssh-add -l` lists it. The pull never asks for a passphrase.
- The pull must use the ssh that comes with Windows. The one inside Git Bash does not use the Windows ssh-agent. `HOSTIT_SSH` chooses the program, as at the top of this page. The script below sets it for the job.
- Name the vault by its full network path, not by a drive letter. A mapped drive may not be connected when a scheduled job starts.
- The server's host key must be on record. The pull never accepts a new host key, so a run of the pull cannot put it there. If this account has never connected to the server, connect once by hand with `ssh admin@10.77.0.1` and accept the key.
- Then run the pull once by hand in Git Bash, exactly as the job will, to see it work:

  ```sh
  export HOSTIT_SSH=C:/Windows/System32/OpenSSH/ssh.exe
  /d/src/hostit/home/backup-pull.sh --server admin@10.77.0.1 \
    --vault //nas.example.test/backups/hostit --verify-key C:/Users/you/hostit/vault-key.txt
  ```

Save this as `C:\Users\you\hostit\hostit-pull.ps1` and set the first six values. Leave `$key` empty if you do not use `--verify-key`.

```powershell
# hostit-pull.ps1: pull the backup sets into the vault, and say so when that fails.
$bash   = 'C:\Program Files\Git\bin\bash.exe'
$hostit = 'D:/src/hostit'                        # your clone of the product repo
$server = 'admin@10.77.0.1'
$vault  = '//nas.example.test/backups/hostit'    # the share, with forward slashes
$key    = 'C:/Users/you/hostit/vault-key.txt'    # '' if you do not use --verify-key
$state  = "$env:LOCALAPPDATA\hostit"             # the report and the last output go here

# The ssh that comes with Windows, so the keys in the Windows ssh-agent work.
$env:HOSTIT_SSH = 'C:/Windows/System32/OpenSSH/ssh.exe'

New-Item -ItemType Directory -Force $state | Out-Null
$report = "$state\last-pull.txt"
Remove-Item $report -ErrorAction SilentlyContinue

$pull = @("$hostit/home/backup-pull.sh", '--server', $server, '--vault', $vault, '--report', $report)
if ($key) { $pull += @('--verify-key', $key) }
$out = & $bash @pull 2>&1 | ForEach-Object { "$_" }
$code = $LASTEXITCODE
$out | Set-Content "$state\last-pull.log"

if ($code -ne 0) {
    $why = 'The backup pull did not start.'
    if (Test-Path $report) { $why = Get-Content $report -TotalCount 1 }
    # A box on the screen. It closes by itself after 20 hours, so that
    # tomorrow's pull is not held up by a box nobody clicked.
    (New-Object -ComObject WScript.Shell).Popup("$why`n`nMore in $state\last-pull.log", 72000, 'hostit backups', 4144) | Out-Null
}
exit $code
```

Then register the job, once, in PowerShell. No administrator window is needed. Set `-At` to your local time for a moment between one and six hours after the nightly run, which is 09:00 to 14:00 UTC unless you moved it. The `12:00` below is a placeholder.

```powershell
$action    = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -WindowStyle Hidden -ExecutionPolicy RemoteSigned -File "C:\Users\you\hostit\hostit-pull.ps1"'
$trigger   = New-ScheduledTaskTrigger -Daily -At '12:00'
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited
$settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 23)
Register-ScheduledTask -TaskName 'hostit backup pull' -Action $action -Trigger $trigger -Principal $principal -Settings $settings
```

What the settings do: `-LogonType Interactive` runs the job in your session and only while you are signed in. `-StartWhenAvailable` runs a missed pull as soon as the machine is next on. `-WindowStyle Hidden` hides the window, though one may flash for a moment as the job starts.

Try it, both ways:

```powershell
Start-ScheduledTask -TaskName 'hostit backup pull'
Get-Content "$env:LOCALAPPDATA\hostit\last-pull.log"
```

Give it a minute before you read the log. Success: its last line says `ok: the vault holds ... and the server reports no trouble`, and `last-pull.txt` beside it says `ok`. Then disconnect WireGuard and start the job again. Once ssh has given up, which can take a minute, a box must appear that begins `Backups need a look: the list of backup sets could not be fetched from the server`. If no box appears, the job cannot tell you anything, so fix that before you rely on it.

### On Linux, with cron

`crontab -e`, with the time in the machine's local time, between one and six hours after the nightly run:

```
30 10 * * * /home/you/src/hostit/home/backup-pull.sh --server admin@10.77.0.1 --vault /mnt/vault/hostit --verify-key /home/you/.config/hostit/vault-key.txt --report /home/you/hostit-backups.txt >/dev/null 2>&1 || echo "hostit backups need a look: see /home/you/hostit-backups.txt"
```

cron mails the line after `||` to you when the machine has local mail set up. Where it has not, replace the `echo` with something that reaches you. A cron job does not see your ssh-agent: give the admin key to an agent that keeps running and set `SSH_AUTH_SOCK` to its socket at the top of the crontab, or the pull fails with `the list of backup sets could not be fetched from the server`.

The report file never keeps the `ok` of the day before. A pull that ends before it has an outcome leaves `The backup pull did not finish. Run it by hand to see why.` in it.

### What is in the vault

```
hostit-vault                 the marker
sets/SET/manifest            what the set holds: one line per file, with size and hash
sets/SET/NAME.tar.gz.age     one encrypted archive per app, and hostit-canary.tar.gz.age
pull.log                     one line per thing every pull did
last-pull                    the last run: TIME, ok or failed, the newest set held
```

By default the pull keeps every set of the last 30 days that have one, and the newest set of each of the last 12 months that have one. `--keep N` and `--keep-monthly M` change that. A second set made on the same day never replaces the first: both stay until that day is no longer among the N. Until the vault holds sets from more than N different days it removes nothing. It names each set it removes.

One pull takes in at most eight new sets, the newest first. The server holds four, and more only while its runs fail, so this limit is met only after the vault was away through a row of failed runs, or by a server that is not to be trusted.

## Reading `hostit backup status`

```sh
sudo hostit backup status
```

```
backups       configured, 2 key(s) can open them
last run      20261206T080214Z ok 20261206T080003Z
next run      Mon 2026-12-07 08:03:41 UTC
newest set    20261206T080003Z (2026-12-06 08:00:03 UTC), 123768 bytes
                holds   hostit-canary
                holds   notes
sets here     4
in the vault  20261206T080003Z is the newest set it holds, 3 hour(s) old
opened        20261206T080003Z is the newest set a key was tried on
set aside     1.1G in /srv/hostit/data/.replaced. Clear it by hand when you are sure
```

| Line | Read it as |
| --- | --- |
| `backups` | `configured`, or `not configured` with the reason, or `NOT WORKING` when the recipients file is there but wrong |
| `last run` | When the last run ended, `ok` or `failed`, and its set. After `failed` comes the reason, such as `missed wiki (the copy failed)` |
| `next run` | When the timer fires next |
| `newest set` | The newest complete set and what is in it. `MISSED  wiki` means wiki should have been in it and is not |
| `sets here` | Complete sets on the server. Four after a run that missed nothing. A run that missed an app removes none, so more pile up until the miss is fixed. When room is short the oldest go, until three are left, and that can remove the last set here that holds an app the newer ones missed. The vault keeps its own |
| `in the vault` | The newest set your pull has confirmed. If this is more than a day behind `newest set`, look at the pull at home |
| `opened` | The newest set that was opened with a key at home |
| `STOPPED` | An app was stopped for a copy and not started again. Run `sudo hostit backup recover` |
| `set aside` | Old data that a restore or a removal kept. See "Clearing old data" below |

`sudo hostit backup list` prints one line per set, oldest first: the set, `acked` or `waiting`, the number of files and the bytes.

## Restoring an app (you)

A restore replaces the app's whole data folder with the copy from a set. What the app wrote since that set is no longer live, but it is not deleted: the folder from before is kept on the server.

```sh
/path/to/hostit/home/backup-restore.sh --server admin@10.77.0.1 \
  --vault //nas.example.test/backups/hostit --key /path/to/key.txt notes
```

It uses the newest set that holds the app. To choose another, add `--set 20261204T080011Z`. The sets are the folder names under `sets/` in the vault, and `manifest` in each says what it holds and how large.

If the key file is protected by a passphrase, age asks for it.

Success:

```
[hostit] using set 20261206T080003Z, made 2026-12-06 08:00:03 UTC: notes.tar.gz.age, 123456 bytes
[hostit] sending the backup of notes to admin@10.77.0.1. The server checks it before it changes anything
[hostit] change: /srv/hostit/data/notes now holds the restored data (214 entries)
[hostit] the data from before is kept at /srv/hostit/data/.replaced/notes-20261206T153012Z. hostit never deletes it: clear it by hand when you are sure
[hostit] notes is healthy on the restored data
[hostit] the server restored notes from set 20261206T080003Z
```

The app is stopped only for the swap, after every check on the archive has passed. A refusal before that says `Nothing was changed`.

If the app does not answer on the restored data, the server prints four commands that put the old folder back. Use them, or look at `sudo hostit app logs notes` first.

**After a break-in, or damage you found late, always use `--set`** with the last set from before the trouble. The newest set may hold the damage.

## The restore drill (you)

A backup you have never restored is a guess. Do this once after the first app with data is live, and again after any change to the keys or the vault.

1. Start a timer.
2. Make a fresh set and pull it, so the drill costs no data: `sudo hostit backup run` on the server, then the pull at home.
3. Prove the app's archive opens, with the key from your recovery kit, not the one on the machine that pulls:

   ```sh
   /path/to/hostit/home/backup-restore.sh --vault //nas.example.test/backups/hostit \
     --key /path/to/key-from-the-kit.txt --check notes
   ```

   Success: `it opens: the backup of notes in set ... holds ... entries`.
4. Restore it for real, with the command in the section above.
5. Open the app and look at something you know should be there.
6. Stop the timer.

Write the elapsed time here: ______

Then clear the folder the drill left under `.replaced`, as described below.

## Rebuilding an empty server (you, and the server)

The server is gone, or you no longer trust it. The vault and the two repos are what you have. The order matters, because a new server accepts an app with data only after it has seen one of its own sets pulled and opened.

Before you start, find the set to restore from and write its name down: the last one from before the loss. In the vault, the folder names under `sets/` are the times, and each `manifest` lists the apps with their sizes.

The pulls in steps 4 and 7 add the new server's sets to the vault and remove nothing you need. Every set of the last 30 days stays, also when the new server's first set is made on the same day as the one you wrote down. The daily pull job can stay on while you work.

1. Rebuild the server as in step 15 of `docs/runbook-phase-1.md`: bootstrap, WireGuard, lockdown, the changes in `docs/recovery-kit.md`, then `sudo hostit edge up`.
2. Connect once by hand with `ssh admin@10.77.0.1`. The server has a new host key. Remove the old one when ssh tells you to, and accept the new one as you did at the first install. The pull never does that for you.
3. On the server: `sudo hostit backup run`. Success: `is complete: 0 app(s)`. The set holds only the canary.
4. At home: pull, with the proof that it opens, exactly as in step 5 of the first setup.
5. On the server: `sudo hostit deploy`. The apps start with empty data folders. If deploy says `backups are not ready`, step 4 is not done.
6. At home, for each app that keeps data:

   ```sh
   /path/to/hostit/home/backup-restore.sh --server admin@10.77.0.1 \
     --vault //nas.example.test/backups/hostit --key /path/to/key.txt \
     --set 20261205T080007Z notes
   ```

7. On the server: `sudo hostit backup run`, pull at home, then `sudo hostit verify --on-server`. Success: `0 failed`.

Always give `--set` here. Once the apps run empty, the next nightly set holds empty folders, and without `--set` the restore would pick that one.

A restore before step 5 is refused: `notes has no container on this server yet. Nothing was changed.` The message repeats this order.

Write the elapsed time here: ______

## Clearing old data by hand

hostit never deletes a data folder. A restore moves the folder it replaced to `/srv/hostit/data/.replaced/NAME-TIME`, and removing an app moves its folder to `/srv/hostit/data/.removed/NAME-TIME`. They are not backed up, and they take room that the nightly copy needs. `sudo hostit backup status` shows how much.

Look first, then remove one folder at a time, by its full name:

```sh
sudo ls -l /srv/hostit/data/.replaced /srv/hostit/data/.removed
sudo du -sh /srv/hostit/data/.replaced/notes-20261206T153012Z
sudo rm -rf /srv/hostit/data/.replaced/notes-20261206T153012Z
```

Keep a replaced folder until you have used the app on the restored data and found nothing missing. Keep a removed app's folder until you are sure nobody wants it back.

## Afterwards

| To | Do |
| --- | --- |
| Make a set now | `sudo hostit backup run`. Each app with data is stopped for the length of its copy |
| See what the server holds | `sudo hostit backup status`, `sudo hostit backup list` |
| See what the vault holds | The folders under `sets/`, the file `last-pull`, and the end of `pull.log` |
| Prove a set opens | `backup-restore.sh --vault ... --key ... --check notes`, or with no app name for the canary |
| Change who can open backups | Edit `backup/recipients.txt`, commit, sign, push, `sudo hostit deploy`. It applies to sets made from then on. Sets already made keep the readers they had |
| Change when the nightly run starts | Set `HOSTIT_BACKUP_ONCALENDAR` in `instance.conf`, commit, sign, push, then `sudo hostit deploy` to fetch it and `sudo hostit bootstrap --skip-upgrade` to rewrite the timer. The deploy ends with check 80 failing until bootstrap has run. Move the pull at home to match |
| Keep more or fewer sets at home | `--keep` and `--keep-monthly` on the pull. The number on the server is not a setting: four after a run that missed nothing, more while runs fail |
| Start an app that a backup left stopped | `sudo hostit backup recover`. It also runs at every boot |

## If something goes wrong

On the server:

| Message | What to do |
| --- | --- |
| `refused: NAME: keeps data in ... and backups are not ready: ...` | The words after `not ready:` name the half that is missing. No recipients file or no key in it: step 3. `no backup set has been pulled to the vault and opened there yet`: step 5 |
| `refused: backups: backup/recipients.txt line N is not an age public key` | A typing mistake, a key of the newer kind, or an SSH key. Only `age1...` keys, comments and blank lines. Deploy refuses the commit whatever the apps hold |
| `refused: backups: backup/recipients.txt line N is this server's own key ...` | Take that line out. It usually arrives by copying `secrets/recipients.txt` |
| `a backup or restore is running, try again in a minute. Nothing was changed` | From deploy. Wait and run it again |
| `a deploy, a restore or another backup is running. Nothing was done` | From `backup run`. The same |
| `backups are not configured: ... Nothing to do` | From `backup run`. The instance has no usable recipients file yet. If you pushed one, the server has not fetched it: `sudo hostit deploy` |
| `Docker does not answer` | Nothing was stopped or copied. `sudo systemctl status docker` |
| `the canary could not be encrypted. Look at backup/recipients.txt` | age refused a key in the list |
| `backup set SET is missing: NAME (not enough free space)` | The other apps were copied. Clear old data as described above, or get a larger disk. The folder's size plus 1 GiB must be free |
| `backup set SET is missing: NAME (it could not be stopped)` or `(the copy failed)` | `sudo hostit app logs NAME`, then `sudo hostit backup run` again |
| `backup set SET is missing: NAME (its app.conf does not load)` | The instance holds an `app.conf` that deploy would refuse. Fix it in the instance repo |
| `NAME after its backup: no answer on /healthz` | The set is good. The app did not come back. `sudo hostit app logs NAME` |
| `47-backups`: `the newest backup set, SET, is older than 30 hours` | The nightly run did not happen. `systemctl status hostit-backup.timer hostit-backup.service` |
| `47-backups`: `the last backup run failed: ...` | The reason follows. Fix it and run `sudo hostit backup run` |
| `47-backups`: `NAME keeps data that matters and is not in the newest backup set` | The last run missed it. `sudo hostit backup status` says why |
| `47-backups`: `the newest set the vault says it holds, SET, is older than 54 hours. Look at the pull at home` | The newest set in the vault was made more than 54 hours ago. With a pull that runs within six hours of the nightly run, two pulls in a row did not happen or failed. With a pull later in the day, one missed pull is enough. Read `pull.log` in the vault |
| `47-backups`: `NAME was stopped for a backup or a restore and is still marked as stopped` | `sudo hostit backup recover` |
| `refused: entry N is outside NAME/ or has a .. in its path. Nothing was changed` | From a restore. The archive is not a backup of that app's folder. Check the set and the app name |
| `refused: entry N is not a file, a folder, a link or a pipe (a device, for example). Nothing was changed` | From a restore. The archive holds something no app can put in its folder, so it is not a backup that hostit made. Find out where it came from |
| `an earlier restore of NAME did not finish and left ...` | Look at the folder it names and at `.replaced`, move or remove the leftover by hand, and restore again |
| `the restore of NAME stopped before the old folder was moved. Nothing was changed` | The restore failed just before the swap, for the reason printed above that line. The app runs on the data from before. Run the restore again |
| `the restore of NAME was cut short between two moves ...` | The app has no data folder and is left stopped. The message names where the old data and the restored copy are. Move the one you want to the app's folder, then `sudo hostit backup recover`. Remove what is left of the `.restore-NAME-...` folder before the next restore. The old data can go back as it is. The restored copy still belongs to root: before you move that one, hand it to the app's user with `sudo chown -R -h UID:GID`, the two numbers in `HOSTIT_APP_USER`, and close it with `sudo chmod 700`. The simple way is to move the old data back and run the restore again |
| `NAME was stopped for a backup or a restore and was not started: its data folder ... is missing ...` | From `recover`, a backup run, a restore or the unit that runs at boot, after a restore that was cut short between its two moves. Starting the app would have Docker make an empty folder. Put a folder back as in the row above, then `sudo hostit backup recover` |
| `the archive is larger than the free space allows` | Clear old data as described above |

At home:

| Message | What to do |
| --- | --- |
| `... is not a hostit vault: the marker file hostit-vault is not there. Is the share connected?` | Connect the share. For a new vault, `--init` |
| `another pull is running, or one was cut short less than 12 hours ago ...` | If none is running, remove the folder `pull.lock` in the vault. After 12 hours the next pull takes it over by itself |
| `failed: the server did not give its list of sets` | WireGuard is not connected, the agent does not hold the key, the host key is new, or on Windows `HOSTIT_SSH` is not set in this Git Bash window (see the top of this page). The lines after it are what ssh said. Try `ssh admin@10.77.0.1` by hand. On Windows, a bare `ssh` typed in Git Bash is the other ssh program and may work by asking for the passphrase, which proves nothing about the pull: try `$HOSTIT_SSH admin@10.77.0.1` |
| `refused N set(s) dated more than an hour ahead of this machine's clock` | Check this machine's clock first. If it is right, the server's is wrong, or the server is not to be trusted |
| `refused N set(s) named after a date that does not exist` | The server listed a set under a date such as the 31st of November. No honest server does. The run fails. Do not trust the server until you know why |
| `refused N set(s): one pull takes in the newest 8 new sets and no more` | More than eight sets were new to the vault. The newest eight came home and the run fails. A server holds that many only after a row of failed runs, with the vault away all the while. If that is not what happened, ask why the server lists so many |
| `refused N set(s) dated before the newest one the vault holds` | The server offered sets older than the newest one in the vault, and the vault never takes those. The usual cause is harmless: on an earlier pull a newer set came through and an older one did not. It is then counted every day until the server drops it. A large number means the server is offering history the vault never saw. Ask why |
| `refused SET: a file in it does not open with the key given` | The key given to `--verify-key` is not in `backup/recipients.txt`, or was added after that set was made |
| `refused SET: NAME.tar.gz.age does not match the hash in its manifest` | The transfer was damaged, or the server changed the file. The next pull tries again |
| `refused SET: it does not fit in the vault with 1 GiB left free` | The vault is nearly full, or the server claims a set far larger than it should be. Compare the size with earlier sets in `pull.log`. A smaller `--keep` does not help here: the pull thins out old sets only after it has taken in the server's newest set. Make room by hand: free space on the vault's disk, or move the oldest folders out of `sets/` to another disk. The oldest are safe to move: the pull takes in nothing older than the newest set the vault holds, so it does not fetch them again. Then pull again |
| `failed SET: it could not be moved into sets/` | The set arrived whole, but the vault refused the last rename, as a share does while another program holds a file of the set open. The server was not told. If it was the newest set, the run fails and the next pull fetches it again. An older one is left behind and shows up in the row about sets dated before the newest one the vault holds |
| `removed nothing: the list of sets to keep did not hold the newest set in the vault` | The vault could not be read in full while old sets were being thinned out, so nothing was removed and the run fails. If it happens twice, look at the share |
| `The backup pull did not finish. Run it by hand to see why.` in the report file | The pull ended before it had an outcome: a key file that is not there, a share that dropped, a full disk. Run the same command by hand and read what it says |
| `failed SET: sets/SET is in the vault already but is not whole. Move it away by hand` | A folder of that name is in `sets/` with a file missing or cut short. Move it out of `sets/` and pull again |
| `Backups need a look: the last backup run on the server failed.` | `sudo hostit backup status` on the server gives the reason |
| `Backups need a look: the newest backup set on the server is older than 30 hours.` | The timer did not run. See the server table |
| `no set in the vault holds a backup of NAME` | The app is newer than every set, or the name is mistyped |
| `NAME.tar.gz.age in set SET does not match the hash in its manifest. The copy in the vault is damaged: use another set with --set` | Do that, and find out what damaged the vault |
| `the backup of NAME in set SET did not open with that key` | That key was not in the list when the set was made. Try the other key, or an older or newer set |
| `the check passed, but the server could not be told. Run this again when it can be reached` | The backup opens. Connect WireGuard and run the same command again, so the server knows. On Windows, check first that `HOSTIT_SSH` is set in this Git Bash window |
