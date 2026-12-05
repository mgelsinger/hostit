#!/usr/bin/env bash
# hostit backup: copies of the apps' data folders, kept until the vault at
# home has pulled them.
#
# Usage: hostit backup run [--wait SECONDS]
#        hostit backup status [--line]
#        hostit backup list
#        hostit backup send SET FILE
#        hostit backup ack SET [opened]
#        hostit backup restore NAME < NAME.tar.gz
#        hostit backup recover
#
#   run      make a new set: stop each app whose data matters, copy its data
#            folder into an archive only the keys in backup/recipients.txt can
#            open, start it again. The timer runs this every night. --wait
#            waits that long when a deploy or a restore is in the way
#   status   what is configured, the last run, the newest set and what the
#            vault holds. --line prints one line for the home script
#   list     the complete sets, oldest first: SET acked|waiting FILES BYTES
#   send     write one file of a set to standard output. The home script
#            pulls sets with this. FILE is "manifest" or NAME.tar.gz.age
#   ack      record that the vault holds SET. "opened" adds that a file of
#            it was opened there with a key, which is what lets apps keep
#            data
#   restore  replace an app's data folder with the plain archive on standard
#            input. The folder from before is kept, never deleted
#   recover  start any app that an interrupted run or restore left stopped.
#            Runs at boot
#
# The server only ever holds public keys for this. It cannot read a set it
# made, and it never connects to the vault: the vault pulls. To get a set
# home and to restore one, use home/backup-pull.sh and home/backup-restore.sh.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../bootstrap/lib/common.sh
. "$HERE/../../bootstrap/lib/common.sh"
# shellcheck source=../app/lib.sh
. "$HERE/../app/lib.sh"
# shellcheck source=../backup/lib.sh
. "$HERE/lib.sh"

BACKUP="$HOSTIT_STATE_DIR/backup"

usage() {
	sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//' >&2
}

# A bad argument ends with status 2, before any path is built from it.
bad_arg() {
	printf '[hostit] ERROR: %s\n' "$*" >&2
	exit 2
}

load_instance() {
	load_conf "$HOSTIT_INSTANCE_DIR/instance.conf"
	set_paths
}

# last_run_field N: the Nth word of the last-run line, or nothing.
last_run_field() {
	local -a w=()
	read -r -a w 2>/dev/null <"$BACKUP/last-run" || true
	printf '%s' "${w[$(($1 - 1))]:-}"
}

# newest_ack [opened]: prints the newest set the vault has acknowledged, or
# the newest it has opened.
newest_ack() {
	local f kind newest=""
	for f in "$BACKUP"/acked/*; do
		valid_backup_set "${f##*/}" || continue
		kind=""
		read -r _ kind 2>/dev/null <"$f" || true
		if [ -z "${1:-}" ] || [ "$kind" = opened ]; then
			newest="${f##*/}"
		fi
	done
	printf '%s' "$newest"
}

# ---- run ---------------------------------------------------------------------

RUN_SET=""
RUN_DIR=""
RUN_TMP=""
RUN_RECORDED=0
RUN_REASON="the run stopped early"
AGE_ARGS=()

# run_record RESULT SET-or-dash [REASON]: the one line the check and the home
# script read. Written by rename.
run_record() {
	printf '%s %s %s%s\n' "$(backup_now)" "$1" "$2" "${3:+ $3}" >"$BACKUP/last-run.part"
	mv "$BACKUP/last-run.part" "$BACKUP/last-run"
	RUN_RECORDED=1
}

# run_fail REASON: ends the run. The exit trap does the rest.
run_fail() {
	RUN_REASON="$1"
	die "$1"
}

# Whatever ends the run, every app it stopped is started again, a set without
# a manifest is removed, and the outcome is on record. The set goes first, so
# that a full disk has room for the record. A second signal must not cut this
# short, so from here on signals are ignored.
run_exit() {
	local rc=$? f
	trap '' INT TERM HUP
	trap - EXIT
	[ -z "$RUN_TMP" ] || rm -rf "$RUN_TMP"
	for f in "$BACKUP"/stopped/*; do
		[ -e "$f" ] || continue
		backup_start_app "${f##*/}" || warn "${f##*/} could not be started again. Run: sudo hostit backup recover"
	done
	if [ -n "$RUN_DIR" ] && [ -d "$RUN_DIR" ] && [ ! -f "$RUN_DIR/manifest" ]; then
		rm -rf "$RUN_DIR"
	fi
	if [ "$RUN_RECORDED" -eq 0 ]; then
		run_record failed "${RUN_SET:--}" "$RUN_REASON" || true
	fi
	exit "$rc"
}

