#!/usr/bin/env bash
# Pull the server's backup sets into the vault. Run it on your own machine,
# with WireGuard connected, by hand or from a scheduled task. It works in Git
# Bash on Windows and on Linux, and the vault may be a network share.
#
# Usage: backup-pull.sh --vault DIR --init
#        backup-pull.sh --server USER@HOST --vault DIR [OPTIONS]
#
#   --vault DIR         the folder that holds the backups
#   --init              make DIR a vault: its folders and a marker file. Run
#                       it once. Every other run refuses a folder without the
#                       marker, which is how a share that is not connected
#                       gets noticed
#   --server USER@HOST  the server, as you would name it to ssh
#   --keep N            days to keep: every set of the newest N days that
#                       have one (default 30). A second set made on the same
#                       day never replaces the first
#   --keep-monthly M    and the newest set of each of the newest M months that
#                       have one (default 12)
#   --verify-key FILE   an age identity. Every file of a new set must open
#                       with it, and the server is told the set was opened
#   --report FILE       also write the outcome to FILE: "ok" or one sentence.
#                       Put it outside the vault, where you will see it
#
# What it does: asks the server which sets it has, fetches the ones the vault
# lacks, newest first and eight at most, checks each file against the set's
# manifest, moves the set into DIR/sets, and tells the server. Then it thins
# out old sets and asks the server how its own nightly run went. The exit
# status is 0 only when the vault holds the server's newest set and the server
# reports no trouble.
#
# The server is not trusted. Every name, list and manifest it sends must pass
# a strict pattern before it is used, shown or stored. When a command fails,
# up to three short lines of what ssh or the server wrote as an error are
# shown, cut down to printable ASCII. The server cannot add sets dated before
# the newest one the vault holds, more than an hour ahead, or on a date that
# does not exist. It can add sets, but it cannot have a set inside the kept
# days removed, and it cannot read or change what the vault holds. It can
# fill the vault's disk, down to 1 GiB free.
#
# The ssh program comes from HOSTIT_SSH (default: ssh). Nothing secret is
# written anywhere, and nothing here relies on file permissions in the vault.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../bootstrap/lib/common.sh
. "$HERE/../bootstrap/lib/common.sh"
# shellcheck source=../stacks/app/lib.sh
. "$HERE/../stacks/app/lib.sh"
# shellcheck source=../stacks/backup/lib.sh
. "$HERE/../stacks/backup/lib.sh"

SSH="${HOSTIT_SSH:-ssh}"
SERVER=""
VAULT=""
INIT=0
KEEP=30
KEEP_MONTHLY=12
VERIFY_KEY=""
REPORT=""
LOCKED=0
# The most new sets one pull takes in. An honest server holds four, and more
# only while its runs fail.
MAX_NEW=8

while [ "$#" -gt 0 ]; do
	case "$1" in
	--server | --vault | --keep | --keep-monthly | --verify-key | --report)
		[ "$#" -ge 2 ] || die "$1 needs a value"
		case "$1" in
		--server) SERVER="$2" ;;
		--vault) VAULT="${2%/}" ;;
		--keep) KEEP="$2" ;;
		--keep-monthly) KEEP_MONTHLY="$2" ;;
		--verify-key) VERIFY_KEY="$2" ;;
		--report) REPORT="$2" ;;
		esac
		shift
		;;
	--init) INIT=1 ;;
	-h | --help)
		sed -n '2,42p' "$0" | sed 's/^# \{0,1\}//'
		exit 0
		;;
	*) die "unknown option: $1 (see --help)" ;;
	esac
	shift
done

# stop SENTENCE: the run cannot go on. The sentence goes to the report file
# too, since the vault and its log may be the thing that is missing.
stop() {
	[ -z "$REPORT" ] || printf '%s\n' "$1" >"$REPORT"
	die "$1"
}

[ -n "$VAULT" ] || die "say where the vault is with --vault DIR"
MARKER="$VAULT/hostit-vault"
if [ "$INIT" -eq 1 ]; then
	[ -d "$VAULT" ] || die "$VAULT is not a folder. Make it first, or connect the share it is on"
	mkdir -p "$VAULT/sets" "$VAULT/partial"
	[ -e "$MARKER" ] || printf 'A hostit backup vault. backup-pull.sh refuses to run where this file is missing.\n' >"$MARKER"
	info "$VAULT is ready to hold backups"
	exit 0
