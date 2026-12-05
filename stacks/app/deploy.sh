#!/usr/bin/env bash
# hostit deploy: make this server run what the newest signed commits describe.
#
# Usage: hostit deploy [--check] [--no-fetch]
#
#   --check     Check the apps in the current checkout and say what a real run
#               would do. Fetches nothing and changes nothing.
#   --no-fetch  Deploy the checkouts as they are, without contacting GitHub.
#
# In order: fetch both repos (signed commits only), check every app, and stop
# before changing anything if a check fails. Then decrypt secrets, join Caddy
# to each app's network, start or update each app, stop apps whose folder is
# gone, and run the server checks.
#
# Safe to run again. It changes nothing when nothing changed. It does not
# apply anything while a backup or a restore is running: try again after.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# bootstrap.sh is sourced for its functions only: sync_repo and its helpers.
# shellcheck source=../../bootstrap/bootstrap.sh
. "$HERE/../../bootstrap/bootstrap.sh"
# shellcheck source=lib.sh
. "$HERE/lib.sh"
# For the lock that keeps a deploy and a backup apart.
# shellcheck source=../backup/lib.sh
. "$HERE/../backup/lib.sh"

FETCH=1
PREV=""

while [ "$#" -gt 0 ]; do
	case "$1" in
	--check)
		CHECK_ONLY=1
		FETCH=0
		;;
	--no-fetch) FETCH=0 ;;
	--synced)
		# Internal: this run was started by an older copy of itself after
		# it fetched. The argument is the instance commit from before.
		FETCH=0
		PREV="${2:-}"
		shift
		;;
	-h | --help)
		sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'
		exit 0
		;;
	*) die "unknown option: $1" ;;
	esac
	shift
done

require_root
[ -r "$HOSTIT_ETC/paths.conf" ] || die "this server is not bootstrapped yet"
# shellcheck disable=SC1091
. "$HOSTIT_ETC/paths.conf"
load_conf "$HOSTIT_INSTANCE_DIR/instance.conf"
validate_conf
set_paths

# Puts the instance checkout back where it was before this run fetched. A
# commit that was fetched but not deployed must not stay on disk: Caddy reads
# its site files from the checkout at every restart, and a settings file that
# does not load would stop every later run before it could fetch a fix.
roll_back() {
	local cur
	if [ -z "$PREV" ] || [ "$PREV" = none ]; then
		return 0
	fi
	cur="$(git -C "$HOSTIT_INSTANCE_REPO_DIR" rev-parse -q --verify HEAD 2>/dev/null || true)"
	[ "$PREV" != "$cur" ] || return 0
	if verify_commit "$HOSTIT_INSTANCE_REPO_DIR" "$PREV"; then
		git -C "$HOSTIT_INSTANCE_REPO_DIR" -c advice.detachedHead=false checkout -q --detach "$PREV"
		warn "the instance checkout is back at ${PREV:0:12}, the commit from before this run"
	else
		warn "could not put the instance checkout back at ${PREV:0:12}. It is on a commit that was not deployed"
	fi
}

# ---- 1. fetch --------------------------------------------------------------
if [ "$FETCH" -eq 1 ]; then
	PREV="$(git -C "$HOSTIT_INSTANCE_REPO_DIR" rev-parse -q --verify HEAD 2>/dev/null || true)"
	step_repos
	if [ "$REPOS_REFUSED" -ne 0 ]; then
		roll_back
		die "a commit was refused (see above). Nothing was deployed"
	fi
	if [ "$REPOS_PENDING" -ne 0 ]; then
		roll_back
		die "could not fetch the repos. Nothing was deployed. Use --no-fetch to deploy the checkouts as they are"
	fi
	# The new commit's settings are read in a subshell first, where a file
	# that does not load ends only the subshell.
	if ! (
		load_conf "$HOSTIT_INSTANCE_DIR/instance.conf"
		validate_conf
		load_conf "$HOSTIT_INSTANCE_DIR/images.conf"
	); then
		roll_back
		die "the settings in the new commit do not load (see above). Nothing was deployed"
	fi
	# Start again from the copy that was just fetched, so a change to this
	# script takes effect on the same run.
	exec "$HOSTIT_PRODUCT_DIR/stacks/app/deploy.sh" --synced "${PREV:-none}"
fi

verify_commit "$HOSTIT_PRODUCT_DIR" HEAD || die "the product checkout is not on a signed commit"
verify_commit "$HOSTIT_INSTANCE_REPO_DIR" HEAD || die "the instance checkout is not on a signed commit"
load_conf "$HOSTIT_INSTANCE_DIR/images.conf"

# ---- 2. check everything before changing anything --------------------------

