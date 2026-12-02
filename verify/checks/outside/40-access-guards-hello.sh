#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: the hello page is behind the Cloudflare Access login.
run_check() {
	local url="https://hello.$HOSTIT_DOMAIN/" res code dest
	need curl
	res="$(curl -sS -o /dev/null --max-time 20 -w '%{http_code} %{redirect_url}' "$url" 2>/dev/null || true)"
	code="${res%% *}"
	dest="${res#* }"
	case "$code" in
	302 | 303)
		if [[ "$dest" =~ ^https://[a-z0-9-]+\.cloudflareaccess\.com/cdn-cgi/access/login/ ]]; then
			pass "$url sends a visitor with no session to the Access login"
		fi
		fail "$url redirects somewhere other than the Access login: $dest"
		;;
	200) fail "$url answered 200 with no session. The page is PUBLIC. Check the Access application." ;;
	000 | "") fail "$url did not answer; is the tunnel up and the DNS record in place?" ;;
	*) fail "$url answered HTTP $code, expected a redirect to the Access login" ;;
	esac
}
