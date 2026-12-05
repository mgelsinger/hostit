#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: every app in the instance runs the image its app.conf pins and answers
# its health path, nothing runs that the instance does not list, and no app
# keeps data that is neither disposable nor backed up.
run_check() {
	local dir name running n=0 listed=" " ready=1 not_ready=""
	need docker
	# shellcheck source=lib.sh
	. "$SCRIPT_DIR/../stacks/app/lib.sh"
	if ! backups_ready "$HOSTIT_INSTANCE_DIR"; then
		ready=0
		not_ready="$BACKUPS_WHY"
	fi

	for dir in "$HOSTIT_INSTANCE_DIR"/apps/*/; do
		[ -d "$dir" ] || continue
		name="$(basename "$dir")"
		listed="$listed$name "
		n=$((n + 1))
		if ! app_parse "$dir/app.conf"; then
			problem "$name: app.conf does not load"
			continue
		fi
		app_defaults
		running="$(docker inspect --format '{{.State.Running}} {{.Config.Image}}' "hostit-app-$name" 2>/dev/null)"
		if [ "${running%% *}" != true ]; then
			problem "$name is not running"
		elif [ "${running#* }" != "${HOSTIT_APP_IMAGE:-}" ]; then
			problem "$name does not run the image its app.conf pins"
		elif ! app_healthy "$name" "${HOSTIT_APP_PORT:-0}" "${HOSTIT_APP_HEALTH:-/}" "$(app_host "$name")"; then
			problem "$name does not answer on ${HOSTIT_APP_HEALTH:-/}"
		fi
		if [ -n "$HOSTIT_APP_DATA" ] && [ "$HOSTIT_APP_DATA_DISPOSABLE" != yes ] && [ "$ready" -eq 0 ]; then
			problem "$name keeps data that is not disposable, and backups are not ready: $not_ready"
		fi
	done

	for name in $(docker ps --filter label=hostit.app --format '{{.Label "hostit.app"}}' 2>/dev/null); do
		case "$listed" in
		*" $name "*) ;;
		*) problem "$name is running but is not in the instance" ;;
		esac
	done

	[ "$n" -gt 0 ] || [ -n "$PROBLEMS" ] || skip "no apps in the instance"
	finish "$n app(s): each runs its pinned image and answers its health path"
}
