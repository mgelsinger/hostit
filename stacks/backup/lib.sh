#!/usr/bin/env bash
# shellcheck shell=bash disable=SC2034
# Backup helpers for hostit: the names a set and its files may have, the
# manifest, the check of an archive before a restore, the list of sets,
# pruning, the lock, and the markers for apps stopped during a copy. This file
# is sourced, never run. It needs bootstrap/lib/common.sh and
# stacks/app/lib.sh loaded first.
#
# The server keeps its backup state under $HOSTIT_STATE_DIR/backup, mode 700:
#
#   sets/SET/NAME.tar.gz.age  one encrypted archive per app, and the canary
#   sets/SET/manifest         written last and by rename. No manifest, no set
#   acked/SET                 the vault holds SET: "TIME plain" or "TIME opened"
#   since/NAME                when deploy first saw NAME keep data that matters
#   stopped/NAME              NAME was stopped for a copy and must start again
#   last-run                  "TIME ok SET" or "TIME failed SET-or-dash REASON"
#   lock                      held by a run, a restore and deploy's apply phase
#
# A SET is named after the second it was started, in UTC. Every age is worked
# out from those names and from file content, never from file times.
#
# The home scripts load this file too. They put everything a server sends
# through the same patterns and the same manifest check.

BACKUP_SET_RE='^[0-9]{8}T[0-9]{6}Z$'
# Every set holds one tiny archive under this name. Its one file holds the set
# name, so even a set with no app in it can be opened as proof.
BACKUP_CANARY="hostit-canary"
# Complete sets kept on the server. The variable exists for the tests.
BACKUP_KEEP="${HOSTIT_TEST_BACKUP_KEEP:-4}"
# Free space that must be left after a copy, a restore or a pull into the
# vault, in KiB: 1 GiB. The variable exists for the tests.
BACKUP_MARGIN_KB="${HOSTIT_TEST_BACKUP_MARGIN_KB:-1048576}"
# The most one file of a set may claim to hold: 1 TiB.
BACKUP_MAX_BYTES=1099511627776
# A manifest or a list is short text. Nothing longer is read.
BACKUP_TEXT_CAP=65536

# ---- names, sizes and ages --------------------------------------------------

backup_now() {
	date -u +%Y%m%dT%H%M%SZ
}

valid_backup_set() {
	[[ "$1" =~ $BACKUP_SET_RE ]]
}

# valid_backup_time SET: true when SET is a set name and its digits are a real
# second in UTC. The pattern alone also matches a 31st of November or a 13th
# month, and a server that lies could use such names to add days and months
# that never were. The name is turned into a time and back, and must come out
# the same. The home scripts ask this of every name that comes from a server
# or from the command line.
valid_backup_time() {
	local s="$1"
	valid_backup_set "$s" || return 1
	[ "$(date -u -d "${s:0:4}-${s:4:2}-${s:6:2} ${s:9:2}:${s:11:2}:${s:13:2}" +%Y%m%dT%H%M%SZ 2>/dev/null)" = "$s" ]
}

# valid_backup_file FILE: an app's name or the canary's, plus .tar.gz.age.
valid_backup_file() {
	local base="${1%.tar.gz.age}"
	[ "$base.tar.gz.age" = "$1" ] || return 1
	[ "$base" = "$BACKUP_CANARY" ] || valid_app_name "$base"
}

# file_size FILE: prints its size in bytes.
file_size() {
	[ -f "$1" ] || return 1
	printf '%s' "$(($(wc -c <"$1")))"
}

# sha256_of FILE: prints the hash alone. The file is read from standard input
# so its path, which may hold a backslash on Windows, never reaches the output.
sha256_of() {
	sha256sum <"$1" | cut -d' ' -f1
}

# free_kb PATH: free space on the disk that holds PATH, in KiB.
free_kb() {
	df -k --output=avail "$1" 2>/dev/null | tail -n 1 | tr -d ' '
}

