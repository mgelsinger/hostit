#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: the edge stack is up and every part reports healthy. For cloudflared,
# healthy means it holds a live connection to Cloudflare. Caddy must also be
# able to start again: the Caddyfile makes it listen on a name that only a
# container made from the current Compose file has.
run_check() {
	local svc state id
	need docker
	need jq
	for svc in cloudflared caddy hello site; do
		state="$(docker ps --filter label=com.docker.compose.project=hostit-edge \
			--filter "label=com.docker.compose.service=$svc" \
			--format '{{.Status}}' 2>/dev/null | head -n 1)"
		case "$state" in
		*"(healthy)"*) ;;
		"") problem "$svc is not running" ;;
		*) problem "$svc is not healthy: $state" ;;
		esac
	done
	id="$(docker ps -q --filter label=com.docker.compose.project=hostit-edge \
		--filter label=com.docker.compose.service=caddy 2>/dev/null | head -n 1)"
	if [ -n "$id" ] && ! docker inspect "$id" |
		jq -e '.[0].NetworkSettings.Networks["hostit-edge_proxy"] | ((.Aliases // []) + (.DNSNames // [])) | index("hostit-edge-in") != null' >/dev/null; then
		problem "caddy was made from an older Compose file and will not start again as it is. Run: hostit edge up"
	fi
	finish "cloudflared, caddy, hello and site are running and healthy"
}
