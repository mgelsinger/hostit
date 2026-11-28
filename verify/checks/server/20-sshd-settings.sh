#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: sshd is really using the hostit settings, whatever other drop-ins say.
run_check() {
	local out want
	need sshd
	install -d -m 755 /run/sshd 2>/dev/null || true
	out="$(sshd -T 2>/dev/null)" || fail "sshd -T failed; the SSH configuration does not parse"
	for want in "permitrootlogin no" "passwordauthentication no" \
		"kbdinteractiveauthentication no" "pubkeyauthentication yes" \
		"allowusers $HOSTIT_ADMIN_USER"; do
		grep -ix "$want" <<<"$out" >/dev/null || problem "not in effect: $want"
	done
	finish "no root login, no passwords, keys only, AllowUsers $HOSTIT_ADMIN_USER"
}