# dir_kb PATH: space a folder takes on disk, in KiB.
dir_kb() {
	du -sk "$1" 2>/dev/null | cut -f1
}

# backup_stamp_ago HOURS: the name a set started HOURS ago would have.
backup_stamp_ago() {
	date -u -d "$1 hours ago" +%Y%m%dT%H%M%SZ
}

# backup_older_than SET HOURS: true when SET was started more than HOURS ago.
# Set names sort as text in the order of their times, so this compares text.
backup_older_than() {
	[[ "$1" < "$(backup_stamp_ago "$2")" ]]
}

# backup_set_date SET: the time in a set name, written for a person.
backup_set_date() {
	local s="$1"
	printf '%s-%s-%s %s:%s:%s UTC' "${s:0:4}" "${s:4:2}" "${s:6:2}" "${s:9:2}" "${s:11:2}" "${s:13:2}"
}

# backup_age_hours SET: whole hours since SET was started. The compact name is
# taken apart first: date reads single letters such as T and Z as time zones.
backup_age_hours() {
	local s="$1" at now
	valid_backup_set "$s" || return 1
	at="$(date -u -d "${s:0:4}-${s:4:2}-${s:6:2} ${s:9:2}:${s:11:2}:${s:13:2}" +%s 2>/dev/null)" || return 1
	now="$(date -u +%s)"
	printf '%s' "$(((now - at) / 3600))"
}

# backup_recipients INSTANCE_DIR: prints the age public keys in the instance's
# backup/recipients.txt, one per line. Call backups_configured first: this
# prints only lines that are keys and says nothing about the others.
backup_recipients() {
	tr -d '\r' <"$1/backup/recipients.txt" | grep -E '^age1[0-9a-z]{58}$' || true
}

# ---- the manifest -----------------------------------------------------------
#
#   hostit-backup 1
#   set 20261206T080003Z
#   file hostit-canary.tar.gz.age 312 <sha256 of the encrypted file>
#   file notes.tar.gz.age 123456 <sha256 of the encrypted file>
#   missed wiki
#   end
#
# "missed" names an app that should have been in the set and is not. The hash
# is written by the server that made the file, so it proves the transfer and
# nothing about the content.

# backup_manifest_write DIR SET [MISSED_NAME...]
# Lists every finished archive in DIR, then the apps that were missed.
backup_manifest_write() {
	local dir="$1" set="$2" f
	shift 2
	{
		printf 'hostit-backup 1\nset %s\n' "$set"
		for f in "$dir"/*.tar.gz.age; do
			[ -f "$f" ] || continue
			printf 'file %s %s %s\n' "${f##*/}" "$(file_size "$f")" "$(sha256_of "$f")"
		done
		for f in "$@"; do
			printf 'missed %s\n' "$f"
		done
		printf 'end\n'
	} >"$dir/manifest.part"
	mv "$dir/manifest.part" "$dir/manifest"
}

