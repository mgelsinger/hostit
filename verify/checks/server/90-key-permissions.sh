#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: private keys and decrypted secrets are readable only by who needs them.
run_check() {
	local f
	for f in "$HOSTIT_ETC/age.key" /etc/wireguard/server.key \
		"$HOSTIT_ETC/deploy/product_ed25519" "$HOSTIT_ETC/deploy/instance_ed25519"; do
		if [ ! -e "$f" ]; then
			problem "$f is missing"
		elif [ "$(stat -c '%a %U' "$f")" != "600 root" ]; then
			problem "$f is not mode 600 owned by root"
		fi
	done
	if [ -d /run/hostit/secrets ]; then
		f="$(find /run/hostit/secrets -type f -perm /o+rwx 2>/dev/null | head -n 1)"
		[ -z "$f" ] || problem "a decrypted secret is readable by everyone: $f"
		df --output=fstype /run/hostit/secrets 2>/dev/null | tail -n 1 | grep -x tmpfs >/dev/null ||
			problem "/run/hostit/secrets is not on a memory-only filesystem"
	fi
	finish "private keys are root-only and decrypted secrets stay in memory"
}
