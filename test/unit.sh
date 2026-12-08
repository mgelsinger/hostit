#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2030,SC2031
# Unit tests for the hostit scripts. Needs bash, git, ssh-keygen, age and nft.
# Touches nothing outside a temporary folder. Run as any user:
#
#   test/unit.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
pass=0
fail=0

ok() {
	pass=$((pass + 1))
	printf 'ok    %s\n' "$1"
}
bad() {
	fail=$((fail + 1))
	printf 'FAIL  %s\n' "$1"
}
expect_ok() {
	local name="$1"
	shift
	if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name"; fi
}
expect_fail() {
	local name="$1"
	shift
	if "$@" >/dev/null 2>&1; then bad "$name"; else ok "$name"; fi
}
expect_eq() {
	if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi
}

# shellcheck source=../bootstrap/lib/common.sh
. "$ROOT/bootstrap/lib/common.sh"

# ---- validators -----------------------------------------------------------
expect_ok "ipv4 accepts 203.0.113.9" valid_ipv4 203.0.113.9
expect_fail "ipv4 rejects 256.1.1.1" valid_ipv4 256.1.1.1
expect_fail "ipv4 rejects text" valid_ipv4 example.com
expect_ok "cidr accepts 10.77.0.1/24" valid_ipv4_cidr 10.77.0.1/24
expect_fail "cidr rejects /33" valid_ipv4_cidr 10.77.0.1/33
expect_ok "port accepts 51820" valid_port 51820
expect_fail "port rejects 70000" valid_port 70000
expect_ok "username accepts mickey" valid_username mickey
expect_fail "username rejects root" valid_username root
expect_fail "username rejects spaces" valid_username "a b"
expect_ok "domain accepts mooglehome.com" valid_domain mooglehome.com
expect_fail "domain rejects a URL" valid_domain https://mooglehome.com
expect_ok "ip inside subnet" ipv4_in_cidr 10.77.0.2 10.77.0.1/24
expect_fail "ip outside subnet" ipv4_in_cidr 10.78.0.2 10.77.0.1/24

ssh-keygen -q -t ed25519 -N "" -C admin -f "$T/admin"
ssh-keygen -q -t ed25519 -N "" -C signer -f "$T/signer"
ssh-keygen -q -t ed25519 -N "" -C stranger -f "$T/stranger"
expect_ok "ssh key accepted" valid_ssh_pubkey "$(cat "$T/admin.pub")"
expect_fail "ssh private key rejected" valid_ssh_pubkey "$(head -n 1 "$T/admin")"
expect_fail "ssh garbage rejected" valid_ssh_pubkey "ssh-ed25519 notbase64!"
WGKEY="$(head -c 32 /dev/urandom | base64)"
expect_ok "wireguard key accepted" valid_wg_key "$WGKEY"
expect_fail "wireguard short key rejected" valid_wg_key "abc="

# ---- load_conf ------------------------------------------------------------
cat >"$T/good.conf" <<CONF
# comment
HOSTIT_DOMAIN="example.test"
HOSTIT_VPS_PUBLIC_IP=203.0.113.9
HOSTIT_ADMIN_USER='tester'
HOSTIT_ADMIN_SSH_PUBKEY="$(cat "$T/admin.pub")"
HOSTIT_SIGNING_PUBKEY="$(cat "$T/signer.pub")"
HOSTIT_SIGNER_PRINCIPAL="hostit-owner"
HOSTIT_WG_PORT="51820"
HOSTIT_WG_SERVER_ADDR="10.77.0.1/24"
HOSTIT_WG_PEERS="pc,10.77.0.2,$WGKEY phone,10.77.0.3,$WGKEY"
HOSTIT_REBOOT_ONCALENDAR="Sun *-*-* 04:00:00"
HOSTIT_REPO_PRODUCT="git@github.com:example/hostit.git"
HOSTIT_REPO_INSTANCE="git@github.com:example/home.git"
HOSTIT_REPO_BRANCH="main"
HOSTIT_INSTANCE_SUBDIR="instance"
HOSTIT_UNTOUCHED_DOMAINS="example.org"
CONF
(load_conf "$T/good.conf" && [ "$HOSTIT_DOMAIN" = example.test ] && [ "$HOSTIT_ADMIN_USER" = tester ] && validate_conf) >/dev/null 2>&1 &&
	ok "good settings load and validate" || bad "good settings load and validate"

printf 'HOSTIT_DOMAIN="example.test"\r\nHOSTIT_WG_PORT=51820\r\n' >"$T/crlf.conf"
(load_conf "$T/crlf.conf" && [ "$HOSTIT_DOMAIN" = example.test ] && [ "$HOSTIT_WG_PORT" = 51820 ]) >/dev/null 2>&1 &&
	ok "Windows line endings are tolerated" || bad "Windows line endings are tolerated"

printf 'HOSTIT_DOMAIN="$(touch %s/pwned)"\n' "$T" >"$T/evil.conf"
(load_conf "$T/evil.conf") >/dev/null 2>&1
[ ! -e "$T/pwned" ] && ok "settings are never executed" || bad "settings are never executed"

printf 'rm -rf /\n' >"$T/junk.conf"
expect_fail "a non-setting line is rejected" bash -c ". '$ROOT/bootstrap/lib/common.sh'; load_conf '$T/junk.conf'"

sed 's#^HOSTIT_WG_PEERS=.*#HOSTIT_WG_PEERS="pc,10.99.0.2,'"$WGKEY"'"#' "$T/good.conf" >"$T/badpeer.conf"
expect_ok "the bad-peer fixture was written" grep -F '10.99.0.2' "$T/badpeer.conf"
expect_fail "a peer outside the subnet is rejected" bash -c ". '$ROOT/bootstrap/lib/common.sh'; load_conf '$T/badpeer.conf'; validate_conf"
sed 's/^HOSTIT_ADMIN_USER=.*/HOSTIT_ADMIN_USER=root/' "$T/good.conf" >"$T/rootadmin.conf"
expect_fail "root as the admin user is rejected" bash -c ". '$ROOT/bootstrap/lib/common.sh'; load_conf '$T/rootadmin.conf'; validate_conf"

# ---- rendered files -------------------------------------------------------
(
	# shellcheck source=../bootstrap/bootstrap.sh
	. "$ROOT/bootstrap/bootstrap.sh"
	load_conf "$T/good.conf"
	wg_conf >"$T/wg0.conf"
)
grep -c '^\[Peer\]' "$T/wg0.conf" | grep -x 2 >/dev/null && ok "wg0.conf has one block per peer" || bad "wg0.conf has one block per peer"
grep -F 'PrivateKey' "$T/wg0.conf" >/dev/null && bad "wg0.conf holds no private key" || ok "wg0.conf holds no private key"
grep -x 'AllowedIPs = 10.77.0.2/32' "$T/wg0.conf" >/dev/null && ok "peers get a single address each" || bad "peers get a single address each"

if command -v nft >/dev/null 2>&1; then
	sed 's/@WG_PORT@/51820/' "$ROOT/bootstrap/files/firewall.nft.tmpl" >"$T/fw.nft"
	if nft -c -f "$T/fw.nft" >/dev/null 2>&1; then ok "firewall rules pass nft's syntax check"; else
		[ "$(id -u)" -eq 0 ] && bad "firewall rules pass nft's syntax check" || printf 'skip  firewall syntax check needs root\n'
	fi
	grep -F 'flush ruleset' "$T/fw.nft" | grep -v '^#' >/dev/null && bad "firewall never flushes the whole ruleset" || ok "firewall never flushes the whole ruleset"
fi

# ---- signed checkouts -----------------------------------------------------
G="-c gpg.format=ssh -c gpg.ssh.program=ssh-keygen -c commit.gpgsign=false -c user.name=t -c user.email=t@example.com"
git init -q -b main "$T/remote"
commit() { # commit KEY|none MESSAGE
	echo "$2" >>"$T/remote/file"
	git -C "$T/remote" add file
	if [ "$1" = none ]; then
		# shellcheck disable=SC2086
		git -C "$T/remote" $G commit -q -m "$2"
	else
		# shellcheck disable=SC2086
		git -C "$T/remote" $G -c user.signingkey="$T/$1.pub" commit -q -S -m "$2"
	fi
	git -C "$T/remote" rev-parse HEAD
}
(
	# shellcheck source=../bootstrap/bootstrap.sh
	. "$ROOT/bootstrap/bootstrap.sh"
	set +e
	HOSTIT_ETC="$T/etc"
	mkdir -p "$HOSTIT_ETC"
	HOSTIT_SIGNERS="$HOSTIT_ETC/allowed_signers"
	HOSTIT_REPO_BRANCH=main
	printf 'hostit-owner namespaces="git" %s\n' "$(cut -d' ' -f1,2 "$T/signer.pub")" >"$HOSTIT_SIGNERS"
	dir="$T/checkout"

	c1="$(commit signer one)"
	sync_repo product "$T/remote" "$dir" /dev/null >/dev/null 2>&1
	[ "$(git -C "$dir" rev-parse HEAD 2>/dev/null)" = "$c1" ] && echo "ok    a commit signed by the listed key is checked out" || echo "FAIL  a commit signed by the listed key is checked out"

	commit none two >/dev/null
	REPOS_REFUSED=0
	sync_repo product "$T/remote" "$dir" /dev/null >/dev/null 2>&1
	[ "$(git -C "$dir" rev-parse HEAD)" = "$c1" ] && [ "$REPOS_REFUSED" -eq 1 ] && echo "ok    an unsigned commit is refused and the checkout stays put" || echo "FAIL  an unsigned commit is refused and the checkout stays put"

	commit stranger three >/dev/null
	REPOS_REFUSED=0
	sync_repo product "$T/remote" "$dir" /dev/null >/dev/null 2>&1
	[ "$(git -C "$dir" rev-parse HEAD)" = "$c1" ] && [ "$REPOS_REFUSED" -eq 1 ] && echo "ok    a commit signed by an unlisted key is refused" || echo "FAIL  a commit signed by an unlisted key is refused"

	c4="$(commit signer four)"
	REPOS_REFUSED=0
	sync_repo product "$T/remote" "$dir" /dev/null >/dev/null 2>&1
	[ "$(git -C "$dir" rev-parse HEAD)" = "$c4" ] && [ "$REPOS_REFUSED" -eq 0 ] && echo "ok    the next signed commit is accepted, covering what came before" || echo "FAIL  the next signed commit is accepted, covering what came before"
) >"$T/sync.out"
cat "$T/sync.out"
pass=$((pass + $(grep -c '^ok' "$T/sync.out")))
fail=$((fail + $(grep -c '^FAIL' "$T/sync.out")))

# ---- secrets round trip ---------------------------------------------------
if command -v age >/dev/null 2>&1; then
	E="$T/setc"
	I="$T/inst"
	mkdir -p "$E" "$I/secrets/edge"
	age-keygen -o "$E/age.key" 2>/dev/null
	age-keygen -o "$T/owner.key" 2>/dev/null
	{
		age-keygen -y "$T/owner.key"
		age-keygen -y "$E/age.key"
	} >"$I/secrets/recipients.txt"
	printf 'HOSTIT_INSTANCE_DIR=%s\n' "$I" >"$E/paths.conf"
	printf 'not-a-real-token' | age -R "$I/secrets/recipients.txt" -o "$I/secrets/edge/tunnel-token.age"
	printf '# test\nedge/tunnel-token.age %s:%s 0400\n' "$(id -u)" "$(id -g)" >"$I/secrets/manifest.conf"
	if HOSTIT_ETC="$E" HOSTIT_SECRETS_OUT="$T/run/secrets" "$ROOT/bootstrap/files/hostit-secrets" >/dev/null 2>&1 &&
		[ "$(cat "$T/run/secrets/edge/tunnel-token")" = "not-a-real-token" ]; then
		ok "a secret decrypts with the server key"
	else bad "a secret decrypts with the server key"; fi
	expect_eq "the decrypted secret has the listed mode" "$(stat -c '%a' "$T/run/secrets/edge/tunnel-token" 2>/dev/null)" "400"
	[ "$(age -d -i "$T/owner.key" "$I/secrets/edge/tunnel-token.age" 2>/dev/null)" = "not-a-real-token" ] && ok "the owner's key decrypts it too" || bad "the owner's key decrypts it too"
	printf '../escape.age 0:0 0400\n' >"$I/secrets/manifest.conf"
	expect_fail "a manifest path that climbs out is rejected" env HOSTIT_ETC="$E" HOSTIT_SECRETS_OUT="$T/run/secrets" "$ROOT/bootstrap/files/hostit-secrets"
fi

# ---- app settings ---------------------------------------------------------
# shellcheck source=../stacks/app/lib.sh
. "$ROOT/stacks/app/lib.sh"
# The backup gate reads the state folder, so the tests get one of their own.
HOSTIT_STATE_DIR="$T/state"
DIGEST="sha256:$(printf 'a%.0s' $(seq 1 64))"

expect_ok "app name accepts notes" valid_app_name notes
expect_ok "app name accepts watch-it2" valid_app_name watch-it2
expect_fail "app name rejects capitals" valid_app_name Notes
expect_fail "app name rejects a leading digit" valid_app_name 2fast
expect_fail "app name rejects caddy, which the edge uses" valid_app_name caddy
expect_fail "app name rejects a name ending in -out" valid_app_name notes-out
expect_fail "app name rejects a path" valid_app_name ../etc
expect_fail "app name rejects app, the service name in every rendered file" valid_app_name app
expect_fail "app name rejects a name that looks like a container's" valid_app_name hostit-app-notes
expect_fail "app name rejects localhost" valid_app_name localhost
expect_ok "image pinned by digest is accepted" valid_image_ref "ghcr.io/example/notes:1.4.0@$DIGEST"
expect_ok "a tag may hold capitals and underscores" valid_image_ref "ghcr.io/example/notes:v1.4.0-RC_1@$DIGEST"
expect_fail "the image name itself may not hold capitals" valid_image_ref "ghcr.io/Example/notes:1.4.0@$DIGEST"
expect_fail "image with only a tag is rejected" valid_image_ref "ghcr.io/example/notes:1.4.0"
expect_fail "image with a short digest is rejected" valid_image_ref "ghcr.io/example/notes@sha256:abc"
expect_ok "app user 10101:10101 is accepted" valid_app_user 10101:10101
expect_fail "app user root is rejected" valid_app_user 0:0
expect_fail "app user in the edge's range is rejected" valid_app_user 10001:10001
expect_eq "memory 256m is 256 MB" "$(memory_mb 256m)" "256"
expect_eq "memory 1g is 1024 MB" "$(memory_mb 1g)" "1024"
expect_fail "memory without a unit is rejected" memory_mb 256
expect_fail "memory below 16m is rejected" memory_mb 8m

