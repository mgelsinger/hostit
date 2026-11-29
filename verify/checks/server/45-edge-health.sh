#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: the edge stack is up and every part reports healthy. For cloudflared,
# healthy means it holds a live connection to Cloudflare.
run_check() {
	local svc state
	need docker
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
	finish "cloudflared, caddy, hello and site are running and healthy"
}
