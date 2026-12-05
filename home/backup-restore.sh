#!/usr/bin/env bash
# Open a backup set from the vault, to prove it opens or to put an app's data
# back on the server. Run it on your own machine, with WireGuard connected.
# It works in Git Bash on Windows and on Linux.
#
# Usage: backup-restore.sh --vault DIR --key IDENTITY --check [NAME]
#        backup-restore.sh --vault DIR --key IDENTITY --server USER@HOST NAME
#
#   --vault DIR         the folder backup-pull.sh fills
#   --key IDENTITY      the age identity file that opens the backups. If it is
#                       protected by a passphrase, age asks for it
#   --set SET           use this set, not the newest one that holds NAME.
#                       After a break-in or a loss, name the last set from
#                       before the trouble: the newest one may hold the damage
#   --check             change nothing on the server. Decrypt the app's
#                       archive and count what is in it. With no NAME, open
#                       the small canary file every set holds. With --server,
#                       the server is then told that a set was opened, which
#                       is what lets apps keep data
#   --server USER@HOST  the server, as you would name it to ssh
#
# A restore decrypts here and sends the plain archive over SSH to
# "hostit backup restore NAME" on the server. That command checks the archive,
# swaps the app's data folder and keeps the old one. The server never sees the
# key. The set that will be used is printed, with its date and size, before
# anything is sent.
#
# The ssh program comes from HOSTIT_SSH (default: ssh).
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
KEY=""
SET=""
CHECK=0
NAME=""

while [ "$#" -gt 0 ]; do
	case "$1" in
	--server | --vault | --key | --set)
		[ "$#" -ge 2 ] || die "$1 needs a value"
		case "$1" in
		--server) SERVER="$2" ;;
		--vault) VAULT="${2%/}" ;;
		--key) KEY="$2" ;;
		--set) SET="$2" ;;
		esac
		shift
		;;
	--check) CHECK=1 ;;
	-h | --help)
		sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'
		exit 0
		;;
	-*) die "unknown option: $1 (see --help)" ;;
	*)
		[ -z "$NAME" ] || die "give one app name, not two"
		NAME="$1"
		;;
	esac
	shift
done

[ -n "$VAULT" ] || die "say where the vault is with --vault DIR"
[ -n "$KEY" ] || die "say which age identity opens the backups with --key FILE"
[ -r "$KEY" ] || die "cannot read the identity file given with --key"
if [ -n "$NAME" ]; then
	valid_app_name "$NAME" || die "'$NAME' is not an app name"
elif [ "$CHECK" -eq 0 ]; then
	die "say which app to restore, or use --check to only prove that a set opens (see --help)"
fi
if [ "$CHECK" -eq 0 ] && [ -z "$SERVER" ]; then
	die "say which server with --server USER@HOST"
fi
if [ -n "$SERVER" ]; then
	[[ "$SERVER" =~ ^[A-Za-z0-9_][A-Za-z0-9._@-]*$ ]] || die "--server must look like USER@HOST"
fi
if [ -n "$SET" ]; then
	valid_backup_time "$SET" || die "--set takes a set name, like 20261206T080003Z"
fi
command -v age >/dev/null 2>&1 || die "age is needed to open a backup"
if [ ! -d "$VAULT/sets" ] || [ ! -f "$VAULT/hostit-vault" ]; then
	die "$VAULT is not a hostit vault: the marker file hostit-vault is not there. Is the share connected?"
fi

FILE="${NAME:-$BACKUP_CANARY}.tar.gz.age"

# The set to use: the one named, or the newest whole set that holds the file.
if [ -n "$SET" ]; then
	backup_set_complete "$VAULT/sets/$SET" || die "the vault holds no whole set named $SET"
	manifest_has "$FILE" || die "set $SET holds no backup of $NAME"
else
	for s in $(backup_sets "$VAULT/sets" | sort -r); do
		backup_set_complete "$VAULT/sets/$s" || continue
		if manifest_has "$FILE"; then
			SET="$s"
			break
		fi
	done
	[ -n "$SET" ] || die "no set in the vault holds a backup of ${NAME:-anything}"
fi

# The file must still be what the manifest says it is.
ARCHIVE="$VAULT/sets/$SET/$FILE"
size=0
sum=""
for i in "${!MANIFEST_FILES[@]}"; do
	if [ "${MANIFEST_FILES[$i]}" = "$FILE" ]; then
		size="${MANIFEST_SIZES[$i]}"
		sum="${MANIFEST_SUMS[$i]}"
	fi
done
[ "$(sha256_of "$ARCHIVE")" = "$sum" ] || die "$FILE in set $SET does not match the hash in its manifest. The copy in the vault is damaged: use another set with --set"
info "using set $SET, made $(backup_set_date "$SET"): $FILE, $size bytes"

if [ "$CHECK" -eq 1 ]; then
	if [ -n "$NAME" ]; then
		entries="$(age -d -i "$KEY" "$ARCHIVE" | tar -tzf - | wc -l)" || die "the backup of $NAME in set $SET did not open with that key"
		[ "$((entries))" -gt 0 ] || die "the backup of $NAME in set $SET opened but holds nothing"
		info "it opens: the backup of $NAME in set $SET holds $((entries)) entries"
	else
		# The canary's one file holds the name of its set.
		inside="$(age -d -i "$KEY" "$ARCHIVE" | tar -xzOf - | tr -d '\r\n')" || die "the canary of set $SET did not open with that key"
		[ "$inside" = "$SET" ] || die "the canary of set $SET opened but does not name its set"
		info "it opens: the canary of set $SET decrypts with that key and names its set"
	fi
	if [ -z "$SERVER" ]; then
		info "the server was not told (no --server). Until it is, it may still refuse apps that keep data"
		exit 0
	fi
	rc=0
	"$SSH" -o BatchMode=yes -- "$SERVER" "sudo hostit backup ack $SET opened" </dev/null >/dev/null || rc=$?
	case "$rc" in
	0) info "told the server that set $SET was opened with a key" ;;
	3) info "the server no longer has set $SET, so there was nothing to tell it. The check itself passed" ;;
	*) die "the check passed, but the server could not be told. Run this again when it can be reached" ;;
	esac
	exit 0
fi

info "sending the backup of $NAME to $SERVER. The server checks it before it changes anything"
if age -d -i "$KEY" "$ARCHIVE" | "$SSH" -o BatchMode=yes -- "$SERVER" "sudo hostit backup restore $NAME"; then
	info "the server restored $NAME from set $SET"
else
	die "the restore of $NAME did not go through. What the server said is above"
fi