# The site files are checked with the same Caddy image that will read them. A
# mistake in one site file would otherwise stop Caddy, and with it every app.
# caddy_tool validate: loads the files as a starting Caddy would.
# caddy_tool adapt: prints the routes Caddy would hold, as one line of JSON.
caddy_tool() {
	docker run --rm --network none --read-only --cap-drop ALL \
		--security-opt no-new-privileges --user 10001:10001 \
		--memory 64m --pids-limit 64 \
		--env "HOSTIT_DOMAIN=$HOSTIT_DOMAIN" \
		--volume "$HOSTIT_PRODUCT_DIR/stacks/edge/Caddyfile:/etc/caddy/Caddyfile:ro" \
		--volume "$HOSTIT_INSTANCE_DIR/caddy/sites:/etc/caddy/sites:ro" \
		--tmpfs /data:uid=10001,gid=10001,mode=0700 \
		--tmpfs /config:uid=10001,gid=10001,mode=0700 \
		"$HOSTIT_CADDY_IMAGE" \
		caddy "$1" --config /etc/caddy/Caddyfile --adapter caddyfile
}

apps_plan "$HOSTIT_INSTANCE_DIR" || true

# A network with an app's name that hostit did not make, or one with a way out
# where there should be none, would quietly undo the isolation between apps.
net_state() {
	docker network inspect "$1" --format '{{index .Labels "hostit.app"}} {{.Internal}}' 2>/dev/null || true
}
for name in "${APP_NAMES[@]:-}"; do
	[ -n "$name" ] || continue
	s="$(net_state "hostit-app-$name")"
	[ -z "$s" ] || [ "$s" = "$name true" ] || app_problem "$name: a network named hostit-app-$name already exists and is not one hostit made, or it has a way out. Remove it by hand"
	s="$(net_state "hostit-app-$name-out")"
	[ -z "$s" ] || [ "$s" = "$name false" ] || app_problem "$name: a network named hostit-app-$name-out already exists and is not one hostit made. Remove it by hand"
done

# Caddy listens only on its tunnel-side address (see the Caddyfile). A site
# file that sets its own address could open Caddy to the app networks.
if grep -REqs '^[[:space:]]*(default_)?bind([[:space:]]|$)' "$HOSTIT_INSTANCE_DIR/caddy/sites"; then
	app_problem "caddy: a site file sets \"bind\". Site files must leave where Caddy listens alone"
fi

if ! caddy_out="$(caddy_tool validate 2>&1)"; then
	app_problem "caddy: the site files do not load: $(grep -v '^$' <<<"$caddy_out" | tail -n 1)"
elif ! caddy_routes="$(caddy_tool adapt 2>/dev/null)" || [ -z "$caddy_routes" ]; then
	# The files have just loaded, so this is not a mistake in the commit. The
	# second throwaway container did not run. Its reason is fetched now.
	app_problem "caddy: the site files load, but their routes could not be listed. Deploy again, and if it repeats check that Docker can start a container: $(caddy_tool adapt 2>&1 >/dev/null | grep -v '^$' | tail -n 1)"
else
	# A site file can load and still leave an app out: a public app's file is
	# read only where the bare domain's site file imports it, and a name or a
	# port can be mistyped. Such an app would start and report healthy while
	# its address shows something else, so every app must be the target of a
	# route Caddy holds.
	for name in "${APP_NAMES[@]:-}"; do
		[ -n "$name" ] || continue
		# An app.conf that does not load is already on the list of problems.
		app_parse "$HOSTIT_INSTANCE_DIR/apps/$name/app.conf" || continue
		app_defaults
		valid_port "${HOSTIT_APP_PORT:-}" || continue
		if ! grep -qF "\"dial\":\"$name:$HOSTIT_APP_PORT\"" <<<"$caddy_routes"; then
			if [ -n "$HOSTIT_APP_PUBLIC_PATH" ]; then
				app_problem "$name: no route in the site files sends requests to $name:$HOSTIT_APP_PORT. Check the name and the port in caddy/sites/$name.public, and that the bare domain's site file has the line: import /etc/caddy/sites/*.public"
			else
				app_problem "$name: no route in the site files sends requests to $name:$HOSTIT_APP_PORT. Check the name and the port in caddy/sites/$name.caddy"
			fi
		fi
	done
	app_reset
fi

if [ "${#APP_PROBLEMS[@]}" -gt 0 ]; then
	for p in "${APP_PROBLEMS[@]}"; do
		printf '[hostit] refused: %s\n' "$p" >&2
	done
	roll_back
	die "${#APP_PROBLEMS[@]} problem(s). Nothing was changed"
fi

