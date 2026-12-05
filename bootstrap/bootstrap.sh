#!/usr/bin/env bash
# hostit bootstrap, stage 1: the base system.
#
# Takes a fresh Ubuntu 24.04 LTS server to a known state: admin user, SSH
# settings, WireGuard, Docker, swap, log cap, security updates, the server's
# keys, the nightly backup timer and the verified checkouts of the two repos.
#
# It does not touch the firewall. That is lockdown.sh, stage 2, which you run
# only after SSH over WireGuard is proven.
#
# Usage:
#   sudo ./bootstrap.sh [--check] [--skip-upgrade] [SETTINGS_FILE]
#
#   --check          Change nothing. Report what a real run would change.
#                    Exit status 0 means nothing would change, 3 means
#                    something would.
#   --skip-upgrade   Skip the full package upgrade (useful for quick reruns).
#   SETTINGS_FILE    Path to instance.conf. Defaults to the verified checkout.
#
# Safe to run again at any time.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

FILES="$SCRIPT_DIR/files"
DOCKER_KEY_FPR="9DC858229FC7DD38854AE2D88D81803C0EBFCD88"
GITHUB_HOST_KEY="github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"

SKIP_UPGRADE=0
ALLOW_OTHER_OS=0
CONF=""
APT_UPDATED=0
UNITS_CHANGED=0
SIGNER_MISMATCH=0
REPOS_PENDING=0
REPOS_REFUSED=0

parse_args() {
	while [ "$#" -gt 0 ]; do
		case "$1" in
		--check) CHECK_ONLY=1 ;;
		--skip-upgrade) SKIP_UPGRADE=1 ;;
		--allow-other-os) ALLOW_OTHER_OS=1 ;;
		-h | --help)
			sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'
			exit 0
			;;
		-*) die "unknown option: $1" ;;
		*) CONF="$1" ;;
		esac
		shift
	done
}

# Runs a follow-up action (a reload or restart) after a counted change.
followup() {
	[ "$CHECK_ONLY" -eq 1 ] && return 0
	"$@"
}

apt_update_once() {
	[ "$APT_UPDATED" -eq 1 ] && return 0
	apt-get update -qq
	APT_UPDATED=1
}

_apt_install() {
	apt_update_once
	DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a \
		apt-get install -y -qq --no-install-recommends "$@"
}

install_missing() {
	local missing=() p
	for p in "$@"; do
		pkg_installed "$p" || missing+=("$p")
	done
	[ "${#missing[@]}" -eq 0 ] && return 0
	change "install packages: ${missing[*]}" _apt_install "${missing[@]}"
}

step_os() {
	local id="" ver=""
	# shellcheck disable=SC1091
	id="$(. /etc/os-release && printf '%s' "${ID:-}")"
	# shellcheck disable=SC1091
	ver="$(. /etc/os-release && printf '%s' "${VERSION_ID:-}")"
	if [ "$id" != "ubuntu" ] || [ "$ver" != "24.04" ]; then
		[ "$ALLOW_OTHER_OS" -eq 1 ] || die "this script is written for Ubuntu 24.04 LTS, found $id $ver (use --allow-other-os to try anyway)"
		warn "untested OS: $id $ver"
	fi
	command -v systemctl >/dev/null 2>&1 || die "systemd is required"
}

step_packages() {
	if [ "$CHECK_ONLY" -eq 0 ] && [ "$SKIP_UPGRADE" -eq 0 ]; then
		info "updating packages (not counted as a change)"
		apt_update_once
		DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get -y -qq \
			-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
			full-upgrade
	fi
	install_missing ca-certificates curl gnupg git jq sudo iproute2 \
		openssh-server wireguard-tools nftables unattended-upgrades \
		systemd-timesyncd age
}