# run_copy ROOT NAME: the folder ROOT/NAME as an encrypted archive in the set.
# The archive gets its final name only when tar and age both ended well.
run_copy() {
	local out="$RUN_DIR/$2.tar.gz.age"
	if tar --numeric-owner --sparse -C "$1" -czf - "$2" | age "${AGE_ARGS[@]}" -o "$out.part"; then
		mv "$out.part" "$out"
	else
		rm -f "$out.part"
		return 1
	fi
}

# run_has_room NAME: true when the disk can take a copy of the app's folder
# and still have the margin left. The folder's own size is the measure: the
# archive is smaller. When space is short, the oldest sets go first.
run_has_room() {
	local need free
	need=$(($(dir_kb "$HOSTIT_DATA_ROOT/$1") + BACKUP_MARGIN_KB))
	free="$(free_kb "$BACKUP")"
	[[ "$free" =~ ^[0-9]+$ ]] || return 1
	[ "$free" -lt "$need" ] || return 0
	backup_prune "$((BACKUP_KEEP > 1 ? BACKUP_KEEP - 1 : 1))"
	free="$(free_kb "$BACKUP")"
	[ "$free" -ge "$need" ]
}

cmd_run() {
	local wait=0 name key state rc=0
	local -a keys=() missed=() why=() restarted=()
	while [ "$#" -gt 0 ]; do
		case "$1" in
		--wait)
			[[ "${2:-}" =~ ^[0-9]{1,5}$ ]] || bad_arg "--wait needs a number of seconds"
			wait="$2"
			shift
			;;
		*) bad_arg "unknown option for run: $1" ;;
		esac
		shift
	done
	load_instance
	backup_dirs
	# A run that never got the lock leaves no record: it did not happen.
	backup_lock "$wait" || die "a deploy, a restore or another backup is running. Nothing was done"

	if ! backups_configured "$HOSTIT_INSTANCE_DIR"; then
		if [ "$BACKUPS_BROKEN" -eq 1 ]; then
			run_record failed - "$BACKUPS_WHY"
			die "refused: $BACKUPS_WHY"
		fi
		info "backups are not configured: $BACKUPS_WHY. Nothing to do"
		exit 0
	fi

	trap run_exit EXIT
	trap 'exit 130' INT
	trap 'exit 143' TERM

	# Without Docker nothing is known about what runs, and a folder copied
	# under a running app is not a backup.
	docker info >/dev/null 2>&1 || run_fail "Docker does not answer"
	backup_recover || true

	RUN_SET="$(backup_now)"
	[ ! -e "$BACKUP/sets/$RUN_SET" ] || run_fail "a set named $RUN_SET exists already. Run again"
	RUN_DIR="$BACKUP/sets/$RUN_SET"
	install -d -m 700 "$RUN_DIR"
	# Only the keys that passed the pattern reach age, each as an argument.
	mapfile -t keys < <(backup_recipients "$HOSTIT_INSTANCE_DIR")
	for key in "${keys[@]}"; do
		AGE_ARGS+=(-r "$key")
	done

	RUN_TMP="$(mktemp -d)"
	install -d -m 700 "$RUN_TMP/$BACKUP_CANARY"
	printf '%s\n' "$RUN_SET" >"$RUN_TMP/$BACKUP_CANARY/set"
	run_copy "$RUN_TMP" "$BACKUP_CANARY" || run_fail "the canary could not be encrypted. Look at backup/recipients.txt"
	rm -rf "$RUN_TMP"
	RUN_TMP=""

	backup_apps "$HOSTIT_INSTANCE_DIR"
	for name in "${BACKUP_UNREADABLE[@]}"; do
		if [ -d "$HOSTIT_DATA_ROOT/$name" ]; then
			missed+=("$name")
			why+=("$name (its app.conf does not load)")
		fi
	done
	# One app that cannot be copied does not cost the others their backup.
	for name in "${BACKUP_KEEPERS[@]}"; do
		[ -d "$HOSTIT_DATA_ROOT/$name" ] || continue
		if ! run_has_room "$name"; then
			missed+=("$name")
			why+=("$name (not enough free space)")
			warn "$name: not enough free space for a copy of its data"
			continue
		fi
		if ! backup_stop_app "$name"; then
			missed+=("$name")
			why+=("$name (it could not be stopped)")
			warn "$name: could not be stopped, so its data was not copied"
			backup_start_app "$name" || true
			continue
		fi
		[ ! -e "$BACKUP/stopped/$name" ] || restarted+=("$name")
		if run_copy "$HOSTIT_DATA_ROOT" "$name"; then
			info "copied $name"
		else
			missed+=("$name")
			why+=("$name (the copy failed)")
			warn "$name: the copy of its data failed"
		fi
		backup_start_app "$name" || [ "$?" -eq 2 ] ||
			warn "$name could not be started again. It stays marked, and the next run or 'hostit backup recover' tries again"
	done

	backup_manifest_write "$RUN_DIR" "$RUN_SET" "${missed[@]}"
	backup_manifest_check "$RUN_DIR/manifest" "$RUN_SET" || run_fail "the manifest of $RUN_SET did not come out whole"
	if [ "${#missed[@]}" -eq 0 ]; then
		run_record ok "$RUN_SET"
		info "backup set $RUN_SET is complete: $((${#MANIFEST_FILES[@]} - 1)) app(s), $MANIFEST_BYTES bytes"
		backup_prune "$BACKUP_KEEP"
	else
		key="$(printf '%s, ' "${why[@]}")"
		run_record failed "$RUN_SET" "missed ${key%, }"
		warn "backup set $RUN_SET is missing: ${key%, }"
		rc=1
	fi

	# The set stands whatever the apps do next. An app that does not come
	# back is its own problem, and the apps check reports it too.
	for name in "${restarted[@]}"; do
		app_parse "$HOSTIT_INSTANCE_DIR/apps/$name/app.conf" || continue
		app_defaults
		if ! state="$(app_wait_healthy "$name")"; then
			warn "$name after its backup: $state"
			rc=1
		fi
	done
	app_reset
	exit "$rc"
}