# backup_manifest_check FILE SET
# True when FILE is a whole, well-formed manifest of SET. Fills MANIFEST_FILES,
# MANIFEST_SIZES and MANIFEST_SUMS (same order), MANIFEST_MISSED and
# MANIFEST_BYTES. When false, MANIFEST_ERROR says why, in words of its own: it
# never repeats text from the file, which may come from a server that lies.
# Call it directly, not in a subshell: it sets variables.
MANIFEST_ERROR=""
MANIFEST_FILES=()
MANIFEST_SIZES=()
MANIFEST_SUMS=()
MANIFEST_MISSED=()
MANIFEST_BYTES=0
backup_manifest_check() {
	local file="$1" set="$2" line name size sum n=0 ended=0 seen=" "
	local file_re='^file ([^ ]+) (0|[1-9][0-9]{0,12}) ([0-9a-f]{64})$'
	local missed_re='^missed ([^ ]+)$'
	MANIFEST_ERROR=""
	MANIFEST_FILES=()
	MANIFEST_SIZES=()
	MANIFEST_SUMS=()
	MANIFEST_MISSED=()
	MANIFEST_BYTES=0
	if [ ! -f "$file" ] || [ ! -r "$file" ]; then
		MANIFEST_ERROR="the manifest is missing"
		return 1
	fi
	if [ "$(file_size "$file")" -gt "$BACKUP_TEXT_CAP" ]; then
		MANIFEST_ERROR="the manifest is longer than a manifest can be"
		return 1
	fi
	while IFS= read -r line || [ -n "$line" ]; do
		n=$((n + 1))
		line="${line%$'\r'}"
		if [ "$ended" -eq 1 ]; then
			MANIFEST_ERROR="manifest line $n comes after the end"
			return 1
		fi
		if [ "$n" -eq 1 ]; then
			[ "$line" = "hostit-backup 1" ] && continue
			MANIFEST_ERROR="manifest line 1 is not the heading of a version 1 manifest"
			return 1
		fi
		if [ "$n" -eq 2 ]; then
			[ "$line" = "set $set" ] && continue
			MANIFEST_ERROR="manifest line 2 does not name the set that was asked for"
			return 1
		fi
		if [ "$line" = end ]; then
			ended=1
		elif [[ "$line" =~ $file_re ]]; then
			# Copy the captures first: the name check runs its own match.
			name="${BASH_REMATCH[1]}"
			size="${BASH_REMATCH[2]}"
			sum="${BASH_REMATCH[3]}"
			if ! valid_backup_file "$name"; then
				MANIFEST_ERROR="manifest line $n names a file that is not a backup file"
				return 1
			fi
			case "$seen" in
			*" $name "*)
				MANIFEST_ERROR="manifest line $n names a file a second time"
				return 1
				;;
			esac
			if [ "$size" -gt "$BACKUP_MAX_BYTES" ]; then
				MANIFEST_ERROR="manifest line $n gives a size beyond the limit"
				return 1
			fi
			seen="$seen$name "
			MANIFEST_FILES+=("$name")
			MANIFEST_SIZES+=("$size")
			MANIFEST_SUMS+=("$sum")
			MANIFEST_BYTES=$((MANIFEST_BYTES + size))
		elif [[ "$line" =~ $missed_re ]]; then
			name="${BASH_REMATCH[1]}"
			if ! valid_app_name "$name"; then
				MANIFEST_ERROR="manifest line $n does not name an app"
				return 1
			fi
			MANIFEST_MISSED+=("$name")
		else
			MANIFEST_ERROR="manifest line $n is not a line a manifest can hold"
			return 1
		fi
	done <"$file"
	if [ "$ended" -eq 0 ]; then
		MANIFEST_ERROR="the manifest does not end with the word end, so the set is not complete"
		return 1
	fi
	case "$seen" in
	*" $BACKUP_CANARY.tar.gz.age "*) ;;
	*)
		MANIFEST_ERROR="the manifest does not list the canary that every set holds"
		return 1
		;;
	esac
}

# manifest_has FILE_NAME: true when the manifest last checked lists the file.
manifest_has() {
	local f
	for f in "${MANIFEST_FILES[@]}"; do
		[ "$f" != "$1" ] || return 0
	done
	return 1
}

# backup_set_complete DIR
# True when DIR, named after its set, holds a whole manifest and every file
# the manifest lists, each with the size it states. Leaves the manifest loaded.
backup_set_complete() {
	local dir="${1%/}" i
	backup_manifest_check "$dir/manifest" "${dir##*/}" || return 1
	for i in "${!MANIFEST_FILES[@]}"; do
		[ "$(file_size "$dir/${MANIFEST_FILES[$i]}" || true)" = "${MANIFEST_SIZES[$i]}" ] || return 1
	done
}

# backup_sets SETS_DIR: prints the name of every complete set, oldest first.
# Folders with any other kind of name are passed over.
backup_sets() {
	local d
	for d in "$1"/*/; do
		[ -d "$d" ] || continue
		d="${d%/}"
		valid_backup_set "${d##*/}" || continue
		backup_set_complete "$d" || continue
		printf '%s\n' "${d##*/}"
	done
}