# A small instance folder with three apps.
AI="$T/appinst"
mkdir -p "$AI/apps/notes" "$AI/apps/walk" "$AI/apps/cache" "$AI/caddy/sites" "$AI/secrets"
app_conf() { # NAME UID [extra lines]
	local n="$1" u="$2"
	shift 2
	{
		printf 'HOSTIT_APP_IMAGE="ghcr.io/example/%s:1.0.0@%s"\n' "$n" "$DIGEST"
		printf 'HOSTIT_APP_PORT="8080"\nHOSTIT_APP_USER="%s:%s"\nHOSTIT_APP_MEMORY="256m"\nHOSTIT_APP_HEALTH="/healthz"\n' "$u" "$u"
		[ "$#" -eq 0 ] || printf '%s\n' "$@"
	} >"$AI/apps/$n/app.conf"
}
app_conf notes 10101 'HOSTIT_APP_EGRESS="yes"'
app_conf walk 10102 'HOSTIT_APP_PUBLIC_PATH="/walk"' 'HOSTIT_APP_TMPFS="/data /config"'
app_conf cache 10103 'HOSTIT_APP_DATA="/data"' 'HOSTIT_APP_DATA_DISPOSABLE="yes"'
printf 'x\n' >"$AI/caddy/sites/notes.caddy"
printf 'x\n' >"$AI/caddy/sites/cache.caddy"
printf 'x\n' >"$AI/caddy/sites/walk.public"
printf 'edge/tunnel-token.age 65532:65532 0400\nnotes/api-key.age 10101:10101 0400\n' >"$AI/secrets/manifest.conf"
# An empty stand-in. The plan only looks at whether the file is there.
mkdir -p "$AI/secrets/notes"
: >"$AI/secrets/notes/api-key.age"
export HOSTIT_TEST_MEMORY_MB=4000
HOSTIT_DATA_ROOT="$T/data"

plan() { # runs apps_plan in a subshell and prints the problems
	(
		apps_plan "$AI"
		rc=$?
		[ "${#APP_PROBLEMS[@]}" -eq 0 ] || printf '%s\n' "${APP_PROBLEMS[@]}"
		exit "$rc"
	)
}
expect_ok "a good set of apps passes the plan" plan
expect_eq "the plan finds all three apps" "$(apps_plan "$AI" >/dev/null 2>&1; echo "${#APP_NAMES[@]}")" "3"

printf 'HOSTIT_APP_IMAGE="$(touch %s/app-pwned)"\n' "$T" >"$T/evil-app.conf"
app_parse "$T/evil-app.conf" >/dev/null 2>&1
[ ! -e "$T/app-pwned" ] && ok "app settings are never executed" || bad "app settings are never executed"
printf 'HOSTIT_DOMAIN="evil.test"\n' >"$T/steal.conf"
HOSTIT_DOMAIN=example.test
app_parse "$T/steal.conf" >/dev/null 2>&1
expect_eq "an app.conf cannot change an instance setting" "$HOSTIT_DOMAIN" "example.test"
printf 'HOSTIT_APP_EGRES="yes"\n' >"$T/typo.conf"
expect_fail "a misspelt app setting is rejected, not ignored" app_parse "$T/typo.conf"
printf 'HOSTIT_APP_PORT="8080"\ntouch %s/app-pwned\n' "$T" >"$T/command.conf"
expect_fail "a line that is not a setting is rejected" app_parse "$T/command.conf"
[ ! -e "$T/app-pwned" ] && ok "and it is not run" || bad "and it is not run"

breaks() { # NAME PATTERN: the plan must fail and name the problem
	local out
	if out="$(plan 2>&1)"; then
		bad "$1 (the plan passed)"
	elif grep -Eq -- "$2" <<<"$out"; then
		ok "$1"
	else
		bad "$1 (got: $out)"
	fi
}
cp "$AI/apps/notes/app.conf" "$T/notes.keep"
restore() { cp "$T/notes.keep" "$AI/apps/notes/app.conf"; }

sed -i 's/@sha256:[0-9a-f]*//' "$AI/apps/notes/app.conf"
breaks "an image that is not pinned by digest is refused" 'notes: HOSTIT_APP_IMAGE'
restore
sed -i 's/10101:10101/10103:10103/' "$AI/apps/notes/app.conf"
breaks "two apps with the same user ID are refused" 'user ID 10103 .* already used by cache'
restore
sed -i 's/10101:10101/10103:10199/' "$AI/apps/notes/app.conf"
breaks "a shared user ID is refused even with another group" 'user ID 10103 .* already used by cache'
restore
sed -i 's/10101:10101/10199:10103/' "$AI/apps/notes/app.conf"
breaks "a shared group ID is refused too" 'group ID 10103 .* already used by cache'
restore
mkdir -p "$T/globme" && : >"$T/globme/one" && : >"$T/globme/two"
printf 'HOSTIT_APP_TMPFS="/tmp %s/globme/*"\n' "$T" >>"$AI/apps/notes/app.conf"
breaks "a temporary folder with a * in it is refused as written, not expanded" "globme/\*' is not an absolute path"
restore
printf 'HOSTIT_APP_DATA="/data"\n' >>"$AI/apps/notes/app.conf"
breaks "data that is not disposable is refused while backups are not set up" 'notes: keeps data in /data and backups are not ready: the instance has no backup/recipients.txt'
restore
sed -i 's/256m/4g/' "$AI/apps/notes/app.conf"
breaks "apps that ask for more memory than the budget are refused" 'three quarters'
restore
mv "$AI/caddy/sites/notes.caddy" "$T/notes.caddy.keep"
breaks "an app with no site file is refused" 'needs a site file'
mv "$T/notes.caddy.keep" "$AI/caddy/sites/notes.caddy"
printf 'HOSTIT_APP_EGRESS="yes"\n' >>"$AI/apps/walk/app.conf"
breaks "a public app may not have a way out" 'public app may not have a way out'
sed -i '$d' "$AI/apps/walk/app.conf"
printf 'HOSTIT_APP_DATA="/data"\nHOSTIT_APP_DATA_DISPOSABLE="yes"\n' >>"$AI/apps/walk/app.conf"
breaks "a public app may not have a data folder" 'public app may not have a data folder'
sed -i '$d' "$AI/apps/walk/app.conf"
sed -i '$d' "$AI/apps/walk/app.conf"
printf 'A=b\n' >"$AI/apps/walk/env"
breaks "a public app may not have an env file" 'public app may not have an env file'
rm "$AI/apps/walk/env"
printf 'walk/x.age 10102:10102 0400\n' >>"$AI/secrets/manifest.conf"
breaks "a public app may not have secrets" 'public app may not have secrets'
sed -i '$d' "$AI/secrets/manifest.conf"
printf 'HOSTIT_APP_PUBLIC_PATH="/walk"\n' >>"$AI/apps/cache/app.conf"
breaks "two apps may not share a public path" 'public path /walk is already used by'
sed -i '$d' "$AI/apps/cache/app.conf"
printf 'notes/other.age 10999:10999 0400\n' >>"$AI/secrets/manifest.conf"
breaks "a secret given to the wrong user is refused" 'gives one of its secrets to 10999:10999'
sed -i '$d' "$AI/secrets/manifest.conf"
mv "$AI/secrets/notes/api-key.age" "$T/api-key.keep"
breaks "a secret the manifest lists but the folder lacks is refused" 'lists notes/api-key.age, which is not in the secrets folder'
mv "$T/api-key.keep" "$AI/secrets/notes/api-key.age"
mkdir -p "$AI/apps/Bad_Name"
breaks "a folder that is not a usable app name is refused" 'not a usable app name'
rmdir "$AI/apps/Bad_Name"
mkdir -p "$T/data/cache"
breaks "a data folder owned by someone else is refused" 'its data folder belongs to'
rmdir "$T/data/cache"

# A public app at a name of its own: the same rules as a public path, and a
# route that throws the identity header away.
cp "$AI/apps/walk/app.conf" "$T/walk.keep"
mv "$AI/caddy/sites/walk.public" "$T/walk.public.keep"
walk_named() { # [extra lines]: walk as a public app at its own name
	app_conf walk 10102 'HOSTIT_APP_PUBLIC_NAME="yes"' 'HOSTIT_APP_TMPFS="/data /config"' "$@"
}
walk_named
printf 'import hostit_open walk 8080\n' >"$AI/caddy/sites/walk.caddy"
expect_ok "a public app at a name of its own passes the plan" plan
app_parse "$AI/apps/walk/app.conf" >/dev/null && app_defaults
expect_ok "it counts as public" app_is_public
expect_eq "and is asked for its health by its own name" "$(app_host walk)" "walk.example.test"
app_parse "$AI/apps/notes/app.conf" >/dev/null && app_defaults
expect_fail "an app that says nothing is not public" app_is_public
app_reset
walk_named 'HOSTIT_APP_EGRESS="yes"'
breaks "a public app at its own name may not have a way out" 'walk: a public app may not have a way out'
walk_named 'HOSTIT_APP_DATA="/data"' 'HOSTIT_APP_DATA_DISPOSABLE="yes"'
breaks "nor a data folder" 'walk: a public app may not have a data folder'
walk_named
printf 'A=b\n' >"$AI/apps/walk/env"
breaks "nor an env file" 'walk: a public app may not have an env file'
rm "$AI/apps/walk/env"
printf 'walk/x.age 10102:10102 0400\n' >>"$AI/secrets/manifest.conf"
breaks "nor secrets" 'walk: a public app may not have secrets'
sed -i '$d' "$AI/secrets/manifest.conf"
walk_named 'HOSTIT_APP_PUBLIC_PATH="/walk"'
breaks "an app cannot be public both ways" 'set HOSTIT_APP_PUBLIC_PATH or HOSTIT_APP_PUBLIC_NAME, not both'
app_conf walk 10102 'HOSTIT_APP_PUBLIC_NAME="maybe"' 'HOSTIT_APP_TMPFS="/data /config"'
breaks "HOSTIT_APP_PUBLIC_NAME takes only yes or no" 'HOSTIT_APP_PUBLIC_NAME must be yes or no'
walk_named
printf 'import hostit_app walk 8080\n' >"$AI/caddy/sites/walk.caddy"
breaks "a public app whose route is the one for apps behind the login is refused" "walk: a public app's site file must use the public route"
breaks "and the message names the route that is wrong" 'may not use hostit_app'
printf 'import hostit_open walk 8080\nreverse_proxy walk:8080\n' >"$AI/caddy/sites/walk.caddy"
breaks "so is one with a route of its own beside the public one" 'may not have a reverse_proxy line of its own'
printf 'import hostit_open walk 8080\n' >"$AI/caddy/sites/walk.caddy"
printf 'import hostit_open notes 8080\n' >"$AI/caddy/sites/notes.caddy"
breaks "the public route on an app that app.conf keeps behind the login is refused" 'notes: its site file uses hostit_open'
printf 'x\n' >"$AI/caddy/sites/notes.caddy"
mv "$AI/caddy/sites/walk.caddy" "$AI/caddy/sites/walk.public"
breaks "a public app at its own name needs a site file, not a path file" 'walk: needs a site file at caddy/sites/walk.caddy'
rm "$AI/caddy/sites/walk.public"
mv "$T/walk.public.keep" "$AI/caddy/sites/walk.public"
cp "$T/walk.keep" "$AI/apps/walk/app.conf"
expect_ok "after putting everything back, the plan passes again" plan

# The rendered Compose files.
render() { # NAME
	app_parse "$AI/apps/$1/app.conf" >/dev/null && app_defaults && app_render "$AI" "$1"
}
render notes >"$T/notes.yaml"
render walk >"$T/walk.yaml"
render cache >"$T/cache.yaml"
has() { # NAME FILE TEXT
	if grep -qF -- "$3" "$2"; then ok "$1"; else bad "$1"; fi
}
hasnt() {
	if grep -qF -- "$3" "$2"; then bad "$1"; else ok "$1"; fi
}
has "a rendered app is read-only" "$T/notes.yaml" 'read_only: true'
has "a rendered app drops every capability" "$T/notes.yaml" '- ALL'
has "a rendered app gets a small first process that passes signals on" "$T/notes.yaml" 'init: true'
has "a rendered app runs as its own user" "$T/notes.yaml" 'user: "10101:10101"'
has "a rendered app has a memory limit" "$T/notes.yaml" 'mem_limit: 256m'
has "a rendered app is pinned by digest" "$T/notes.yaml" "@$DIGEST"
hasnt "a rendered app publishes no port" "$T/notes.yaml" 'ports:'
has "an app with egress joins its second network" "$T/notes.yaml" 'name: hostit-app-notes-out'
hasnt "an app without egress has no second network" "$T/cache.yaml" '-out'
has "an app with secrets gets them read-only" "$T/notes.yaml" "/notes:/run/secrets:ro"
hasnt "an app without secrets mounts none" "$T/cache.yaml" '/run/secrets'
has "an app with data gets its own folder" "$T/cache.yaml" "$T/data/cache:/data"
has "temporary folders belong to the app's user" "$T/walk.yaml" '/config:uid=10102,gid=10102'
has "the app's name is written as text, so a name like null stays a name" "$T/notes.yaml" '- "notes"'
if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
	for a in notes walk cache; do
		expect_ok "docker compose accepts the rendered file for $a" docker compose --file "$T/$a.yaml" config --quiet
	done
fi
HOSTIT_DOMAIN="example.test"
app_parse "$AI/apps/notes/app.conf" >/dev/null && app_defaults
expect_eq "an app is asked for its health by its own name" "$(app_host notes)" "notes.example.test"
app_parse "$AI/apps/walk/app.conf" >/dev/null && app_defaults
expect_eq "a public app is asked by the bare domain" "$(app_host walk)" "example.test"
app_reset
expect_eq "with no apps, the Caddy override is empty" "$(edge_override | tail -n 1)" "services: {}"
edge_override notes cache >"$T/edge.apps.yaml"
has "the Caddy override joins each app network" "$T/edge.apps.yaml" 'hostit-app-cache: {}'

# ---- the outside check for who sees which app -----------------------------
# Check 48 with a stand-in for curl that answers from a table: one line per
# URL with the status and where it redirects to.
LI="$T/logininst"
mkdir -p "$LI/apps/notes" "$LI/apps/walk" "$LI/apps/demo" "$T/cbin"
printf 'HOSTIT_APP_HEALTH="/healthz"\n' >"$LI/apps/notes/app.conf"
printf 'HOSTIT_APP_HEALTH="/healthz"\nHOSTIT_APP_PUBLIC_NAME="yes"\n' >"$LI/apps/walk/app.conf"
printf 'HOSTIT_APP_HEALTH="/"\nHOSTIT_APP_PUBLIC_PATH="/demo"\n' >"$LI/apps/demo/app.conf"
cat >"$T/cbin/curl" <<'CURL'
#!/usr/bin/env bash
url="${!#}"
while read -r u code dest; do
	if [ "$u" = "$url" ]; then
		printf '%s %s' "$code" "$dest"
		exit 0
	fi
done <"$CURL_TABLE"
printf '000 '
exit 6
CURL
chmod +x "$T/cbin/curl"
LOGIN="https://team.cloudflareaccess.com/cdn-cgi/access/login/x"
check48() { # prints the one line the check ends with
	(
		SCRIPT_DIR="$ROOT/verify"
		HOSTIT_INSTANCE_DIR="$LI"
		HOSTIT_DOMAIN="example.test"
		PATH="$T/cbin:$PATH"
		export CURL_TABLE="$T/curl.table"
		# shellcheck source=../verify/lib.sh
		. "$ROOT/verify/lib.sh"
		# shellcheck source=../verify/checks/outside/48-app-logins.sh
		. "$ROOT/verify/checks/outside/48-app-logins.sh"
		PROBLEMS=""
		run_check
	) 2>&1 | tail -n 1
}
c48() { # NAME PATTERN
	local out
	out="$(check48)"
	if grep -Eq -- "$2" <<<"$out"; then ok "$1"; else bad "$1 (got: $out)"; fi
}
table() { # NOTES WALK DEMO: what each app's address answers, as "CODE [DEST]"
	printf 'https://notes.example.test/ %s\nhttps://walk.example.test/healthz %s\nhttps://example.test/demo/ %s\n' "$1" "$2" "$3" >"$T/curl.table"
}
table "302 $LOGIN" 200 200
c48 "the login check passes when public apps answer and the rest ask for the login" '^PASS.3 app\(s\): 2 public and open to everyone, 1 behind the Access login$'
table 200 200 200
c48 "an app that answers with no login and is not marked public fails it" '^FAIL.*notes is PUBLIC and its app.conf does not say so'
table "302 $LOGIN" "302 $LOGIN" 200
c48 "a public app at its own name that still asks for the login fails it" '^FAIL.*walk is marked public but https://walk.example.test/healthz asks for the login'
table "302 $LOGIN" 200 "302 $LOGIN"
c48 "so does a public path that asks for the login" '^FAIL.*demo is marked public but https://example.test/demo/ asks for the login'
table "302 $LOGIN" 404 200
c48 "a public app that does not answer 200 fails it" '^FAIL.*walk is marked public but .* answered HTTP 404'
table "302 https://elsewhere.example/" 200 200
c48 "an app that redirects somewhere other than the login fails it" '^FAIL.*redirects somewhere other than the Access login'
table 403 200 200
c48 "an app that answers anything else with no session fails it" '^FAIL.*answered HTTP 403 with no session'
printf 'https://walk.example.test/healthz 200\nhttps://example.test/demo/ 200\n' >"$T/curl.table"
c48 "an app that does not answer fails it" '^FAIL.*https://notes.example.test/ did not answer'
table "302 $LOGIN" 200 200
printf 'HOSTIT_APP_NO_SUCH="x"\n' >>"$LI/apps/notes/app.conf"
c48 "an app.conf that does not load fails it" '^FAIL.*notes: app.conf does not load'
rm -r "$LI/apps/notes" "$LI/apps/walk" "$LI/apps/demo"
c48 "with no apps the login check is skipped" '^SKIP.*the instance has no apps'

# ---- home commands --------------------------------------------------------
HI="$T/homeinst"
mkdir -p "$HI/caddy/sites"
cp "$T/good.conf" "$HI/instance.conf"
cp "$ROOT/instance.example/caddy/sites/site.caddy" "$HI/caddy/sites/site.caddy"
expect_ok "new-app writes the files for an app" "$ROOT/home/new-app.sh" --instance "$HI" --image ghcr.io/example/notes --source example/notes notes
expect_ok "new-app writes the files for a public static app" "$ROOT/home/new-app.sh" --instance "$HI" --image ghcr.io/example/walk --source example/walk --public /walk walk
# In a folder of its own, so the apps above keep their user IDs.
HI2="$T/homeinst2"
mkdir -p "$HI2/caddy/sites"
cp "$T/good.conf" "$HI2/instance.conf"
"$ROOT/home/new-app.sh" --instance "$HI2" --image ghcr.io/example/aim --source example/aim --public-name aim >"$T/new-app-open.out" 2>&1 &&
	ok "new-app writes the files for a public app at its own name" || bad "new-app writes the files for a public app at its own name"
has "its app.conf says it is public at its own name" "$HI2/apps/aim/app.conf" 'HOSTIT_APP_PUBLIC_NAME="yes"'
hasnt "and has no place for data" "$HI2/apps/aim/app.conf" 'HOSTIT_APP_DATA'
hasnt "or for a way out" "$HI2/apps/aim/app.conf" 'HOSTIT_APP_EGRESS'
has "its site file uses the public route" "$HI2/caddy/sites/aim.caddy" 'import hostit_open aim 8080'
has "new-app says the login is still on until Cloudflare is told" "$T/new-app-open.out" 'stays behind the login until Cloudflare is told otherwise'
expect_fail "new-app refuses a public path and a public name together" "$ROOT/home/new-app.sh" --instance "$HI2" --image ghcr.io/example/both --public /both --public-name both
expect_fail "new-app refuses to overwrite an app" "$ROOT/home/new-app.sh" --instance "$HI" --image ghcr.io/example/notes notes
expect_fail "new-app refuses a reserved name" "$ROOT/home/new-app.sh" --instance "$HI" --image ghcr.io/example/caddy caddy
printf 'left over\n' >"$HI/caddy/sites/chess.caddy"
expect_fail "new-app refuses to overwrite a site file" "$ROOT/home/new-app.sh" --instance "$HI" --image ghcr.io/example/chess chess
has "and leaves that file alone" "$HI/caddy/sites/chess.caddy" 'left over'
rm "$HI/caddy/sites/chess.caddy"
"$ROOT/home/new-app.sh" --instance "$HI" chess --image >"$T/new-app-novalue.out" 2>&1 || true
has "new-app says so when an option has no value" "$T/new-app-novalue.out" '--image needs a value'
has "the second app gets the next user ID" "$HI/apps/walk/app.conf" 'HOSTIT_APP_USER="10102:10102"'
has "an app's site file uses the shared snippet" "$HI/caddy/sites/notes.caddy" 'import hostit_app notes 8080'
has "a public app's file uses the public snippet" "$HI/caddy/sites/walk.public" 'import hostit_public walk 8080 /walk'
AI_KEEP="$AI"
AI="$HI"
breaks "a fresh app is refused until its image is pinned" 'HOSTIT_APP_IMAGE'

# Stand-ins for docker and gh, so pin.sh can be tested with no registry.
mkdir -p "$T/bin"
cat >"$T/bin/docker" <<STUB
#!/usr/bin/env bash
case "\$*" in
*"imagetools inspect ghcr.io/example/"*":1.0.0"*)
	# The plain listing, as every version of the tool prints it.
	printf 'Name:      %s\nMediaType: application/vnd.oci.image.index.v1+json\nDigest:    %s\n\nManifests:\n  Name:      x@sha256:%s\n' "\$4" "$DIGEST" "$(printf 'b%.0s' $(seq 1 64))"
	;;