# ---- recover -----------------------------------------------------------------

cmd_recover() {
	[ "$#" -eq 0 ] || bad_arg "recover takes no arguments"
	backup_dirs
	backup_lock 0 || die "a deploy, a restore or a backup is running. A backup and a restore do this recovery themselves"
	docker info >/dev/null 2>&1 || die "Docker does not answer, so nothing could be started"
	backup_recover || die "an app is still stopped (see above)"
	info "no app is left stopped, and no unfinished set is left"
}

# ---- list, send, ack ---------------------------------------------------------
# list, send and status --line write only their answer to standard output.
# Anything said to a person goes to standard error.

cmd_list() {
	local s
	[ "$#" -eq 0 ] || bad_arg "list takes no arguments"
	backup_sets "$BACKUP/sets" | while IFS= read -r s; do
		backup_manifest_check "$BACKUP/sets/$s/manifest" "$s" || continue
		if [ -e "$BACKUP/acked/$s" ]; then
			printf '%s acked %s %s\n' "$s" "${#MANIFEST_FILES[@]}" "$MANIFEST_BYTES"
		else
			printf '%s waiting %s %s\n' "$s" "${#MANIFEST_FILES[@]}" "$MANIFEST_BYTES"
		fi
	done
}

# Status 3 from send and ack means the set is not there, which is what the
# home script sees when a set was pruned between its list and its request.
cmd_send() {
	local set="${1:-}" file="${2:-}"
	[ "$#" -eq 2 ] || bad_arg "usage: hostit backup send SET FILE"
	valid_backup_set "$set" || bad_arg "that is not the name of a set"
	if [ "$file" != manifest ] && ! valid_backup_file "$file"; then
		bad_arg "that is not the name of a file in a set"
	fi
	if [ ! -f "$BACKUP/sets/$set/manifest" ] || [ ! -f "$BACKUP/sets/$set/$file" ]; then
		printf '[hostit] ERROR: no set %s with a file %s on this server\n' "$set" "$file" >&2
		exit 3
	fi
	exec cat "$BACKUP/sets/$set/$file"
}

cmd_ack() {
	local set="${1:-}" kind="${2:-plain}" old=""
	if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
		bad_arg "usage: hostit backup ack SET [opened]"
	fi
	valid_backup_set "$set" || bad_arg "that is not the name of a set"
	[ "$#" -eq 1 ] || [ "$kind" = opened ] || bad_arg "the word after the set can only be: opened"
	backup_dirs
	if ! backup_set_complete "$BACKUP/sets/$set"; then
		printf '[hostit] ERROR: no complete set %s on this server\n' "$set" >&2
		exit 3
	fi
	# A marker is written once, and once more to go from plain to opened.
	# It is never taken back.
	read -r _ old 2>/dev/null <"$BACKUP/acked/$set" || true
	if [ "$old" = opened ] || [ "$old" = "$kind" ]; then
		info "the vault was already on record as holding $set"
		return 0
	fi
	printf '%s %s\n' "$(backup_now)" "$kind" >"$BACKUP/acked/$set.part"
	mv "$BACKUP/acked/$set.part" "$BACKUP/acked/$set"
	if [ "$kind" = opened ]; then
		info "change: on record that the vault holds $set and opened it with a key"
	else
		info "change: on record that the vault holds $set"
	fi
}

