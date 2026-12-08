#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: the bare domain serves the public page without a login, and the
# www name is not public. Nothing is served at www, so an answer there means
# the login is off for a name nobody chose. Apps with a name of their own
# are the business of check 48.
run_check() {
	local url="https://$HOSTIT_DOMAIN/" www="https://www.$HOSTIT_DOMAIN/" code
	need curl
	if [ ! -f "$HOSTIT_INSTANCE_DIR/caddy/sites/site.caddy" ]; then
		skip "no caddy/sites/site.caddy in the instance, so no public page"
	fi
	code="$(curl -sS -o /dev/null --max-time 20 -w '%{http_code}' "$url" 2>/dev/null || true)"
	case "$code" in
	200) ;;
	302 | 303) fail "$url redirects; it should be public. Remove it from any Access application." ;;
	000 | "") fail "$url did not answer; is there a tunnel public hostname and a DNS record for the bare domain?" ;;
	*) fail "$url answered HTTP $code, expected 200" ;;
	esac
	code="$(curl -sS -o /dev/null --max-time 20 -w '%{http_code}' "$www" 2>/dev/null || true)"
	if [ "$code" = 200 ]; then
		fail "$www answered 200 with no session. Nothing is meant to be public at that name."
	fi
	pass "$url is public and $www is not"
}
