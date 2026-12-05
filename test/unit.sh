#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016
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
breaks "data that is not disposable is refused until backups exist" 'backups do not exist yet'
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

# ---- home commands --------------------------------------------------------
HI="$T/homeinst"
mkdir -p "$HI/caddy/sites"
cp "$T/good.conf" "$HI/instance.conf"
cp "$ROOT/instance.example/caddy/sites/site.caddy" "$HI/caddy/sites/site.caddy"
expect_ok "new-app writes the files for an app" "$ROOT/home/new-app.sh" --instance "$HI" --image ghcr.io/example/notes --source example/notes notes
expect_ok "new-app writes the files for a public static app" "$ROOT/home/new-app.sh" --instance "$HI" --image ghcr.io/example/walk --source example/walk --public /walk walk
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
