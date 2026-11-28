#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: a container cannot reach the server's WireGuard address or any peer.
#
# It proves three things with a throwaway container:
#   1. the container has working internet (so a failure below means something)
#   2. it cannot open the server's SSH port on the tunnel address
#   3. a packet it sends toward a peer is counted by the fence rule and dropped
run_check() {
	local img peer before after out
	need docker
	need nft
	need jq
	# shellcheck disable=SC1091
	img="$(grep -E '^HOSTIT_CADDY_IMAGE=' "$HOSTIT_INSTANCE_DIR/images.conf" 2>/dev/null | head -n 1 | cut -d= -f2- | tr -d "\"'")"
	[ -n "$img" ] || fail "HOSTIT_CADDY_IMAGE is not set in images.conf (the test container uses that image)"
	peer="$(awk -F, '{ print $2 }' <<<"${HOSTIT_WG_PEERS%% *}")"

	counter_cmd() {
		nft -j list chain inet hostit forward 2>/dev/null |
			jq '[.nftables[] | select(.rule != null) | .rule
				| select([.expr[]? | select(.match? != null) | .match
					| select(.left.meta.key? == "oifname" and .right == "wg0")] | length > 0)
				| .expr[] | select(.counter? != null) | .counter.packets] | add // -1'
	}
	before="$(counter_cmd)"
	[ "${before:--1}" -ge 0 ] || fail "the fence rule is not loaded; run lockdown"

	out="$(docker run --rm --network bridge --read-only --cap-drop ALL \
		--security-opt no-new-privileges:true --user 65534:65534 --memory 32m --pids-limit 32 \
		--entrypoint sh "$img" -c "
			nc -z -w 5 1.1.1.1 443 && echo INTERNET_OK
			nc -z -w 4 $HOSTIT_WG_SERVER_IP 22 && echo REACHED_SERVER_SSH
			nc -z -w 3 $peer 22
			nc -z -w 3 $peer 443
			true" 2>&1)" || fail "could not run the test container: $(tail -n 1 <<<"$out")"
	after="$(counter_cmd)"

	grep -x INTERNET_OK <<<"$out" >/dev/null ||
		skip "the test container has no internet, so the fence cannot be proven from here"
	if grep -x REACHED_SERVER_SSH <<<"$out" >/dev/null; then
		problem "a container reached SSH on the tunnel address $HOSTIT_WG_SERVER_IP"
	fi
	[ "$after" -gt "$before" ] ||
		problem "packets from a container toward peer $peer were not caught by the fence rule"
	finish "a container has internet but cannot reach $HOSTIT_WG_SERVER_IP:22, and the fence dropped its packets toward $peer"
}
