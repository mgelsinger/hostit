#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: a hostname nobody configured is also behind the Access login, which
# proves the wildcard default-deny application is in place.
run_check() {
	local host url res code dest
	need curl
	host="hostit-verify-$RANDOM$RANDOM.$HOSTIT_DOMAIN"
	url="https://$host/"
	res="$(curl -sS -o /dev/null --max-time 20 -w '%{http_code} %{redirect_url}' "$url" 2>/dev/null || true)"
	code="${res%% *}"
	dest="${res#* }"
	case "$code" in
	302 | 303)
		if [[ "$dest" =~ ^https://[a-z0-9-]+\.cloudflareaccess\.com/cdn-cgi/access/login/ ]]; then
			pass "a made-up hostname ($host) also lands on the Access login"
		fi
		fail "$host redirects somewhere other than the Access login: $dest"
		;;
	000 | "") fail "$host did not answer; the wildcard DNS record or tunnel route may be missing" ;;
	*) fail "$host answered HTTP $code with no session; the wildcard Access application is not catching it" ;;
	esac
}