fi
# Whatever ends this run early, the report file must not go on saying "ok"
# from the day before. The end of the run writes the real outcome over this.
[ -z "$REPORT" ] || printf 'The backup pull did not finish. Run it by hand to see why.\n' >"$REPORT"
[ -n "$SERVER" ] || die "say which server with --server USER@HOST"
[[ "$SERVER" =~ ^[A-Za-z0-9_][A-Za-z0-9._@-]*$ ]] || die "--server must look like USER@HOST"
[[ "$KEEP" =~ ^[1-9][0-9]{0,3}$ ]] || die "--keep must be a whole number of days, at least 1"
[[ "$KEEP_MONTHLY" =~ ^[0-9]{1,3}$ ]] || die "--keep-monthly must be a whole number of months"
if [ -n "$VERIFY_KEY" ]; then
	[ -r "$VERIFY_KEY" ] || die "cannot read the identity file given with --verify-key"
	command -v age >/dev/null 2>&1 || die "age is needed for --verify-key"
fi
if [ ! -d "$VAULT/sets" ] || [ ! -f "$MARKER" ]; then
	stop "$VAULT is not a hostit vault: the marker file hostit-vault is not there. Is the share connected? A new vault is made with --init"
fi

ERR="$VAULT/partial/ssh.err"

# log TEXT: one line in the vault's log and on the screen.
log() {
	printf '%s %s\n' "$(backup_now)" "$*" >>"$VAULT/pull.log"
	printf '[hostit] %s\n' "$*"
}

# What ssh or the server said on standard error, cut down to plain letters
# and a few short lines before it is shown.
show_err() {
	[ -s "$ERR" ] || return 0
	LC_ALL=C tr -cd '\11\12\40-\176' <"$ERR" | head -n 3 | cut -c1-200 >&2 || true
}

# remote COMMAND: runs one command on the server. The command is one string,
# so nothing on the way can take a part of it for a path or an option.
remote() {
	"$SSH" -o BatchMode=yes -- "$SERVER" "$1" </dev/null
}

# fetch_text COMMAND FILE: the answer to a command, kept as short text with
# Windows line ends removed. Returns the command's own status, or 1 when the
# answer is longer than any honest answer would be.
fetch_text() {
	local rc
	if remote "$1" 2>"$ERR" | head -c "$((BACKUP_TEXT_CAP + 1))" | tr -d '\r' >"$2"; then
		rc=0
	else
		rc="${PIPESTATUS[0]}"
	fi
	[ "$rc" -eq 0 ] || return "$rc"
	[ "$(file_size "$2")" -le "$BACKUP_TEXT_CAP" ]
}

# set_opens DIR: true when every file the loaded manifest lists opens with the
# identity and holds an archive. File data is never changed on the way.
set_opens() {
	local f
	for f in "${MANIFEST_FILES[@]}"; do
		age -d -i "$VERIFY_KEY" "$1/$f" | tar -tzf - >/dev/null 2>&1 || return 1
	done
}

# ack SET plain|opened: tells the server what the vault holds.
ack() {
	local word="" rc=0
	[ "$2" != opened ] || word=" opened"
	remote "sudo hostit backup ack $1$word" >/dev/null 2>"$ERR" || rc=$?
	case "$rc" in
	0) log "told the server that the vault holds $1${word:+ and opened it}" ;;
	3) log "the server no longer has $1, so there was nothing to tell it" ;;
	*)
		log "could not tell the server that the vault holds $1"
		show_err
		return 1
		;;
	esac
}

