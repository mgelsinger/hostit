#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: the domains this work must not touch still have the nameservers they
# had before it began. Address records are not compared, because sites behind
# a CDN change those on their own.
run_check() {
	local d now want
	[ -n "${HOSTIT_UNTOUCHED_DOMAINS:-}" ] || skip "HOSTIT_UNTOUCHED_DOMAINS is empty"
	need dig "apt install dnsutils"
	for d in $HOSTIT_UNTOUCHED_DOMAINS; do
		if [ ! -s "$BASELINE_DIR/$d.ns" ]; then
			problem "$d has no baseline (run verify.sh --record-baseline first)"
			continue
		fi
		want="$(sort "$BASELINE_DIR/$d.ns")"
		now="$(ns_records "$d")"
		[ "$now" = "$want" ] || problem "$d nameservers changed: now '$(tr '\n' ' ' <<<"$now")'"
	done
	finish "nameservers unchanged for: $HOSTIT_UNTOUCHED_DOMAINS"
}