# ---- status ------------------------------------------------------------------

cmd_status() {
	local configured=unconfigured result newest acked opened next f size
	if [ "${1:-}" = --line ] && [ "$#" -eq 1 ]; then
		# configured|unconfigured LAST-RUN NEWEST-SET-or-dash NEWEST-ACKED-or-dash
		! backups_configured "$HOSTIT_INSTANCE_DIR" || configured=configured
		result="$(last_run_field 2)"
		[ "$result" = ok ] || [ "$result" = failed ] || result=none
		newest="$(backup_sets "$BACKUP/sets" | tail -n 1)"
		acked="$(newest_ack)"
		printf '%s %s %s %s\n' "$configured" "$result" "${newest:--}" "${acked:--}"
		return 0
	fi
	[ "$#" -eq 0 ] || bad_arg "usage: hostit backup status [--line]"

	if backups_configured "$HOSTIT_INSTANCE_DIR"; then
		printf 'backups       configured, %s key(s) can open them\n' "$(backup_recipients "$HOSTIT_INSTANCE_DIR" | wc -l)"
	elif [ "$BACKUPS_BROKEN" -eq 1 ]; then
		printf 'backups       NOT WORKING: %s\n' "$BACKUPS_WHY"
	else
		printf 'backups       not configured: %s\n' "$BACKUPS_WHY"
	fi

	if [ -r "$BACKUP/last-run" ]; then
		printf 'last run      %s\n' "$(cat "$BACKUP/last-run")"
	else
		printf 'last run      never\n'
	fi
	next="$(systemctl show hostit-backup.timer --property=NextElapseUSecRealtime --value 2>/dev/null || true)"
	printf 'next run      %s\n' "${next:-not scheduled (is hostit-backup.timer enabled?)}"

	newest="$(backup_sets "$BACKUP/sets" | tail -n 1)"
	if [ -n "$newest" ] && backup_manifest_check "$BACKUP/sets/$newest/manifest" "$newest"; then
		printf 'newest set    %s (%s), %s bytes\n' "$newest" "$(backup_set_date "$newest")" "$MANIFEST_BYTES"
		for f in "${MANIFEST_FILES[@]}"; do
			printf '                holds   %s\n' "${f%.tar.gz.age}"
		done
		for f in "${MANIFEST_MISSED[@]}"; do
			printf '                MISSED  %s\n' "$f"
		done
		printf 'sets here     %s\n' "$(backup_sets "$BACKUP/sets" | wc -l)"
	else
		printf 'newest set    none yet. Run: sudo hostit backup run\n'
	fi

	acked="$(newest_ack)"
	opened="$(newest_ack opened)"
	if [ -n "$acked" ]; then
		printf 'in the vault  %s is the newest set it holds, %s hour(s) old\n' "$acked" "$(backup_age_hours "$acked" || printf '?')"
	else
		printf 'in the vault  nothing yet. Pull from home with backup-pull.sh\n'
	fi
	if [ -n "$opened" ]; then
		printf 'opened        %s is the newest set a key was tried on\n' "$opened"
	else
		printf 'opened        never. At home run: backup-restore.sh --check\n'
	fi

	for f in "$BACKUP"/stopped/*; do
		[ -e "$f" ] || continue
		printf 'STOPPED       %s was stopped for a copy and not started again. Run: sudo hostit backup recover\n' "${f##*/}"
	done
	# Old data that restores and removals set aside. hostit never deletes it.
	for f in "$HOSTIT_DATA_ROOT/.replaced" "$HOSTIT_DATA_ROOT/.removed"; do
		[ -d "$f" ] || continue
		size="$(du -sh "$f" 2>/dev/null | cut -f1)"
		printf 'set aside     %s in %s. Clear it by hand when you are sure\n' "${size:-?}" "$f"
	done
}

# ---- restore -----------------------------------------------------------------