# backup_keep_list DAYS MONTHS
# The vault's retention rule. Reads set names on standard input, one per line,
# and prints the ones to keep: every set of the newest DAYS days that have a
# set, and the newest set of each of the newest MONTHS months that have one.
# Nothing is thinned out inside a kept day: a second set made on the same day
# never costs the first. A rebuilt server, or one that lies, can therefore
# add sets but cannot have a set inside the kept days removed. While the sets
# come from fewer than DAYS days, the same rule keeps them all. It works from
# the names alone, so the days and months are UTC and no clock is involved.
backup_keep_list() {
	local days="$1" months="$2" s keep last_day="" last_month="" nd=0 nm=0
	while IFS= read -r s; do
		valid_backup_set "$s" || continue
		keep=0
		if [ "${s:0:8}" != "$last_day" ]; then
			last_day="${s:0:8}"
			nd=$((nd + 1))
		fi
		if [ "$nd" -le "$days" ]; then
			keep=1
		fi
		if [ "${s:0:6}" != "$last_month" ]; then
			last_month="${s:0:6}"
			nm=$((nm + 1))
			if [ "$nm" -le "$months" ]; then
				keep=1
			fi
		fi
		if [ "$keep" -eq 1 ]; then
			printf '%s\n' "$s"
		fi
	done < <(sort -r)
}

# ---- the archive check before a restore -------------------------------------

# backup_archive_check FILE NAME
# True when the gzip-compressed tar archive FILE holds the data folder of app
# NAME and nothing that could reach outside it. An archive is not trusted for
# having decrypted: anyone with the public key can make one. The rules:
#   - every entry is NAME or under NAME/
#   - no entry has a path part that is exactly ".." (a..b is an ordinary name)
#   - the entry NAME itself is a folder, not a link
#   - only files, folders, symbolic links, hard links and named pipes. No
#     device. A pipe is let through because the nightly copy stores one as it
#     finds it, and an app can make one in its own folder at any time
#   - a hard link points at an entry under NAME/
# Fills ARCHIVE_ENTRIES and ARCHIVE_BYTES, the unpacked size. When false,
# ARCHIVE_ERROR says why. Call it directly, not in a subshell.
ARCHIVE_ERROR=""
ARCHIVE_ENTRIES=0
ARCHIVE_BYTES=0
backup_archive_check() {
	local file="$1" name="$2" names types rc=0
	ARCHIVE_ERROR=""
	ARCHIVE_ENTRIES=0
	ARCHIVE_BYTES=0
	# Two listings of the same entries in the same order: the names alone,
	# which are exact, and the long form, which has each entry's kind and size.
	# A name is on one line in both, because tar writes a line break inside a
	# name as two characters.
	names="$(mktemp)"
	types="$(mktemp)"
	if ! LC_ALL=C tar --quoting-style=escape -tzf "$file" >"$names" 2>/dev/null ||
		! LC_ALL=C TZ=UTC tar --quoting-style=escape --numeric-owner -tvzf "$file" >"$types" 2>/dev/null; then
		ARCHIVE_ERROR="it is not a gzip-compressed tar archive, or it is cut short"
		rc=1
	elif [ ! -s "$names" ]; then
		ARCHIVE_ERROR="the archive is empty"
		rc=1
	elif [ "$(wc -l <"$names")" -ne "$(wc -l <"$types")" ]; then
		ARCHIVE_ERROR="the archive's listing could not be read"
		rc=1
	else
		_archive_entries "$name" 3<"$names" 4<"$types" || rc=1
	fi
	rm -f "$names" "$types"
	return "$rc"
}