# pull_set SET: fetches one set into partial/, checks it and moves it into
# sets/ with one rename. Returns 0 when the vault now holds it, 3 when the
# server no longer has it, 1 for anything else.
pull_set() {
	local set="$1" dir="$VAULT/partial/$1" rc i f got free kind=plain
	local -a files=() sizes=() sums=()
	mkdir -p "$dir"
	rc=0
	fetch_text "sudo hostit backup send $set manifest" "$dir/manifest" || rc=$?
	[ "$rc" -ne 3 ] || return 3
	if [ "$rc" -ne 0 ]; then
		log "failed $set: its manifest did not arrive"
		show_err
		return 1
	fi
	if ! backup_manifest_check "$dir/manifest" "$set"; then
		log "refused $set: $MANIFEST_ERROR"
		return 1
	fi
	files=("${MANIFEST_FILES[@]}")
	sizes=("${MANIFEST_SIZES[@]}")
	sums=("${MANIFEST_SUMS[@]}")
	# The margin is what keeps the log, last-pull and the report writable when
	# a server sends more than the vault can take.
	free="$(free_kb "$VAULT" || true)"
	if [[ "$free" =~ ^[0-9]+$ ]] && [ "$((MANIFEST_BYTES / 1024 + BACKUP_MARGIN_KB))" -ge "$free" ]; then
		log "refused $set: it does not fit in the vault with 1 GiB left free"
		return 1
	fi
	for i in "${!files[@]}"; do
		f="${files[$i]}"
		# One byte more than stated is read, so a file that runs on shows.
		if remote "sudo hostit backup send $set $f" 2>"$ERR" | head -c "$((sizes[i] + 1))" >"$dir/$f"; then
			rc=0
		else
			rc="${PIPESTATUS[0]}"
		fi
		[ "$rc" -ne 3 ] || return 3
		got="$(file_size "$dir/$f")"
		if [ "$got" -gt "${sizes[$i]}" ]; then
			log "refused $set: $f is longer than its manifest says"
			return 1
		fi
		if [ "$got" -lt "${sizes[$i]}" ]; then
			log "failed $set: $f arrived cut short"
			show_err
			return 1
		fi
		if [ "$(sha256_of "$dir/$f")" != "${sums[$i]}" ]; then
			log "refused $set: $f does not match the hash in its manifest"
			return 1
		fi
	done
	if [ -n "$VERIFY_KEY" ]; then
		if ! set_opens "$dir"; then
			log "refused $set: a file in it does not open with the key given"
			return 1
		fi
		kind=opened
	fi
	if [ -e "$VAULT/sets/$set" ]; then
		log "failed $set: sets/$set is in the vault already but is not whole. Move it away by hand"
		return 1
	fi
	# The server is told only about a set that is in sets/.
	if ! mv "$dir" "$VAULT/sets/$set"; then
		log "failed $set: it could not be moved into sets/"
		return 1
	fi
	log "pulled $set: ${#files[@]} file(s), $MANIFEST_BYTES bytes"
	ack "$set" "$kind"
}

# ---- the lock ----------------------------------------------------------------
# A folder, because making one either works or fails, on a share too. It
# holds who took it and when. One left behind by a machine that went to sleep
# is taken over after 12 hours.
trap '[ "$LOCKED" -eq 0 ] || rm -rf "${VAULT:?}/pull.lock"' EXIT
STALE=""
if ! mkdir "$VAULT/pull.lock" 2>/dev/null; then
	read -r _ STALE 2>/dev/null <"$VAULT/pull.lock/owner" || true
	if ! valid_backup_set "$STALE" || ! backup_older_than "$STALE" 12; then
		stop "another pull is running, or one was cut short less than 12 hours ago. If none is running, remove the folder $VAULT/pull.lock"
	fi
fi
LOCKED=1
printf '%s %s\n' "${HOSTNAME:-unknown}" "$(backup_now)" >"$VAULT/pull.lock/owner"
[ -z "$STALE" ] || log "took over a lock left behind by a pull that started at $STALE"
rm -rf "${VAULT:?}/partial"
mkdir -p "$VAULT/partial"

# ---- what the server has, and what of it to take ------------------------------
PROBLEMS=()
HELD=" $(backup_sets "$VAULT/sets" | tr '\n' ' ')"
# The newest set the vault holds as this run starts.
FLOOR="${HELD% }"
FLOOR="${FLOOR##* }"
AHEAD="$(date -u -d '1 hour' +%Y%m%dT%H%M%SZ)"
LIST_RE='^([0-9]{8}T[0-9]{6}Z) (acked|waiting) [0-9]+ [0-9]+$'
LISTED=()
WANTED=()
REACK=()
GONE=" "
TARGET=""
listed_ok=0
unreadable=0
future=0
backdated=0
invented=0
over=0

