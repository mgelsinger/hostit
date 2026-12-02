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

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
