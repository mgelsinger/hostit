#!/usr/bin/env bash
# shellcheck disable=SC2015
# Add the files for a new app to an instance folder. Run it on your own
# machine. It writes files and nothing else: you review, commit, sign and push.
#
# Usage: new-app.sh [OPTIONS] NAME
#
#   --instance DIR     the instance folder (default: the current folder)
#   --image REPO       where the image lives, without a tag,
#                      for example ghcr.io/example/notes
#   --source OWNER/REPO  the GitHub repo the image is built from, so that
#                      pin.sh can check where an image came from
#   --port N           the port the app listens on (default 8080)
#   --static           a static site built by the static-image workflow
#   --public /PATH     serve it to everyone as a path under the bare domain.
#                      Static sites only
#   --public-name      serve it to everyone at its own name, with no login.
#                      Static sites only. The login is switched off for that
#                      one name at Cloudflare: see docs/runbook-apps.md
#
# NAME becomes the app's address: notes is served at notes.<your domain>.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../bootstrap/lib/common.sh
. "$HERE/../bootstrap/lib/common.sh"
# shellcheck source=../stacks/app/lib.sh
. "$HERE/../stacks/app/lib.sh"

INST="."
IMAGE=""
SOURCE=""
PORT=""
STATIC=0
PUBLIC=""
PUBLIC_NAME=0
NAME=""

while [ "$#" -gt 0 ]; do
	case "$1" in
	--instance)
		[ "$#" -ge 2 ] || die "$1 needs a value"
		INST="$2"
		shift
		;;
	--image)
		[ "$#" -ge 2 ] || die "$1 needs a value"
		IMAGE="$2"
		shift
		;;
	--source)
		[ "$#" -ge 2 ] || die "$1 needs a value"
		SOURCE="$2"
		shift
		;;
	--port)
		[ "$#" -ge 2 ] || die "$1 needs a value"
		PORT="$2"
		shift
		;;
	--static) STATIC=1 ;;
	--public-name)
		PUBLIC_NAME=1
		STATIC=1
		;;
	--public)
		[ "$#" -ge 2 ] || die "$1 needs a value"
		PUBLIC="$2"
		STATIC=1
		shift
		;;
	-h | --help)
		sed -n '3,21p' "$0" | sed 's/^# \{0,1\}//'
		exit 0
		;;
	-*) die "unknown option: $1" ;;
	*) NAME="$1" ;;
	esac
	shift
done

[ -r "$INST/instance.conf" ] || die "no instance.conf in $INST. Run this in the instance folder, or pass --instance DIR"
valid_app_name "$NAME" || die "'$NAME' is not a usable app name: lowercase letters, digits and hyphens, starting with a letter, and not one of: $APP_RESERVED_NAMES"
[ ! -e "$INST/apps/$NAME" ] || die "apps/$NAME already exists"
for f in "$INST/caddy/sites/$NAME.caddy" "$INST/caddy/sites/$NAME.public"; do
	[ ! -e "$f" ] || die "${f#"$INST"/} already exists. Remove it first if it is left over"
done
PORT="${PORT:-8080}"
valid_port "$PORT" || die "--port is not a port number"
[ -n "$IMAGE" ] || die "say where the image lives with --image, for example --image ghcr.io/example/$NAME"
[[ "$IMAGE" =~ ^[a-z0-9]([a-z0-9._/:-]*[a-z0-9])?$ ]] || die "--image must be lowercase, like ghcr.io/example/$NAME"
case "${IMAGE##*/}" in
*:*) die "--image takes the image without a tag or digest. pin.sh adds those" ;;
esac
if [ -n "$PUBLIC" ]; then
	valid_public_path "$PUBLIC" || die "--public must be one lowercase path part, like /walk"
fi
if [ -n "$PUBLIC" ] && [ "$PUBLIC_NAME" -eq 1 ]; then
	die "choose --public /PATH or --public-name, not both"