step_admin() {
	local u="$HOSTIT_ADMIN_USER" home tmp
	if ! id -u "$u" >/dev/null 2>&1; then
		change "create admin user $u" adduser --quiet --disabled-password --gecos "" "$u"
	fi
	if id -u "$u" >/dev/null 2>&1; then
		if ! id -nG "$u" | tr ' ' '\n' | grep -x sudo >/dev/null; then
			change "add $u to the sudo group" usermod -aG sudo "$u"
		fi
		home="$(getent passwd "$u" | cut -d: -f6)"
		ensure_dir "$home/.ssh" 700 "$u:$u"
		ensure_file "$home/.ssh/authorized_keys" 600 "$u:$u" <<<"$HOSTIT_ADMIN_SSH_PUBKEY"
	fi
	# The admin user has no password, so sudo cannot ask for one.
	tmp="$(mktemp)"
	printf '%s ALL=(ALL:ALL) NOPASSWD: ALL\n' "$u" >"$tmp"
	visudo -cf "$tmp" >/dev/null || {
		rm -f "$tmp"
		die "generated sudoers entry failed validation"
	}
	ensure_file /etc/sudoers.d/90-hostit-admin 440 root:root <"$tmp"
	rm -f "$tmp"
}

sshd_effective_ok() {
	local out want
	out="$(sshd -T 2>/dev/null)" || return 1
	for want in "permitrootlogin no" "passwordauthentication no" \
		"kbdinteractiveauthentication no" "pubkeyauthentication yes" \
		"allowusers $HOSTIT_ADMIN_USER"; do
		grep -qix "$want" <<<"$out" || {
			warn "sshd effective setting missing: $want"
			return 1
		}
	done
}

step_sshd() {
	local dropin=/etc/ssh/sshd_config.d/00-hostit.conf home
	home="$(getent passwd "$HOSTIT_ADMIN_USER" | cut -d: -f6 || true)"
	if [ "$CHECK_ONLY" -eq 0 ] && [ ! -s "$home/.ssh/authorized_keys" ]; then
		die "refusing to restrict SSH: $HOSTIT_ADMIN_USER has no authorized key yet"
	fi
	# The name sorts first on purpose. sshd keeps the first value it reads, so
	# a later drop-in (cloud-init writes one) cannot turn passwords back on.
	ensure_file "$dropin" 600 root:root <<EOF
# Managed by hostit bootstrap. Do not edit by hand.
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AuthenticationMethods publickey
AllowUsers $HOSTIT_ADMIN_USER
X11Forwarding no
EOF
	if [ "$LAST_CHANGED" -eq 1 ] && [ "$CHECK_ONLY" -eq 0 ]; then
		install -d -m 755 /run/sshd
		if ! sshd -t; then
			rm -f "$dropin"
			die "sshd rejected the new settings; the drop-in was removed and nothing was reloaded"
		fi
		systemctl try-reload-or-restart ssh.service 2>/dev/null ||
			systemctl try-reload-or-restart sshd.service
	fi
	if [ "$LAST_CHANGED" -eq 0 ] || [ "$CHECK_ONLY" -eq 0 ]; then
		install -d -m 755 /run/sshd 2>/dev/null || true
		sshd_effective_ok || die "sshd is not using the hostit settings; look for a conflicting file in /etc/ssh/sshd_config.d"
	fi
}

_wg_genkey() {
	(
		umask 077
		wg genkey >/etc/wireguard/server.key
	)
}

wg_conf() {
	local entry name ip key
	cat <<EOF
# Managed by hostit bootstrap. Do not edit by hand.
# The private key stays in /etc/wireguard/server.key and is loaded by PostUp.
[Interface]
Address = $HOSTIT_WG_SERVER_ADDR
ListenPort = $HOSTIT_WG_PORT
PostUp = wg set %i private-key /etc/wireguard/server.key
EOF
	for entry in $HOSTIT_WG_PEERS; do
		IFS=, read -r name ip key <<<"$entry"
		cat <<EOF

[Peer]
# $name
PublicKey = $key
AllowedIPs = $ip/32
EOF
	done
}

step_wireguard() {
	local conf_changed
	ensure_dir /etc/wireguard 700 root:root
	if [ ! -s /etc/wireguard/server.key ]; then
		change "generate the WireGuard server key" _wg_genkey
	fi
	wg_conf | ensure_file /etc/wireguard/wg0.conf 600 root:root
	conf_changed="$LAST_CHANGED"
	if ! systemctl is-enabled -q wg-quick@wg0 2>/dev/null; then
		change "enable WireGuard at boot" systemctl enable -q wg-quick@wg0
	fi
	if ! systemctl is-active -q wg-quick@wg0; then
		change "start WireGuard" systemctl start wg-quick@wg0
	elif [ "$conf_changed" -eq 1 ]; then
		followup systemctl restart wg-quick@wg0
	fi
}