# Apps that are on this server now but no longer in the instance.
deployed="$({
	docker ps -a --filter label=hostit.app --format '{{.Label "hostit.app"}}'
	docker network ls --filter label=hostit.app --format '{{.Label "hostit.app"}}'
} 2>/dev/null | sort -u)"
REMOVED=()
for name in $deployed; do
	case " ${APP_NAMES[*]:-} " in
	*" $name "*) ;;
	*) REMOVED+=("$name") ;;
	esac
done

if [ "$CHECK_ONLY" -eq 1 ]; then
	info "check finished: ${#APP_NAMES[@]} app(s) in the instance, no problems"
	for name in "${APP_NAMES[@]:-}"; do
		[ -n "$name" ] && info "would start or update: $name"
	done
	for name in "${REMOVED[@]:-}"; do
		[ -n "$name" ] && info "would stop and set aside: $name"
	done
	exit 0
fi

# ---- 3. apply ---------------------------------------------------------------
FAILED=0

# A backup stops an app to copy its folder, and a restore swaps the folder.
# Neither may overlap with the steps below, in either direction, so they share
# one lock and this run holds it from here to its end. The folder the lock
# lives in is the one thing made before it is taken.
install -d -m 755 "$HOSTIT_STATE_DIR" "$HOSTIT_STATE_DIR/apps"
backup_dirs
if ! backup_lock 0; then
	roll_back
	die "a backup or restore is running, try again in a minute. Nothing was changed"
fi

/usr/local/sbin/hostit-secrets || {
	warn "some secrets could not be decrypted (see above)"
	FAILED=1
}

install -d -m 711 "$(dirname "$HOSTIT_DATA_ROOT")" "$HOSTIT_DATA_ROOT"

ensure_network() { # NAME APP [internal]
	local net="$1" app="$2" internal="${3:-}"
	if docker network inspect "$net" >/dev/null 2>&1; then
		# The checks above already refused one that hostit did not make.
		return 0
	fi
	if [ "$internal" = internal ]; then
		docker network create --internal --label "hostit.app=$app" "$net" >/dev/null
	else
		docker network create --label "hostit.app=$app" "$net" >/dev/null
	fi
	info "change: network $net"
}

KEEPERS=()
for name in "${APP_NAMES[@]:-}"; do
	[ -n "$name" ] || continue
	app_parse "$HOSTIT_INSTANCE_DIR/apps/$name/app.conf"
	app_defaults
	ensure_network "hostit-app-$name" "$name" internal
	if [ "$HOSTIT_APP_EGRESS" = yes ]; then
		ensure_network "hostit-app-$name-out" "$name"
	fi
	if [ -n "$HOSTIT_APP_DATA" ] && [ "$HOSTIT_APP_DATA_DISPOSABLE" != yes ]; then
		KEEPERS+=("$name")
	fi
done
# Note since when each app keeps data that matters. The backup check excuses
# an app that is newer than the newest set, and no other.
backup_since_keep "${KEEPERS[@]}"

# Caddy joins the network of every app in the instance, and leaves the rest.
# Joining or leaving a network remakes the Caddy container.
caddy_before="$(caddy_started)"
edge_override "${APP_NAMES[@]}" | ensure_file "$HOSTIT_STATE_DIR/edge.apps.yaml" 644 root:root
if ! "$HOSTIT_PRODUCT_DIR/stacks/edge/edge.sh" up >/dev/null 2>"$HOSTIT_STATE_DIR/edge-up.err"; then
	warn "the edge stack did not come up healthy: $(grep -v '^$' "$HOSTIT_STATE_DIR/edge-up.err" | tail -n 1)"
	FAILED=1
fi
rm -f "$HOSTIT_STATE_DIR/edge-up.err"
caddy_after="$(caddy_started)"
# Only two readings that are both there and differ show a new start. An
# empty one may mean Docker did not answer, and then nothing is known.
CADDY_FRESH=0
if [ -n "$caddy_before" ] && [ -n "$caddy_after" ] && [ "$caddy_after" != "$caddy_before" ]; then
	CADDY_FRESH=1
	info "change: the edge stack started Caddy again"
fi

# Caddy reads its files once, at start. Restart it when they changed, unless
# the step above has just started it: the files in the checkout were already
# the new ones then, and a second start would pause every name for nothing.
routes_hash="$({
	cat "$HOSTIT_PRODUCT_DIR/stacks/edge/Caddyfile"
	find "$HOSTIT_INSTANCE_DIR/caddy/sites" -type f | sort | while IFS= read -r f; do
		printf '%s\n' "$f"
		cat "$f"
	done
} | sha256sum | cut -d' ' -f1)"
CADDY_RESTARTED=""
if [ "$(cat "$HOSTIT_STATE_DIR/routes.sha256" 2>/dev/null || true)" != "$routes_hash" ]; then
	caddy="$(caddy_container)"
	if [ -n "$caddy" ]; then
		if [ "$CADDY_FRESH" -eq 0 ]; then
			docker restart "$caddy" >/dev/null
			info "change: restarted Caddy to load the site files"
			CADDY_RESTARTED="$caddy"
		fi
		printf '%s\n' "$routes_hash" >"$HOSTIT_STATE_DIR/routes.sha256"
	fi
