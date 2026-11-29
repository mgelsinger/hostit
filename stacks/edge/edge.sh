#!/usr/bin/env bash
# Manage the edge stack: cloudflared, Caddy, the hello page and the public page.
#
# Usage: hostit edge up|down|status|logs
#
#   up      decrypt the tunnel token into memory, then start or update the stack
#   down    stop and remove the stack's containers
#   status  show the containers and their health
#   logs    show recent logs (add -f to follow)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[ "$(id -u)" -eq 0 ] || {
	echo "edge: run this as root (use sudo)" >&2
	exit 1
}
[ -r /etc/hostit/paths.conf ] || {
	echo "edge: this server is not bootstrapped yet" >&2
	exit 1
}
# shellcheck disable=SC1091
. /etc/hostit/paths.conf
export HOSTIT_PRODUCT_DIR HOSTIT_INSTANCE_DIR

for f in "$HOSTIT_INSTANCE_DIR/instance.conf" "$HOSTIT_INSTANCE_DIR/images.conf"; do
	[ -r "$f" ] || {
		echo "edge: missing $f" >&2
		exit 1
	}
done

compose() {
	docker compose \
		--project-name hostit-edge \
		--file "$SCRIPT_DIR/compose.yaml" \
		--env-file "$HOSTIT_INSTANCE_DIR/instance.conf" \
		--env-file "$HOSTIT_INSTANCE_DIR/images.conf" \
		"$@"
}

cmd="${1:-}"
[ "$#" -gt 0 ] && shift
case "$cmd" in
up)
	/usr/local/sbin/hostit-secrets
	[ -s /run/hostit/secrets/edge/tunnel-token ] || {
		echo "edge: the tunnel token was not decrypted. Check secrets/manifest.conf and secrets/edge/tunnel-token.age in the instance folder." >&2
		exit 1
	}
	compose up --detach --remove-orphans --wait "$@"
	compose ps
	;;
down) compose down "$@" ;;
status) compose ps "$@" ;;
logs) compose logs --tail 100 "$@" ;;
*)
	sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//' >&2
	exit 2
	;;
esac