docker_key_ok() {
	[ -s /etc/apt/keyrings/docker.asc ] || return 1
	[ "$(gpg --show-keys --with-colons /etc/apt/keyrings/docker.asc 2>/dev/null |
		awk -F: '$1 == "fpr" { print $10; exit }')" = "$DOCKER_KEY_FPR" ]
}

_docker_key_fetch() {
	local tmp got
	tmp="$(mktemp)"
	curl -fsSL --max-time 60 https://download.docker.com/linux/ubuntu/gpg -o "$tmp"
	got="$(gpg --show-keys --with-colons "$tmp" 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')"
	if [ "$got" != "$DOCKER_KEY_FPR" ]; then
		rm -f "$tmp"
		die "Docker's apt key has fingerprint '$got', expected $DOCKER_KEY_FPR; nothing was installed"
	fi
	install -D -m 644 -o root -g root "$tmp" /etc/apt/keyrings/docker.asc
	rm -f "$tmp"
}

step_docker() {
	local arch codename daemon_changed
	# daemon.json goes in before the packages, so Docker's very first start
	# already uses these settings.
	ensure_file /etc/docker/daemon.json 644 root:root <"$FILES/docker-daemon.json"
	daemon_changed="$LAST_CHANGED"

	docker_key_ok || change "fetch and check Docker's apt signing key" _docker_key_fetch
	arch="$(dpkg --print-architecture)"
	# shellcheck disable=SC1091
	codename="$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-noble}")"
	ensure_file /etc/apt/sources.list.d/docker.list 644 root:root <<EOF
deb [arch=$arch signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $codename stable
EOF
	if [ "$LAST_CHANGED" -eq 1 ]; then
		APT_UPDATED=0
	fi

	if pkg_installed docker-ce; then
		if [ "$daemon_changed" -eq 1 ]; then
			followup systemctl restart docker
		fi
	fi
	install_missing docker-ce docker-ce-cli containerd.io docker-compose-plugin
	if ! systemctl is-enabled -q docker 2>/dev/null; then
		change "enable Docker at boot" systemctl enable -q docker
	fi
	if pkg_installed docker-ce && ! systemctl is-active -q docker; then
		change "start Docker" systemctl start docker
	fi
}

_make_swap() {
	fallocate -l 2G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
	chmod 600 /swapfile
	mkswap -q /swapfile
	swapon /swapfile
	grep -q '^/swapfile[[:space:]]' /etc/fstab || printf '/swapfile none swap sw 0 0\n' >>/etc/fstab
}

step_swap() {
	# HOSTIT_TEST_CONTAINER exists for the integration test, which runs in a
	# container, where the kernel refuses swap files and systemd will not run
	# a time sync service. Never set it on a server.
	if [ "${HOSTIT_TEST_CONTAINER:-0}" = "1" ]; then
		warn "skipping the swap file (HOSTIT_TEST_CONTAINER is set)"
	elif [ -z "$(swapon --noheadings --show=NAME 2>/dev/null)" ]; then
		change "create a 2 GB swap file" _make_swap
	fi
	ensure_file /etc/sysctl.d/90-hostit.conf 644 root:root <<<"vm.swappiness = 10"
	if [ "$LAST_CHANGED" -eq 1 ]; then
		followup sysctl -q -p /etc/sysctl.d/90-hostit.conf
	fi
}

step_journald() {
	ensure_file /etc/systemd/journald.conf.d/90-hostit.conf 644 root:root <<EOF
# Managed by hostit bootstrap.
[Journal]
SystemMaxUse=200M
EOF
	if [ "$LAST_CHANGED" -eq 1 ]; then
		followup systemctl restart systemd-journald
	fi
}

install_unit() {
	# install_unit NAME (content on stdin)
	ensure_file "/etc/systemd/system/$1" 644 root:root
	if [ "$LAST_CHANGED" -eq 1 ]; then
		UNITS_CHANGED=1
	fi
}