fi
if [ -n "$SOURCE" ]; then
	[[ "$SOURCE" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || die "--source must look like owner/repo"
fi

# The next free user ID, starting at 10101.
uid=10100
for f in "$INST"/apps/*/app.conf; do
	[ -r "$f" ] || continue
	u="$(sed -n 's/^HOSTIT_APP_USER="\{0,1\}\([0-9]\{5\}\):.*/\1/p' "$f" | head -n 1)"
	if [ -n "$u" ] && [ "$u" -gt "$uid" ]; then
		uid="$u"
	fi
done
uid=$((uid + 1))

mkdir -p "$INST/apps/$NAME" "$INST/caddy/sites"
{
	cat <<EOF
# What hostit needs to run $NAME. No secrets in this file.
# Format: HOSTIT_APP_NAME="value", one per line. Nothing here is executed.

# The image. It is not pinned yet, and hostit refuses it until it is. Do not
# add the digest by hand: run
#   pin.sh --source-dir YOUR_CLONE_OF_THE_APP $NAME TAG
# which looks the digest up and checks where the image came from.
HOSTIT_APP_IMAGE="$IMAGE"

# The GitHub repo the image is built from. pin.sh uses it.
HOSTIT_APP_SOURCE="$SOURCE"

# The port the app listens on inside its container, and a path that answers
# without a login when the app is well.
HOSTIT_APP_PORT="$PORT"
HOSTIT_APP_HEALTH="/"

# The user the container runs as. One ID per app, never shared.
HOSTIT_APP_USER="$uid:$uid"

# The most memory the app may use.
HOSTIT_APP_MEMORY="$([ "$STATIC" -eq 1 ] && echo 64m || echo 256m)"

# Folders the app may write temporary files to. They live in memory and are
# empty after a restart.
HOSTIT_APP_TMPFS="$([ "$STATIC" -eq 1 ] && echo "/data /config" || echo "/tmp")"
EOF
	if [ -n "$PUBLIC" ]; then
		cat <<EOF

# Served to everyone, with no login, at this path under the bare domain.
HOSTIT_APP_PUBLIC_PATH="$PUBLIC"
EOF
	elif [ "$PUBLIC_NAME" -eq 1 ]; then
		cat <<EOF

# Served to everyone, with no login, at its own name. The login is switched
# off for this one name at Cloudflare: docs/runbook-apps.md says how.
HOSTIT_APP_PUBLIC_NAME="yes"
EOF
	else
		cat <<EOF

# Where the image keeps what it must not lose. Empty means it holds nothing.
HOSTIT_APP_DATA=""
# "yes" only for data that can be thrown away, such as a cache. Data that is
# not disposable needs backups: hostit refuses the app until they are set up
# and one set has been pulled to the vault and opened there.
HOSTIT_APP_DATA_DISPOSABLE="no"

# "yes" lets the app make connections out to the internet.
HOSTIT_APP_EGRESS="no"
EOF
	fi
} >"$INST/apps/$NAME/app.conf"

if [ -n "$PUBLIC" ]; then
	site="$INST/caddy/sites/$NAME.public"
	cat >"$site" <<EOF
# $NAME: a public static app, served at $PUBLIC under the bare domain.
import hostit_public $NAME $PORT $PUBLIC
EOF
	grep -qF 'import /etc/caddy/sites/*.public' "$INST/caddy/sites/site.caddy" 2>/dev/null ||
		warn "caddy/sites/site.caddy does not import the public files yet. Add this line inside its block: import /etc/caddy/sites/*.public"
elif [ "$PUBLIC_NAME" -eq 1 ]; then
	site="$INST/caddy/sites/$NAME.caddy"
	cat >"$site" <<EOF
# $NAME: a public static app at its own name, with no login.
http://$NAME.{\$HOSTIT_DOMAIN} {
	import hostit_open $NAME $PORT
}
EOF
	warn "$NAME stays behind the login until Cloudflare is told otherwise. docs/runbook-apps.md, \"A public app at its own name\", has the one step"
else
	site="$INST/caddy/sites/$NAME.caddy"
	cat >"$site" <<EOF
# $NAME, behind the login.
http://$NAME.{\$HOSTIT_DOMAIN} {
	import hostit_app $NAME $PORT
}
EOF
fi

info "wrote apps/$NAME/app.conf and ${site#"$INST"/}"
pin="$HERE/pin.sh"
[ "$INST" = . ] || pin="$pin --instance $INST"
cat <<EOF

Next:
  1. Look over apps/$NAME/app.conf.
  2. Pin the image:   $pin --source-dir YOUR_CLONE_OF_THE_APP $NAME TAG
  3. Commit, sign and push. Then on the server: sudo hostit deploy
EOF
