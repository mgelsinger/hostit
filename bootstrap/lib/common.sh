#!/usr/bin/env bash
# shellcheck shell=bash disable=SC2034
# Shared helpers for the hostit scripts. This file is sourced, never run.
#
# Conventions:
#   - Every change to the system goes through change() or ensure_file(), so
#     check mode can report what would happen without doing it.
#   - CHANGES counts changes made (or needed, in check mode).
#   - LAST_CHANGED is 1 after an ensure_* call that changed something.

HOSTIT_ETC="${HOSTIT_ETC:-/etc/hostit}"

CHANGES=0
CHECK_ONLY=0
LAST_CHANGED=0

info() { printf '[hostit] %s\n' "$*"; }
warn() { printf '[hostit] WARNING: %s\n' "$*" >&2; }
die() {
	printf '[hostit] ERROR: %s\n' "$*" >&2
	exit 1
}

require_root() {
	[ "$(id -u)" -eq 0 ] || die "run this as root (use sudo)"
}

# change DESCRIPTION COMMAND [ARGS...]
# Runs the command unless in check mode. Always counts as one change.
change() {
	local desc="$1"
	shift
	CHANGES=$((CHANGES + 1))
	LAST_CHANGED=1
	if [ "$CHECK_ONLY" -eq 1 ]; then
		info "would change: $desc"
		return 0
	fi
	info "change: $desc"
	"$@"
}

# ensure_file PATH MODE OWNER:GROUP
# Content comes from stdin. Writes only when content, mode or owner differ.
# MODE is octal without a leading zero, for example 644.
ensure_file() {
	local path="$1" mode="$2" owner="$3" tmp
	LAST_CHANGED=0
	tmp="$(mktemp)"
	cat >"$tmp"
	if [ -f "$path" ] && cmp -s "$tmp" "$path" &&
		[ "$(stat -c '%a %U:%G' "$path")" = "$mode $owner" ]; then
		rm -f "$tmp"
		return 0
	fi
	CHANGES=$((CHANGES + 1))
	LAST_CHANGED=1
	if [ "$CHECK_ONLY" -eq 1 ]; then
		info "would change: write $path"
		rm -f "$tmp"
		return 0
	fi
	install -D -m "$mode" -o "${owner%%:*}" -g "${owner##*:}" "$tmp" "$path"
	rm -f "$tmp"
	info "change: wrote $path"
}

# ensure_dir PATH MODE OWNER:GROUP
ensure_dir() {
	local path="$1" mode="$2" owner="$3"
	LAST_CHANGED=0
	if [ -d "$path" ] && [ "$(stat -c '%a %U:%G' "$path")" = "$mode $owner" ]; then
		return 0
	fi
	CHANGES=$((CHANGES + 1))
	LAST_CHANGED=1
	if [ "$CHECK_ONLY" -eq 1 ]; then
		info "would change: directory $path"
		return 0
	fi
	install -d -m "$mode" -o "${owner%%:*}" -g "${owner##*:}" "$path"
	info "change: directory $path"
}

pkg_installed() {
	dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'
}