step_updates() {
	if ! systemd-analyze calendar "$HOSTIT_REBOOT_ONCALENDAR" >/dev/null 2>&1; then
		die "HOSTIT_REBOOT_ONCALENDAR is not a systemd calendar expression: $HOSTIT_REBOOT_ONCALENDAR"
	fi
	ensure_file /etc/apt/apt.conf.d/52hostit-unattended-upgrades 644 root:root <"$FILES/52hostit-unattended-upgrades"
	ensure_file /usr/local/sbin/hostit-reboot-if-required 755 root:root <"$FILES/hostit-reboot-if-required"
	install_unit hostit-reboot.service <"$FILES/hostit-reboot.service"
	sed "s|@ONCALENDAR@|$HOSTIT_REBOOT_ONCALENDAR|" "$FILES/hostit-reboot.timer" | install_unit hostit-reboot.timer
	if [ "$UNITS_CHANGED" -eq 1 ]; then
		followup systemctl daemon-reload
		followup systemctl try-restart hostit-reboot.timer
	fi
	if ! systemctl is-enabled -q hostit-reboot.timer 2>/dev/null; then
		change "enable the weekly reboot window" systemctl enable -q --now hostit-reboot.timer
	fi
	if ! systemctl is-enabled -q unattended-upgrades 2>/dev/null; then
		change "enable unattended upgrades" systemctl enable -q --now unattended-upgrades
	fi
}

step_time() {
	# The reboot window and every log line are easier to reason about in UTC.
	if [ "$(timedatectl show -p Timezone --value 2>/dev/null)" != "UTC" ]; then
		change "set the server's time zone to UTC" timedatectl set-timezone UTC
	fi
	if [ "${HOSTIT_TEST_CONTAINER:-0}" = "1" ]; then
		warn "skipping time sync (HOSTIT_TEST_CONTAINER is set)"
	elif [ "$(timedatectl show -p NTP --value 2>/dev/null)" != "yes" ]; then
		change "turn on time sync" timedatectl set-ntp true
	fi
}

_age_keygen() {
	(
		umask 077
		age-keygen -o "$HOSTIT_ETC/age.key" 2>/dev/null
	)
}

step_keys() {
	local want name key
	ensure_dir "$HOSTIT_ETC" 755 root:root
	ensure_dir "$HOSTIT_ETC/deploy" 700 root:root

	if [ ! -s "$HOSTIT_ETC/age.key" ]; then
		change "generate the server's age key" _age_keygen
	elif [ "$(stat -c '%a %U:%G' "$HOSTIT_ETC/age.key")" != "600 root:root" ]; then
		change "restrict the age key to root" chmod 600 "$HOSTIT_ETC/age.key"
		followup chown root:root "$HOSTIT_ETC/age.key"
	fi

	# The signer list is the trust anchor for everything the server runs.
	# It is written once. After that only a person changes it, by hand.
	want="$HOSTIT_SIGNER_PRINCIPAL namespaces=\"git\" $(cut -d' ' -f1,2 <<<"$HOSTIT_SIGNING_PUBKEY")"
	if [ ! -e "$HOSTIT_SIGNERS" ]; then
		ensure_file "$HOSTIT_SIGNERS" 644 root:root <<<"$want"
	elif ! grep -qxF "$want" "$HOSTIT_SIGNERS"; then
		SIGNER_MISMATCH=1
		warn "the signer list on this server does not match HOSTIT_SIGNING_PUBKEY"
		warn "it was left alone; edit $HOSTIT_SIGNERS by hand if the change is intended"
	fi

	ensure_file "$HOSTIT_ETC/known_hosts" 644 root:root <<<"$GITHUB_HOST_KEY"

	for name in product instance; do
		key="$HOSTIT_ETC/deploy/${name}_ed25519"
		if [ ! -s "$key" ]; then
			change "generate the read-only deploy key for the $name repo" \
				ssh-keygen -q -t ed25519 -N "" -C "hostit-deploy-$name@$(hostname)" -f "$key"
		fi
	done
}