RESTORE_NAME=""
RESTORE_TMP=""
RESTORE_WORK=""
RESTORE_ASIDE=""
# 0 before the old folder is moved, 1 between the two moves, 2 after.
RESTORE_SWAP=0

# Whatever ends the restore, the app is started again unless it was cut short
# between its two moves: the app's folder is then missing, and a person has to
# choose which copy goes back. Signals are ignored from here on, as in a run.
restore_exit() {
	local rc=$?
	trap '' INT TERM HUP
	trap - EXIT
	[ -z "$RESTORE_TMP" ] || rm -f "$RESTORE_TMP"
	# The first move never happened: the old folder is where it was and nothing
	# was set aside. That is the same as nothing changed.
	if [ "$RESTORE_SWAP" -eq 1 ] && [ -d "$HOSTIT_DATA_ROOT/$RESTORE_NAME" ] && [ ! -e "$RESTORE_ASIDE" ]; then
		RESTORE_SWAP=0
		warn "the restore of $RESTORE_NAME stopped before the old folder was moved. Nothing was changed"
	fi
	case "$RESTORE_SWAP" in
	0) [ -z "$RESTORE_WORK" ] || rm -rf "$RESTORE_WORK" ;;
	1) warn "the restore of $RESTORE_NAME was cut short between two moves. The data from before is under $HOSTIT_DATA_ROOT/.replaced and the restored copy is in $RESTORE_WORK. Move the one you want to $HOSTIT_DATA_ROOT/$RESTORE_NAME" ;;
	esac
	if [ -e "$BACKUP/stopped/$RESTORE_NAME" ] && [ "$RESTORE_SWAP" -ne 1 ]; then
		backup_start_app "$RESTORE_NAME" || warn "$RESTORE_NAME could not be started again. Run: sudo hostit backup recover"
	fi
	exit "$rc"
}

