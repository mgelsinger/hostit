#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: running bootstrap and lockdown again would change nothing, so the
# scripts fully describe the state of this server.
run_check() {
	local out rc
	rc=0
	out="$("$HOSTIT_PRODUCT_DIR/bootstrap/bootstrap.sh" --check "$CONF" 2>&1)" || rc=$?
	if [ "$rc" -ne 0 ]; then
		problem "bootstrap would change: $(grep -F 'would change' <<<"$out" | sed 's/.*would change: //' | tr '\n' ',' | sed 's/,$//')$(grep -F 'ERROR' <<<"$out" | head -n 1)"
	fi
	rc=0
	out="$("$HOSTIT_PRODUCT_DIR/bootstrap/lockdown.sh" --check "$CONF" 2>&1)" || rc=$?
	if [ "$rc" -ne 0 ]; then
		problem "lockdown would change: $(grep -F 'would change' <<<"$out" | sed 's/.*would change: //' | tr '\n' ',' | sed 's/,$//')$(grep -F 'ERROR' <<<"$out" | head -n 1)"
	fi
	finish "a second run of bootstrap and lockdown would change nothing"
}
