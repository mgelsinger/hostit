# Backups: copies the server cannot read, pulled by a vault it cannot reach

Status: built, and tested off the server only. It has not run on a real server yet, and no real vault has pulled from one. `docs/STATUS.md` says what the tests cover and what they do not. The section "What was built, and what was not" near the end says where the code differs from the first design. `docs/runbook-backups.md` has the steps.

This is Phase 2. Phase 1.5 decided what there is to back up: one data folder per app, declared in `app.conf`. Until this phase, `hostit deploy` refused any app whose data was not marked disposable. This phase makes the copies, gets them off the server, proves they open, and only then lets such an app in.

The goal is that losing the server, or losing trust in it, costs at most one day of an app's data, and that this is true without anyone having to remember to check.

## What is backed up, and what is not

The backup set is the data folder of every app that keeps data that matters: an app whose `app.conf` sets `HOSTIT_APP_DATA` and does not set `HOSTIT_APP_DATA_DISPOSABLE="yes"`. On the server that is `/srv/hostit/data/NAME`, one folder per app, owned by the app's own user.

Nothing else is backed up, because everything else is rebuilt from somewhere else:

| Not in a backup | Where it comes from in a rebuild |
| --- | --- |
| The scripts, the edge stack, the app settings, the site files | The two repos, at signed commits |
| The images | The registry, by the digest a signed commit names |
| The secrets | The age files in the instance repo, opened with the owner's key and encrypted again for the new server |
| The server's own keys | A rebuilt server makes new ones. That is deliberate |
| Data marked disposable | Nowhere. That is what the mark means |
| Folders that a restore or a removal set aside, under `.replaced` and `.removed` | Nowhere. They are the owner's to keep or clear |

## The shape of it

```
server, every night    stop the app -> tar | age (public keys only) -> one file in a set -> start the app
home, every day        backup-pull.sh -> SSH over WireGuard -> hostit backup list, send, ack -> the vault
a restore              backup-restore.sh: age opens the file at home -> SSH -> hostit backup restore NAME
```

Three places hold a copy: the live folder, the newest sets on the server (four, as a rule), and the vault. Only the vault is a backup in the full sense. The sets on the server are a waiting room: they are on the same disk as the data.

## The vault pulls

The server has no route to the home network. Home devices dial in over WireGuard, and the firewall's fence keeps containers off that interface. Backups keep that shape: the server never connects out to the vault, holds no address for it and no key to it. A machine at home runs `home/backup-pull.sh`, which signs in the way the owner does, over WireGuard with the admin SSH key, and asks for what is new with three small commands:

```
sudo hostit backup list              the complete sets: SET acked|waiting FILES BYTES
sudo hostit backup send SET FILE     one file of a set, to standard output
sudo hostit backup ack SET [opened]  put on record that the vault holds SET
```

So someone who takes over the server finds nothing that leads to the vault, and cannot read, change or delete what is in it.

The pull does not trust the server either. Every name, list and manifest the server sends must pass a strict pattern before it is used, shown on screen or stored. When a command fails, up to three short lines of what ssh or the server wrote as an error are shown, cut down to printable ASCII. They go to the screen only, never into the vault's log or the report file. A list or a manifest longer than 64 KiB is not read. A file is read only as far as its manifest says it goes, plus one byte to notice one that runs on, and is then checked against the size and the SHA-256 hash in the manifest. A set arrives in `partial/` and enters `sets/` by one folder rename, so a set in the vault is whole or it is not there.

## Who can open a backup

