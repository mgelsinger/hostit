#!/usr/bin/env bash
# shellcheck shell=bash disable=SC2034
# App settings for hostit: parsing, validation, the plan for a whole instance
# and the rendered Compose file. This file is sourced, never run. It needs
# bootstrap/lib/common.sh loaded first.
#
# An app is a folder apps/NAME/ in the instance folder. Its app.conf has the
# same format as instance.conf: one HOSTIT_APP_NAME="value" per line. Nothing
# in it is executed, and only the keys listed below are accepted.

APP_KEYS="HOSTIT_APP_IMAGE HOSTIT_APP_PORT HOSTIT_APP_USER HOSTIT_APP_MEMORY HOSTIT_APP_HEALTH HOSTIT_APP_DATA HOSTIT_APP_DATA_DISPOSABLE HOSTIT_APP_EGRESS HOSTIT_APP_TMPFS HOSTIT_APP_PUBLIC_PATH HOSTIT_APP_PUBLIC_NAME HOSTIT_APP_SOURCE"

# Names the edge stack already uses on the networks Caddy sits on, names that
# mean something else when Caddy looks them up ("app" is the service name in
# every rendered Compose file), and a few that would read as something else.
APP_RESERVED_NAMES="app caddy cloudflared hello site www edge registry hostit localhost"

# Memory the edge stack's own limits add up to, in MB.
EDGE_MEMORY_MB=384

HOSTIT_STATE_DIR="${HOSTIT_STATE_DIR:-/var/lib/hostit}"
HOSTIT_DATA_ROOT="${HOSTIT_DATA_ROOT:-/srv/hostit/data}"
HOSTIT_SECRETS_OUT="${HOSTIT_SECRETS_OUT:-/run/hostit/secrets}"

APP_NAMES=()
APP_PROBLEMS=()

app_problem() {
	APP_PROBLEMS+=("$*")
}

valid_app_name() {
	local name="$1" r
	[[ "$name" =~ ^[a-z]([a-z0-9-]{0,29}[a-z0-9])?$ ]] || return 1
	# NAME-out is the name of an app's second network.
	[[ "$name" != *-out ]] || return 1
	# hostit-app-NAME is the container name of app NAME, and Docker answers
	# to container names too. Every backup set also holds a file of its own
	# named hostit-canary. So no app name starts with hostit.
	[[ "$name" != hostit* ]] || return 1
	for r in $APP_RESERVED_NAMES; do
		[ "$name" != "$r" ] || return 1
	done
}

# An image named by digest. A tag before the digest is allowed and ignored by
# Docker: the digest alone decides what runs. A tag may hold capitals and
# underscores, the rest of the name may not.
valid_image_ref() {
	[[ "$1" =~ ^[a-z0-9]([a-z0-9._/:-]*[a-z0-9])?(:[A-Za-z0-9_][A-Za-z0-9_.-]{0,127})?@sha256:[0-9a-f]{64}$ ]]
}

# UID:GID, both between 10100 and 59999. The edge stack uses 10001 to 10003
# and 65532, so an app can never share an ID with it.
valid_app_user() {
	local uid gid
	[[ "$1" =~ ^([0-9]{5}):([0-9]{5})$ ]] || return 1
	uid="${BASH_REMATCH[1]}"
	gid="${BASH_REMATCH[2]}"
	[ "$uid" -ge 10100 ] && [ "$uid" -le 59999 ] && [ "$gid" -ge 10100 ] && [ "$gid" -le 59999 ]
}

# memory_mb VALUE: prints megabytes for a value such as 256m or 1g.
memory_mb() {
	local n
	[[ "$1" =~ ^([1-9][0-9]{0,5})([mg])$ ]] || return 1
	n="${BASH_REMATCH[1]}"
	[ "${BASH_REMATCH[2]}" = m ] || n=$((n * 1024))
	[ "$n" -ge 16 ] || return 1
	printf '%s' "$n"
}