step_helpers() {
	ensure_file "$HOSTIT_ETC/paths.conf" 644 root:root <<EOF
# Written by hostit bootstrap. Read by the helper scripts.
HOSTIT_PRODUCT_DIR=$HOSTIT_PRODUCT_DIR
HOSTIT_INSTANCE_REPO_DIR=$HOSTIT_INSTANCE_REPO_DIR
HOSTIT_INSTANCE_DIR=$HOSTIT_INSTANCE_DIR
EOF
	ensure_file /usr/local/sbin/hostit 755 root:root <"$FILES/hostit"
	ensure_file /usr/local/sbin/hostit-secrets 755 root:root <"$FILES/hostit-secrets"
	install_unit hostit-secrets.service <"$FILES/hostit-secrets.service"
	if [ "$UNITS_CHANGED" -eq 1 ]; then
		followup systemctl daemon-reload
	fi
	if ! systemctl is-enabled -q hostit-secrets.service 2>/dev/null; then
		change "enable secret decryption at boot" systemctl enable -q hostit-secrets.service
	fi
}

step_backup() {
	# The units run /usr/local/sbin/hostit, which the step before this wrote.
	if ! systemd-analyze calendar "$HOSTIT_BACKUP_ONCALENDAR" >/dev/null 2>&1; then
		die "HOSTIT_BACKUP_ONCALENDAR is not a systemd calendar expression: $HOSTIT_BACKUP_ONCALENDAR"
	fi
	install_unit hostit-backup.service <"$FILES/hostit-backup.service"
	install_unit hostit-backup-recover.service <"$FILES/hostit-backup-recover.service"
	sed "s|@ONCALENDAR@|$HOSTIT_BACKUP_ONCALENDAR|" "$FILES/hostit-backup.timer" | install_unit hostit-backup.timer
	if [ "$UNITS_CHANGED" -eq 1 ]; then
		followup systemctl daemon-reload
		followup systemctl try-restart hostit-backup.timer
	fi
	# The timer is on even before backups are configured. Until they are, the
	# nightly run says so and does nothing.
	if ! systemctl is-enabled -q hostit-backup.timer 2>/dev/null || ! systemctl is-active -q hostit-backup.timer 2>/dev/null; then
		change "enable the nightly backup timer" systemctl enable -q --now hostit-backup.timer
	fi
	if ! systemctl is-enabled -q hostit-backup-recover.service 2>/dev/null; then
		change "enable the start, at boot, of apps a backup left stopped" systemctl enable -q hostit-backup-recover.service
	fi
}

git_ssh() {
	# git_ssh KEYFILE: prints the ssh command git should use.
	printf 'ssh -i %s -o IdentitiesOnly=yes -o IdentityAgent=none -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=%s -o GlobalKnownHostsFile=/dev/null -o ConnectTimeout=20' \
		"$1" "$HOSTIT_ETC/known_hosts"
}

# sync_repo NAME URL DIR KEYFILE
# Fetches the branch and moves the checkout to its newest commit, but only if
# that commit is signed by a key in the signer list.
sync_repo() {
	local name="$1" url="$2" dir="$3" key="$4" cur new err
	if [ "$CHECK_ONLY" -eq 1 ]; then
		if ! git -C "$dir" rev-parse -q --verify HEAD >/dev/null 2>&1; then
			REPOS_PENDING=1
			info "the $name repo is not cloned yet (register its deploy key, then run again)"
		elif ! verify_commit "$dir" HEAD; then
			REPOS_REFUSED=1
			warn "the $name checkout is not on a commit signed by a listed key"
		fi
		return 0
	fi
	if [ ! -d "$dir/.git" ]; then
		install -d -m 755 "$dir"
		git init -q "$dir"
		git -C "$dir" remote add origin "$url"
	fi
	err="$(mktemp)"
	if ! GIT_SSH_COMMAND="$(git_ssh "$key")" git -C "$dir" fetch -q --depth 50 origin "$HOSTIT_REPO_BRANCH" 2>"$err"; then
		REPOS_PENDING=1
		info "could not fetch the $name repo yet (deploy key not registered, or GitHub unreachable): $(grep -v '^$' "$err" | head -n 1)"
		rm -f "$err"
		return 0
	fi
	rm -f "$err"
	new="$(git -C "$dir" rev-parse FETCH_HEAD)"
	cur="$(git -C "$dir" rev-parse -q --verify HEAD 2>/dev/null || true)"
	if ! verify_commit "$dir" "$new"; then
		REPOS_REFUSED=1
		warn "refusing $name commit ${new:0:12}: it is not signed by a key in $HOSTIT_SIGNERS"
		warn "the checkout stays on ${cur:-nothing}"
		return 0
	fi
	if [ "$new" != "$cur" ]; then
		git -C "$dir" -c advice.detachedHead=false checkout -q --detach "$new"
		info "the $name repo is now at ${new:0:12} (signature verified)"
	fi
}