*) exit 1 ;;
esac
STUB
cat >"$T/bin/gh" <<STUB
#!/usr/bin/env bash
# Succeeds only for the expected repo, signer and tag, like a real record would,
# and prints what the jq filter would: the source commit and the workflow's
# commit from the certificate, one line per record.
case "\$*" in
*"--repo example/notes --signer-repo example/hostit --source-ref refs/tags/1.0.0 "*) cat "$T/gh-records" ;;
*"--repo example/walk --signer-repo example/hostit --source-ref refs/tags/1.0.0 "*) cat "$T/gh-records" ;;
*) echo "no attestations found" >&2; exit 1 ;;
esac
STUB
chmod +x "$T/bin/docker" "$T/bin/gh"

# One repo stands in for both the app's source and the hostit clone. It has
# two signed commits, the first of them tagged 1.0.0, and one unsigned commit.
S="$T/source"
git init -q -b main "$S"
echo one >"$S/f"
git -C "$S" add f
# shellcheck disable=SC2086
git -C "$S" $G -c user.signingkey="$T/signer.pub" commit -q -S -m signed
signed_commit="$(git -C "$S" rev-parse HEAD)"
git -C "$S" tag 1.0.0
echo later >>"$S/f"
# shellcheck disable=SC2086
git -C "$S" $G -c user.signingkey="$T/signer.pub" commit -q -S -am later
later_commit="$(git -C "$S" rev-parse HEAD)"
echo two >>"$S/f"
# shellcheck disable=SC2086
git -C "$S" $G commit -q -am unsigned
unsigned_commit="$(git -C "$S" rev-parse HEAD)"
pin() { PATH="$T/bin:$PATH" HOSTIT_PIN_PRODUCT_DIR="$S" "$ROOT/home/pin.sh" --instance "$HI" "$@"; }
pinned() { grep -qF ":1.0.0@$DIGEST" "$HI/apps/$1/app.conf"; }

printf '%s %s\n' "$unsigned_commit" "$signed_commit" >"$T/gh-records"
expect_fail "pin refuses a source commit the owner did not sign" pin --source-dir "$S" notes 1.0.0
expect_fail "a refused pin leaves app.conf alone" pinned notes
printf '%s %s\n' "$signed_commit" "$unsigned_commit" >"$T/gh-records"
expect_fail "pin refuses an image built by a workflow commit the owner did not sign" pin --source-dir "$S" notes 1.0.0
printf '%s %s\n' "$signed_commit" "$(printf 'c%.0s' $(seq 1 40))" >"$T/gh-records"
expect_fail "pin refuses a workflow commit the hostit clone does not have" pin --source-dir "$S" notes 1.0.0
printf '%s %s\n%s %s\n' "$signed_commit" "$signed_commit" "$unsigned_commit" "$signed_commit" >"$T/gh-records"
expect_fail "pin refuses an image with records from two different runs" pin --source-dir "$S" notes 1.0.0
printf '%s %s\n' "$later_commit" "$signed_commit" >"$T/gh-records"
expect_fail "pin refuses a signed commit that is not the one the owner's tag points at" pin --source-dir "$S" notes 1.0.0
printf ' \n' >"$T/gh-records"
expect_fail "pin refuses a record that names no commits" pin --source-dir "$S" notes 1.0.0
printf '%s %s\n' "$signed_commit" "$signed_commit" >"$T/gh-records"
expect_fail "pin wants the source clone unless told otherwise" pin notes 1.0.0
expect_fail "after all those refusals app.conf is still unpinned" pinned notes
expect_ok "pin accepts an image built from a signed commit by a signed workflow" pin --source-dir "$S" notes 1.0.0
has "pin writes the tag and the digest" "$HI/apps/notes/app.conf" "HOSTIT_APP_IMAGE=\"ghcr.io/example/notes:1.0.0@$DIGEST\""
expect_fail "pin refuses a tag the registry does not have" pin --source-dir "$S" notes 9.9.9
sed -i 's#^HOSTIT_APP_SOURCE=.*#HOSTIT_APP_SOURCE="stranger/notes"#' "$HI/apps/walk/app.conf"
expect_fail "pin refuses an image with no record from the named repo" pin --source-dir "$S" walk 1.0.0
expect_fail "that refusal leaves app.conf alone too" pinned walk
sed -i 's#^HOSTIT_APP_SOURCE=.*#HOSTIT_APP_SOURCE="example/walk"#' "$HI/apps/walk/app.conf"
printf '%s %s\n' "$unsigned_commit" "$signed_commit" >"$T/gh-records"
expect_ok "pin --no-source-check skips only the source signature" pin --no-source-check walk 1.0.0
sed -i 's#^HOSTIT_APP_IMAGE=.*#HOSTIT_APP_IMAGE="ghcr.io/example/walk"#' "$HI/apps/walk/app.conf"
expect_ok "pin --no-provenance pins without a record" pin --no-provenance walk 1.0.0
expect_ok "once pinned, the new apps pass the plan" plan
AI="$AI_KEEP"

# ---- backups ---------------------------------------------------------------
# shellcheck source=../stacks/backup/lib.sh
. "$ROOT/stacks/backup/lib.sh"
BK="$HOSTIT_STATE_DIR/backup"
ago() { date -u -d "$1 ago" +%Y%m%dT%H%M%SZ; }
names() { find "$1" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort | tr '\n' ' '; }
count() { find "$1" -mindepth 1 -maxdepth 1 | wc -l; }
says() { # NAME PATTERN TEXT
	if grep -Eq -- "$2" <<<"$3"; then ok "$1"; else bad "$1 (got: $3)"; fi
}

# Names. Everything that becomes a path is matched against these first.
expect_fail "app name rejects anything that starts with hostit" valid_app_name hostitbox
expect_ok "app name still accepts host" valid_app_name host
expect_ok "a set name is a UTC second" valid_backup_set 20261206T080003Z
expect_fail "a set name with a colon is rejected" valid_backup_set 2026-12-06T08:00:03Z
expect_fail "a set name that is a path is rejected" valid_backup_set ../20261206T080003Z
expect_fail "a set name with more after it is rejected" valid_backup_set "20261206T080003Z x"
# The home scripts also want the digits to be a real second: a made-up day or
# month would count as one more day or month in the vault.
expect_ok "a set name that is a real second passes the date test" valid_backup_time 20261130T080003Z
expect_ok "so does the 29th of February in a leap year" valid_backup_time 20280229T235959Z
for s in 20261131T000000Z 20261199T000000Z 20261301T000000Z 20260229T000000Z 20260000T000000Z 20261130T240000Z 20261130T235960Z; do
	expect_fail "a set name that is no real date fails it: $s" valid_backup_time "$s"
done
expect_fail "and so does a name that is not a set name at all" valid_backup_time 2026-11-30
expect_ok "a set file is an app name plus .tar.gz.age" valid_backup_file notes.tar.gz.age
expect_ok "the canary is a set file" valid_backup_file hostit-canary.tar.gz.age
expect_fail "a set file that climbs out is rejected" valid_backup_file ../notes.tar.gz.age
expect_fail "a set file with a Windows stream name is rejected" valid_backup_file notes.tar.gz.age:x
expect_fail "a set file with capitals is rejected" valid_backup_file Notes.tar.gz.age
expect_fail "a set file with no name is rejected" valid_backup_file .tar.gz.age
expect_fail "a set file with another ending is rejected" valid_backup_file notes.tar.gz