# load_conf FILE
# Reads HOSTIT_NAME=value lines into shell variables. Nothing in the file is
# executed. A value may be wrapped in one pair of single or double quotes.
load_conf() {
	local file="$1" line key val n=0
	[ -r "$file" ] || die "cannot read settings file: $file"
	while IFS= read -r line || [ -n "$line" ]; do
		n=$((n + 1))
		line="${line%$'\r'}"
		[[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue
		if [[ "$line" =~ ^(HOSTIT_[A-Z0-9_]+)=(.*)$ ]]; then
			key="${BASH_REMATCH[1]}"
			val="${BASH_REMATCH[2]}"
			if [[ "$val" =~ ^\"(.*)\"$ ]] || [[ "$val" =~ ^\'(.*)\'$ ]]; then
				val="${BASH_REMATCH[1]}"
			fi
			printf -v "$key" '%s' "$val"
		else
			die "$file line $n: expected HOSTIT_NAME=value"
		fi
	done <"$file"
}

valid_ipv4() {
	local ip="$1" o IFS=.
	[[ "$ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
	for o in $ip; do
		[ "$((10#$o))" -le 255 ] || return 1
	done
}

valid_ipv4_cidr() {
	local cidr="$1" ip bits
	[[ "$cidr" =~ ^([0-9.]+)/([0-9]{1,2})$ ]] || return 1
	# Copy the captures first: valid_ipv4 runs its own match and resets them.
	ip="${BASH_REMATCH[1]}"
	bits="${BASH_REMATCH[2]}"
	valid_ipv4 "$ip" && [ "$bits" -le 32 ]
}

valid_port() {
	[[ "$1" =~ ^[0-9]{1,5}$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

valid_username() {
	[[ "$1" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] && [ "$1" != "root" ]
}

valid_domain() {
	[[ "$1" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,}$ ]]
}

valid_wg_key() {
	[[ "$1" =~ ^[A-Za-z0-9+/]{43}=$ ]]
}

# valid_ssh_pubkey "type base64 [comment]"
valid_ssh_pubkey() {
	local key="$1" tmp rc=0
	[[ "$key" =~ ^(ssh-ed25519|sk-ssh-ed25519@openssh\.com|ecdsa-sha2-nistp(256|384|521)|sk-ecdsa-sha2-nistp256@openssh\.com|ssh-rsa)\ [A-Za-z0-9+/]+=*(\ .*)?$ ]] || return 1
	tmp="$(mktemp)"
	printf '%s\n' "$key" >"$tmp"
	ssh-keygen -l -f "$tmp" >/dev/null 2>&1 || rc=1
	rm -f "$tmp"
	return "$rc"
}

# ipv4_in_cidr IP CIDR
ipv4_in_cidr() {
	local ip="$1" net="${2%/*}" bits="${2#*/}" a b c d ipn netn mask
	IFS=. read -r a b c d <<<"$ip"
	ipn=$(((a << 24) | (b << 16) | (c << 8) | d))
	IFS=. read -r a b c d <<<"$net"
	netn=$(((a << 24) | (b << 16) | (c << 8) | d))
	if [ "$bits" -eq 0 ]; then
		mask=0
	else
		mask=$(((0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF))
	fi
	[ $((ipn & mask)) -eq $((netn & mask)) ]
}

# Settings every hostit script needs. Fails with one message per problem.
validate_conf() {
	local problems=0 entry name ip key
	local subnet="${HOSTIT_WG_SERVER_ADDR:-}"

	_bad() {
		printf '[hostit] settings: %s\n' "$*" >&2
		problems=$((problems + 1))
	}

	valid_domain "${HOSTIT_DOMAIN:-}" || _bad "HOSTIT_DOMAIN is not a domain name"
	valid_ipv4 "${HOSTIT_VPS_PUBLIC_IP:-}" || _bad "HOSTIT_VPS_PUBLIC_IP is not an IPv4 address"
	valid_username "${HOSTIT_ADMIN_USER:-}" || _bad "HOSTIT_ADMIN_USER is not a valid user name (and may not be root)"
	valid_ssh_pubkey "${HOSTIT_ADMIN_SSH_PUBKEY:-}" || _bad "HOSTIT_ADMIN_SSH_PUBKEY is not an SSH public key"
	valid_ssh_pubkey "${HOSTIT_SIGNING_PUBKEY:-}" || _bad "HOSTIT_SIGNING_PUBKEY is not an SSH public key"
	[[ "${HOSTIT_SIGNER_PRINCIPAL:-}" =~ ^[A-Za-z0-9._@+-]+$ ]] || _bad "HOSTIT_SIGNER_PRINCIPAL must be one word"
	valid_port "${HOSTIT_WG_PORT:-}" || _bad "HOSTIT_WG_PORT is not a port number"
	valid_ipv4_cidr "$subnet" || _bad "HOSTIT_WG_SERVER_ADDR must look like 10.77.0.1/24"
	[ -n "${HOSTIT_REBOOT_ONCALENDAR:-}" ] || _bad "HOSTIT_REBOOT_ONCALENDAR is empty"
	[[ "${HOSTIT_REPO_PRODUCT:-}" =~ ^git@github\.com:[A-Za-z0-9._-]+/[A-Za-z0-9._-]+\.git$ ]] || _bad "HOSTIT_REPO_PRODUCT must look like git@github.com:owner/repo.git"
	[[ "${HOSTIT_REPO_INSTANCE:-}" =~ ^git@github\.com:[A-Za-z0-9._-]+/[A-Za-z0-9._-]+\.git$ ]] || _bad "HOSTIT_REPO_INSTANCE must look like git@github.com:owner/repo.git"
	[[ "${HOSTIT_REPO_BRANCH:-}" =~ ^[A-Za-z0-9._/-]+$ ]] || _bad "HOSTIT_REPO_BRANCH is not a branch name"
	[[ "${HOSTIT_INSTANCE_SUBDIR:-}" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ ]] || _bad "HOSTIT_INSTANCE_SUBDIR must be a relative path"
	[[ "${HOSTIT_INSTANCE_SUBDIR:-}" != *..* ]] || _bad "HOSTIT_INSTANCE_SUBDIR may not contain .."

	if [ -z "${HOSTIT_WG_PEERS:-}" ]; then
		_bad "HOSTIT_WG_PEERS needs at least one peer"
	elif valid_ipv4_cidr "$subnet"; then
		for entry in $HOSTIT_WG_PEERS; do
			IFS=, read -r name ip key <<<"$entry"
			[[ "$name" =~ ^[a-z0-9][a-z0-9-]{0,30}$ ]] || _bad "peer '$entry': name must be lowercase letters, digits or hyphens"
			if valid_ipv4 "$ip"; then
				ipv4_in_cidr "$ip" "$subnet" || _bad "peer '$name': $ip is outside $subnet"
				[ "$ip" != "${subnet%/*}" ] || _bad "peer '$name': $ip is the server's own address"
			else
				_bad "peer '$name': '$ip' is not an IPv4 address"
			fi
			valid_wg_key "$key" || _bad "peer '$name': public key is not a WireGuard key"
		done
	fi

	unset -f _bad
	[ "$problems" -eq 0 ] || die "$problems problem(s) in the settings file"
}

# Paths derived from the settings.
set_paths() {
	HOSTIT_PRODUCT_DIR="${HOSTIT_PRODUCT_DIR:-/opt/hostit}"
	HOSTIT_INSTANCE_REPO_DIR="${HOSTIT_INSTANCE_REPO_DIR:-/opt/hostit-instance}"
	# When the nightly backup runs. Optional in instance.conf. Server time is
	# UTC, and the value is a systemd calendar expression.
	HOSTIT_BACKUP_ONCALENDAR="${HOSTIT_BACKUP_ONCALENDAR:-*-*-* 08:00:00}"
	HOSTIT_INSTANCE_DIR="$HOSTIT_INSTANCE_REPO_DIR/$HOSTIT_INSTANCE_SUBDIR"
	HOSTIT_SIGNERS="$HOSTIT_ETC/allowed_signers"
	HOSTIT_WG_SERVER_IP="${HOSTIT_WG_SERVER_ADDR%/*}"
}

# verify_commit REPO_DIR COMMIT
# True only when COMMIT carries a good signature from a key in the signer list.
# Git picks the verifier from the signature itself, so the other kinds are
# turned off here: a signature that some key in a GnuPG keyring vouches for
# is not one from the signer list.
verify_commit() {
	git -C "$1" \
		-c gpg.program=false \
		-c gpg.openpgp.program=false \
		-c gpg.x509.program=false \
		-c gpg.format=ssh \
		-c gpg.ssh.program=ssh-keygen \
		-c "gpg.ssh.allowedSignersFile=$HOSTIT_SIGNERS" \
		verify-commit "$2" >/dev/null 2>&1
}