fi

for name in "${REMOVED[@]:-}"; do
	[ -n "$name" ] || continue
	docker rm -f "hostit-app-$name" >/dev/null 2>&1 || true
	docker network rm "hostit-app-$name" "hostit-app-$name-out" >/dev/null 2>&1 || true
	rm -f "$HOSTIT_STATE_DIR/apps/$name.yaml"
	info "change: stopped $name, which is no longer in the instance"
	if [ -d "$HOSTIT_DATA_ROOT/$name" ]; then
		aside="$HOSTIT_DATA_ROOT/.removed/$name-$(date -u +%Y%m%dT%H%M%SZ)"
		install -d -m 700 "$HOSTIT_DATA_ROOT/.removed"
		mv "$HOSTIT_DATA_ROOT/$name" "$aside"
		info "its data was kept and moved to $aside"
	fi
done

pull_image() {
	local ref="$1" cfg="$HOSTIT_SECRETS_OUT/registry"
	docker image inspect "$ref" >/dev/null 2>&1 && return 0
	info "pulling $ref"
	if [ -r "$cfg/config.json" ]; then
		docker --config "$cfg" pull -q "$ref" >/dev/null
	else
		docker pull -q "$ref" >/dev/null
	fi
}

RESULTS=()
for name in "${APP_NAMES[@]:-}"; do
	[ -n "$name" ] || continue
	app_parse "$HOSTIT_INSTANCE_DIR/apps/$name/app.conf"
	app_defaults
	if [ -n "$HOSTIT_APP_DATA" ] && [ ! -d "$HOSTIT_DATA_ROOT/$name" ]; then
		# An existing folder is left alone. The plan above already refused
		# one that belongs to a different user.
		install -d -m 700 -o "${HOSTIT_APP_USER%%:*}" -g "${HOSTIT_APP_USER##*:}" "$HOSTIT_DATA_ROOT/$name"
		info "change: data folder $HOSTIT_DATA_ROOT/$name"
	fi
	if ! pull_image "$HOSTIT_APP_IMAGE"; then
		warn "$name: could not pull its image"
		RESULTS+=("$name"$'\t'"image not pulled")
		FAILED=1
		continue
	fi
	app_render "$HOSTIT_INSTANCE_DIR" "$name" | ensure_file "$HOSTIT_STATE_DIR/apps/$name.yaml" 644 root:root
	if ! docker compose --project-name "hostit-app-$name" --file "$HOSTIT_STATE_DIR/apps/$name.yaml" \
		up --detach --remove-orphans --quiet-pull >/dev/null 2>"$HOSTIT_STATE_DIR/app-up.err"; then
		warn "$name: did not start: $(grep -v '^$' "$HOSTIT_STATE_DIR/app-up.err" | tail -n 1)"
		RESULTS+=("$name"$'\t'"did not start")
		FAILED=1
		continue
	fi
	state="$(app_wait_healthy "$name")" || FAILED=1
	RESULTS+=("$name"$'\t'"$state")
done
rm -f "$HOSTIT_STATE_DIR/app-up.err"
app_reset

# ---- 4. report --------------------------------------------------------------
# A restarted Caddy says "starting" until its first health probe, a quarter of
# a minute later. Wait for that, so the edge check judges a settled state.
if [ -n "$CADDY_RESTARTED" ]; then
	for _ in $(seq 1 20); do
		[ "$(docker inspect --format '{{.State.Health.Status}}' "$CADDY_RESTARTED" 2>/dev/null || true)" = "starting" ] || break
		sleep 2
	done
fi
printf '\n'
if ! "$HOSTIT_PRODUCT_DIR/verify/verify.sh" --on-server; then
	FAILED=1
fi
printf '\n'
if [ "${#RESULTS[@]}" -eq 0 ]; then
	info "no apps in the instance"
fi
for r in "${RESULTS[@]:-}"; do
	[ -n "$r" ] && printf '%-24s %s\n' "${r%%$'\t'*}" "${r#*$'\t'}"
done
if [ "$FAILED" -ne 0 ]; then
	die "deploy finished with problems (see above)"
fi
info "deploy finished"