# The manifest: written last, read strictly.
SET1=20200304T080000Z
mkdir -p "$T/set/$SET1"
printf 'canary bytes' >"$T/set/$SET1/hostit-canary.tar.gz.age"
head -c 3000 /dev/urandom >"$T/set/$SET1/notes.tar.gz.age"
backup_manifest_write "$T/set/$SET1" "$SET1" wiki
M="$T/set/$SET1/manifest"
expect_eq "a manifest ends with the word end" "$(tail -n 1 "$M")" "end"
expect_eq "a manifest names its set" "$(sed -n 2p "$M")" "set $SET1"
[ ! -e "$M.part" ] && ok "a manifest is written by rename" || bad "a manifest is written by rename"
expect_ok "a written manifest reads back" backup_manifest_check "$M" "$SET1"
backup_manifest_check "$M" "$SET1"
expect_eq "it lists every file" "${MANIFEST_FILES[*]}" "hostit-canary.tar.gz.age notes.tar.gz.age"
expect_eq "with its size" "${MANIFEST_SIZES[1]}" "3000"
expect_eq "and its hash" "${MANIFEST_SUMS[1]}" "$(sha256sum <"$T/set/$SET1/notes.tar.gz.age" | cut -d' ' -f1)"
expect_eq "it adds the sizes up" "$MANIFEST_BYTES" "3012"
expect_eq "it names the app that was missed" "${MANIFEST_MISSED[*]}" "wiki"
expect_ok "a set with its manifest and files is complete" backup_set_complete "$T/set/$SET1"
manifest_error() { # FILE SET: prints why a manifest is refused
	backup_manifest_check "$1" "$2" && return 0
	printf '%s' "$MANIFEST_ERROR"
	return 1
}
manifest_refused() { # NAME PATTERN: the manifest in $T/m must be refused for that reason
	local out
	if out="$(manifest_error "$T/m" "$SET1")"; then
		bad "$1 (accepted)"
	else
		says "$1" "$2" "$out"
	fi
}
HASH="$(printf 'a%.0s' $(seq 1 64))"
sed 's/$/\r/' "$M" >"$T/m"
expect_ok "a manifest with Windows line ends reads the same" backup_manifest_check "$T/m" "$SET1"
cp "$M" "$T/m"
expect_fail "a manifest is refused for any set but its own" backup_manifest_check "$T/m" 20200305T080000Z
sed '$d' "$M" >"$T/m"
manifest_refused "a manifest with no end is not complete" 'does not end'
{ cat "$M" && printf 'file late.tar.gz.age 1 %s\n' "$HASH"; } >"$T/m"
manifest_refused "nothing may follow the end" 'after the end'
sed "3p" "$M" >"$T/m"
manifest_refused "a file may be listed once" 'second time'
sed "s|^file notes\.tar\.gz\.age|file ../notes.tar.gz.age|" "$M" >"$T/m"
manifest_refused "a file name that climbs out is refused" 'not a backup file'
sed "s|^file notes\.tar\.gz\.age 3000|file notes.tar.gz.age 03000|" "$M" >"$T/m"
manifest_refused "a size must be a plain number" 'not a line a manifest can hold'
sed "s|^file notes\.tar\.gz\.age 3000|file notes.tar.gz.age 9999999999999|" "$M" >"$T/m"
manifest_refused "a size beyond the limit is refused" 'beyond the limit'
sed "s|^\(file notes\.tar\.gz\.age 3000 \).*|\1abc|" "$M" >"$T/m"
manifest_refused "a hash must be 64 hex characters" 'not a line a manifest can hold'
grep -v 'hostit-canary' "$M" >"$T/m"
manifest_refused "a manifest must list the canary" 'canary'
sed '3i rm -rf /' "$M" >"$T/m"
manifest_refused "any other line is refused" 'line 3 is not a line a manifest can hold'
{ sed '$d' "$M" && for i in $(seq 1 900); do printf 'missed app%s\n' "$i"; done && printf 'end\n'; } >"$T/m"
expect_ok "a long but honest manifest still reads" backup_manifest_check "$T/m" "$SET1"
{ sed '$d' "$M" && for i in $(seq 1 9000); do printf 'missed app%s\n' "$i"; done && printf 'end\n'; } >"$T/m"
manifest_refused "a manifest longer than 64 KiB is not read" 'longer than a manifest can be'
printf 'x' >>"$T/set/$SET1/notes.tar.gz.age"
expect_fail "a set whose file has the wrong size is not complete" backup_set_complete "$T/set/$SET1"
rm "$T/set/$SET1/notes.tar.gz.age"
expect_fail "a set with a file missing is not complete" backup_set_complete "$T/set/$SET1"

# The archive check a restore makes before it unpacks anything.
A="$T/arch"
mkdir -p "$A/good/notes/sub" "$A/top" "$A/fifo/notes" "$A/dots/notes" "$A/dots/evil" "$A/out/notes" "$A/out/other" "$A/hl/notes" "$A/hl/other"
printf 'hello\n' >"$A/good/notes/a..b"
printf 'hello\n' >"$A/good/notes/x...y"
printf 'hello\n' >"$A/good/notes/Wait... what.md"
printf 'hello\n' >"$A/good/notes/arrow -> name"
ln -s ../elsewhere "$A/good/notes/sub/link"
ln "$A/good/notes/a..b" "$A/good/notes/sub/hard"
truncate -s 1M "$A/good/notes/sparse"
tar --numeric-owner --sparse -C "$A/good" -czf "$A/good.tgz" notes
archive_error() { # FILE: prints why an archive of notes is refused
	backup_archive_check "$1" notes && return 0
	printf '%s' "$ARCHIVE_ERROR"
	return 1
}
archive_refused() { # NAME FILE PATTERN
	local out
	if out="$(archive_error "$2")"; then
		bad "$1 (accepted)"
	else
		says "$1" "$3" "$out"
	fi
}
expect_ok "an archive of the app's folder passes, with names like a..b and x...y" backup_archive_check "$A/good.tgz" notes
backup_archive_check "$A/good.tgz" notes
expect_eq "its entries are counted" "$ARCHIVE_ENTRIES" "9"
expect_eq "and its unpacked size added up" "$ARCHIVE_BYTES" "$((1048576 + 24))"
expect_fail "an archive of one app is refused for another" backup_archive_check "$A/good.tgz" wiki
ln -s /etc "$A/top/notes"
tar -C "$A/top" -czf "$A/top.tgz" notes
archive_refused "a link as the top entry is refused" "$A/top.tgz" 'top entry notes is not a folder'
mkfifo "$A/fifo/notes/pipe"
tar -C "$A/fifo" -czf "$A/fifo.tgz" notes
expect_ok "an archive that holds a named pipe passes: the nightly copy stores a pipe as it finds it" backup_archive_check "$A/fifo.tgz" notes
if [ "$(id -u)" -eq 0 ] && mkdir -p "$A/dev/notes" && mknod "$A/dev/notes/null" c 1 3 2>/dev/null; then
	tar -C "$A/dev" -czf "$A/dev.tgz" notes
	archive_refused "a device node is refused" "$A/dev.tgz" 'not a file, a folder, a link or a pipe'
else
	printf 'skip  the device node archive needs root\n'
fi
printf 'x\n' >"$A/dots/evil/f"
tar -C "$A/dots" -P -czf "$A/dots.tgz" notes notes/../evil/f 2>/dev/null
archive_refused "a path part that is .. is refused" "$A/dots.tgz" 'outside notes/ or has a \.\.'
printf 'x\n' >"$A/out/other/f"
tar -C "$A/out" -czf "$A/out.tgz" notes other/f
archive_refused "an entry outside the app's folder is refused" "$A/out.tgz" 'entry 2 is outside notes/'
printf 'x\n' >"$A/hl/other/b"
ln "$A/hl/other/b" "$A/hl/notes/a"
tar -C "$A/hl" --transform='flags=r;s|^other/|notes/|' -czf "$A/hl.tgz" other/b notes/a
archive_refused "a hard link to something outside is refused" "$A/hl.tgz" 'hard link to something outside'
head -c 100 "$A/good.tgz" >"$A/cut.tgz"
archive_refused "an archive that is cut short is refused" "$A/cut.tgz" 'cut short'
printf 'not an archive\n' >"$A/junk.tgz"
archive_refused "a file that is no archive is refused" "$A/junk.tgz" 'not a gzip-compressed tar archive'

# Ages come from set names, compared as text.
expect_ok "a set from 31 hours ago is older than 30 hours" backup_older_than "$(ago '31 hours')" 30
expect_fail "a set from 29 hours ago is not" backup_older_than "$(ago '29 hours')" 30
expect_eq "the age of a set is read from its name" "$(backup_age_hours "$(ago '5 hours')")" "5"
expect_fail "a name that is not a set has no age" backup_age_hours 2026-12-06
expect_eq "a set name is shown as a date" "$(backup_set_date 20261206T080003Z)" "2026-12-06 08:00:03 UTC"

# Retention in the vault, from names alone.
KEEP_IN="20200110T080000Z 20200215T080000Z 20200228T080000Z 20200301T080000Z 20200302T010000Z 20200302T080000Z 20200303T080000Z 20200304T080000Z"
keep_list() { # DAYS MONTHS: the sets kept, oldest first, on one line
	# shellcheck disable=SC2086
	printf '%s\n' $KEEP_IN not-a-set | backup_keep_list "$1" "$2" | sort | tr '\n' ' '
}
expect_eq "retention keeps every set of the newest days, a day's older sets too" "$(keep_list 3 0)" "20200302T010000Z 20200302T080000Z 20200303T080000Z 20200304T080000Z "
expect_eq "and the newest set of each of the newest months" "$(keep_list 1 3)" "20200110T080000Z 20200228T080000Z 20200304T080000Z "
expect_eq "with fewer days than asked, everything stays" "$(keep_list 30 12 | wc -w)" "8"
expect_eq "with exactly the days asked, everything stays as well" "$(keep_list 7 0 | wc -w)" "8"
expect_eq "a later set on the newest day never costs the earlier one" "$(printf '%s\n' 20200303T080000Z 20200304T080000Z 20200304T193000Z | backup_keep_list 1 0 | sort | tr '\n' ' ')" "20200304T080000Z 20200304T193000Z "
# Thirty days of sets and one more set on the last of them, as after a rebuild
# on the day of the loss.
KEEP_MONTH="$(for d in $(seq -w 1 30); do printf '202006%sT080000Z\n' "$d"; done)"
expect_eq "nor does one on the last of thirty full days" "$(printf '%s\n' "$KEEP_MONTH" 20200630T193000Z | backup_keep_list 30 12 | wc -l)" "31"
expect_eq "a set on a new day pushes out the oldest day, and only that" "$(printf '%s\n' "$KEEP_MONTH" 20200630T193000Z 20200701T080000Z | backup_keep_list 30 0 | sort | head -n 1)" "20200602T080000Z"
expect_eq "no sets, nothing to keep" "$(echo not-a-set | backup_keep_list 30 12 | wc -l)" "0"

# Server state: folders, sets, pruning, markers. A stand-in docker keeps each
# container's state in a file.
backup_dirs
expect_eq "the backup state folder is for root alone" "$(stat -c '%a' "$BK")" "700"
state_set() { # SET [NAME...]: a complete set in the state folder
	local s="$1" n
	shift
	mkdir -p "$BK/sets/$s"
	printf 'canary' >"$BK/sets/$s/hostit-canary.tar.gz.age"
	for n in "$@"; do
		printf 'data of %s' "$n" >"$BK/sets/$s/$n.tar.gz.age"
	done
	backup_manifest_write "$BK/sets/$s" "$s"
}
for d in 1 2 3 4 5 6; do
	state_set "2020030${d}T080000Z" notes
done
mkdir -p "$BK/sets/20200307T080000Z" "$BK/sets/a-folder-of-mine"
printf 'half' >"$BK/sets/20200307T080000Z/notes.tar.gz.age.part"
expect_eq "only complete sets are listed, oldest first" "$(backup_sets "$BK/sets" | tr '\n' ' ')" "20200301T080000Z 20200302T080000Z 20200303T080000Z 20200304T080000Z 20200305T080000Z 20200306T080000Z "
printf '%s plain\n' "$(backup_now)" >"$BK/acked/20200301T080000Z"
printf '%s opened\n' "$(backup_now)" >"$BK/acked/20200302T080000Z"
printf '%s plain\n' "$(backup_now)" >"$BK/acked/20200305T080000Z"
backup_prune 4 >/dev/null
expect_eq "pruning keeps the newest sets" "$(backup_sets "$BK/sets" | tr '\n' ' ')" "20200303T080000Z 20200304T080000Z 20200305T080000Z 20200306T080000Z "
[ -d "$BK/sets/a-folder-of-mine" ] && ok "pruning leaves other folders alone" || bad "pruning leaves other folders alone"
expect_eq "ack markers go with their sets, but the newest opened one stays" "$(names "$BK/acked")" "20200302T080000Z 20200305T080000Z "
backup_prune 1 >/dev/null
expect_eq "the newest set is never pruned" "$(backup_sets "$BK/sets" | tr '\n' ' ')" "20200306T080000Z "
expect_eq "and the newest marker of each kind is kept" "$(names "$BK/acked")" "20200302T080000Z 20200305T080000Z "

backup_since_keep notes wiki
SINCE_NOTES="$(cat "$BK/since/notes")"
expect_ok "a since marker holds the moment it was made" valid_backup_set "$SINCE_NOTES"
printf '20200101T000000Z\n' >"$BK/since/notes"
backup_since_keep notes
expect_eq "a since marker is written once and then left alone" "$(cat "$BK/since/notes")" "20200101T000000Z"
[ ! -e "$BK/since/wiki" ] && ok "the marker of an app that no longer counts goes" || bad "the marker of an app that no longer counts goes"
backup_since_keep
expect_eq "with no app that counts, no marker is left" "$(count "$BK/since")" "0"

DK="$T/dockerstub"
mkdir -p "$T/bbin" "$DK/state"
cat >"$T/bbin/docker" <<STUB
#!/usr/bin/env bash
# Stand-in for docker: each container's state is a file.
D="$DK"
printf '%s\n' "\$*" >>"\$D/log"
case "\$1" in
info) [ ! -e "\$D/down" ] ;;
inspect)
	n="\${4#hostit-app-}"
	# For a container that is not there, the real one prints an empty line
	# before it fails.
	[ -r "\$D/state/\$n" ] || {
		echo
		exit 1
	}
	cat "\$D/state/\$n"
	;;
stop)
	n="\${4#hostit-app-}"
	[ ! -e "\$D/nostop-\$n" ] || exit 1
	if [ -r "\$D/slowstop-\$n" ]; then
		# A container that takes the seconds in that file to stop. As with the
		# real daemon, the stop goes on when the command that asked for it is
		# gone, and until it is done the container reads as running. The part
		# that goes on shuts out the signals first and only then makes the
		# file that says a stop is on its way, so a test that waits for the
		# file can never signal it too early.
		(
			trap '' INT TERM HUP
			touch "\$D/stopping-\$n"
			sleep "\$(cat "\$D/slowstop-\$n")"
			echo exited >"\$D/state/\$n"
			rm -f "\$D/stopping-\$n"
		) </dev/null >/dev/null 2>&1 9>&- &
		wait "\$!"
		exit 0
	fi
	echo exited >"\$D/state/\$n"
	;;
start)
	# Starting a container that still runs changes nothing and ends well: a
	# stop that is on its way stops it all the same, a moment later.
	n="\${2#hostit-app-}"
	[ -r "\$D/state/\$n" ] || exit 1
	echo running >"\$D/state/\$n"
	;;
restart)
	# A restart waits for a stop that is on its way, then starts for real.
	# It waits 30 seconds at most, so a stop that never ends fails a test
	# and does not hang it.
	n="\${4#hostit-app-}"
	[ -r "\$D/state/\$n" ] || exit 1
	i=0
	while [ -e "\$D/stopping-\$n" ]; do
		i=\$((i + 1))
		[ "\$i" -le 300 ] || exit 1
		sleep 0.1
	done
	echo running >"\$D/state/\$n"
	;;