# _path_inside PATH NAME: true when PATH is NAME or under NAME/ and no part of
# it is "..".
_path_inside() {
	local path="$1" name="$2" part
	local -a parts=()
	[ "$path" = "$name" ] || [[ "$path" == "$name"/* ]] || return 1
	IFS=/ read -r -a parts <<<"$path" || true
	for part in "${parts[@]}"; do
		[ "$part" != ".." ] || return 1
	done
}

# _archive_entries NAME: the names on descriptor 3, the long listing on 4.
_archive_entries() {
	local name="$1" member line kind rest size target=""
	# Mode, owner, size, date, time, then the name as the short listing has it.
	local line_re='^[^ ]+ +[^ ]+ +([0-9]+) +[0-9-]+ +[0-9:]+ (.*)$'
	while IFS= read -r member <&3 && IFS= read -r line <&4; do
		ARCHIVE_ENTRIES=$((ARCHIVE_ENTRIES + 1))
		kind="${line:0:1}"
		case "$kind" in
		- | d | l | h | p) ;;
		*)
			ARCHIVE_ERROR="entry $ARCHIVE_ENTRIES is not a file, a folder, a link or a pipe (a device, for example)"
			return 1
			;;
		esac
		if [[ ! "$line" =~ $line_re ]]; then
			ARCHIVE_ERROR="entry $ARCHIVE_ENTRIES of the listing could not be read"
			return 1
		fi
		size="${BASH_REMATCH[1]}"
		rest="${BASH_REMATCH[2]}"
		# A link's line goes on after its name, with where it points.
		case "$kind" in
		l) [[ "$rest" == "$member -> "* ]] || rest="" ;;
		h)
			target="${rest#"$member link to "}"
			[ "$target" != "$rest" ] || rest=""
			;;
		*) [ "$rest" = "$member" ] || rest="" ;;
		esac
		if [ -z "$rest" ]; then
			ARCHIVE_ERROR="entry $ARCHIVE_ENTRIES of the listing could not be read"
			return 1
		fi
		member="${member%/}"
		if ! _path_inside "$member" "$name"; then
			ARCHIVE_ERROR="entry $ARCHIVE_ENTRIES is outside $name/ or has a .. in its path"
			return 1
		fi
		if [ "$member" = "$name" ] && [ "$kind" != d ]; then
			ARCHIVE_ERROR="the top entry $name is not a folder"
			return 1
		fi
		if [ "$kind" = h ] && { [ "$target" = "$name" ] || ! _path_inside "$target" "$name"; }; then
			ARCHIVE_ERROR="entry $ARCHIVE_ENTRIES is a hard link to something outside $name/"
			return 1
		fi
		if [ "$kind" = - ]; then
			ARCHIVE_BYTES=$((ARCHIVE_BYTES + 10#$size))
		fi
	done
}

# ---- server state: folders and the lock -------------------------------------

# backup_dirs: makes the state folders, root only. Deploy or a backup command,
# whichever gets there first.
backup_dirs() {
	local b="$HOSTIT_STATE_DIR/backup"
	[ -d "$HOSTIT_STATE_DIR" ] || install -d -m 755 "$HOSTIT_STATE_DIR"
	install -d -m 700 "$b" "$b/sets" "$b/acked" "$b/since" "$b/stopped"
}

# backup_lock SECONDS
# Takes the one lock that keeps a backup run, a restore and deploy's apply
# phase apart. It waits that many seconds for it, and with 0 it gives up at
# once when the lock is held. The lock is held on descriptor 9 until the
# calling script ends.
backup_lock() {
	local wait="$1"
	exec 9>"$HOSTIT_STATE_DIR/backup/lock"
	if [ "$wait" -gt 0 ]; then
		flock -w "$wait" 9
	else
		flock -n 9
	fi
}

# ---- server state: stopping and starting apps -------------------------------
#
# An app is stopped while its folder is copied or replaced. Docker does not
# bring back a container that was stopped on purpose, not even after a reboot,
# so a marker is written before the stop and removed only after the start.
# Whatever interrupts the work, the marker says what still has to be started.

# backup_app_state NAME: prints Docker's word for the state of the app's
# container (running, restarting, exited and so on), or "missing". Docker
# prints an empty line for a container that is not there before it fails, so
# the answer is taken from what it printed, never from its status alone.
backup_app_state() {
	local state
	state="$(docker inspect --format '{{.State.Status}}' "hostit-app-$1" 2>/dev/null)" || state=""
	printf '%s' "${state:-missing}"
}

# backup_stop_app NAME
# Stops the app if it runs, leaving a marker, and is true only when the
# container is then known to be stopped. A container that was not running is
# left alone and gets no marker. The app is not stopped when its marker could
# not be written: without one, nothing would start it again.
backup_stop_app() {
	local name="$1" state
	state="$(backup_app_state "$name")"
	if [ "$state" = missing ]; then
		# "missing" is also what a Docker that does not answer looks like, and
		# the app may be running all the same. It counts as not there only
		# when Docker answers and says so a second time.
		docker info >/dev/null 2>&1 || return 1
		state="$(backup_app_state "$name")"
	fi
	case "$state" in
	exited | created | dead | missing) return 0 ;;
	esac
	backup_now >"$HOSTIT_STATE_DIR/backup/stopped/$name" || return 1
	docker stop -t 30 "hostit-app-$name" >/dev/null 2>&1 || return 1
	case "$(backup_app_state "$name")" in
	exited | created | dead) return 0 ;;
	esac
	return 1
}

# backup_start_app NAME
# Starts an app that has a marker and removes the marker. Returns 0 when it
# started or had no marker, 2 when its container is gone (the marker goes
# too: there is nothing left to start), 3 when its data folder is missing
# (the marker stays), and 1 when the start failed (the marker stays).
backup_start_app() {
	local name="$1" marker="$HOSTIT_STATE_DIR/backup/stopped/$1" state _
	local -a how=()
	[ -e "$marker" ] || return 0
	state="$(backup_app_state "$name")"
	if [ "$state" = missing ]; then
		# "missing" is also what a Docker that does not answer looks like, or
		# a question that was cut short. Ask again before believing it.
		docker info >/dev/null 2>&1 || return 1
		state="$(backup_app_state "$name")"
		if [ "$state" = missing ]; then
			rm -f "$marker"
			return 2
		fi
	fi
	# Docker makes a missing data folder anew when a container starts, empty
	# and owned by root. A restore that was cut short between its two moves
	# leaves the folder missing, and the app must then stay stopped until a
	# person has put a folder back.
	[ -d "$HOSTIT_DATA_ROOT/$name" ] || return 3
	for _ in 1 2 3; do
		# A container that does not read as stopped may have a stop on its way:
		# the stop goes on when the command that asked for it was cut short.
		# "docker start" would then do nothing and say all is well, and the
		# container would exit a moment later and stay down. A restart waits
		# for that stop and then starts the container for real.
		case "$(backup_app_state "$name")" in
		exited | created | dead) how=(start) ;;
		*) how=(restart -t 30) ;;
		esac
		if docker "${how[@]}" "hostit-app-$name" >/dev/null 2>&1; then
			rm -f "$marker"
			return 0
		fi
		sleep 2
	done
	return 1
}

# backup_recover
# Puts right what an interrupted run or restore left behind: starts every app
# that still has a marker, and removes set folders that never got a whole
# manifest. Call it only while holding the lock. An app whose data folder is
# missing is not started: it keeps its marker and gets a warning that names
# the folder. Returns 1 when an app could not be started.
backup_recover() {
	local root="$HOSTIT_STATE_DIR/backup" f name rc=0 started
	for f in "$root"/stopped/*; do
		[ -e "$f" ] || continue
		name="${f##*/}"
		if ! valid_app_name "$name"; then
			rm -f "$f"
			continue
		fi
		started=0
		backup_start_app "$name" || started=$?
		case "$started" in
		0) info "change: started $name, which a backup or a restore had left stopped" ;;
		2) info "change: $name was marked as stopped for a backup, but its container is gone. The marker was removed" ;;
		3)
			warn "$name was stopped for a backup or a restore and was not started: its data folder $HOSTIT_DATA_ROOT/$name is missing. If a restore was cut short, the data from before is under $HOSTIT_DATA_ROOT/.replaced. Put a folder back at $HOSTIT_DATA_ROOT/$name, then run: sudo hostit backup recover"
			rc=1
			;;
		*)
			warn "$name was stopped for a backup or a restore and could not be started again"
			rc=1
			;;
		esac
	done
	for f in "$root"/sets/*/; do
		[ -d "$f" ] || continue
		f="${f%/}"
		name="${f##*/}"
		valid_backup_set "$name" || continue
		backup_set_complete "$f" && continue
		rm -rf "${root:?}/sets/$name"
		info "change: removed the unfinished backup set $name"
	done
	return "$rc"
}