cmd_restore() {
	local name="${1:-}" live aside stamp f free limit size state was_running=0
	local leftover_re
	if [ "$#" -ne 1 ] || ! valid_app_name "$name"; then
		bad_arg "give the name of one app, for example: hostit backup restore notes < notes.tar.gz"
	fi
	load_instance
	[ -d "$HOSTIT_INSTANCE_DIR/apps/$name" ] || die "$name is not an app in the instance. Nothing was changed"
	app_parse "$HOSTIT_INSTANCE_DIR/apps/$name/app.conf" || die "apps/$name/app.conf does not load. Nothing was changed"
	app_defaults
	[ -n "$HOSTIT_APP_DATA" ] || die "$name keeps no data folder (HOSTIT_APP_DATA is empty), so there is nothing to restore"
	valid_app_user "${HOSTIT_APP_USER:-}" || die "apps/$name/app.conf has no usable HOSTIT_APP_USER. Nothing was changed"
	[ ! -t 0 ] || die "the archive is read from standard input. Use home/backup-restore.sh, which decrypts a set and sends it here"

	backup_dirs
	backup_lock 0 || die "a deploy, a backup or another restore is running. Try again in a minute. Nothing was changed"
	docker info >/dev/null 2>&1 || die "Docker does not answer. Nothing was changed"
	backup_recover || true

	# Everything that can be refused is refused before anything is touched.
	live="$HOSTIT_DATA_ROOT/$name"
	[ "$(backup_app_state "$name")" != missing ] ||
		die "$name has no container on this server yet. Nothing was changed. On a rebuilt server the order is: sudo hostit backup run, pull from home, sudo hostit deploy, and only then the restore. See docs/runbook-backups.md"
	leftover_re="^\\.restore-$name-[0-9]{8}T[0-9]{6}Z(\\.tar\\.gz)?\$"
	for f in "$HOSTIT_DATA_ROOT"/.restore-*; do
		[ -e "$f" ] || continue
		[[ "${f##*/}" =~ $leftover_re ]] || continue
		die "an earlier restore of $name did not finish and left $f. If $live is missing, the data from before is under $HOSTIT_DATA_ROOT/.replaced. Look at both, move or remove $f by hand, then run the restore again. Nothing was changed"
	done
	[ -d "$live" ] ||
		die "$name has no data folder at $live. If an earlier restore was cut short, the data from before is under $HOSTIT_DATA_ROOT/.replaced: move it back by hand. If the app is new, run sudo hostit deploy first. Nothing was changed"
	free="$(free_kb "$HOSTIT_DATA_ROOT")"
	[[ "$free" =~ ^[0-9]+$ ]] || die "could not read the free space under $HOSTIT_DATA_ROOT. Nothing was changed"
	limit=$(((free - BACKUP_MARGIN_KB) * 1024))
	[ "$limit" -gt 0 ] || die "too little space is free under $HOSTIT_DATA_ROOT for a restore. Nothing was changed"

	stamp="$(backup_now)"
	RESTORE_NAME="$name"
	RESTORE_TMP="$HOSTIT_DATA_ROOT/.restore-$name-$stamp.tar.gz"
	RESTORE_WORK="$HOSTIT_DATA_ROOT/.restore-$name-$stamp"
	trap restore_exit EXIT
	trap 'exit 130' INT
	trap 'exit 143' TERM

	# The archive lands in a file only root can read. One byte more than the
	# limit is read, so that an archive that is too large shows as such.
	(
		umask 077
		head -c "$((limit + 1))" >"$RESTORE_TMP"
	)
	size="$(file_size "$RESTORE_TMP")"
	[ "$size" -gt 0 ] || die "nothing arrived on standard input. Nothing was changed"
	[ "$size" -le "$limit" ] || die "the archive is larger than the free space allows. Nothing was changed"
	backup_archive_check "$RESTORE_TMP" "$name" || die "refused: $ARCHIVE_ERROR. Nothing was changed"
	free="$(free_kb "$HOSTIT_DATA_ROOT")"
	[ "$((ARCHIVE_BYTES / 1024 + BACKUP_MARGIN_KB))" -le "$free" ] ||
		die "unpacked, the archive needs $((ARCHIVE_BYTES / 1048576)) MB, and too little would be left free. Nothing was changed"

	install -d -m 700 "$RESTORE_WORK"
	tar --no-same-owner -C "$RESTORE_WORK" -xzf "$RESTORE_TMP" || die "the archive did not unpack. Nothing was changed"
	# What came out must be one real folder with the app's name, not a link.
	if [ "$(ls -A "$RESTORE_WORK")" != "$name" ] || [ ! -d "$RESTORE_WORK/$name" ] || [ -L "$RESTORE_WORK/$name" ]; then
		die "refused: the archive did not unpack to one folder named $name. Nothing was changed"
	fi
	rm -f "$RESTORE_TMP"
	RESTORE_TMP=""

	# All checks passed. Only now is the app stopped, and the two moves are
	# back to back.
	backup_stop_app "$name" || die "$name could not be stopped. Nothing was changed"
	[ ! -e "$BACKUP/stopped/$name" ] || was_running=1
	aside="$HOSTIT_DATA_ROOT/.replaced/$name-$stamp"
	RESTORE_ASIDE="$aside"
	install -d -m 700 "$HOSTIT_DATA_ROOT/.replaced"
	RESTORE_SWAP=1
	mv "$live" "$aside"
	mv "$RESTORE_WORK/$name" "$live"
	RESTORE_SWAP=2
	rmdir "$RESTORE_WORK"
	# -h: a link in the data is given to the app, not what it points at.
	chown -R -h "$HOSTIT_APP_USER" "$live"
	chmod 700 "$live"
	info "change: $live now holds the restored data ($ARCHIVE_ENTRIES entries)"
	info "the data from before is kept at $aside. hostit never deletes it: clear it by hand when you are sure"

	if [ "$was_running" -eq 0 ]; then
		info "$name was not running before the restore and was left that way"
		return 0
	fi
	state="could not be started"
	if backup_start_app "$name" && state="$(app_wait_healthy "$name")"; then
		info "$name is healthy on the restored data"
		return 0
	fi
	warn "$name after the restore: $state"
	cat >&2 <<EOF

The restored data is in place, but $name does not answer. To go back to the
data from before:

  sudo docker stop hostit-app-$name
  sudo mv $live $aside-restored
  sudo mv $aside $live
  sudo docker start hostit-app-$name
EOF
	exit 1
}

# ---- main --------------------------------------------------------------------

require_root
[ -r "$HOSTIT_ETC/paths.conf" ] || die "this server is not bootstrapped yet"
# shellcheck disable=SC1091
. "$HOSTIT_ETC/paths.conf"

cmd="${1:-}"
[ "$#" -gt 0 ] && shift
case "$cmd" in
run) cmd_run "$@" ;;
recover) cmd_recover "$@" ;;
list) cmd_list "$@" ;;
send) cmd_send "$@" ;;
ack) cmd_ack "$@" ;;
status) cmd_status "$@" ;;
restore) cmd_restore "$@" ;;
*)
	usage
	exit 2
	;;
esac