ps) echo caddy123 ;;
exec) exit 0 ;;
*) exit 1 ;;
esac
STUB
cat >"$T/bbin/systemctl" <<STUB
#!/usr/bin/env bash
# Stand-in for systemctl: the backup timer is on unless a file says otherwise.
case "\$1" in
is-enabled | is-active) [ ! -e "$DK/timer-off" ] ;;
show) echo "soon" ;;
*) exit 0 ;;
esac
STUB
chmod +x "$T/bbin/docker" "$T/bbin/systemctl"
with_stub() { PATH="$T/bbin:$PATH" "$@"; }
settled() { # NAME: waits until a stop the stand-in docker has on its way is done
	local _
	for _ in $(seq 1 100); do
		[ -e "$DK/stopping-$1" ] || return 0
		sleep 0.1
	done
	return 1
}
# Only an app with a data folder is ever stopped, and only one is started.
mkdir -p "$HOSTIT_DATA_ROOT/notes"
echo running >"$DK/state/notes"
expect_ok "a running app is stopped for its copy" with_stub backup_stop_app notes
expect_eq "and the container is then stopped" "$(cat "$DK/state/notes")" "exited"
[ -e "$BK/stopped/notes" ] && ok "a marker says it must be started again" || bad "a marker says it must be started again"
expect_ok "the app is started again" with_stub backup_start_app notes
expect_eq "and runs" "$(cat "$DK/state/notes")" "running"
[ ! -e "$BK/stopped/notes" ] && ok "the marker goes only after the start" || bad "the marker goes only after the start"
echo exited >"$DK/state/cache"
expect_ok "an app that was not running needs no stop" with_stub backup_stop_app cache
[ ! -e "$BK/stopped/cache" ] && ok "and gets no marker, so it is not started later" || bad "and gets no marker, so it is not started later"
touch "$DK/nostop-notes"
expect_fail "an app that will not stop is reported" with_stub backup_stop_app notes
rm "$DK/nostop-notes"
expect_ok "and is brought back, which clears its marker" with_stub backup_start_app notes
# No container is one thing, a Docker that does not answer is another: the app
# may be running then, and its folder must not be copied under it.
expect_ok "an app with no container needs no stop either" with_stub backup_stop_app ghost
touch "$DK/down"
expect_fail "but while Docker does not answer, no container is not taken to mean no app" with_stub backup_stop_app ghost
rm "$DK/down"
[ ! -e "$BK/stopped/ghost" ] && ok "and neither leaves a marker" || bad "and neither leaves a marker"
# Without a marker nothing would start the app again, so no marker, no stop.
mv "$BK/stopped" "$BK/stopped.away"
: >"$DK/log"
expect_fail "an app whose marker cannot be written is not stopped" with_stub backup_stop_app notes
expect_eq "docker was never asked to stop it" "$(grep -c '^stop ' "$DK/log") $(cat "$DK/state/notes")" "0 running"
mv "$BK/stopped.away" "$BK/stopped"
# A stop whose command was cut short goes on in the daemon. Until it is done
# the container reads as running, and "docker start" would do nothing.
echo 2 >"$DK/slowstop-notes"
backup_now >"$BK/stopped/notes"
PATH="$T/bbin:$PATH" timeout -s TERM 0.5 docker stop -t 30 hostit-app-notes
rm "$DK/slowstop-notes"
expect_eq "a stop that was cut short is still on its way, and the container reads as running" "$(cat "$DK/state/notes") $(count "$BK/stopped")" "running 1"
: >"$DK/log"
expect_ok "an app with a stop on its way is started all the same" with_stub backup_start_app notes
settled notes
expect_eq "and runs once that stop has run its course, with its marker gone" "$(cat "$DK/state/notes") $(count "$BK/stopped")" "running 0"
has "because it was restarted, which waits for the stop" "$DK/log" 'restart -t 30 hostit-app-notes'
# What a run that was killed leaves behind: a marker and half a set.
echo exited >"$DK/state/notes"
backup_now >"$BK/stopped/notes"
backup_now >"$BK/stopped/gone"
with_stub backup_recover >"$T/recover.out" 2>&1
expect_eq "recovery starts an app that was left stopped" "$(cat "$DK/state/notes")" "running"
expect_eq "and clears every marker, also of a container that is gone" "$(count "$BK/stopped")" "0"
[ ! -e "$BK/sets/20200307T080000Z" ] && ok "recovery removes a set that never got its manifest" || bad "recovery removes a set that never got its manifest"
[ -d "$BK/sets/20200306T080000Z" ] && [ -d "$BK/sets/a-folder-of-mine" ] && ok "and nothing else" || bad "and nothing else"
# A restore cut short between its two moves leaves no data folder. Docker
# would make an empty one at the start, so such an app is not started.
echo exited >"$DK/state/notes"
backup_now >"$BK/stopped/notes"
mv "$HOSTIT_DATA_ROOT/notes" "$HOSTIT_DATA_ROOT/notes.away"
: >"$DK/log"
with_stub backup_start_app notes
expect_eq "an app whose data folder is missing is not started, with a status of its own" "$?" "3"
with_stub backup_recover >"$T/recover.out" 2>&1
expect_eq "recovery fails for it" "$?" "1"
has "and names the folder that is missing" "$T/recover.out" "its data folder $HOSTIT_DATA_ROOT/notes is missing"
expect_eq "docker was never asked to start it, and it stays marked" "$(grep -cE '^(start|restart) ' "$DK/log") $(count "$BK/stopped")" "0 1"
rm "$BK/stopped/notes"
# The folder goes again: the plan tests below want the app to have none yet.
rmdir "$HOSTIT_DATA_ROOT/notes.away"
HOSTIT_APP_PORT=8080 HOSTIT_APP_HEALTH=/healthz
expect_eq "the shared health wait says healthy when the app answers" "$(with_stub app_wait_healthy notes 1)" "healthy"
app_reset

if command -v flock >/dev/null 2>&1; then
	(
		backup_lock 0 || exit 1
		sleep 2
	) &
	sleep 0.5
	(backup_lock 0) 2>/dev/null && bad "a held lock turns the next one away at once" || ok "a held lock turns the next one away at once"
	(backup_lock 10) 2>/dev/null && ok "a caller that waits gets the lock when it is free" || bad "a caller that waits gets the lock when it is free"
	wait
fi

if command -v age >/dev/null 2>&1; then
	# The gate, both ways. The instance from the app tests gets a recipients
	# file, and notes gets data that matters.
	age-keygen -o "$T/vault.key" 2>/dev/null
	VAULT_PUB="$(age-keygen -y "$T/vault.key")"
	ETC_KEEP="${HOSTIT_ETC:-$T/etc}"
	HOSTIT_ETC="$T/betc"
	mkdir -p "$HOSTIT_ETC" "$AI/backup"
	age-keygen -o "$HOSTIT_ETC/age.key" 2>/dev/null
	rm -rf "$BK/acked" "$BK/sets"
	backup_dirs
	printf 'HOSTIT_APP_DATA="/data"\n' >>"$AI/apps/notes/app.conf"
	gate() { # prints why the gate is shut. True when it is open
		backups_ready "$AI" && return 0
		printf '%s' "$BACKUPS_WHY"
		return 1
	}
	printf '# nobody yet\n\n' >"$AI/backup/recipients.txt"
	expect_fail "a recipients file with no key leaves backups off" backups_configured "$AI"
	expect_eq "and that is not a mistake in the file" "$(backups_configured "$AI" || echo "$BACKUPS_BROKEN")" "0"
	printf '# owner\r\n%s\r\n' "$VAULT_PUB" >"$AI/backup/recipients.txt"
	expect_ok "one age public key configures backups" backups_configured "$AI"
	expect_eq "the keys are read for age without their line ends" "$(backup_recipients "$AI")" "$VAULT_PUB"
	says "configured is not ready: the gate wants a set that reached the vault" 'no backup set has been pulled' "$(gate)"
	breaks "data that is not disposable is refused until a backup was opened" 'notes: keeps data in /data and backups are not ready: no backup set has been pulled .* docs/runbook-backups.md'
	printf '%s plain\n' "$(backup_now)" >"$BK/acked/20200306T080000Z"
	expect_fail "a set the vault holds but never opened does not open the gate" gate
	printf '%s opened\n' "$(backup_now)" >"$BK/acked/20200306T080000Z"
	expect_ok "a set that was opened with a key opens the gate" gate
	expect_ok "and the plan then lets an app keep data" plan
	printf '%s\nssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIexample\n' "$VAULT_PUB" >"$AI/backup/recipients.txt"
	says "a line that is not an age key shuts the gate and names the line" 'recipients.txt line 2 is not an age public key' "$(gate)"
	breaks "and deploy refuses the commit for it" 'backups: backup/recipients.txt line 2'
	printf '%s\n%s\n' "$VAULT_PUB" "$(age-keygen -y "$HOSTIT_ETC/age.key")" >"$AI/backup/recipients.txt"
	says "the server's own key in the list shuts the gate" "line 2 is this server's own key" "$(gate)"
	breaks "and deploy refuses that too" "backups: .* server's own key"
	rm -r "$AI/backup"
	says "with no recipients file the gate is shut" 'no backup/recipients.txt' "$(gate)"
	cp "$T/notes.keep" "$AI/apps/notes/app.conf"
	expect_ok "after putting the app back, the plan passes without backups" plan

	# Check 47, run the way verify runs a check. It wants the state folder
	# owned by root, so it is tested only as root.
	if [ "$(id -u)" -eq 0 ]; then
		BI="$T/binst"
		mkdir -p "$BI/apps/notes" "$BI/apps/cache" "$BI/backup" "$T/data/notes"
		printf 'HOSTIT_APP_DATA="/data"\n' >"$BI/apps/notes/app.conf"
		printf 'HOSTIT_APP_DATA="/data"\nHOSTIT_APP_DATA_DISPOSABLE="yes"\n' >"$BI/apps/cache/app.conf"
		check47() { # prints the one line the check ends with
			(
				SCRIPT_DIR="$ROOT/verify"
				HOSTIT_INSTANCE_DIR="$BI"
				PATH="$T/bbin:$PATH"
				# shellcheck source=../verify/lib.sh
				. "$ROOT/verify/lib.sh"
				# shellcheck source=../verify/checks/server/47-backups.sh
				. "$ROOT/verify/checks/server/47-backups.sh"
				PROBLEMS=""
				run_check
			) 2>&1 | tail -n 1
		}
		c47() { # NAME PATTERN
			says "$1" "$2" "$(check47)"
		}
		fresh47() { # a state the check passes: a set from an hour ago, in the vault and opened
			rm -rf "$BK"
			backup_dirs
			NEW="$(ago '1 hour')"
			state_set "$NEW" notes
			printf '%s opened\n' "$(backup_now)" >"$BK/acked/$NEW"
			printf '%s ok %s\n' "$(backup_now)" "$NEW" >"$BK/last-run"
		}
		fresh47
		printf '# nobody\n' >"$BI/backup/recipients.txt"
		c47 "check 47: data that matters with backups off fails" '^FAIL.*not configured.*notes'
		mv "$BI/apps/notes" "$T/notes-app.keep"
		c47 "check 47: no backups and no data that matters is skipped" '^SKIP'
		mv "$T/notes-app.keep" "$BI/apps/notes"
		printf 'junk\n' >"$BI/backup/recipients.txt"
		c47 "check 47: a recipients file with a bad line fails" '^FAIL.*line 1 is not an age public key'
		printf '%s\n' "$VAULT_PUB" >"$BI/backup/recipients.txt"
		c47 "check 47: a fresh set that the vault holds and opened passes" "^PASS.*$NEW, holds 1 app\\(s\\); the vault holds $NEW, 1 hour"
		touch "$DK/timer-off"
		c47 "check 47: the timer switched off fails" '^FAIL.*timer is not enabled'
		rm "$DK/timer-off"
		backup_now >"$BK/stopped/notes"
		c47 "check 47: an app still marked as stopped fails" '^FAIL.*notes was stopped'
		rm "$BK/stopped/notes"
		chmod 755 "$BK"
		c47 "check 47: a state folder others can read fails" '^FAIL.*not mode 700'
		chmod 700 "$BK"
		printf '%s failed %s missed notes (the copy failed)\n' "$(backup_now)" "$NEW" >"$BK/last-run"
		c47 "check 47: a failed run fails and gives the reason" '^FAIL.*last backup run failed: missed notes \(the copy failed\)'
		fresh47
		rm -rf "$BK/sets/$NEW"
		c47 "check 47: no set yet fails and says what to run" '^FAIL.*no complete backup set yet. Run: sudo hostit backup run'
		fresh47
		rm -rf "$BK/sets/$NEW"
		OLD="$(ago '31 hours')"
		state_set "$OLD" notes
		c47 "check 47: a newest set older than 30 hours fails" "^FAIL.*$OLD, is older than 30 hours"
		fresh47
		rm -rf "$BK/sets/$NEW"
		state_set "$NEW"
		c47 "check 47: an app missing from the newest set fails" '^FAIL.*notes keeps data that matters and is not in the newest'
		ago '10 minutes' >"$BK/since/notes"
		c47 "check 47: an app newer than the newest set is excused" '^PASS.*holds 0 app'
		ago '2 hours' >"$BK/since/notes"
		c47 "check 47: an app older than the newest set is not" '^FAIL.*notes keeps data'
		fresh47
		rm "$BK/acked/$NEW"
		c47 "check 47: no set in the vault fails" '^FAIL.*vault has not said it holds any set'
		OLD="$(ago '55 hours')"
		printf '%s opened\n' "$(backup_now)" >"$BK/acked/$OLD"
		c47 "check 47: a vault 55 hours behind fails, whenever the ack was written" "^FAIL.*$OLD, is older than 54 hours"
		fresh47
		printf '%s plain\n' "$(backup_now)" >"$BK/acked/$NEW"
		c47 "check 47: a vault that never opened a set fails" '^FAIL.*no backup has been opened'
	else
		printf 'skip  the backup check needs root\n'
	fi

	# The home scripts, against a stand-in for ssh that serves a folder as the
	# server would. It refuses anything but the one shape of command line the
	# scripts may use.
	FS="$T/fakeserver"
	V="$T/vault"
	mkdir -p "$FS/sets" "$V" "$T/src/notes"
	printf 'the notes\n' >"$T/src/notes/a..b"
	tar -C "$T/src" -czf "$T/notes.plain.tgz" notes
	cat >"$T/bbin/fake-ssh" <<STUB
#!/usr/bin/env bash
FS="$FS"
if [ "\$#" -ne 5 ] || [ "\$1 \$2 \$3" != "-o BatchMode=yes --" ]; then
	echo "fake ssh: not the command line the scripts may use" >&2
	exit 255
fi
printf '%s\n' "\$5" >>"\$FS/commands"
# shellcheck disable=SC2086
set -- \$5
case "\$*" in
"sudo hostit backup list") cat "\$FS/list" ;;
"sudo hostit backup status --line") cat "\$FS/status" ;;
"sudo hostit backup send "*)
	[ -f "\$FS/sets/\$5/\$6" ] || exit 3
	cat "\$FS/sets/\$5/\$6"
	;;
"sudo hostit backup ack "*)
	[ -d "\$FS/sets/\$5" ] || exit 3
	printf '%s %s\n' "\$5" "\${6:-plain}" >>"\$FS/acks"
	;;
"sudo hostit backup restore "*) cat >"\$FS/restored-\$5.tar.gz" ;;
*) exit 2 ;;
esac
STUB
	chmod +x "$T/bbin/fake-ssh"
	export HOSTIT_SSH="$T/bbin/fake-ssh"
	server_set() { # SET [notes]: a real set on the stand-in server
		local s="$1" d="$FS/sets/$1" c="$T/canary-src"
		mkdir -p "$d" "$c/hostit-canary"
		printf '%s\n' "$s" >"$c/hostit-canary/set"
		tar -C "$c" -czf - hostit-canary | age -r "$VAULT_PUB" -o "$d/hostit-canary.tar.gz.age"
		[ "${2:-}" != notes ] || age -r "$VAULT_PUB" -o "$d/notes.tar.gz.age" "$T/notes.plain.tgz"
		backup_manifest_write "$d" "$s"
	}
	server_says() { # writes the list as the server would, and a status with no trouble
		local s state
		for s in $(backup_sets "$FS/sets"); do
			state=waiting
			! grep -qs "^$s " "$FS/acks" || state=acked
			backup_manifest_check "$FS/sets/$s/manifest" "$s"
			printf '%s %s %s %s\n' "$s" "$state" "${#MANIFEST_FILES[@]}" "$MANIFEST_BYTES"
		done >"$FS/list"
		printf 'configured ok %s -\n' "$(backup_sets "$FS/sets" | tail -n 1)" >"$FS/status"
	}
	# The pull leaves a margin free in the vault. The tests make it small, so
	# that they pass on a disk that is nearly full, and PULL_MARGIN_KB sets it.
	pull() {
		HOSTIT_TEST_BACKUP_MARGIN_KB="${PULL_MARGIN_KB:-1024}" "$ROOT/home/backup-pull.sh" \
			--server tester@10.77.0.1 --vault "$V" "$@" >"$T/pull.out" 2>&1
	}
	vault_sets() { names "$V/sets"; }
	# Stand-ins that go in front of the real mv and sort for one command.
	# This mv refuses a move whose target matches the pattern in a file, as
	# a share or a disk might. This sort gives nothing back.
	REAL_MV="$(command -v mv)"
	mkdir -p "$T/mvbin" "$T/sortbin"
	cat >"$T/mvbin/mv" <<STUB