# ---- server state: which apps, since when, and pruning ----------------------

# backup_apps INSTANCE_DIR
# Fills BACKUP_KEEPERS with the apps whose data matters: a data folder that is
# not marked disposable. BACKUP_UNREADABLE gets the apps whose app.conf does
# not load, so nothing is known about their data. Call it directly.
BACKUP_KEEPERS=()
BACKUP_UNREADABLE=()
backup_apps() {
	local dir name
	BACKUP_KEEPERS=()
	BACKUP_UNREADABLE=()
	for dir in "$1"/apps/*/; do
		[ -d "$dir" ] || continue
		name="$(basename "$dir")"
		valid_app_name "$name" || continue
		if ! app_parse "$dir/app.conf"; then
			BACKUP_UNREADABLE+=("$name")
			continue
		fi
		app_defaults
		if [ -n "$HOSTIT_APP_DATA" ] && [ "$HOSTIT_APP_DATA_DISPOSABLE" != yes ]; then
			BACKUP_KEEPERS+=("$name")
		fi
	done
	app_reset
}

# backup_since_keep [NAME...]
# Deploy calls this with the apps whose data matters. Each gets a marker, the
# first time only, that holds the moment it was first seen. Markers of all
# other names go. The backup check uses the marker to excuse an app that is
# newer than the newest set.
backup_since_keep() {
	local dir="$HOSTIT_STATE_DIR/backup/since" f name
	for name in "$@"; do
		[ -e "$dir/$name" ] || backup_now >"$dir/$name"
	done
	for f in "$dir"/*; do
		[ -e "$f" ] || continue
		case " $* " in
		*" ${f##*/} "*) ;;
		*) rm -f "$f" ;;
		esac
	done
}

# backup_prune KEEP
# Removes complete sets older than the newest KEEP, then the ack markers of
# sets that are gone. The newest marker and the newest one that says "opened"
# always stay: they are what the gate and the check read.
backup_prune() {
	local keep="$1" root="$HOSTIT_STATE_DIR/backup" s f n extra newest="" newest_opened="" kind
	local -a sets=()
	mapfile -t sets < <(backup_sets "$root/sets")
	n="${#sets[@]}"
	extra=$((n > keep ? n - keep : 0))
	for s in "${sets[@]:0:$extra}"; do
		rm -rf "${root:?}/sets/$s"
		info "change: removed backup set $s, older than the newest $keep"
	done
	for f in "$root"/acked/*; do
		valid_backup_set "${f##*/}" || continue
		newest="${f##*/}"
		kind=""
		read -r _ kind 2>/dev/null <"$f" || true
		[ "$kind" != opened ] || newest_opened="$newest"
	done
	for f in "$root"/acked/*; do
		s="${f##*/}"
		valid_backup_set "$s" || continue
		[ ! -d "$root/sets/$s" ] || continue
		[ "$s" != "$newest" ] || continue
		[ "$s" != "$newest_opened" ] || continue
		rm -f "$f"
	done
}