Each archive is encrypted with [age](https://github.com/FiloSottile/age) to the public keys in `backup/recipients.txt` in the instance folder. Encrypting to a public key needs no secret, so the server holds none for this, and it cannot read a set it made a minute ago. age was already on the server for secrets. No new tool was added.

- Whoever holds the private half of a key that was listed when a set was made can open that set. Nobody else can.
- The file holds age public keys, comments and blank lines. Any other line means backups are not configured, and deploy refuses the commit with the line number.
- The server's own key may not be listed. `secrets/recipients.txt` lists it, so the two files are never copies of each other. A backup that the server's key opens would be readable by anyone who gets into the server, old sets included. `hostit backup run`, deploy and check 47 all refuse such a file.
- Changing the list changes who can open sets made from then on. Older sets stay as they were.

Which keys to list is the owner's choice, and `docs/runbook-backups.md` sets out the trade. In short: the owner's existing age key is already in the recovery kit but is not a key to leave lying on a machine, and a separate key kept on the machine that pulls lets that machine prove every night that each new set opens. Listing both gives the nightly proof and a key in the kit.

## Stop, copy, start

A folder copied while its app writes to it may hold a database caught mid-write. So for each app, in turn:

1. Ask Docker for the container's state. A running or restarting container is stopped with `docker stop -t 30 hostit-app-NAME`, after a marker is written to `stopped/NAME`. A container that is not running is left alone. If the marker cannot be written, the app is not stopped. If Docker gives no answer about the container, Docker is asked whether it answers at all: only a Docker that answers and knows no such container means there is nothing to stop. Otherwise the app is skipped, because it may be running.
2. Confirm it is stopped. If it is not, the app is skipped and started again.
3. `tar --numeric-owner --sparse` of the folder, piped into `age`, written beside its final name and renamed when both ended well.
4. Start the container again with `docker start`, and remove the marker when that command ended well. A container that does not read as stopped at that moment is restarted with `docker restart -t 30` instead. That is the case when the stop was cut short: Docker carries a stop through after the command that asked for it is gone, and until it is done the container reads as running. A plain start would do nothing and report success, and the container would exit a moment later and stay down. A restart waits for the stop and then starts the container for real.

After the last app, the run waits for each app it restarted to answer its health path, the same wait deploy uses.

Each app is down for as long as its own copy takes, once a night. For data in the tens or hundreds of megabytes that is seconds.

**An app is always started again.** The marker is written before the stop and removed only after the start. Whatever ends a run, the exit path starts every app that still has a marker, and it ignores further signals while it does, so a second Ctrl-C does not cut it short. If the server itself goes down mid-copy, `hostit-backup-recover.service` starts them at boot, because Docker does not bring back a container that was stopped on purpose. The next run and the next restore do the same recovery first, and check 47 fails while a marker exists. One app is left stopped on purpose: one whose data folder is missing, which only a restore cut short between its two moves leaves behind. Docker would make an empty folder for it. It keeps its marker, and every recovery names the folder that has to be put back.

**One app failing does not sink the set.** An app that cannot be stopped, has too little room for its copy, or whose copy fails is written into the manifest as `missed NAME`. The other apps are still copied. The run then ends with a failure, and the record of the run names the app and the reason.

**Room is tested per app,** just before that app is stopped: the size of its folder plus 1 GiB must be free. When it is not, the oldest sets on the server are removed until three are left, and the test is made again.

**One lock keeps a backup, a restore and a deploy apart.** Deploy takes it at the start of its apply phase and holds it to the end. `deploy --check` takes none. The nightly run waits up to 15 minutes for it (`hostit backup run --wait 900`). A run by hand, a restore and a deploy do not wait: they say that something else is running and change nothing. A run that never got the lock leaves no record, because it did not happen.

**The timer.** `hostit-backup.timer` runs the job every night at 08:00 UTC, with up to five minutes of random delay, and catches up after a boot if the server was off at that time. `HOSTIT_BACKUP_ONCALENDAR` in `instance.conf` changes the time. It is optional and is the only setting backups add. Bootstrap installs and enables the timer whether or not backups are configured. Until they are, the nightly run says so and does nothing.

## Sets, the manifest and the canary

A set is one run's worth of files, named after the second it started in UTC, such as `20261206T080003Z`. Every age that matters is worked out from those names and from file content, never from file times.

The server keeps its backup state under `/var/lib/hostit/backup`, readable by root alone:

| Path | Holds |
| --- | --- |
| `sets/SET/NAME.tar.gz.age` | One encrypted archive per app |
| `sets/SET/hostit-canary.tar.gz.age` | The canary, in every set |
| `sets/SET/manifest` | What the set holds. Written last, by rename |
| `acked/SET` | The vault holds SET: `TIME plain` or `TIME opened` |
| `since/NAME` | When deploy first saw NAME keep data that matters |
| `stopped/NAME` | NAME was stopped for a copy and must be started again |
| `last-run` | One line: `TIME ok SET` or `TIME failed SET-or-dash REASON` |
| `lock` | Held by a run, a restore and deploy's apply phase |

The manifest is plain text:

```
hostit-backup 1
set 20261206T080003Z
file hostit-canary.tar.gz.age 312 <sha256 of the encrypted file>
file notes.tar.gz.age 123456 <sha256 of the encrypted file>
missed wiki
end
```

A set is complete only when its manifest exists, ends with `end`, and every file it lists is there with the size it states. A set folder without a whole manifest is removed by the next recovery. The manifest is read strictly, on the server and at home alike: a line of any other kind, a file listed twice, a name that is not an app name plus `.tar.gz.age`, a manifest that names another set, or one without the canary, is refused.

**The hash proves the transfer, not the content.** It is written by the server that made the file. It shows that what reached the vault is what the server sent. It says nothing about whether the server sent the truth.

**The canary** is a tiny archive with one file that holds the name of its set, encrypted like the rest. It lets a set be opened as proof even when no app keeps data yet, which is how a new server shows that the whole path works before any data depends on it. No app can be named anything that starts with `hostit`, so the canary's name can never collide with an app's.

## The gate and the check

Two different things watch over this, on purpose.

**The gate** decides whether deploy accepts an app whose data matters. It asks for two things:

- backups are configured: `backup/recipients.txt` holds at least one key and nothing wrong, and
- at least one set has made the whole trip: copied on this server, pulled to the vault, and opened there with a key.

The vault says the second with `hostit backup ack SET opened`. `backup-pull.sh --verify-key FILE` sends that after every file of a new set, canary and apps, has decrypted and listed as an archive. `backup-restore.sh --check` sends it after opening one file by hand. A plain `ack` says only that the files arrived and matched their hashes, and does not open the gate. A marker is never taken back from `opened` to `plain`.

When the gate is shut, deploy names the half that is missing:

```
refused: notes: keeps data in /data and backups are not ready: no backup set has been pulled to the vault and opened there yet. Until they are, only data marked HOSTIT_APP_DATA_DISPOSABLE="yes" is allowed. See docs/runbook-backups.md
```

The gate is one opened set, once. It does not ask how old that set is. A vault that was off for a week should not stop the owner from deploying a fix.

**Freshness is a check.** `server/47-backups` runs with the other server checks, at the end of every deploy and whenever the owner runs `hostit verify --on-server`. It skips when backups are not configured and no app keeps data that matters. Otherwise it fails when any of these is true:

| It fails when | Why this limit |
| --- | --- |
| The recipients file is there but wrong: a line that is not a key, or the server's own key | Backups are off by mistake |
| Backups are not configured while an app keeps data that matters | The data has no copy |
| The timer is not enabled or not active | Nothing would run tonight |
| An app still has a `stopped` marker | An app is down because of a backup |
| The backup state folder is not mode 700 owned by root | It holds every app's data, even if encrypted |
| `last-run` says failed | It names the reason |
| There is no complete set yet | Says to run `sudo hostit backup run`, then pull |
| The newest complete set is older than 30 hours | A day, plus six hours of slack for a slow night |
| An app with data that matters, whose folder exists, is not in the newest set | Unless its `since` marker is newer than that set: a new app is excused until the first set made after deploy first saw it |
| The vault has acknowledged no set, or the newest set it acknowledged is older than 54 hours | 30 hours plus one more day, counted from when that set was made. That is room for one missed pull when the daily pull runs within six hours of the nightly run. A pull later in the day leaves none: after one missed pull the check then fails for some hours, until the next pull |
| No set has ever been opened with a key | A backup nobody has opened is a guess |

When it passes it prints one line: the newest set, how many apps are in it, and how old the newest set in the vault is.

So a deploy on a day when the vault is behind is applied, and ends with check 47 failing until the vault catches up. Check `server/46-apps` keeps its own line for the gate.

**The pull reports too.** A check on the server is seen only when someone looks at the server. The pull runs every day on a machine the owner uses, so after pulling it asks `sudo hostit backup status --line` and ends with a failure and one plain sentence when the nightly run failed, the newest set on the server is older than 30 hours, or the vault does not hold the newest set. `--report FILE` writes that sentence, or `ok`, where the owner will see it. A run that ends before it has an outcome leaves `The backup pull did not finish. Run it by hand to see why.` there, never the `ok` of the day before.

## How long things are kept

**On the server: the newest four complete sets.** The number is fixed. Older sets are removed after a run that missed nothing, and when room is short, down to three. A run that missed an app removes none, so more than four pile up while runs fail, until the miss is fixed or room runs short. A prune for room keeps the three newest sets whatever they hold, so it can remove the last set on the server that holds an app the newer ones missed. The vault keeps its own. The newest set is never removed. Ack markers go with their sets, except the newest marker and the newest one that says `opened`, which the gate and the check read.

**In the vault: days and months.** The pull keeps every set of the newest N days that have a set (`--keep`, default 30) and the newest set of each of the newest M months that have one (`--keep-monthly`, default 12). Nothing is thinned out inside a kept day: a second set made on the same day never replaces the first. That matters on the day of a rebuild or a break-in, when a later set of the same day holds nothing, or holds the damage, and the earlier one is the last good copy. While the vault holds sets from fewer than N days, nothing is removed at all. Thinning runs only after a pull that left the server's newest set safely in the vault, and works from set names alone. The sets are read once, the list of what to keep is made from that reading, and only names from that reading are removed. If that list does not hold the newest set that was read, nothing is removed and the run ends with a failure. The pull prints each set it removes, and never touches a folder with any other kind of name.

Each set is a whole copy. There is no deduplication, so the vault needs about N plus M times the size of one night's archives, and more when days hold several sets.

**The pull accepts only newer sets, with real dates, and eight at most.** Let the floor be the newest set the vault holds when a run starts. A set is taken only if its name is a real date and time, later than the floor and not more than one hour ahead of the home machine's clock. Anything else is refused, counted and logged, and a set dated in the future or on a date that does not exist also fails the run. One pull takes in at most eight new sets, the newest first. The rest are refused and counted, and the run fails. An honest server holds four, and more only while its runs fail.

Without the floor a server could list dozens of made-up sets dated across the kept days and have the vault thin the real ones out. Without the date test it could do the same with days that never were: a name such as the 31st of November matches the pattern, sorts after the last real day of the month, and would count as a day of its own. With both, a server can add a day to the vault only when that day has come, so it can push out at most one day of history for each day that passes, and always the oldest. A set dated far ahead would otherwise become the floor and lock every honest set out after it.

## What a compromised server can and cannot do

Assume someone has root on the server.

They can:

- Read the live data of every app. That is what root on the server means, with or without backups.
- Spoil every set made after the break-in: copy garbage, copy changed data, write a manifest that says all is well. The hash proves the transfer, not the content.
- Stop making sets, delete the sets on the server, or write false ack markers. The server's own checks are then worth nothing, which is why the pull reports from home.
- Fill the vault's disk down to the 1 GiB the pull leaves free, with sets that claim any size, and add sets to the vault, eight a pull at most. They can add sets, but can never cause a set inside the kept days to be removed.

They cannot:

- Read the sets waiting on the server's disk. The server holds only public keys.
- Reach the vault, or read or change a set that is already in it, or have a set inside the kept days removed.
- Push good history out of the vault faster than a day per day, because of the acceptance rule above. What goes then is the oldest day, never a newer one.

So after a break-in the vault still holds every set from before it, for as long as retention keeps them, and a restore must name one of those with `--set`. The newest set may hold the damage.

Two things follow that are accepted and written into `docs/threat-model.md`:

- **Whoever can write to the vault decides what a restore puts back.** The files there are not signed. Anyone who has a listed public key can make an archive that decrypts. The archive check in the next section keeps such an archive inside the one app's data folder, so it can replace that app's data and nothing else on the server. Guard the vault's folder as you guard the data.
- **The machine that pulls holds admin access to the server.** It can already read every app's live data. A key that opens backups, kept on that same machine, therefore exposes no live data that was not exposed, but it does expose the old copies in the vault to whoever takes that machine.

## Restore, and its safety rules

`home/backup-restore.sh` picks a set in the vault, checks the file against the manifest once more, decrypts it at home, and sends the plain archive over SSH to `hostit backup restore NAME`. The key never reaches the server. Before anything is sent it prints the set it chose, with its date and size.

The server command treats the archive as untrusted, since decrypting proves nothing about who made it. In order:

1. Refuse up front, before touching anything: a name that is not an app with a data folder, an app with no container yet, a folder left by an earlier restore that did not finish, a missing live folder, too little free space, a lock that is held.
2. Read standard input into a file only root can read, through a limit of the free space less 1 GiB. An archive that hits the limit is refused.
3. List the archive and refuse it unless every entry is `NAME` or under `NAME/`, no part of any path is exactly `..` (a name like `a..b` is fine), the top entry is a real folder, every entry is a file, a folder, a symbolic link, a named pipe or a hard link to something under `NAME/`, and the unpacked size fits with 1 GiB to spare. Devices are refused. A pipe is let through because the nightly copy stores one as it finds it, and an app can make one in its own folder at any time: a backup that every check called good must be one the restore takes.
4. Unpack with `--no-same-owner` into a new folder of mode 700, and require that exactly one thing came out: a real folder named `NAME`.
5. Only now stop the app. Move the live folder to `.replaced/NAME-STAMP`, move the restored folder into place, back to back, hand it to the app's current user with `chown -R -h`, and close it to others. If the restore ends before the first move, nothing has changed and the app is started again. If it is cut short between the two moves, the app has no folder: it is left stopped and marked, the message says where both copies are, and no recovery starts it until a folder is back in place.
6. Start the app and wait for its health path.

Nothing is deleted except the temporary archive. The data from before stays under `/srv/hostit/data/.replaced` until the owner clears it by hand. If the app does not come back healthy on the restored data, the command prints where the old data is and the four commands that put it back.

`backup-restore.sh --check` changes nothing on the server. With an app name it decrypts that app's archive and counts what is in it. With no name it opens the canary and compares its content with the set name. Given `--server` as well, it then tells the server the set was opened.

## Rebuilding a server

A rebuilt server is a new machine with no ack markers, so its gate is shut. The order that follows from that:

1. Bootstrap, lockdown, `hostit edge up`, as in Phase 1.
2. `sudo hostit backup run`. No app has data yet, so the set holds only the canary.
3. Pull from home, with the proof that it opens. The gate is now open on this server.
4. `sudo hostit deploy`. The apps start, empty.
5. For each app, `backup-restore.sh --set SET NAME`, with the last set from before the loss.

`--set` matters here. Once the apps run empty, the next nightly set holds empty folders, and "the newest set that holds this app" would be that one.

The pull in step 3 brings the new server's first set into the vault and removes nothing that step 5 needs. Every set of a kept day stays, so the last set from before the loss is still there when the rebuild happens on the same day, and a daily pull that runs in the middle of a rebuild does no harm either.

## What was built, and what was not

| Piece | Where |
| --- | --- |
| `hostit backup`: run, recover, list, send, ack, status, restore | `stacks/backup/backup.sh` |
| The manifest, the archive check, the vault's retention rule, the lock, the stopped markers, pruning | `stacks/backup/lib.sh`, which the home scripts load too |
| The gate: `backups_configured` and `backups_ready`, and the health wait that deploy, run and restore share | `stacks/app/lib.sh` |
| The lock in deploy's apply phase, and the `since` markers | `stacks/app/deploy.sh` |
| The timer, the nightly unit and the unit that recovers at boot | `bootstrap/files/hostit-backup.timer`, `hostit-backup.service`, `hostit-backup-recover.service` |
| The check | `verify/checks/server/47-backups.sh` |
| The vault side | `home/backup-pull.sh` and `home/backup-restore.sh` |
| The steps | `docs/runbook-backups.md` |

Where the code differs from the first design:

- **One optional setting, not two.** The number of sets kept on the server is a constant, four. A setting nobody needs to change is one more thing to get wrong.
- **Apps are stopped and started with `docker stop` and `docker start`,** not through Compose. A backup must not remake a container. A container whose stop was cut short is brought back with `docker restart`.
- **One app failing does not end the run.** The first design stopped at the first failure and threw the set away.
- **Every set holds a canary,** so that an empty server can prove the path.
- **The gate asks for an opened set,** not just a pulled one.
- **The server's-own-key rule sits in `backups_configured`,** so every caller applies it. Keys reach age as `-r KEY` arguments after the pattern check, not as a file.
- **`send` and `ack` end with status 3 when the set is gone,** so the pull can tell a set that was pruned in the meantime from a failure.
- **Sets are pruned after a run that missed nothing, and when room is short.** A night that missed an app removes no set, so the last set that has the app stays on the server until room runs short. The prune for room keeps the three newest sets whatever they hold.
- **Vault retention counts days that have a set,** not sets, and keeps every set of a kept day. The pull takes in nothing older than what it holds, nothing named after a date that does not exist, and at most eight new sets a run.
- **A restore accepts a named pipe,** because the nightly copy stores one. The first design refused pipes along with devices.
- **`backup-restore.sh --check` works without `--server`.** It then says that the server was not told.

Not built:

- A snapshot command per app. Stop, copy, start is the only method.
- An SSH key that can only pull backups.
- Deduplication, or sending only what changed.

## Known limits

- **No deduplication.** Every night is a whole encrypted archive per app. Fine for tens or hundreds of megabytes per app, costly beyond that.
- **Stop, copy, start only.** Every app with data is down for the length of its copy, every night. An app that could snapshot itself while running still gets stopped.
- **The pull uses the admin device's access.** There is no backup-only key yet. A forced-command key needs bootstrap to manage `authorized_keys` in a new way.
- **`.replaced` and `.removed` are cleared by hand.** hostit never deletes a data folder. `hostit backup status` shows how much they hold.
- **`hostit backup run` trusts the instance checkout that deploy last verified.** It does not check the commit's signature again before reading the recipients and the app list.
- **A restore needs room for three copies for a moment:** the live folder, the archive and the unpacked folder, on the data disk.
- **The nightly unit is cut off after two hours.** The exit path and the recovery described above are what start the apps again, and the run counts as failed. No test runs that long.
- **The vault's free-space test is best effort.** A set is refused when it would leave less than 1 GiB free. On some network shares the free space cannot be read, and the pull then finds out by failing to write.
- **A pull takes the newest eight new sets and never comes back for the rest.** Sets older than the newest one the vault holds are refused from then on. This only matters when more than eight sets piled up on a server whose runs kept failing while the vault was away, and what is left behind are the oldest of them.
- **`backup-restore.sh` passes over a damaged set without a word** when it looks for the newest set that holds an app. A set whose file has the wrong size is not counted as a set. A file with the right size and the wrong hash is refused with a message.
- **Old sets keep their old readers.** Removing a key from the recipients does not close the sets already made.