#!/usr/bin/env bash
if [ -r "$T/mv-refuses" ]; then
	# shellcheck disable=SC2254
	case "\${*: -1}" in
	\$(cat "$T/mv-refuses"))
		echo "mv: stand-in: cannot move: Permission denied" >&2
		exit 1
		;;
	esac
fi
exec "$REAL_MV" "\$@"
STUB
	printf '#!/usr/bin/env bash\ncat >/dev/null\n' >"$T/sortbin/sort"
	chmod +x "$T/mvbin/mv" "$T/sortbin/sort"

	pull && bad "a folder without the marker is not taken for a vault" || ok "a folder without the marker is not taken for a vault"
	has "and the refusal asks whether the share is connected" "$T/pull.out" 'Is the share connected'
	expect_fail "a vault is not made in a folder that is not there" "$ROOT/home/backup-pull.sh" --vault "$T/no-such-share" --init
	expect_ok "--init makes the vault" "$ROOT/home/backup-pull.sh" --vault "$V" --init
	expect_fail "a server name that starts with a dash is refused" "$ROOT/home/backup-pull.sh" --server -oProxyCommand=x --vault "$V"
	expect_fail "--keep 0 is refused" "$ROOT/home/backup-pull.sh" --server tester@10.77.0.1 --vault "$V" --keep 0

	S1="$(ago '50 hours')"
	S2="$(ago '25 hours')"
	server_set "$S1" notes
	server_set "$S2" notes
	server_says
	pull --verify-key "$T/vault.key" --report "$T/report" && ok "a pull of two new sets succeeds" || bad "a pull of two new sets succeeds ($(tail -n 3 "$T/pull.out"))"
	expect_eq "the vault holds both sets" "$(vault_sets)" "$S1 $S2 "
	expect_ok "each as a complete set" backup_set_complete "$V/sets/$S2"
	expect_eq "the newest set was fetched first" "$(grep -m 1 ' send ' "$FS/commands")" "sudo hostit backup send $S2 manifest"
	expect_eq "the server was told, and that the sets opened" "$(sort "$FS/acks" | tr '\n' ' ')" "$S1 opened $S2 opened "
	expect_eq "the report file says ok" "$(cat "$T/report")" "ok"
	says "last-pull records the newest set held" "^[0-9TZ]+ ok $S2\$" "$(cat "$V/last-pull")"
	expect_eq "nothing is left in partial" "$(count "$V/partial")" "0"
	[ ! -e "$V/pull.lock" ] && ok "the lock is gone after the run" || bad "the lock is gone after the run"
	has "the log has a line for each set" "$V/pull.log" "pulled $S1"
	# A run that ends before it has anything to report must not leave
	# yesterday's "ok" in the report file.
	pull --verify-key "$T/no-such-key" --report "$T/report" && bad "a pull that cannot read its key fails" || ok "a pull that cannot read its key fails"
	expect_eq "and the report file no longer says ok" "$(cat "$T/report")" "The backup pull did not finish. Run it by hand to see why."

	server_says
	SENDS="$(grep -c ' send ' "$FS/commands")"
	pull && ok "a second pull succeeds" || bad "a second pull succeeds"
	has "and says there was nothing new" "$T/pull.out" 'nothing new'
	expect_eq "and fetches nothing" "$(grep -c ' send ' "$FS/commands")" "$SENDS"
	: >"$FS/acks"
	server_says
	pull
	expect_eq "a set the server still counts as waiting is acknowledged again" "$(sort "$FS/acks" | tr '\n' ' ')" "$S1 plain $S2 plain "

	# A server that lies: 25 sets dated into the vault's past, 25 dated ahead,
	# and one honest new one. Lines that are not sets are counted, never shown.
	S3="$(backup_now)"
	server_set "$S3" notes
	server_says
	{
		for i in $(seq 1 25); do
			printf '%s waiting 1 300\n' "$(ago "$((i + 30)) days")"
			printf '%s waiting 1 300\n' "$(date -u -d "$((i * 3)) hours" +%Y%m%dT%H%M%SZ)"
		done
		printf '../../outside waiting 1 300\n'
		printf '\033]0;pwned\007 waiting 1 300\n'
	} >>"$FS/list"
	: >"$FS/commands"
	pull --report "$T/report" && bad "a server that lists sets from the future fails the run" || ok "a server that lists sets from the future fails the run"
	expect_eq "the honest set still comes home, and none of the others" "$(vault_sets)" "$S1 $S2 $S3 "
	expect_eq "not one of the made-up sets was asked for" "$(grep ' send ' "$FS/commands" | grep -vc " $S3 ")" "0"
	has "the backdated sets are counted" "$T/pull.out" 'refused 25 set(s) dated before'
	has "the future ones too" "$T/pull.out" 'refused 25 set(s) dated more than an hour ahead'
	has "the report file says why" "$T/report" 'dated in the future'
	hasnt "a line that is not a set is never shown" "$T/pull.out" 'pwned'
	hasnt "nor one that is a path" "$T/pull.out" 'outside'
	has "they are only counted" "$T/pull.out" 'passed over 2 line'

	# A set that is pruned on the server between the list and the request.
	server_says
	GONE_SET="$(date -u -d '30 minutes' +%Y%m%dT%H%M%SZ)"
	printf '%s waiting 2 600\n' "$GONE_SET" >>"$FS/list"
	pull && ok "a set that disappears before it is fetched is no failure" || bad "a set that disappears before it is fetched is no failure ($(tail -n 2 "$T/pull.out"))"
	has "it is skipped with a line in the log" "$V/pull.log" "skipped $GONE_SET"

	# Sets the pull must refuse. Each is the newest, so the run fails.
	bad_set() { # NAME PATTERN: the set in $FS/sets/$S4 must be refused for that reason
		server_says
		grep -q "^$S4 " "$FS/list" || printf '%s waiting 2 600\n' "$S4" >>"$FS/list"
		if pull; then
			bad "$1 (the pull succeeded)"
		elif [ -e "$V/sets/$S4" ]; then
			bad "$1 (the set is in the vault)"
		else
			has "$1" "$T/pull.out" "$2"
		fi
	}
	S4="$(date -u -d '10 minutes' +%Y%m%dT%H%M%SZ)"
	server_set "$S4" notes
	cp "$FS/sets/$S4/manifest" "$T/s4.manifest"
	printf 'and more' >>"$FS/sets/$S4/notes.tar.gz.age"
	bad_set "a file longer than its manifest says is refused" "refused $S4: notes.tar.gz.age is longer"
	age -r "$VAULT_PUB" -o "$FS/sets/$S4/notes.tar.gz.age" "$T/notes.plain.tgz"
	bad_set "a file that does not match its hash is refused" "refused $S4: notes.tar.gz.age does not match the hash"
	sed "s|^file notes\.tar\.gz\.age|file ../../evil.tar.gz.age|" "$T/s4.manifest" >"$FS/sets/$S4/manifest"
	printf 'x' >"$FS/evil.tar.gz.age"
	bad_set "a manifest with a bad file name is refused" "refused $S4: manifest line 4 names a file that is not a backup file"
	[ -z "$(find "$T" -name 'evil.tar.gz.age' -not -path "$FS/*")" ] && ok "and nothing is written under that name" || bad "and nothing is written under that name"
	sed "s|^set .*|set $S3|" "$T/s4.manifest" >"$FS/sets/$S4/manifest"
	bad_set "a manifest of another set under a new name is refused" "refused $S4: manifest line 2 does not name the set"
	age-keygen -o "$T/other.key" 2>/dev/null
	rm -rf "$FS/sets/$S4"
	server_set "$S4" notes
	server_says
	pull --verify-key "$T/other.key" && bad "a set that does not open with the key given is refused" || ok "a set that does not open with the key given is refused"
	has "and the log says so" "$T/pull.out" "refused $S4: a file in it does not open"
	# The same set is good now. It is still refused when it would not leave
	# the margin free, and the server is told nothing when the move into
	# sets/ fails.
	: >"$FS/acks"
	server_says
	PULL_MARGIN_KB="$(($(free_kb "$V") + 1))" pull --verify-key "$T/vault.key" && bad "a set that would not leave the margin free is refused" || ok "a set that would not leave the margin free is refused"
	has "and the log says so" "$T/pull.out" "refused $S4: it does not fit in the vault with 1 GiB left free"
	printf '%s' '*/sets/*' >"$T/mv-refuses"
	PATH="$T/mvbin:$PATH" pull --verify-key "$T/vault.key" && bad "a set that cannot be moved into sets/ fails the pull" || ok "a set that cannot be moved into sets/ fails the pull"
	rm "$T/mv-refuses"
	has "with a line that says so" "$T/pull.out" "failed $S4: it could not be moved into sets/"
	hasnt "it is not logged as pulled" "$T/pull.out" "pulled $S4"
	expect_eq "and the server is not told that the vault holds it" "$(grep -c "^$S4 " "$FS/acks")" "0"
	expect_eq "after all those refusals the vault holds what it held" "$(vault_sets)" "$S1 $S2 $S3 "
	says "and last-pull says the run failed" "^[0-9TZ]+ failed $S3\$" "$(cat "$V/last-pull")"
	rm -rf "$FS/sets/$S4"

	# The pull is also the reporter of the server's own nightly run.
	server_says
	printf 'configured failed %s %s\n' "$S3" "$S3" >"$FS/status"
	pull --report "$T/report" && bad "a failed nightly run on the server fails the pull" || ok "a failed nightly run on the server fails the pull"
	expect_eq "with one sentence in the report file" "$(cat "$T/report")" "Backups need a look: the last backup run on the server failed."
	printf 'configured ok %s %s\n' "$(ago '31 hours')" "$S3" >"$FS/status"
	pull && bad "a server whose newest set is older than 30 hours fails the pull" || ok "a server whose newest set is older than 30 hours fails the pull"
	has "and the sentence says so" "$T/pull.out" 'older than 30 hours'
	printf 'all is well, trust me\n' >"$FS/status"
	pull && bad "a status line that is not one fails the pull" || ok "a status line that is not one fails the pull"
	hasnt "and is not shown" "$T/pull.out" 'trust me'

	# The lock.
	server_says
	mkdir "$V/pull.lock"
	printf 'otherpc %s\n' "$(ago '1 hour')" >"$V/pull.lock/owner"
	pull && bad "a pull does not start while another holds the lock" || ok "a pull does not start while another holds the lock"
	[ -d "$V/pull.lock" ] && ok "and leaves that lock alone" || bad "and leaves that lock alone"
	printf 'otherpc %s\n' "$(ago '13 hours')" >"$V/pull.lock/owner"
	pull && ok "a lock older than 12 hours is taken over" || bad "a lock older than 12 hours is taken over"
	has "with a line in the log" "$V/pull.log" 'took over a lock'

	# Retention, by days and by months, in a vault of its own. Its sets are
	# old, so nothing here depends on today's date.
	V_KEEP="$V"
	V="$T/vault2"
	mkdir -p "$V"
	"$ROOT/home/backup-pull.sh" --vault "$V" --init >/dev/null
	rm -rf "$FS/sets" "$FS/acks"
	mkdir -p "$FS/sets" "$V/sets/my-own-copy" "$V/sets/20200101T080000Z"
	# shellcheck disable=SC2086
	for s in $KEEP_IN; do
		server_set "$s"
		cp -r "$FS/sets/$s" "$V/sets/$s"
		printf '%s plain\n' "$s" >>"$FS/acks"
	done
	server_says
	printf 'configured ok %s %s\n' "$S3" "$S3" >"$FS/status"
	# A list of sets to keep that comes out empty must never be the reason a
	# set goes. Here sort gives nothing back, as a share that drops might.
	PATH="$T/sortbin:$PATH" pull --keep 3 --keep-monthly 2 && bad "a pull that cannot work out what to keep fails" || ok "a pull that cannot work out what to keep fails"
	has "it says that it removed nothing" "$T/pull.out" 'removed nothing: the list of sets to keep did not hold the newest set in the vault'
	expect_eq "and every set is still there" "$(vault_sets | wc -w)" "10"
	pull --keep 3 --keep-monthly 2 && ok "a pull with nothing new still thins out the vault" || bad "a pull with nothing new still thins out the vault ($(tail -n 2 "$T/pull.out"))"
	expect_eq "every set of three days and two months of sets are kept, and other folders" "$(vault_sets)" "20200101T080000Z 20200228T080000Z 20200302T010000Z 20200302T080000Z 20200303T080000Z 20200304T080000Z my-own-copy "
	has "each set removed is named" "$T/pull.out" 'removed 20200215T080000Z'
	hasnt "a day's earlier set is not among them" "$T/pull.out" 'removed 20200302T010000Z'

	# A rebuild on the day of the loss. The vault holds thirty days of sets
	# from the server that is gone, the last from that morning. The new server
	# makes a set with only the canary the same day, and the pull takes it.
	# The morning's set must still be there for the restore that follows.
	V="$T/vault3"
	mkdir -p "$V"
	"$ROOT/home/backup-pull.sh" --vault "$V" --init >/dev/null
	rm -rf "$FS/sets" "$FS/acks"
	mkdir -p "$FS/sets"
	for d in $(seq -w 1 30); do
		server_set "202006${d}T080000Z" notes
	done
	mv "$FS/sets"/* "$V/sets/"
	server_set 20200630T193000Z
	server_says
	printf 'configured ok %s -\n' "$(backup_now)" >"$FS/status"
	pull --verify-key "$T/vault.key" && ok "a pull from a rebuilt server into a vault with a month of sets ends well" || bad "a pull from a rebuilt server into a vault with a month of sets ends well ($(tail -n 2 "$T/pull.out"))"
	has "it takes the new server's first set" "$T/pull.out" 'pulled 20200630T193000Z: 1 file(s)'
	hasnt "and removes none of the sets the vault held" "$T/pull.out" 'removed '
	expect_eq "all thirty are still there, with the new one" "$(vault_sets | wc -w)" "31"
	"$ROOT/home/backup-restore.sh" --vault "$V" --key "$T/vault.key" --check --set 20200630T080000Z notes >"$T/restore.out" 2>&1 &&
		ok "the set from the morning of the loss can still be named for a restore" || bad "the set from the morning of the loss can still be named for a restore ($(tail -n 2 "$T/restore.out"))"
	has "and it is the one that is opened" "$T/restore.out" 'it opens: the backup of notes in set 20200630T080000Z'
	# A whole set under a date that does not exist, put into the vault by
	# hand: it opens with the key, so only the date test can refuse its name.
	server_set 20200631T080000Z notes
	mv "$FS/sets/20200631T080000Z" "$V/sets/"
	"$ROOT/home/backup-restore.sh" --vault "$V" --key "$T/vault.key" --check --set 20200631T080000Z notes >"$T/restore.out" 2>&1 &&
		bad "a restore refuses a set name that is no real date, though the vault holds a whole set of that name" || ok "a restore refuses a set name that is no real date, though the vault holds a whole set of that name"
	has "and says that the name is no set name" "$T/restore.out" '--set takes a set name, like 20261206T080003Z'
	rm -rf "$V/sets/20200631T080000Z"

	# A server that makes up dates and lists more sets than a pull takes in.
	# The made-up days sort after the newest set held, so only the date test
	# stops them. Each is a whole set on the server, ready to be fetched.
	for s in 20200631T000000Z 20200645T000000Z 20200699T000000Z 20201301T000000Z; do
		server_set "$s"
	done
	for d in $(seq -w 1 10); do
		server_set "202007${d}T080000Z"
	done
	server_says
	printf 'configured ok %s -\n' "$(backup_now)" >"$FS/status"
	: >"$FS/commands"
	pull --keep 60 --report "$T/report" && bad "a server that makes up dates and lists too many sets fails the run" || ok "a server that makes up dates and lists too many sets fails the run"
	has "the sets under dates that do not exist are refused and counted" "$T/pull.out" 'refused 4 set(s) named after a date that does not exist'
	expect_eq "and not one of them was asked for" "$(grep ' send ' "$FS/commands" | grep -cE ' (202006|202013)')" "0"
	has "of ten new sets, two are refused" "$T/pull.out" 'refused 2 set(s): one pull takes in the newest 8 new sets and no more'
	expect_eq "the newest eight came home, and nothing else" "$(vault_sets | wc -w) $(names "$V/sets" | tr ' ' '\n' | grep -c '^202007')" "39 8"
	[ -d "$V/sets/20200710T080000Z" ] && [ ! -e "$V/sets/20200702T080000Z" ] && ok "the two left behind are the oldest" || bad "the two left behind are the oldest"
	has "the report file names both reasons" "$T/report" 'named after a date that does not exist'
	has "the second of them too" "$T/report" 'more new backup sets than one pull takes in, and 2 were refused'
	V="$V_KEEP"

	# backup-restore.sh: prove a set opens, and send one to the server.
	rm -rf "$FS/sets" "$FS/acks"
	cp -r "$V/sets" "$FS/sets"
	brestore() { "$ROOT/home/backup-restore.sh" --vault "$V" "$@" >"$T/restore.out" 2>&1; }
	brestore --key "$T/vault.key" --check && ok "restore --check opens the canary of the newest set" || bad "restore --check opens the canary of the newest set ($(tail -n 2 "$T/restore.out"))"
	has "and prints the set it used, with its date" "$T/restore.out" "using set $S3, made 20"
	has "and says the server was not told" "$T/restore.out" 'the server was not told'
	brestore --key "$T/vault.key" --server tester@10.77.0.1 --check notes && ok "restore --check opens an app's backup" || bad "restore --check opens an app's backup ($(tail -n 2 "$T/restore.out"))"
	has "and counts what is in it" "$T/restore.out" 'holds 2 entries'
	expect_eq "and tells the server the set was opened" "$(cat "$FS/acks")" "$S3 opened"
	brestore --key "$T/other.key" --check notes && bad "restore --check fails with a key that does not open the set" || ok "restore --check fails with a key that does not open the set"
	brestore --key "$T/vault.key" --check --set "$S1" notes && ok "restore --set picks an older set" || bad "restore --set picks an older set"
	has "and says which" "$T/restore.out" "using set $S1"
	brestore --key "$T/vault.key" --check --set 20200101T080000Z notes && bad "restore refuses a set the vault does not hold" || ok "restore refuses a set the vault does not hold"
	brestore --key "$T/vault.key" --check wiki && bad "restore refuses an app no set holds" || ok "restore refuses an app no set holds"
	brestore --key "$T/vault.key" notes && bad "a real restore wants --server" || ok "a real restore wants --server"
	brestore --key "$T/vault.key" --server tester@10.77.0.1 notes && ok "a restore decrypts here and sends the archive to the server" || bad "a restore decrypts here and sends the archive to the server ($(tail -n 2 "$T/restore.out"))"
	expect_ok "what the server gets is the plain archive, byte for byte" cmp "$FS/restored-notes.tar.gz" "$T/notes.plain.tgz"
	expect_eq "and the command it gets names the app" "$(tail -n 1 "$FS/commands")" "sudo hostit backup restore notes"
	SIZE="$(stat -c '%s' "$V/sets/$S3/notes.tar.gz.age")"
	head -c "$SIZE" /dev/urandom >"$V/sets/$S3/notes.tar.gz.age"
	brestore --key "$T/vault.key" --server tester@10.77.0.1 notes && bad "a vault copy that no longer matches its manifest is not sent" || ok "a vault copy that no longer matches its manifest is not sent"
	unset HOSTIT_SSH

	# The server command itself, start to finish, in a world made of
	# temporary folders with the stand-in docker. It must run as root: it
	# hands a restored folder to the app's user.
	if [ "$(id -u)" -eq 0 ]; then
		WD="$T/world"
		WI="$WD/repo/instance"
		mkdir -p "$WD/etc" "$WI/apps/notes" "$WI/apps/wiki" "$WI/apps/cache" "$WI/backup" "$WD/data"
		cp "$T/good.conf" "$WI/instance.conf"
		printf 'HOSTIT_PRODUCT_DIR=%s\nHOSTIT_INSTANCE_REPO_DIR=%s\nHOSTIT_INSTANCE_DIR=%s\n' "$ROOT" "$WD/repo" "$WI" >"$WD/etc/paths.conf"
		age-keygen -o "$WD/etc/age.key" 2>/dev/null
		printf '%s\n' "$VAULT_PUB" >"$WI/backup/recipients.txt"
		world_app() { # NAME UID [extra lines]
			local n="$1" u="$2"
			shift 2
			{
				printf 'HOSTIT_APP_IMAGE="ghcr.io/example/%s:1.0.0@%s"\n' "$n" "$DIGEST"
				printf 'HOSTIT_APP_PORT="8080"\nHOSTIT_APP_USER="%s:%s"\nHOSTIT_APP_MEMORY="64m"\nHOSTIT_APP_HEALTH="/"\n' "$u" "$u"
				printf '%s\n' "$@"
			} >"$WI/apps/$n/app.conf"
			install -d -m 700 -o "$u" -g "$u" "$WD/data/$n"
			echo running >"$DK/state/$n"
		}
		world_app notes 10101 'HOSTIT_APP_DATA="/data"'
		world_app wiki 10102 'HOSTIT_APP_DATA="/data"'
		world_app cache 10103 'HOSTIT_APP_DATA="/data"' 'HOSTIT_APP_DATA_DISPOSABLE="yes"'
		printf 'first version\n' >"$WD/data/notes/a..b"
		chown 10101:10101 "$WD/data/notes/a..b"
		printf 'wiki page\n' >"$WD/data/wiki/page"
		# "hostit backup" in the world. HB_MARGIN_KB sets the free space it
		# wants left, and HB_PATH goes in front of its PATH.
		hb_command() { # fills HB with the command line
			HB=(env PATH="${HB_PATH:+$HB_PATH:}$T/bbin:$PATH" HOSTIT_ETC="$WD/etc" HOSTIT_STATE_DIR="$WD/state" HOSTIT_DATA_ROOT="$WD/data"
				HOSTIT_TEST_BACKUP_MARGIN_KB="${HB_MARGIN_KB:-1024}" "$ROOT/stacks/backup/backup.sh")
		}
		hb() {
			local -a HB=()
			hb_command
			"${HB[@]}" "$@"
		}
		# hb_group FILE ARGS...: the same, as the leader of a process group of
		# its own, whose number goes into FILE. A signal sent to that group
		# reaches the command and everything it started, as one from a
		# terminal or from systemd does.
		hb_group() {
			local -a HB=()
			local file="$1"
			shift
			hb_command
			setsid bash -c 'echo "$$" >"$1"; shift; exec "$@"' _ "$file" "${HB[@]}" "$@"
		}
		wait_for() { # COMMAND...: waits up to 20 seconds for the command to be true
			local _
			for _ in $(seq 1 200); do
				! "$@" >/dev/null 2>&1 || return 0
				sleep 0.1
			done
			return 1
		}
		WB="$WD/state/backup"
		: >"$DK/log"

		mv "$WI/backup/recipients.txt" "$T/recipients.keep"
		hb run >"$T/run.out" 2>&1 && ok "a run with backups off succeeds and does nothing" || bad "a run with backups off succeeds and does nothing"
		has "and says so" "$T/run.out" 'backups are not configured'
		[ ! -e "$WB/last-run" ] && ok "and leaves no record" || bad "and leaves no record"
		mv "$T/recipients.keep" "$WI/backup/recipients.txt"

		hb run >"$T/run.out" 2>&1 && ok "a backup run succeeds" || bad "a backup run succeeds ($(tail -n 3 "$T/run.out"))"
		WS="$(hb list 2>/dev/null | cut -d' ' -f1)"
		says "list prints the set and nothing else" "^$WS waiting 3 [0-9]+\$" "$(hb list 2>/dev/null)"
		expect_eq "each app whose data matters was stopped, and no other" "$(grep -c '^stop ' "$DK/log")" "2"
		expect_eq "and started again" "$(cat "$DK/state/notes") $(cat "$DK/state/wiki")" "running running"
		expect_eq "no app is left marked as stopped" "$(count "$WB/stopped")" "0"
		says "last-run records the set" "^[0-9TZ]+ ok $WS\$" "$(cat "$WB/last-run")"
		expect_eq "status --line is one line for the home script" "$(hb status --line)" "configured ok $WS -"
		hb send "$WS" manifest >"$T/world.manifest" 2>/dev/null
		expect_ok "send writes the manifest" backup_manifest_check "$T/world.manifest" "$WS"
		hb send "$WS" hostit-canary.tar.gz.age 2>/dev/null | age -d -i "$T/vault.key" | tar -xzOf - >"$T/canary.out" 2>/dev/null
		expect_eq "the canary opens with the vault's key and names the set" "$(cat "$T/canary.out")" "$WS"
		expect_fail "the server's own key does not open a backup" age -d -i "$WD/etc/age.key" -o /dev/null "$WB/sets/$WS/notes.tar.gz.age"
		hb send "$WS" ../../../etc/passwd >/dev/null 2>&1
		expect_eq "send refuses a file name that is a path, with status 2" "$?" "2"
		hb send ../x manifest >/dev/null 2>&1
		expect_eq "and a set name that is a path" "$?" "2"
		hb send 20200101T000000Z manifest >/dev/null 2>&1
		expect_eq "a set that is not there is status 3" "$?" "3"
		hb ack 20200101T000000Z >/dev/null 2>&1
		expect_eq "for ack too" "$?" "3"
		hb ack "$WS" >/dev/null 2>&1
		says "ack records that the vault holds the set" ' plain$' "$(cat "$WB/acked/$WS")"
		hb ack "$WS" opened >/dev/null 2>&1
		hb ack "$WS" >/dev/null 2>&1
		says "an ack that says opened is never taken back" ' opened$' "$(cat "$WB/acked/$WS")"
		expect_eq "list then shows the set as acked" "$(hb list 2>/dev/null | cut -d' ' -f2)" "acked"
		hb status >"$T/status.out" 2>&1
		has "status says what the newest set holds" "$T/status.out" 'holds   notes'

		# Restore: the archive comes back decrypted, as the home script sends it.
		hb send "$WS" notes.tar.gz.age 2>/dev/null | age -d -i "$T/vault.key" >"$T/world-notes.tgz"
		printf 'second version\n' >"$WD/data/notes/a..b"
		: >"$DK/log"
		hb restore notes <"$T/world-notes.tgz" >"$T/wrestore.out" 2>&1 && ok "a restore succeeds" || bad "a restore succeeds ($(tail -n 3 "$T/wrestore.out"))"
		expect_eq "the data from the backup is back" "$(cat "$WD/data/notes/a..b")" "first version"
		expect_eq "the folder belongs to the app and is closed to others" "$(stat -c '%a %u:%g' "$WD/data/notes")" "700 10101:10101"
		expect_eq "the data from before is kept, not deleted" "$(cat "$WD/data/.replaced"/notes-*/a..b)" "second version"
		expect_eq "the app was stopped for the swap and started again" "$(grep -cE '^(stop|start) ' "$DK/log") $(cat "$DK/state/notes")" "2 running"
		expect_eq "no temporary folder is left" "$(find "$WD/data" -maxdepth 1 -name '.restore-*' | wc -l)" "0"
		wrefused() { # NAME ARCHIVE PATTERN: a restore of notes must be refused and change nothing
			if hb restore notes <"$2" >"$T/wrestore.out" 2>&1; then
				bad "$1 (restored)"
			elif [ "$(cat "$WD/data/notes/a..b")" != "first version" ] || [ "$(cat "$DK/state/notes")" != running ] ||
				[ -n "$(find "$WD/data" -maxdepth 1 -name '.restore-*')" ]; then
				bad "$1 (something was changed)"
			else
				has "$1" "$T/wrestore.out" "$3"
			fi
		}
		wrefused "a restore refuses an archive whose top entry is a link" "$A/top.tgz" 'refused: the top entry notes is not a folder. Nothing was changed'
		wrefused "a restore refuses an archive with a .. in a path" "$A/dots.tgz" 'refused: entry 2 is outside notes/'
		wrefused "a restore refuses an archive that is cut short" "$A/cut.tgz" 'cut short'
		wrefused "a restore refuses an empty stream" /dev/null 'nothing arrived'
		rm "$DK/state/notes"
		wrefused_gone="$(hb restore notes <"$T/world-notes.tgz" 2>&1)"
		says "a restore refuses an app with no container and names the order" 'no container on this server yet.*backup run, pull from home, sudo hostit deploy' "$wrefused_gone"
		echo running >"$DK/state/notes"
		hb restore ../notes <"$T/world-notes.tgz" >/dev/null 2>&1
		expect_eq "restore refuses a name that is a path, with status 2" "$?" "2"
		hb restore cache-x <"$T/world-notes.tgz" >/dev/null 2>&1 && bad "restore refuses a name that is not an app in the instance" || ok "restore refuses a name that is not an app in the instance"

		# One app that cannot be copied does not cost the other its backup.
		sleep 1
		touch "$DK/nostop-wiki"
		hb run >"$T/run.out" 2>&1 && bad "a run that misses an app fails" || ok "a run that misses an app fails"
		rm "$DK/nostop-wiki"
		W2="$(hb list 2>/dev/null | tail -n 1 | cut -d' ' -f1)"
		backup_manifest_check "$WB/sets/$W2/manifest" "$W2"
		expect_eq "the set is still made, and names the app it missed" "${MANIFEST_MISSED[*]}" "wiki"
		expect_ok "the other app is in it" manifest_has notes.tar.gz.age
		says "last-run says failed and names the app" "^[0-9TZ]+ failed $W2 missed wiki \\(it could not be stopped\\)\$" "$(cat "$WB/last-run")"
		expect_eq "status --line carries the failure" "$(hb status --line)" "configured failed $W2 $WS"

		# The lock, recovery, and a recipients file that names the server.
		cp "$WB/last-run" "$T/last-run.keep"
		(
			HOSTIT_STATE_DIR="$WD/state"
			backup_lock 0 || exit 1
			sleep 3
		) &
		sleep 0.5
		hb run >"$T/run.out" 2>&1 && bad "a run does not start while the lock is held" || ok "a run does not start while the lock is held"
		expect_ok "and a run that never got the lock leaves no record" cmp "$WB/last-run" "$T/last-run.keep"
		hb restore notes <"$T/world-notes.tgz" >"$T/wrestore.out" 2>&1 && bad "nor does a restore" || ok "nor does a restore"
		has "which says to try again" "$T/wrestore.out" 'Try again in a minute. Nothing was changed'
		wait
		echo exited >"$DK/state/notes"
		backup_now >"$WB/stopped/notes"
		hb recover >/dev/null 2>&1
		expect_eq "recover starts an app that a killed run left stopped" "$(cat "$DK/state/notes") $(count "$WB/stopped")" "running 0"
		touch "$DK/down"
		sleep 1
		hb run >"$T/run.out" 2>&1 && bad "a run fails at once when Docker does not answer" || ok "a run fails at once when Docker does not answer"
		rm "$DK/down"
		says "and puts that on record" 'failed - Docker does not answer$' "$(cat "$WB/last-run")"
		age-keygen -y "$WD/etc/age.key" >>"$WI/backup/recipients.txt"
		hb run >"$T/run.out" 2>&1 && bad "a run refuses a recipients file that lists the server's own key" || ok "a run refuses a recipients file that lists the server's own key"
		has "and says which line" "$T/run.out" "refused: backup/recipients.txt line 2 is this server's own key"
		printf '%s\n' "$VAULT_PUB" >"$WI/backup/recipients.txt"
		for i in 1 2 3 4; do
			sleep 1
			hb run >/dev/null 2>&1
		done
		expect_eq "the server keeps four complete sets" "$(hb list 2>/dev/null | wc -l)" "4"

		# A named pipe in a data folder. The copy stores it, so the restore
		# must take it: what every check called good has to go back.
		mkfifo "$WD/data/notes/ctl"
		sleep 1
		hb run >"$T/run.out" 2>&1 && ok "a run copies a data folder that holds a named pipe" || bad "a run copies a data folder that holds a named pipe ($(tail -n 3 "$T/run.out"))"
		WP="$(hb list 2>/dev/null | tail -n 1 | cut -d' ' -f1)"
		hb send "$WP" notes.tar.gz.age 2>/dev/null | age -d -i "$T/vault.key" >"$T/world-pipe.tgz"
		rm "$WD/data/notes/ctl"
		hb restore notes <"$T/world-pipe.tgz" >"$T/wrestore.out" 2>&1 && ok "and a restore takes that archive" || bad "and a restore takes that archive ($(tail -n 3 "$T/wrestore.out"))"
		[ -p "$WD/data/notes/ctl" ] && ok "the pipe is back with the rest" || bad "the pipe is back with the rest"
		rm -f "$WD/data/notes/ctl"

		# An app whose copy fails after it was stopped is started again, and
		# the set names it as missed. This age fails for wiki alone.
		REAL_AGE="$(command -v age)"
		mkdir -p "$T/agebin"
		cat >"$T/agebin/age" <<STUB
