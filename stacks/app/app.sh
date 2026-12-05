#!/usr/bin/env bash
# Look at the apps on this server.
#
# Usage: hostit app status
#        hostit app logs NAME [-f]
#
#   status  one line per app in the instance: running or not, healthy or not,
#           and the image it runs
#   logs    recent output of one app (add -f to follow)
#
# To add, change or remove an app, commit to the instance repo and run
# "hostit deploy". Nothing here changes anything.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../bootstrap/lib/common.sh
. "$HERE/../../bootstrap/lib/common.sh"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

require_root
[ -r "$HOSTIT_ETC/paths.conf" ] || die "this server is not bootstrapped yet"
# shellcheck disable=SC1091
. "$HOSTIT_ETC/paths.conf"

cmd="${1:-}"
[ "$#" -gt 0 ] && shift
case "$cmd" in
status)
	# The health request carries each app's own name, which needs the domain.
	load_conf "$HOSTIT_INSTANCE_DIR/instance.conf"
	found=0
	for dir in "$HOSTIT_INSTANCE_DIR"/apps/*/; do
		[ -d "$dir" ] || continue
		found=1
		name="$(basename "$dir")"
		if ! app_parse "$dir/app.conf"; then
			printf '%-20s %s\n' "$name" "app.conf does not load"
			continue
		fi
		app_defaults
		running="$(docker inspect --format '{{.State.Running}} {{.Config.Image}}' "hostit-app-$name" 2>/dev/null || true)"
		if [ "${running%% *}" != true ]; then
			state="not running"
		elif [ "${running#* }" != "${HOSTIT_APP_IMAGE:-}" ]; then
			state="running an older image (deploy to update)"
		elif app_healthy "$name" "${HOSTIT_APP_PORT:-0}" "${HOSTIT_APP_HEALTH:-/}" "$(app_host "$name")"; then
			state="healthy"
		else
			state="running, no answer on ${HOSTIT_APP_HEALTH:-/}"
		fi
		image="${HOSTIT_APP_IMAGE:-}"
		printf '%-20s %-44s %s\n' "$name" "$state" "${image%@*}"
	done
	[ "$found" -eq 1 ] || info "no apps in the instance"
	;;
logs)
	name="${1:-}"
	valid_app_name "$name" || die "give the name of an app, for example: hostit app logs notes"
	shift
	docker logs --tail 100 "$@" "hostit-app-$name"
	;;
*)
	sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//' >&2
	exit 2
	;;
esac
