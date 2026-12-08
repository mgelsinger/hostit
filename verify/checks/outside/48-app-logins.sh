#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: every app is behind the Cloudflare Access login, except the ones whose
# app.conf says they are public, and those answer without one. This is the
# check that notices a login switched off for the wrong name at Cloudflare,
# and a public app that nobody can reach.
run_check() {
	local dir name url res code dest n=0 open=0
	need curl
	# shellcheck source=lib.sh
	. "$SCRIPT_DIR/../stacks/app/lib.sh"

	for dir in "$HOSTIT_INSTANCE_DIR"/apps/*/; do
		[ -d "$dir" ] || continue
		name="$(basename "$dir")"
		n=$((n + 1))
		if ! app_parse "$dir/app.conf"; then
			problem "$name: app.conf does not load"
			continue
		fi
		app_defaults
		# A public app is asked for its health path, which answers 200 when
		# the app is well. Any other app is asked for its front page.
		if [ -n "$HOSTIT_APP_PUBLIC_PATH" ]; then
			url="https://$HOSTIT_DOMAIN$HOSTIT_APP_PUBLIC_PATH${HOSTIT_APP_HEALTH:-/}"
		elif [ "$HOSTIT_APP_PUBLIC_NAME" = yes ]; then
			url="https://$name.$HOSTIT_DOMAIN${HOSTIT_APP_HEALTH:-/}"
		else
			url="https://$name.$HOSTIT_DOMAIN/"
		fi
		res="$(curl -sS -o /dev/null --max-time 20 -w '%{http_code} %{redirect_url}' "$url" 2>/dev/null || true)"
		code="${res%% *}"
		dest="${res#* }"

		if app_is_public; then
			open=$((open + 1))
			case "$code" in
			200) ;;
			302 | 303)
				if [[ "$dest" =~ ^https://[a-z0-9-]+\.cloudflareaccess\.com/cdn-cgi/access/login/ ]]; then
					problem "$name is marked public but $url asks for the login. Add an Access application for that name with a Bypass policy for everyone"
				else
					problem "$name is marked public but $url redirects to $dest"
				fi
				;;
			000 | "") problem "$name is marked public but $url did not answer" ;;
			*) problem "$name is marked public but $url answered HTTP $code, expected 200" ;;
			esac
		else
			case "$code" in
			302 | 303)
				[[ "$dest" =~ ^https://[a-z0-9-]+\.cloudflareaccess\.com/cdn-cgi/access/login/ ]] ||
					problem "$url redirects somewhere other than the Access login: $dest"
				;;
			200) problem "$url answered 200 with no session. $name is PUBLIC and its app.conf does not say so. Check the Access applications" ;;
			000 | "") problem "$url did not answer; is the tunnel up and the DNS record in place?" ;;
			*) problem "$url answered HTTP $code with no session, expected a redirect to the Access login" ;;
			esac
		fi
	done

	[ "$n" -gt 0 ] || skip "the instance has no apps"
	finish "$n app(s): $open public and open to everyone, $((n - open)) behind the Access login"
}