if ! fetch_text "sudo hostit backup list" "$VAULT/partial/list"; then
	log "failed: the server did not give its list of sets"
	show_err
	PROBLEMS+=("the list of backup sets could not be fetched from the server")
else
	listed_ok=1
	while IFS= read -r line || [ -n "$line" ]; do
		# A line that is not a set is counted and never shown.
		if [[ ! "$line" =~ $LIST_RE ]]; then
			unreadable=$((unreadable + 1))
			continue
		fi
		set="${BASH_REMATCH[1]}"
		state="${BASH_REMATCH[2]}"
		# A name must be a real second. A 31st of November would otherwise
		# count as one more day, and a 13th month as one more month.
		if ! valid_backup_time "$set"; then
			invented=$((invented + 1))
			continue
		fi
		if [[ "$set" > "$AHEAD" ]]; then
			future=$((future + 1))
			continue
		fi
		case "$HELD" in
		*" $set "*)
			LISTED+=("$set")
			[ "$state" != waiting ] || REACK+=("$set")
			continue
			;;
		esac
		# Nothing dated before what the vault already holds is taken in. A
		# server that could backfill could fill the kept days with sets of
		# its own and push the real ones out.
		if [ -n "$FLOOR" ] && [[ ! "$set" > "$FLOOR" ]]; then
			backdated=$((backdated + 1))
			continue
		fi
		LISTED+=("$set")
		WANTED+=("$set")
	done <"$VAULT/partial/list"
	[ "$unreadable" -eq 0 ] || log "passed over $unreadable line(s) of the server's list that do not name a set"
	[ "$backdated" -eq 0 ] || log "refused $backdated set(s) dated before the newest one the vault holds"
	if [ "$invented" -gt 0 ]; then
		log "refused $invented set(s) named after a date that does not exist"
		PROBLEMS+=("the server listed $invented backup set(s) named after a date that does not exist, which were refused")
	fi
	if [ "$future" -gt 0 ]; then
		log "refused $future set(s) dated more than an hour ahead of this machine's clock"
		PROBLEMS+=("the server listed $future backup set(s) dated in the future, which were refused")
	fi
fi

# Newest first: the copy that matters most is the first one home. A set that
# fails does not stop the others, and one the server has pruned in the
# meantime is passed over without counting as a failure. No more than
# MAX_NEW sets are taken in one run, which bounds what a server can add to
# the kept days with one answer.
if [ "${#WANTED[@]}" -gt 0 ]; then
	mapfile -t WANTED < <(printf '%s\n' "${WANTED[@]}" | sort -r)
