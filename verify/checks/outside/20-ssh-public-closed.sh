#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: SSH does not answer on the public address.
run_check() {
	if tcp_open "$HOSTIT_VPS_PUBLIC_IP" 22 6; then
		fail "port 22 answers on the public address $HOSTIT_VPS_PUBLIC_IP"
	fi
	pass "port 22 does not answer on $HOSTIT_VPS_PUBLIC_IP"
}