#!/usr/bin/env bash
case "\$*" in
*/wiki.tar.gz.age.part)
	cat >/dev/null
	exit 1
	;;
esac
exec "$REAL_AGE" "\$@"
STUB
		chmod +x "$T/agebin/age"
		sleep 1
		: >"$DK/log"
		HB_PATH="$T/agebin" hb run >"$T/run.out" 2>&1 && bad "a run whose copy of one app fails ends as a failure" || ok "a run whose copy of one app fails ends as a failure"
		says "last-run names the app and says the copy failed" ' missed wiki \(the copy failed\)$' "$(cat "$WB/last-run")"
		expect_eq "that app was stopped, and started again" "$(grep -c '^stop -t 30 hostit-app-wiki' "$DK/log") $(cat "$DK/state/wiki") $(count "$WB/stopped")" "1 running 0"
		expect_eq "and no half-written archive is left in any set" "$(find "$WB/sets" -name '*.part' | wc -l)" "0"

		# Free space. With a margin larger than the disk, no app has room for
		# its copy: the oldest set goes to make room, no app is stopped, and
		# the set that is made names each app as missed.
		sleep 1
		hb run >/dev/null 2>&1
		mapfile -t BEFORE < <(hb list 2>/dev/null | cut -d' ' -f1)
		NO_ROOM="$(($(free_kb "$WD/data") * 2 + 1048576))"
		sleep 1
		: >"$DK/log"
		HB_MARGIN_KB="$NO_ROOM" hb run >"$T/run.out" 2>&1 && bad "a run with no room for any copy ends as a failure" || ok "a run with no room for any copy ends as a failure"
		says "last-run names each app and the reason" ' missed notes \(not enough free space\), wiki \(not enough free space\)$' "$(cat "$WB/last-run")"
		expect_eq "no app was stopped for a copy there was no room for" "$(grep -c '^stop ' "$DK/log")" "0"
		mapfile -t AFTER < <(hb list 2>/dev/null | cut -d' ' -f1)
		expect_eq "four sets were held before, and four are held after" "${#BEFORE[@]} ${#AFTER[@]}" "4 4"
		[ ! -e "$WB/sets/${BEFORE[0]}" ] && ok "the oldest set went, to make room" || bad "the oldest set went, to make room"
		[ -d "$WB/sets/${BEFORE[3]}" ] && [ "${AFTER[2]}" = "${BEFORE[3]}" ] && ok "the newest set from before was not touched" || bad "the newest set from before was not touched"
		backup_manifest_check "$WB/sets/${AFTER[3]}/manifest" "${AFTER[3]}"
		expect_eq "the new set holds the canary alone and names both apps as missed" "${MANIFEST_FILES[*]} / ${MANIFEST_MISSED[*]}" "hostit-canary.tar.gz.age / notes wiki"
		# A restore wants room too, and refuses before it touches anything.
		: >"$DK/log"
		HB_MARGIN_KB="$NO_ROOM" wrefused "a restore with too little free space is refused" "$T/world-notes.tgz" 'too little space is free'
		mkdir -p "$T/fat/notes" "$T/wide/notes"
		head -c 33554432 /dev/urandom >"$T/fat/notes/blob"
		tar -C "$T/fat" -czf "$T/fat-notes.tgz" notes
		truncate -s 1G "$T/wide/notes/zeros"
		tar -C "$T/wide" --sparse -czf "$T/wide-notes.tgz" notes
		# The margin is set just under the free space, so the numbers below
		# leave some room for whatever else writes to this disk meanwhile.
		# 16 MiB of room for the archive: the one of 32 MiB does not fit.
		HB_MARGIN_KB="$(($(free_kb "$WD/data") - 16384))" wrefused "an archive larger than the free space allows is refused" "$T/fat-notes.tgz" 'the archive is larger than the free space allows. Nothing was changed'
		rm -rf "$T/fat" "$T/fat-notes.tgz"
		# 64 MiB of room: the small archive fits, the 1 GiB in it does not.
		HB_MARGIN_KB="$(($(free_kb "$WD/data") - 65536))" wrefused "an archive that unpacks to more than the free space allows is refused" "$T/wide-notes.tgz" 'unpacked, the archive needs 1024 MB, and too little would be left free. Nothing was changed'
		expect_eq "the app was never stopped for any of the three" "$(grep -c '^stop ' "$DK/log")" "0"

		# A run that is ended by a signal while it waits for an app to stop.
		# The stop goes on in the daemon, so the container still reads as
		# running when the exit path comes to start it. A second signal
		# arrives while the exit path is at work and must not cut it short.
		echo 3 >"$DK/slowstop-notes"
		sleep 1
		cp "$WB/last-run" "$T/last-run.keep"
		: >"$DK/log"
		hb_group "$T/hb.pid" run >"$T/run.out" 2>&1 &
		job=$!
		wait_for test -e "$DK/stopping-notes" && ok "the run gets as far as stopping the first app" || bad "the run gets as far as stopping the first app"
		kill -TERM -- "-$(cat "$T/hb.pid")"
		wait_for grep -q '^restart -t 30 hostit-app-notes' "$DK/log"
		kill -TERM -- "-$(cat "$T/hb.pid")" 2>/dev/null
		wait "$job"
		expect_eq "a run ended by a signal ends with the status of that signal" "$?" "143"
		settled notes
		rm "$DK/slowstop-notes"
		expect_eq "the app it was stopping runs again once the stop has run its course, and the other was never stopped" "$(cat "$DK/state/notes") $(cat "$DK/state/wiki") $(grep -c '^stop -t 30 hostit-app-wiki' "$DK/log")" "running running 0"
		expect_eq "no marker is left, though a second signal came during the exit path" "$(count "$WB/stopped")" "0"
		has "it was restarted, not started: a start would have done nothing" "$DK/log" 'restart -t 30 hostit-app-notes'
		says "last-run says the run failed" '^[0-9TZ]+ failed [0-9TZ]+ the run stopped early$' "$(cat "$WB/last-run")"
		expect_fail "and it is a new record, not the one from before" cmp -s "$WB/last-run" "$T/last-run.keep"
		expect_eq "the half-made set is gone" "$(hb list 2>/dev/null | cut -d' ' -f1 | tr '\n' ' ')" "$(printf '%s ' "${AFTER[@]}")"
		expect_eq "and no folder of it is left" "$(count "$WB/sets")" "4"

		# A restore that is ended by a signal while it waits for the app to
		# stop: nothing was moved yet, so nothing changes and the app runs.
		printf 'live version\n' >"$WD/data/notes/a..b"
		REPLACED="$(count "$WD/data/.replaced")"
		echo 3 >"$DK/slowstop-notes"
		: >"$DK/log"
		hb_group "$T/hb.pid" restore notes <"$T/world-notes.tgz" >"$T/wrestore.out" 2>&1 &
		job=$!
		wait_for test -e "$DK/stopping-notes" && ok "the restore gets as far as stopping the app" || bad "the restore gets as far as stopping the app"
		kill -TERM -- "-$(cat "$T/hb.pid")"
		wait "$job"
		expect_eq "a restore ended by a signal ends with the status of that signal" "$?" "143"
		settled notes
		rm "$DK/slowstop-notes"
		expect_eq "the app runs again and no marker is left" "$(cat "$DK/state/notes") $(count "$WB/stopped")" "running 0"
		expect_eq "the data is what it was, and nothing was set aside or left behind" "$(cat "$WD/data/notes/a..b") $(count "$WD/data/.replaced") $(find "$WD/data" -maxdepth 1 -name '.restore-*' | wc -l)" "live version $REPLACED 0"

		# A restore whose first move fails: the old folder never moved, so it
		# counts as nothing changed and the app is started again.
		printf '%s' '*/.replaced/*' >"$T/mv-refuses"
		HB_PATH="$T/mvbin" hb restore notes <"$T/world-notes.tgz" >"$T/wrestore.out" 2>&1 && bad "a restore whose first move fails ends as a failure" || ok "a restore whose first move fails ends as a failure"
		rm "$T/mv-refuses"
		has "it says that nothing was changed" "$T/wrestore.out" 'the restore of notes stopped before the old folder was moved. Nothing was changed'
		expect_eq "the app runs on the data from before, with no marker and nothing left behind" "$(cat "$DK/state/notes") $(cat "$WD/data/notes/a..b") $(count "$WB/stopped") $(find "$WD/data" -maxdepth 1 -name '.restore-*' | wc -l)" "running live version 0 0"

		# A restore cut short between its two moves: the app's folder is
		# missing. The app stays stopped and marked until a person has put a
		# folder back. Starting it would have Docker make an empty one.
		sleep 1
		printf '%s' "$WD/data/notes" >"$T/mv-refuses"
		HB_PATH="$T/mvbin" hb restore notes <"$T/world-notes.tgz" >"$T/wrestore.out" 2>&1 && bad "a restore whose second move fails ends as a failure" || ok "a restore whose second move fails ends as a failure"
		rm "$T/mv-refuses"
		has "it says where both copies are" "$T/wrestore.out" 'the restore of notes was cut short between two moves'
		expect_eq "the app is left stopped and marked, with no folder" "$(cat "$DK/state/notes") $(count "$WB/stopped") $([ -e "$WD/data/notes" ] && echo there || echo missing)" "exited 1 missing"
		: >"$DK/log"
		hb recover >"$T/recover.out" 2>&1 && bad "recover does not call that app started" || ok "recover does not call that app started"
		has "it names the folder that is missing" "$T/recover.out" "its data folder $WD/data/notes is missing"
		expect_eq "docker was never asked to start it, and it stays marked" "$(grep -cE '^(start|restart) ' "$DK/log") $(count "$WB/stopped")" "0 1"
		hb restore notes <"$T/world-notes.tgz" >"$T/wrestore.out" 2>&1 && bad "a second restore is refused while the first one's leftovers are there" || ok "a second restore is refused while the first one's leftovers are there"
		has "and says what the first one left" "$T/wrestore.out" 'an earlier restore of notes did not finish and left'
		# What the runbook says to do: move the copy you want into place,
		# clear the leftover, then recover.
		ASIDE=("$WD/data/.replaced"/notes-*)
		mv "${ASIDE[-1]}" "$WD/data/notes"
		rm -rf "$WD/data"/.restore-notes-*
		hb recover >"$T/recover.out" 2>&1 && ok "with a folder back in place, recover starts the app" || bad "with a folder back in place, recover starts the app ($(tail -n 2 "$T/recover.out"))"
		expect_eq "and it runs on the data that was put back, with no marker" "$(cat "$DK/state/notes") $(cat "$WD/data/notes/a..b") $(count "$WB/stopped")" "running live version 0"
	else
		printf 'skip  the round trip of the backup command needs root\n'
	fi
	HOSTIT_ETC="$ETC_KEEP"
fi

# A commit with a good OpenPGP signature from a key in the local keyring is
# still not a commit from the signer list.
if command -v gpg >/dev/null 2>&1; then
	export GNUPGHOME="$T/gnupg"
	mkdir -m 700 "$GNUPGHOME"
	if gpg --batch --quiet --passphrase '' --quick-generate-key 'tester <tester@example.test>' ed25519 sign never >/dev/null 2>&1; then
		P="$T/pgp"
		git init -q -b main "$P"
		echo one >"$P/f"
		git -C "$P" add f
		git -C "$P" -c user.name=tester -c user.email=tester@example.test -c gpg.format=openpgp -c user.signingkey=tester@example.test commit -q -S -m pgp
		HOSTIT_SIGNERS="$T/etc/allowed_signers"
		expect_ok "git itself accepts a commit signed with a local OpenPGP key" git -C "$P" verify-commit HEAD
		expect_fail "verify_commit refuses it: only the listed SSH key counts" verify_commit "$P" HEAD
	fi
	gpgconf --kill gpg-agent >/dev/null 2>&1 || true
	unset GNUPGHOME
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