fi
if [ "${#WANTED[@]}" -gt "$MAX_NEW" ]; then
	over=$((${#WANTED[@]} - MAX_NEW))
	WANTED=("${WANTED[@]:0:$MAX_NEW}")
	log "refused $over set(s): one pull takes in the newest $MAX_NEW new sets and no more"
	PROBLEMS+=("the server listed more new backup sets than one pull takes in, and $over were refused")
fi
for set in "${WANTED[@]}"; do
	rc=0
	pull_set "$set" || rc=$?
	if [ "$rc" -eq 3 ]; then
		GONE="$GONE$set "
		log "skipped $set: the server no longer has it"
	fi
done
# A set the vault holds but the server still counts as waiting: the word did
# not get through last time. Say it again.
for set in "${REACK[@]}"; do
	kind=plain
	if [ -n "$VERIFY_KEY" ] && backup_set_complete "$VAULT/sets/$set" && set_opens "$VAULT/sets/$set"; then
		kind=opened
	fi
	ack "$set" "$kind" || true
done

# The run is judged by the newest set the server still has.
for set in "${LISTED[@]}"; do
	case "$GONE" in
	*" $set "*) continue ;;
	esac
	[[ ! "$set" > "$TARGET" ]] || TARGET="$set"
done
have_newest=0
if [ "$listed_ok" -eq 1 ]; then
	if [ -z "$TARGET" ]; then
		PROBLEMS+=("the server has no complete backup set to pull")
	elif ! backup_set_complete "$VAULT/sets/$TARGET"; then
		PROBLEMS+=("the vault does not hold the server's newest backup set, $TARGET")
	else
		have_newest=1
		[ "${#WANTED[@]}" -gt 0 ] || log "nothing new: the vault already holds the server's newest set, $TARGET"
	fi
fi

# ---- thin out the vault ------------------------------------------------------
# Only after a run that left the server's newest set safely here, and from
# set names alone. A folder with any other kind of name is never touched. The
# sets are read once, the list of what to keep is made from that reading, and
# only names from that reading are removed. Nothing is removed unless the
# list to keep holds the newest of them: a list that came out empty or short
# must never be the reason a set goes.
if [ "$have_newest" -eq 1 ]; then
	mapfile -t IN_VAULT < <(backup_sets "$VAULT/sets")
	KEEPING=" "
	newest_here=""
	if [ "${#IN_VAULT[@]}" -gt 0 ]; then
		newest_here="${IN_VAULT[$((${#IN_VAULT[@]} - 1))]}"
		KEEPING=" $(printf '%s\n' "${IN_VAULT[@]}" | backup_keep_list "$KEEP" "$KEEP_MONTHLY" | tr '\n' ' ')"
	fi
	case "$KEEPING" in
	*" ${newest_here:-none} "*)
		for set in "${IN_VAULT[@]}"; do
			case "$KEEPING" in
			*" $set "*) continue ;;
			esac
			rm -rf "${VAULT:?}/sets/$set"
			log "removed $set: past the $KEEP day(s) and $KEEP_MONTHLY month(s) that are kept"
		done
		;;
	*)
		log "removed nothing: the list of sets to keep did not hold the newest set in the vault"
		PROBLEMS+=("the vault was not thinned out, because its sets could not be read in full")
		;;
	esac
fi
NEWEST="$(backup_sets "$VAULT/sets" | tail -n 1)"

# ---- how the server's own nightly run went -----------------------------------
# This script is the one thing that runs every day on a machine the owner
# looks at, so it is the one that reports.
STATUS_RE='^(configured|unconfigured) (ok|failed|none) ([0-9]{8}T[0-9]{6}Z|-) ([0-9]{8}T[0-9]{6}Z|-)$'
status=""
if fetch_text "sudo hostit backup status --line" "$VAULT/partial/status"; then
	IFS= read -r status <"$VAULT/partial/status" || true
fi
if [[ "$status" =~ $STATUS_RE ]]; then
	[ "${BASH_REMATCH[1]}" = configured ] || PROBLEMS+=("backups are not configured on the server")
	[ "${BASH_REMATCH[2]}" != failed ] || PROBLEMS+=("the last backup run on the server failed")
	if [ "${BASH_REMATCH[3]}" = - ]; then
		PROBLEMS+=("the server has made no backup set yet")
	elif backup_older_than "${BASH_REMATCH[3]}" 30; then
		PROBLEMS+=("the newest backup set on the server is older than 30 hours")
	fi
else
	PROBLEMS+=("the server did not say how its last backup run went")
fi

rm -rf "${VAULT:?}/partial"
mkdir -p "$VAULT/partial"
if [ "${#PROBLEMS[@]}" -eq 0 ]; then
	printf '%s ok %s\n' "$(backup_now)" "${NEWEST:--}" >"$VAULT/last-pull"
	[ -z "$REPORT" ] || printf 'ok\n' >"$REPORT"
	log "ok: the vault holds $NEWEST and the server reports no trouble"
	exit 0
fi
sentence="$(printf '%s; ' "${PROBLEMS[@]}")"
sentence="Backups need a look: ${sentence%; }."
printf '%s failed %s\n' "$(backup_now)" "${NEWEST:--}" >"$VAULT/last-pull"
[ -z "$REPORT" ] || printf '%s\n' "$sentence" >"$REPORT"
log "$sentence"
exit 1