valid_container_path() {
	[[ "$1" =~ ^/[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ ]] && [[ "$1" != *..* ]]
}

valid_health_path() {
	[[ "$1" =~ ^/[A-Za-z0-9._~/-]*$ ]] && [[ "$1" != *..* ]]
}

valid_public_path() {
	[[ "$1" =~ ^/[a-z0-9]([a-z0-9-]{0,29}[a-z0-9])?$ ]]
}

app_reset() {
	local k
	for k in $APP_KEYS; do
		unset "$k"
	done
}

# app_parse FILE
# Reads an app.conf into the HOSTIT_APP_ variables. Returns 1 when the file
# has a line it does not understand or a key that is not an app setting, and
# leaves one line per problem in APP_PARSE_ERRORS. Never exits and never
# executes anything. Call it directly, not in a subshell: it sets variables.
APP_PARSE_ERRORS=""
app_parse() {
	local file="$1" line key val n=0
	app_reset
	APP_PARSE_ERRORS=""
	if [ ! -r "$file" ]; then
		APP_PARSE_ERRORS="cannot be read"
		return 1
	fi
	while IFS= read -r line || [ -n "$line" ]; do
		n=$((n + 1))
		line="${line%$'\r'}"
		[[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue
		if [[ "$line" =~ ^(HOSTIT_APP_[A-Z0-9_]+)=(.*)$ ]]; then
			key="${BASH_REMATCH[1]}"
			val="${BASH_REMATCH[2]}"
			if [[ "$val" =~ ^\"(.*)\"$ ]] || [[ "$val" =~ ^\'(.*)\'$ ]]; then
				val="${BASH_REMATCH[1]}"
			fi
			case " $APP_KEYS " in
			*" $key "*) printf -v "$key" '%s' "$val" ;;
			*) APP_PARSE_ERRORS="${APP_PARSE_ERRORS:+$APP_PARSE_ERRORS$'\n'}line $n: $key is not an app setting" ;;
			esac
		else
			APP_PARSE_ERRORS="${APP_PARSE_ERRORS:+$APP_PARSE_ERRORS$'\n'}line $n: expected HOSTIT_APP_NAME=value"
		fi
	done <"$file"
	[ -z "$APP_PARSE_ERRORS" ]
}

# app_defaults: fills in the optional settings.
app_defaults() {
	HOSTIT_APP_DATA="${HOSTIT_APP_DATA:-}"
	HOSTIT_APP_DATA_DISPOSABLE="${HOSTIT_APP_DATA_DISPOSABLE:-no}"
	HOSTIT_APP_EGRESS="${HOSTIT_APP_EGRESS:-no}"
	HOSTIT_APP_TMPFS="${HOSTIT_APP_TMPFS-/tmp}"
	HOSTIT_APP_PUBLIC_PATH="${HOSTIT_APP_PUBLIC_PATH:-}"
	HOSTIT_APP_PUBLIC_NAME="${HOSTIT_APP_PUBLIC_NAME:-no}"
	HOSTIT_APP_SOURCE="${HOSTIT_APP_SOURCE:-}"
}

# app_is_public: true when the loaded app is open to everyone, with no login.
# There are two ways: a path under the bare domain (HOSTIT_APP_PUBLIC_PATH),
# or the app's own name with the login switched off for that one name at
# Cloudflare (HOSTIT_APP_PUBLIC_NAME). The same rules hold for both.
app_is_public() {
	[ -n "${HOSTIT_APP_PUBLIC_PATH:-}" ] || [ "${HOSTIT_APP_PUBLIC_NAME:-no}" = yes ]
}

# app_validate NAME
# Checks the loaded settings of one app. Records one problem per finding.
app_validate() {
	local name="$1" p
	local -a tmpfs=()
	app_defaults
	valid_image_ref "${HOSTIT_APP_IMAGE:-}" || app_problem "$name: HOSTIT_APP_IMAGE must name an image by digest, like registry/owner/name:tag@sha256:..."
	valid_port "${HOSTIT_APP_PORT:-}" || app_problem "$name: HOSTIT_APP_PORT is not a port number"
	valid_app_user "${HOSTIT_APP_USER:-}" || app_problem "$name: HOSTIT_APP_USER must be UID:GID, both between 10100 and 59999"
	memory_mb "${HOSTIT_APP_MEMORY:-}" >/dev/null || app_problem "$name: HOSTIT_APP_MEMORY must look like 256m or 1g, and be at least 16m"
	valid_health_path "${HOSTIT_APP_HEALTH:-}" || app_problem "$name: HOSTIT_APP_HEALTH must be a path that starts with /"
	if [ -n "$HOSTIT_APP_DATA" ]; then
		valid_container_path "$HOSTIT_APP_DATA" || app_problem "$name: HOSTIT_APP_DATA must be an absolute path inside the container"
	fi
	[[ "$HOSTIT_APP_DATA_DISPOSABLE" =~ ^(yes|no)$ ]] || app_problem "$name: HOSTIT_APP_DATA_DISPOSABLE must be yes or no"
	[[ "$HOSTIT_APP_EGRESS" =~ ^(yes|no)$ ]] || app_problem "$name: HOSTIT_APP_EGRESS must be yes or no"
	# Split on spaces without letting the shell expand * or ? against the
	# server's own folders.
	read -r -a tmpfs <<<"$HOSTIT_APP_TMPFS" || true
	for p in "${tmpfs[@]}"; do
		valid_container_path "$p" || app_problem "$name: HOSTIT_APP_TMPFS entry '$p' is not an absolute path"
		[ "$p" != "$HOSTIT_APP_DATA" ] || app_problem "$name: $p cannot be both the data folder and a temporary folder"
	done
	[[ "$HOSTIT_APP_PUBLIC_NAME" =~ ^(yes|no)$ ]] || app_problem "$name: HOSTIT_APP_PUBLIC_NAME must be yes or no"
	if [ -n "$HOSTIT_APP_PUBLIC_PATH" ]; then
		valid_public_path "$HOSTIT_APP_PUBLIC_PATH" || app_problem "$name: HOSTIT_APP_PUBLIC_PATH must be one lowercase path part, like /walk"
		[ "$HOSTIT_APP_PUBLIC_NAME" != yes ] || app_problem "$name: set HOSTIT_APP_PUBLIC_PATH or HOSTIT_APP_PUBLIC_NAME, not both"
	fi
	if app_is_public; then
		# A public app holds nothing and reaches nothing.
		[ -z "$HOSTIT_APP_DATA" ] || app_problem "$name: a public app may not have a data folder"
		[ "$HOSTIT_APP_EGRESS" = no ] || app_problem "$name: a public app may not have a way out"
	fi
	if [ -n "$HOSTIT_APP_SOURCE" ]; then
		[[ "$HOSTIT_APP_SOURCE" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || app_problem "$name: HOSTIT_APP_SOURCE must look like owner/repo"
	fi
}

# site_uses FILE SNIPPET: true when a site file imports the named snippet.
site_uses() {
	grep -Eq "^[[:space:]]*import[[:space:]]+$2([[:space:]]|\$)" "$1"
}

# app_has_secrets INSTANCE_DIR NAME: true when the manifest lists a secret in
# the app's own folder.
app_has_secrets() {
	[ -r "$1/secrets/manifest.conf" ] && grep -Eq "^[[:space:]]*$2/[^[:space:]]+\.age[[:space:]]" "$1/secrets/manifest.conf"
}

# app_secret_owners INSTANCE_DIR NAME: prints the UID:GID of each secret the
# manifest lists in the app's folder, one per line.
app_secret_owners() {
	[ -r "$1/secrets/manifest.conf" ] || return 0
	awk -v p="$2/" 'index($1, p) == 1 { print $2 }' "$1/secrets/manifest.conf" | tr -d '\r'
}

# app_secret_files INSTANCE_DIR NAME: prints the path of each secret the
# manifest lists in the app's folder, relative to secrets/, one per line.
app_secret_files() {
	[ -r "$1/secrets/manifest.conf" ] || return 0
	awk -v p="$2/" 'index($1, p) == 1 { print $1 }' "$1/secrets/manifest.conf" | tr -d '\r'
}

# backups_configured INSTANCE_DIR
# True when backup/recipients.txt in the instance says who can read backups:
# at least one age public key, and no line that is anything but a key, a
# comment or blank. The server's own key may not be listed: a backup must not
# open with a key that sits on the machine it was taken from.
#
# When false, BACKUPS_WHY says why. BACKUPS_BROKEN is 1 when the file is there
# but wrong, and 0 when backups are simply off. Call it directly, not in a
# subshell: it sets variables.
BACKUPS_WHY=""
BACKUPS_BROKEN=0
backups_configured() {
	local file="$1/backup/recipients.txt" line own="" n=0 keys=0
	BACKUPS_WHY=""
	BACKUPS_BROKEN=0
	if [ ! -r "$file" ]; then
		BACKUPS_WHY="the instance has no backup/recipients.txt"
		return 1
	fi
	if [ -r "$HOSTIT_ETC/age.key" ] && command -v age-keygen >/dev/null 2>&1; then
		own="$(age-keygen -y "$HOSTIT_ETC/age.key" 2>/dev/null || true)"
	fi
	while IFS= read -r line || [ -n "$line" ]; do
		n=$((n + 1))
		line="${line%$'\r'}"
		[[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue
		if [[ ! "$line" =~ ^age1[0-9a-z]{58}$ ]]; then
			BACKUPS_BROKEN=1
			BACKUPS_WHY="backup/recipients.txt line $n is not an age public key"
			return 1
		fi
		if [ "$line" = "$own" ]; then
			BACKUPS_BROKEN=1
			BACKUPS_WHY="backup/recipients.txt line $n is this server's own key, and a backup must not open with a key the server holds"
			return 1
		fi
		keys=$((keys + 1))
	done <"$file"
	if [ "$keys" -eq 0 ]; then
		BACKUPS_WHY="backup/recipients.txt holds no key"
		return 1
	fi
}

# backups_ready INSTANCE_DIR
# True once backups cover the data folders: they are configured, and at least
# one set has made the whole trip, copied here, pulled to the vault and opened
# there with a key. The vault says so with "hostit backup ack SET opened",
# which leaves a marker. Until then an app may keep only data it can afford to
# lose. When false, BACKUPS_WHY says which half is missing.
backups_ready() {
	local f kind
	backups_configured "$1" || return 1
	for f in "$HOSTIT_STATE_DIR"/backup/acked/*; do
		[[ "${f##*/}" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || continue
		kind=""
		read -r _ kind 2>/dev/null <"$f" || true
		[ "$kind" != opened ] || return 0
	done
	BACKUPS_WHY="no backup set has been pulled to the vault and opened there yet"
	return 1
}

# server_memory_mb: the server's memory in MB. HOSTIT_TEST_MEMORY_MB exists
# for the tests.
server_memory_mb() {
	if [ -n "${HOSTIT_TEST_MEMORY_MB:-}" ]; then
		printf '%s' "$HOSTIT_TEST_MEMORY_MB"
	else
		awk '$1 == "MemTotal:" { printf "%d", $2 / 1024 }' /proc/meminfo
	fi
}

# apps_plan INSTANCE_DIR
# Loads and checks every app, alone and against the others. Fills APP_NAMES
# and APP_PROBLEMS. Changes nothing. Returns 1 when there is any problem.
apps_plan() {
	local inst="$1" dir name line total=0 mb budget owner user uid gid file
	local ready=1 not_ready=""
	local -A seen_uid=() seen_gid=() seen_path=()
	APP_NAMES=()
	APP_PROBLEMS=()
	# The data gate, asked once for the whole plan. A recipients file that is
	# there but wrong is a mistake in the commit, whatever the apps hold.
	if ! backups_ready "$inst"; then
		ready=0
		not_ready="$BACKUPS_WHY"
		[ "$BACKUPS_BROKEN" -eq 0 ] || app_problem "backups: $BACKUPS_WHY"
	fi
	for dir in "$inst"/apps/*/; do
		[ -d "$dir" ] || continue
		name="$(basename "$dir")"
		if ! valid_app_name "$name"; then
			app_problem "$name: not a usable app name (lowercase letters, digits and hyphens, starting with a letter, and not one of: $APP_RESERVED_NAMES)"
			continue
		fi
		APP_NAMES+=("$name")
		if ! app_parse "$dir/app.conf"; then
			while IFS= read -r line; do
				app_problem "$name: app.conf $line"
			done <<<"$APP_PARSE_ERRORS"
			continue
		fi
		app_validate "$name"

		user="${HOSTIT_APP_USER:-}"
		# One user ID and one group ID per app, neither ever shared. The group
		# is what a secrets folder is handed to.
		if valid_app_user "$user"; then
			uid="${user%%:*}"
			gid="${user##*:}"
			if [ -n "${seen_uid[$uid]:-}" ]; then
				app_problem "$name: the user ID $uid in HOSTIT_APP_USER is already used by ${seen_uid[$uid]}"
			else
				seen_uid[$uid]="$name"
			fi
			if [ -n "${seen_gid[$gid]:-}" ]; then
				app_problem "$name: the group ID $gid in HOSTIT_APP_USER is already used by ${seen_gid[$gid]}"
			else
				seen_gid[$gid]="$name"
			fi
		fi

		if mb="$(memory_mb "${HOSTIT_APP_MEMORY:-}")"; then
			total=$((total + mb))
		fi

		if [ -n "$HOSTIT_APP_PUBLIC_PATH" ]; then
			if [ -n "${seen_path[$HOSTIT_APP_PUBLIC_PATH]:-}" ]; then
				app_problem "$name: the public path $HOSTIT_APP_PUBLIC_PATH is already used by ${seen_path[$HOSTIT_APP_PUBLIC_PATH]}"
			fi
			seen_path[$HOSTIT_APP_PUBLIC_PATH]="$name"
			[ -r "$inst/caddy/sites/$name.public" ] || app_problem "$name: a public app needs caddy/sites/$name.public"
			[ ! -e "$inst/caddy/sites/$name.caddy" ] || app_problem "$name: a public app may not also have caddy/sites/$name.caddy"
			[ ! -e "$dir/env" ] || app_problem "$name: a public app may not have an env file"
			! app_has_secrets "$inst" "$name" || app_problem "$name: a public app may not have secrets"
		elif [ "$HOSTIT_APP_PUBLIC_NAME" = yes ]; then
			[ -r "$inst/caddy/sites/$name.caddy" ] || app_problem "$name: needs a site file at caddy/sites/$name.caddy"
			[ ! -e "$inst/caddy/sites/$name.public" ] || app_problem "$name: has caddy/sites/$name.public but no HOSTIT_APP_PUBLIC_PATH"
			[ ! -e "$dir/env" ] || app_problem "$name: a public app may not have an env file"
			! app_has_secrets "$inst" "$name" || app_problem "$name: a public app may not have secrets"
			# Nobody is signed in at a public name, so its route must be the
			# one that throws the identity header away. A route of its own, or
			# the one for apps behind the login, would pass on whatever name
			# a stranger chose to send.
			if [ -r "$inst/caddy/sites/$name.caddy" ]; then
				site_uses "$inst/caddy/sites/$name.caddy" hostit_open || app_problem "$name: a public app's site file must use the public route: import hostit_open $name ${HOSTIT_APP_PORT:-PORT}"
				! site_uses "$inst/caddy/sites/$name.caddy" hostit_app || app_problem "$name: a public app's site file may not use hostit_app, the route for apps behind the login"
				! grep -Eq '^[[:space:]]*reverse_proxy([[:space:]]|$)' "$inst/caddy/sites/$name.caddy" || app_problem "$name: a public app's site file may not have a reverse_proxy line of its own. Use: import hostit_open $name ${HOSTIT_APP_PORT:-PORT}"
			fi
		else
			[ -r "$inst/caddy/sites/$name.caddy" ] || app_problem "$name: needs a site file at caddy/sites/$name.caddy"
			[ ! -e "$inst/caddy/sites/$name.public" ] || app_problem "$name: has caddy/sites/$name.public but no HOSTIT_APP_PUBLIC_PATH"
			# The reverse mistake: a route that says "public" on an app that
			# app.conf keeps behind the login. One of the two is wrong.
			if [ -r "$inst/caddy/sites/$name.caddy" ] && site_uses "$inst/caddy/sites/$name.caddy" hostit_open; then
				app_problem "$name: its site file uses hostit_open, the public route, but app.conf does not say HOSTIT_APP_PUBLIC_NAME=\"yes\""
			fi
			while IFS= read -r owner; do
				[ -z "$owner" ] || [ "$owner" = "$user" ] || app_problem "$name: secrets/manifest.conf gives one of its secrets to $owner, but the app runs as ${user:-nobody}"
			done <<<"$(app_secret_owners "$inst" "$name")"
			while IFS= read -r file; do
				[ -z "$file" ] || [ -r "$inst/secrets/$file" ] || app_problem "$name: secrets/manifest.conf lists $file, which is not in the secrets folder"
			done <<<"$(app_secret_files "$inst" "$name")"
		fi

		if [ -n "$HOSTIT_APP_DATA" ]; then
			if [ "$HOSTIT_APP_DATA_DISPOSABLE" != yes ] && [ "$ready" -eq 0 ]; then
				app_problem "$name: keeps data in $HOSTIT_APP_DATA and backups are not ready: $not_ready. Until they are, only data marked HOSTIT_APP_DATA_DISPOSABLE=\"yes\" is allowed. See docs/runbook-backups.md"
			fi
			if [ -d "$HOSTIT_DATA_ROOT/$name" ] && valid_app_user "${HOSTIT_APP_USER:-}"; then
				owner="$(stat -c '%u:%g' "$HOSTIT_DATA_ROOT/$name")"
				[ "$owner" = "$HOSTIT_APP_USER" ] || app_problem "$name: its data folder belongs to $owner but app.conf says $HOSTIT_APP_USER. Change the owner by hand if the new ID is intended"
			fi
		fi
	done
	app_reset

	budget=$(($(server_memory_mb) * 3 / 4))
	if [ $((total + EDGE_MEMORY_MB)) -gt "$budget" ]; then
		app_problem "memory: the apps ask for ${total} MB and the edge for ${EDGE_MEMORY_MB} MB, which is more than three quarters of this server's memory (${budget} MB)"
	fi
	[ "${#APP_PROBLEMS[@]}" -eq 0 ]
}

# app_render INSTANCE_DIR NAME
# Prints the Compose file for one app from the loaded, validated settings.
# Every value has passed a strict pattern, so nothing here can break out of
# its place in the file.
app_render() {
	local inst="$1" name="$2" p
	local uid="${HOSTIT_APP_USER%%:*}" gid="${HOSTIT_APP_USER##*:}"
	local -a tmpfs=()
	read -r -a tmpfs <<<"$HOSTIT_APP_TMPFS" || true
	cat <<EOF
# Rendered by hostit deploy from apps/$name/app.conf. Do not edit by hand.
name: hostit-app-$name

services:
  app:
    container_name: hostit-app-$name
    image: "$HOSTIT_APP_IMAGE"
    user: "$HOSTIT_APP_USER"
    restart: unless-stopped
    init: true
    read_only: true
    cap_drop:
      - ALL
    security_opt:
      - no-new-privileges:true
    pids_limit: 256
    mem_limit: $HOSTIT_APP_MEMORY
    labels:
      hostit.app: "$name"
    networks:
      app:
        aliases:
          - "$name"
EOF
	if [ "$HOSTIT_APP_EGRESS" = yes ]; then
		printf '      out: {}\n'
	fi
	if [ -r "$inst/apps/$name/env" ]; then
		printf '    env_file:\n      - %s\n' "$inst/apps/$name/env"
	fi
	if [ -n "$HOSTIT_APP_DATA" ] || app_has_secrets "$inst" "$name"; then
		printf '    volumes:\n'
		if [ -n "$HOSTIT_APP_DATA" ]; then
			printf '      - %s:%s\n' "$HOSTIT_DATA_ROOT/$name" "$HOSTIT_APP_DATA"
		fi
		if app_has_secrets "$inst" "$name"; then
			printf '      - %s:/run/secrets:ro\n' "$HOSTIT_SECRETS_OUT/$name"
		fi
	fi
	if [ "${#tmpfs[@]}" -gt 0 ]; then
		printf '    tmpfs:\n'
		for p in "${tmpfs[@]}"; do
			printf '      - %s:uid=%s,gid=%s,mode=0700,size=64m\n' "$p" "$uid" "$gid"
		done
	fi
	cat <<EOF

networks:
  app:
    name: hostit-app-$name
    external: true
EOF
	if [ "$HOSTIT_APP_EGRESS" = yes ]; then
		cat <<EOF
  out:
    name: hostit-app-$name-out
    external: true
EOF
	fi
}

# edge_override NAME...
# Prints the Compose override that joins Caddy to each app's network.
edge_override() {
	local name
	printf '# Rendered by hostit deploy. Joins Caddy to each app network.\n'
	if [ "$#" -eq 0 ]; then
		printf 'services: {}\n'
		return 0
	fi
	printf 'services:\n  caddy:\n    networks:\n'
	for name in "$@"; do
		printf '      hostit-app-%s: {}\n' "$name"
	done
	printf 'networks:\n'
	for name in "$@"; do
		printf '  hostit-app-%s:\n    external: true\n' "$name"
	done
}

# caddy_container: prints the ID of the running edge Caddy, or nothing.
caddy_container() {
	docker ps -q --filter label=com.docker.compose.project=hostit-edge \
		--filter label=com.docker.compose.service=caddy 2>/dev/null | head -n 1
}

# caddy_started: prints the ID and start time of the running edge Caddy, or
# nothing. Both stay the same for as long as one Caddy process lives.
caddy_started() {
	local id
	id="$(caddy_container)"
	[ -n "$id" ] || return 0
	docker inspect --format '{{.Id}} {{.State.StartedAt}}' "$id" 2>/dev/null || true
}

# app_host NAME: prints the Host a visitor's request carries when Caddy passes
# it on to this app, from the loaded settings: the bare domain for a public
# app, NAME.DOMAIN for any other.
app_host() {
	if [ -n "${HOSTIT_APP_PUBLIC_PATH:-}" ]; then
		printf '%s' "$HOSTIT_DOMAIN"
	else
		printf '%s.%s' "$1" "$HOSTIT_DOMAIN"
	fi
}

# app_healthy NAME PORT PATH HOST: true when the app answers its health path.
# The request is made from the Caddy container, the only thing that can reach
# an app, so it works for images that have no shell or tools of their own. It
# carries the Host a visitor's request would (see app_host), because an app
# may answer only to its own name.
app_healthy() {
	local caddy
	caddy="$(caddy_container)"
	[ -n "$caddy" ] || return 2
	docker exec "$caddy" wget -q -T 4 -O /dev/null --header "Host: $4" "http://$1:$2$3" >/dev/null 2>&1
}

# app_wait_healthy NAME [TRIES]
# Waits for an app that was just started to answer its health path, using the
# loaded settings. Prints the outcome in words and is true only for "healthy".
# Tries are two seconds apart: a minute in all unless told otherwise. Deploy,
# backup and restore all wait this way.
app_wait_healthy() {
	local name="$1" tries="${2:-30}" _
	if [ -z "$(caddy_container)" ]; then
		printf 'started, but Caddy is not running so its health could not be checked'
		return 1
	fi
	for _ in $(seq 1 "$tries"); do
		if app_healthy "$name" "$HOSTIT_APP_PORT" "$HOSTIT_APP_HEALTH" "$(app_host "$name")"; then
			printf 'healthy'
			return 0
		fi
		sleep 2
	done
	printf 'no answer on %s' "$HOSTIT_APP_HEALTH"
	return 1
}