step_repos() {
	sync_repo product "$HOSTIT_REPO_PRODUCT" "$HOSTIT_PRODUCT_DIR" "$HOSTIT_ETC/deploy/product_ed25519"
	sync_repo instance "$HOSTIT_REPO_INSTANCE" "$HOSTIT_INSTANCE_REPO_DIR" "$HOSTIT_ETC/deploy/instance_ed25519"
}

summary() {
	local wgpub agepub
	printf '\n'
	if [ "$CHECK_ONLY" -eq 1 ]; then
		info "check finished: $CHANGES change(s) needed"
	else
		info "bootstrap finished: $CHANGES change(s) made"
	fi
	[ "$SIGNER_MISMATCH" -eq 0 ] || warn "signer list mismatch (see above)"
	[ "$REPOS_REFUSED" -eq 0 ] || warn "a repo commit was refused (see above)"
	[ "$CHECK_ONLY" -eq 1 ] && return 0

	wgpub="$(wg pubkey </etc/wireguard/server.key)"
	agepub="$(age-keygen -y "$HOSTIT_ETC/age.key")"
	cat <<EOF

Values for your side. All of these are public.

  WireGuard server public key : $wgpub
  WireGuard endpoint          : $HOSTIT_VPS_PUBLIC_IP:$HOSTIT_WG_PORT
  WireGuard server address    : $HOSTIT_WG_SERVER_IP
  Server age public key       : $agepub

EOF
	if [ "$REPOS_PENDING" -eq 1 ]; then
		cat <<EOF
The repos are not cloned yet. Add each key below to its repo on GitHub as a
read-only deploy key, then run this script again.

  $HOSTIT_REPO_PRODUCT
    $(cat "$HOSTIT_ETC/deploy/product_ed25519.pub")

  $HOSTIT_REPO_INSTANCE
    $(cat "$HOSTIT_ETC/deploy/instance_ed25519.pub")

EOF
	fi
	cat <<EOF
Before you close this session, open a second terminal and confirm that
  ssh $HOSTIT_ADMIN_USER@$HOSTIT_VPS_PUBLIC_IP
works. Root and password logins over SSH are now off.

The firewall is unchanged. Run lockdown.sh only after SSH works over WireGuard.
EOF
}

main() {
	require_root
	step_os
	set_paths_early
	load_conf "$CONF"
	command -v ssh-keygen >/dev/null 2>&1 || die "ssh-keygen is required (install openssh-client)"
	validate_conf
	set_paths

	step_packages
	step_admin
	step_sshd
	step_wireguard
	step_docker
	step_swap
	step_journald
	step_updates
	step_time
	step_keys
	step_helpers
	step_backup
	step_repos
	summary

	if [ "$CHECK_ONLY" -eq 1 ] && [ "$CHANGES" -gt 0 ]; then
		exit 3
	fi
}

# Finds the settings file when none was given: the verified checkout.
set_paths_early() {
	if [ -z "$CONF" ]; then
		if [ -r "$HOSTIT_ETC/paths.conf" ]; then
			# shellcheck disable=SC1091
			CONF="$(. "$HOSTIT_ETC/paths.conf" && printf '%s' "$HOSTIT_INSTANCE_DIR")/instance.conf"
		else
			die "give the path to instance.conf (first run), for example: sudo ./bootstrap.sh ./instance.conf"
		fi
	fi
	[ -r "$CONF" ] || die "cannot read settings file: $CONF"
}

# Run only when executed, so tests can source this file and call its functions.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	parse_args "$@"
	main
fi
