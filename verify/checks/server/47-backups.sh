#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: every app with data is in last night's backup, and the vault has it.
#
# Skips when backups are not configured and no app keeps data that matters.
# A new app is excused until the first set made after deploy first saw it.
# Every age is worked out from set names and file content, never from file
# times: the newest set must be younger than 30 hours, and the newest set the
# vault says it holds younger than 54. The 54 hours are counted from when that
# set was made, so they leave room for one missed pull only when the daily
# pull runs within six hours of the nightly run.
run_check() {
	local root name newest acked="" opened="" f kind since n=0
	local -a last=()
	# shellcheck source=../stacks/app/lib.sh
	. "$SCRIPT_DIR/../stacks/app/lib.sh"
	# shellcheck source=../stacks/backup/lib.sh
	. "$SCRIPT_DIR/../stacks/backup/lib.sh"
	root="$HOSTIT_STATE_DIR/backup"

	backup_apps "$HOSTIT_INSTANCE_DIR"
	if ! backups_configured "$HOSTIT_INSTANCE_DIR"; then
		[ "$BACKUPS_BROKEN" -eq 0 ] || fail "$BACKUPS_WHY"
		[ "${#BACKUP_KEEPERS[@]}" -gt 0 ] || skip "backups are not configured and no app keeps data that matters"
		fail "backups are not configured ($BACKUPS_WHY), but data that matters is kept by: ${BACKUP_KEEPERS[*]}"
	fi

	systemctl is-enabled -q hostit-backup.timer 2>/dev/null || problem "the nightly backup timer is not enabled. Run: sudo hostit bootstrap --skip-upgrade"
	systemctl is-active -q hostit-backup.timer 2>/dev/null || problem "the nightly backup timer is not running"
	for f in "$root"/stopped/*; do
		[ -e "$f" ] || continue
		problem "${f##*/} was stopped for a backup or a restore and is still marked as stopped. Run: sudo hostit backup recover"
	done
	if [ -d "$root" ] && [ "$(stat -c '%a %U' "$root")" != "700 root" ]; then
		problem "$root is not mode 700 owned by root"
	fi
	read -r -a last 2>/dev/null <"$root/last-run" || true
	if [ "${last[1]:-}" = failed ]; then
		problem "the last backup run failed: ${last[*]:3}"
	fi

	newest="$(backup_sets "$root/sets" | tail -n 1)"
	if [ -z "$newest" ]; then
		problem "there is no complete backup set yet. Run: sudo hostit backup run, then pull from home"
		finish ""
	fi
	backup_older_than "$newest" 30 && problem "the newest backup set, $newest, is older than 30 hours"

	backup_manifest_check "$root/sets/$newest/manifest" "$newest" || fail "the newest set's manifest does not read: $MANIFEST_ERROR"
	for name in "${BACKUP_KEEPERS[@]}"; do
		[ -d "$HOSTIT_DATA_ROOT/$name" ] || continue
		if manifest_has "$name.tar.gz.age"; then
			n=$((n + 1))
			continue
		fi
		since=""
		read -r since 2>/dev/null <"$root/since/$name" || true
		if valid_backup_set "$since" && [[ "$since" > "$newest" ]]; then
			continue
		fi
		problem "$name keeps data that matters and is not in the newest backup set"
	done

	for f in "$root"/acked/*; do
		valid_backup_set "${f##*/}" || continue
		acked="${f##*/}"
		kind=""
		read -r _ kind 2>/dev/null <"$f" || true
		[ "$kind" != opened ] || opened="$acked"
	done
	if [ -z "$acked" ]; then
		problem "the vault has not said it holds any set. Pull from home with backup-pull.sh"
	elif backup_older_than "$acked" 54; then
		problem "the newest set the vault says it holds, $acked, is older than 54 hours. Look at the pull at home"
	fi
	[ -n "$opened" ] || problem "no backup has been opened with a key yet. At home run: backup-restore.sh --check"

	finish "the newest set, $newest, holds $n app(s); the vault holds $acked, $(backup_age_hours "$acked") hour(s) old"
}
