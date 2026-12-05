#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016
# End-to-end test in Docker: a throwaway "server" and a throwaway "home
# machine", both real systemd Ubuntu 24.04 systems.
#
# It runs bootstrap from scratch, connects WireGuard, exercises lockdown's
# guards and rollback, starts the edge stack, runs both verify modes, breaks
# things on purpose to prove each check notices, and reboots the server.
#
# Then it deploys three sample apps from a signed commit, proves they are
# fenced off from each other, feeds deploy commits it must refuse, and removes
# an app.
#
# What it cannot prove, because a container is not a VPS:
#   - containers coming back after a reboot (the test server's Docker storage
#     is memory only, so the reboot here starts with no containers)
#   - "hostit deploy" fetching from GitHub, and with it the step that puts the
#     checkout back after a refused commit. Deploys here use --no-fetch
#   - the Cloudflare side (no tunnel, no Access), so cloudflared never turns
#     healthy and the two Access checks are not run
#   - kernel WireGuard (it uses the userspace implementation)
#   - swap and time sync (both are skipped through HOSTIT_TEST_CONTAINER)
#
# Needs: docker, git, ssh-keygen, wg, age. Takes about ten minutes.
#
#   test/integration/run.sh
#
# Optional environment:
#   HOSTIT_TEST_KEEP=1          leave the containers running afterwards
#   HOSTIT_TEST_HTTPS_PROXY=URL an HTTPS proxy the containers must use
#   HOSTIT_TEST_CA=FILE         a CA certificate that proxy needs trusted
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
W="$(mktemp -d)"
VPS=hostit-test-vps
HOME_BOX=hostit-test-home
IMG=hostit-test-image
CADDY="caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0"
CFD="cloudflare/cloudflared:2026.11.2@sha256:55c7e3e8d89d5e8d20b75a82f3602cbf98e06db406e73e282073cfdc5a9a3af6"
pass=0
fail=0

say() { printf '\n== %s\n' "$*"; }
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
expect_grep() { # NAME PATTERN FILE
	if grep -E -- "$2" "$3" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi
}

cleanup() {
	if [ "${HOSTIT_TEST_KEEP:-0}" != "1" ]; then
		docker rm -f "$VPS" "$HOME_BOX" >/dev/null 2>&1
	fi
}
trap cleanup EXIT

PROXY_ENV=()
if [ -n "${HOSTIT_TEST_HTTPS_PROXY:-}" ]; then
	PROXY_ENV=(-e "https_proxy=$HOSTIT_TEST_HTTPS_PROXY" -e "HTTPS_PROXY=$HOSTIT_TEST_HTTPS_PROXY")
fi
vps() { docker exec -e HOSTIT_TEST_CONTAINER=1 "${PROXY_ENV[@]}" "$VPS" "$@"; }
home() { docker exec "$HOME_BOX" "$@"; }
over_wg() { docker exec "$HOME_BOX" ssh -o BatchMode=yes -o ConnectTimeout=10 tester@10.77.0.1 "$@"; }
tcp_from_home() { docker exec "$HOME_BOX" timeout 6 bash -c "exec 3<>/dev/tcp/$1/$2"; }
server_fails() { # prints the names of failing server checks, edge health aside
	vps hostit verify --on-server 2>&1 | awk '$1 == "FAIL" && $2 != "45-edge-health" { print $2 }' | tr '\n' ' '
}

say "build the image and start two machines"
docker build -q -t "$IMG" "$ROOT/test/integration" >/dev/null || {
	echo "could not build the test image"
	exit 1
}
docker pull -q "${CADDY%@*}" >/dev/null 2>&1
docker pull -q "${CFD%@*}" >/dev/null 2>&1
docker rm -f "$VPS" "$HOME_BOX" >/dev/null 2>&1
RUN=(--privileged --cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw --tmpfs /run --tmpfs /run/lock --tmpfs /tmp)
docker run -d --name "$VPS" --hostname vps "${RUN[@]}" --tmpfs /var/lib/docker:exec --tmpfs /var/lib/containerd:exec "$IMG" >/dev/null
docker run -d --name "$HOME_BOX" --hostname home "${RUN[@]}" "$IMG" >/dev/null
sleep 8
VPS_IP="$(docker inspect "$VPS" --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}')"
expect_ok "the test server booted with systemd" docker exec "$VPS" systemctl is-active ssh.socket
if [ -n "${HOSTIT_TEST_CA:-}" ]; then
	docker cp "$HOSTIT_TEST_CA" "$VPS:/usr/local/share/ca-certificates/hostit-test-proxy.crt" >/dev/null
	docker exec "$VPS" update-ca-certificates >/dev/null 2>&1
fi

say "keys and settings"
ssh-keygen -q -t ed25519 -N "" -C admin -f "$W/admin"
ssh-keygen -q -t ed25519 -N "" -C signer -f "$W/signer"
wg genkey | tee "$W/home.key" | wg pubkey >"$W/home.pub"
cat >"$W/instance.conf" <<CONF
HOSTIT_DOMAIN="example.test"
HOSTIT_VPS_PUBLIC_IP="$VPS_IP"
HOSTIT_ADMIN_USER="tester"
HOSTIT_ADMIN_SSH_PUBKEY="$(cat "$W/admin.pub")"
HOSTIT_SIGNING_PUBKEY="$(cat "$W/signer.pub")"
HOSTIT_SIGNER_PRINCIPAL="hostit-owner"
HOSTIT_WG_PORT="51820"
HOSTIT_WG_SERVER_ADDR="10.77.0.1/24"
HOSTIT_WG_PEERS="home,10.77.0.2,$(cat "$W/home.pub")"
HOSTIT_REBOOT_ONCALENDAR="Sun *-*-* 09:00:00"
HOSTIT_REPO_PRODUCT="git@github.com:example/hostit.git"
HOSTIT_REPO_INSTANCE="git@github.com:example/my-instance.git"
HOSTIT_REPO_BRANCH="main"
HOSTIT_INSTANCE_SUBDIR="instance"
HOSTIT_UNTOUCHED_DOMAINS=""
CONF

say "bootstrap, first pass, from a copy as the runbook does it"
docker cp "$ROOT/bootstrap" "$VPS:/root/hostit-bootstrap" >/dev/null
docker cp "$W/instance.conf" "$VPS:/root/instance.conf" >/dev/null
vps bash /root/hostit-bootstrap/bootstrap.sh /root/instance.conf >"$W/bootstrap1.log" 2>&1
expect_grep "bootstrap finishes in one pass on a fresh system" 'bootstrap finished: [0-9]+ change' "$W/bootstrap1.log"
expect_grep "it prints the deploy keys and says the repos are pending" 'read-only deploy key' "$W/bootstrap1.log"
grep -E 'ERROR|WARNING' "$W/bootstrap1.log" | grep -v HOSTIT_TEST_CONTAINER | head -n 5
vps bash /root/hostit-bootstrap/bootstrap.sh --check /root/instance.conf >"$W/check1.log" 2>&1
expect_grep "a second run would change nothing" 'check finished: 0 change' "$W/check1.log"
expect_ok "sshd ignores the provider drop-in that allows passwords" docker exec "$VPS" bash -c 'sshd -T 2>/dev/null | grep -x "passwordauthentication no"'
expect_ok "nothing listens publicly except SSH and WireGuard" docker exec "$VPS" bash -c '[ "$(ss -H -tuln | grep -v -E "127\.|\[::1\]|%lo" | wc -l)" -le 4 ]'

say "the home machine connects over WireGuard"
SRVPUB="$(docker exec "$VPS" bash -c 'wg pubkey </etc/wireguard/server.key')"
cat >"$W/home-wg0.conf" <<CONF
[Interface]
PrivateKey = $(cat "$W/home.key")
Address = 10.77.0.2/24

[Peer]
PublicKey = $SRVPUB
Endpoint = $VPS_IP:51820
AllowedIPs = 10.77.0.0/24
PersistentKeepalive = 25
CONF
home mkdir -p /etc/wireguard /root/.ssh /root/inst
docker cp "$W/home-wg0.conf" "$HOME_BOX:/etc/wireguard/wg0.conf" >/dev/null
docker cp "$W/admin" "$HOME_BOX:/root/.ssh/id_ed25519" >/dev/null
docker cp "$W/instance.conf" "$HOME_BOX:/root/inst/instance.conf" >/dev/null
docker cp "$ROOT" "$HOME_BOX:/root/hostit" >/dev/null
home chown root:root /root/.ssh/id_ed25519 /etc/wireguard/wg0.conf
home chmod 600 /root/.ssh/id_ed25519 /etc/wireguard/wg0.conf
home wg-quick up wg0 >/dev/null 2>&1
sleep 3
expect_ok "admin login over the tunnel works, with sudo" docker exec "$HOME_BOX" ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new tester@10.77.0.1 sudo -n true
expect_fail "root login is refused" docker exec "$HOME_BOX" ssh -o BatchMode=yes root@10.77.0.1 true
expect_fail "password login is refused" docker exec "$HOME_BOX" ssh -o BatchMode=yes -o PreferredAuthentications=password -o PubkeyAuthentication=no tester@10.77.0.1 true

say "signed checkouts, standing in for the two GitHub repos"
G=(-c gpg.format=ssh -c gpg.ssh.program=ssh-keygen -c commit.gpgsign=true -c user.name=tester -c user.email=tester@example.test -c "user.signingkey=$W/signer.pub")
mkdir -p "$W/product" "$W/inst/instance"
tar -C "$ROOT" --exclude=.git -cf - . | tar -C "$W/product" -xf -
git -C "$W/product" init -q -b main
git -C "$W/product" add -A
git -C "$W/product" "${G[@]}" commit -q -S -m "test: product"
I="$W/inst/instance"
cp -r "$ROOT/instance.example/." "$I/"
cp "$W/instance.conf" "$I/instance.conf"
age-keygen -o "$W/owner-age.key" 2>/dev/null
{
	age-keygen -y "$W/owner-age.key"
	docker exec "$VPS" age-keygen -y /etc/hostit/age.key
} >"$I/secrets/recipients.txt"
# A well-formed placeholder with made-up values. It is not a credential.
printf '{"a":"%s","t":"00000000-0000-0000-0000-000000000000","s":"%s"}' \
	"00000000000000000000000000000000" "$(head -c 32 /dev/zero | base64)" | base64 -w0 |
	age -R "$I/secrets/recipients.txt" -o "$I/secrets/edge/tunnel-token.age"
git -C "$W/inst" init -q -b main
git -C "$W/inst" add -A
git -C "$W/inst" "${G[@]}" commit -q -S -m "test: instance"
docker exec "$VPS" find /opt/hostit /opt/hostit-instance -mindepth 1 -delete 2>/dev/null
docker cp "$W/product/." "$VPS:/opt/hostit/" >/dev/null
docker cp "$W/inst/." "$VPS:/opt/hostit-instance/" >/dev/null
docker exec "$VPS" chown -R root:root /opt/hostit /opt/hostit-instance
vps hostit bootstrap --check >"$W/check2.log" 2>&1
expect_grep "the installed hostit command runs from the signed checkout" 'check finished: 0 change' "$W/check2.log"

say "lockdown: the guards"
vps hostit lockdown >"$W/lock-a.log" 2>&1
expect_grep "refuses when the session is not SSH over WireGuard" 'did not arrive over WireGuard' "$W/lock-a.log"
docker exec "$HOME_BOX" ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new "tester@$VPS_IP" sudo hostit lockdown --no-confirm >"$W/lock-b.log" 2>&1
expect_grep "refuses an SSH session that came over the public address" 'did not arrive over WireGuard' "$W/lock-b.log"
over_wg sudo hostit lockdown >"$W/lock-c.log" 2>&1
expect_grep "with nobody to confirm, it rolls back" 'rules were removed' "$W/lock-c.log"
expect_fail "after the rollback no firewall table is loaded" docker exec "$VPS" nft list table inet hostit
over_wg sudo hostit lockdown --no-confirm >"$W/lock-d.log" 2>&1
expect_grep "lockdown applies over WireGuard" 'lockdown finished' "$W/lock-d.log"

say "after lockdown"
expect_ok "a new SSH session over the tunnel works" over_wg true
expect_fail "SSH on the public address is closed" tcp_from_home "$VPS_IP" 22
docker save "${CADDY%@*}" "${CFD%@*}" | docker exec -i "$VPS" docker load >/dev/null 2>&1
docker exec "$VPS" docker run -d --name mistake -p 8088:80 "${CADDY%@*}" >/dev/null 2>&1
sleep 3
expect_fail "a container port published by mistake is not reachable" tcp_from_home "$VPS_IP" 8088
docker exec "$VPS" docker rm -f mistake >/dev/null 2>&1

say "the edge stack"
vps hostit edge up >"$W/edge.log" 2>&1
expect_ok "the tunnel token was decrypted into memory for cloudflared" docker exec "$VPS" bash -c '[ "$(stat -c "%a %u" /run/hostit/secrets/edge/tunnel-token)" = "400 65532" ]'
expect_ok "caddy is healthy" docker exec "$VPS" bash -c 'docker ps --filter name=hostit-edge-caddy --format "{{.Status}}" | grep -F "(healthy)"'
expect_ok "hello is healthy" docker exec "$VPS" bash -c 'docker ps --filter name=hostit-edge-hello --format "{{.Status}}" | grep -F "(healthy)"'
expect_ok "caddy routes the hello hostname to the hello page" docker exec "$VPS" docker run --rm --network hostit-edge_proxy --entrypoint sh "${CADDY%@*}" -c 'wget -q -O - --header "Host: hello.example.test" http://caddy/ | grep -F "The edge works"'
expect_ok "site is healthy" docker exec "$VPS" bash -c 'docker ps --filter name=hostit-edge-site --format "{{.Status}}" | grep -F "(healthy)"'
expect_ok "caddy routes the bare domain to the public page" docker exec "$VPS" docker run --rm --network hostit-edge_proxy --entrypoint sh "${CADDY%@*}" -c 'wget -q -O - --header "Host: example.test" http://caddy/ | grep -F "The public page"'
expect_ok "caddy does not serve the public page for www" docker exec "$VPS" docker run --rm --network hostit-edge_proxy --entrypoint sh "${CADDY%@*}" -c '! wget -q -O - --header "Host: www.example.test" http://caddy/ 2>/dev/null | grep -F "The public page"'
expect_fail "caddy answers 404 for any other hostname" docker exec "$VPS" docker run --rm --network hostit-edge_proxy --entrypoint sh "${CADDY%@*}" -c 'wget -q -O /dev/null --header "Host: other.example.test" http://caddy/'
expect_fail "the proxy network has no way out to the internet" docker exec "$VPS" docker run --rm --network hostit-edge_proxy --entrypoint sh "${CADDY%@*}" -c 'nc -z -w 4 1.1.1.1 443'

say "verify --on-server (cloudflared cannot reach Cloudflare here, so edge health is expected to fail)"
vps hostit verify --on-server >"$W/verify-server.log" 2>&1
sed 's/^/      /' "$W/verify-server.log" | cut -c1-150
expect_grep "nine server checks pass" '^9 passed, 1 failed' "$W/verify-server.log"
expect_grep "the one failure is edge health" '^FAIL +45-edge-health' "$W/verify-server.log"
expect_fail "and only for cloudflared: Caddy carries the name it listens on" grep -F 'older Compose file' "$W/verify-server.log"

say "break things on purpose: each check must notice"
docker exec "$VPS" nft flush chain inet hostit forward
f="$(server_fails)"
case "$f" in *30-firewall*50-container-fence*) ok "fence rules removed: caught by the firewall and fence checks" ;; *) bad "fence rules removed: caught ($f)" ;; esac
docker exec "$VPS" systemctl restart hostit-firewall.service

docker exec "$VPS" docker run -d --name mistake -p 8088:80 "${CADDY%@*}" >/dev/null 2>&1
f="$(server_fails)"
case "$f" in *40-containers*) ok "a root container with a published port: caught by the container check" ;; *) bad "a root container with a published port: caught ($f)" ;; esac
docker exec "$VPS" docker rm -f mistake >/dev/null 2>&1

docker exec -d "$VPS" nc -l 0.0.0.0 9999
sleep 1
f="$(server_fails)"
case "$f" in *10-listeners*) ok "an extra listener: caught by the listener check" ;; *) bad "an extra listener: caught ($f)" ;; esac
docker exec "$VPS" pkill -x nc

docker exec "$VPS" bash -c 'printf "PasswordAuthentication yes\n" >/etc/ssh/sshd_config.d/00-aaa.conf'
f="$(server_fails)"
case "$f" in *20-sshd-settings*) ok "a drop-in that turns passwords on: caught by the sshd check" ;; *) bad "a drop-in that turns passwords on: caught ($f)" ;; esac
docker exec "$VPS" unlink /etc/ssh/sshd_config.d/00-aaa.conf

docker exec "$VPS" bash -c 'cd /opt/hostit-instance && echo "# x" >>instance/images.conf && git -c user.name=x -c user.email=x@example.test -c commit.gpgsign=false commit -q -am unsigned'
f="$(server_fails)"
case "$f" in *70-signed-checkouts*) ok "an unsigned commit in the instance checkout: caught by the signature check" ;; *) bad "an unsigned commit in the instance checkout: caught ($f)" ;; esac
docker exec "$VPS" git -C /opt/hostit-instance reset -q --hard HEAD~1

docker exec "$VPS" bash -c 'cd /opt/hostit && echo "# x" >>README.md && git -c user.name=x -c user.email=x@example.test -c commit.gpgsign=false commit -q -am unsigned'
vps hostit verify --on-server >"$W/unsigned-product.log" 2>&1
expect_grep "an unsigned commit in the product checkout: the hostit command refuses to run" 'refusing to run' "$W/unsigned-product.log"
docker exec "$VPS" git -C /opt/hostit reset -q --hard HEAD~1
f="$(server_fails)"
[ -z "${f// /}" ] && ok "after putting everything back, the checks pass again" || bad "after putting everything back, the checks pass again ($f)"

say "verify --from-outside --quick, run from the home machine"
home /root/hostit/verify/verify.sh --from-outside --quick /root/inst/instance.conf >"$W/verify-outside.log" 2>&1
sed 's/^/      /' "$W/verify-outside.log" | cut -c1-150
expect_grep "no common port is open from outside" '^SKIP +10-open-ports +nothing open' "$W/verify-outside.log"
expect_grep "SSH is closed on the public address" '^PASS +20-ssh-public-closed' "$W/verify-outside.log"
expect_grep "SSH works over the tunnel" '^PASS +30-ssh-over-wireguard' "$W/verify-outside.log"

say "apps: three sample apps from one signed commit"
# The sample apps are the pinned Caddy image, which serves a page on port 80
# when started with no arguments. "echo" keeps its own Caddyfile in its data
# folder, so it can answer with the identity header it was given. It answers
# only to its own name, as an app that checks the Host header does, so it is
# healthy only if the health request carries that name.
push_instance() { # MESSAGE: sign what is in $W/inst and move the server's checkout to it
	# The checkout moves with git, as a real fetch does. Replacing the folder
	# would pull the mounted site folders out from under the running containers.
	git -C "$W/inst" add -A
	git -C "$W/inst" "${G[@]}" commit -q -S -m "$1"
	docker exec "$VPS" rm -rf /root/inst-push
	docker cp "$W/inst" "$VPS:/root/inst-push" >/dev/null
	docker exec "$VPS" chown -R root:root /root/inst-push
	docker exec "$VPS" bash -c 'cd /opt/hostit-instance && git fetch -q /root/inst-push main && git reset -q --hard FETCH_HEAD && git clean -qfd'
}
sample_app() { # NAME UID [extra lines]
	local n="$1" u="$2"
	shift 2
	mkdir -p "$I/apps/$n"
	{
		printf 'HOSTIT_APP_IMAGE="%s"\nHOSTIT_APP_PORT="80"\nHOSTIT_APP_USER="%s:%s"\n' "$CADDY" "$u" "$u"
		printf 'HOSTIT_APP_MEMORY="64m"\nHOSTIT_APP_HEALTH="/"\nHOSTIT_APP_TMPFS="/data /config"\n'
		[ "$#" -eq 0 ] || printf '%s\n' "$@"
	} >"$I/apps/$n/app.conf"
}
via_caddy() { # HOST PATH [HEADER]: the body of a request sent through Caddy
	# shellcheck disable=SC2086
	docker exec "$VPS" docker run --rm --network hostit-edge_proxy --entrypoint wget "${CADDY%@*}" \
		-q -T 5 -O - --header "Host: $1" ${3:+--header "$3"} "http://caddy$2"
}
sample_app notes 10101 'HOSTIT_APP_DATA="/srv/notes"' 'HOSTIT_APP_DATA_DISPOSABLE="yes"'
sample_app echo 10102 'HOSTIT_APP_DATA="/etc/caddy"' 'HOSTIT_APP_DATA_DISPOSABLE="yes"' 'HOSTIT_APP_EGRESS="yes"'
sample_app walk 10103 'HOSTIT_APP_PUBLIC_PATH="/walk"'
printf 'http://notes.{$HOSTIT_DOMAIN} {\n\timport hostit_app notes 80\n}\n' >"$I/caddy/sites/notes.caddy"
printf 'http://echo.{$HOSTIT_DOMAIN} {\n\timport hostit_app echo 80\n}\n' >"$I/caddy/sites/echo.caddy"
printf 'import hostit_public walk 80 /walk\n' >"$I/caddy/sites/walk.public"
printf 'http://echo.example.test {\n\trespond "user=[{http.request.header.X-Hostit-User}]"\n}\n:80 {\n\trespond "wrong name" 421\n}\n' >"$W/echo.Caddyfile"
docker exec "$VPS" install -d -m 700 -o 10102 -g 10102 /srv/hostit/data/echo
docker cp "$W/echo.Caddyfile" "$VPS:/srv/hostit/data/echo/Caddyfile" >/dev/null
docker exec "$VPS" chown 10102:10102 /srv/hostit/data/echo/Caddyfile
push_instance "test: three apps"

vps hostit deploy --check >"$W/deploy-check.log" 2>&1
expect_grep "deploy --check finds three apps and no problems" '3 app\(s\) in the instance, no problems' "$W/deploy-check.log"
expect_fail "deploy --check starts nothing" docker exec "$VPS" docker inspect hostit-app-notes
vps hostit deploy --no-fetch >"$W/deploy1.log" 2>&1
sed 's/^/      /' "$W/deploy1.log" | cut -c1-150 | tail -n 22
for a in notes echo walk; do
	expect_grep "deploy starts $a and it answers its health path" "^$a +healthy" "$W/deploy1.log"
done
expect_grep "the container baseline holds for the apps too" '^PASS +40-containers' "$W/deploy1.log"
expect_grep "each app is on its own network" '^PASS +42-app-networks +3 app' "$W/deploy1.log"
expect_grep "each app runs its pinned image and is healthy" '^PASS +46-apps +3 app' "$W/deploy1.log"
expect_fail "deploy waits for Caddy before it runs the checks" grep -F 'caddy is not healthy' "$W/deploy1.log"
expect_grep "adding apps starts Caddy again, to join their networks" 'change: the edge stack started Caddy again' "$W/deploy1.log"
expect_fail "and only once: it is not restarted for the routes as well" grep -F 'restarted Caddy' "$W/deploy1.log"
expect_fail "an app that answers only to its own name refuses any other" docker exec "$VPS" docker exec hostit-edge-caddy-1 wget -q -T 4 -O /dev/null http://echo:80/
expect_ok "each app has a small first process that passes signals on" docker exec "$VPS" bash -c '[ "$(docker inspect --format "{{.HostConfig.Init}}" hostit-app-notes)" = true ]'
expect_ok "caddy routes an app's name to the app" via_caddy notes.example.test /
expect_ok "a public app is served as a path under the bare domain" via_caddy example.test /walk/
via_caddy example.test / >"$W/bare.out" 2>&1
expect_grep "the public page is still at the bare domain" 'The public page' "$W/bare.out"
via_caddy echo.example.test / "Cf-Access-Authenticated-User-Email: pat@example.test" >"$W/echo-a.out" 2>&1
expect_grep "the app is told who signed in" '^user=\[pat@example\.test\]$' "$W/echo-a.out"
via_caddy echo.example.test / "X-Hostit-User: forged@example.test" >"$W/echo-b.out" 2>&1
expect_grep "an identity header sent by the client is replaced" '^user=\[\]$' "$W/echo-b.out"
expect_ok "an app's data folder is made for its own user" docker exec "$VPS" bash -c '[ "$(stat -c "%a %u:%g" /srv/hostit/data/notes)" = "700 10101:10101" ]'
expect_fail "one app cannot reach another" docker exec "$VPS" docker exec hostit-app-notes wget -q -T 4 -O /dev/null --header "Host: echo.example.test" http://hostit-app-echo/
ECHO_IP="$(docker exec "$VPS" docker inspect hostit-app-echo --format '{{(index .NetworkSettings.Networks "hostit-app-echo").IPAddress}}')"
expect_fail "not even by address" docker exec "$VPS" docker exec hostit-app-notes wget -q -T 4 -O /dev/null --header "Host: echo.example.test" "http://$ECHO_IP/"
CADDY_ON_NOTES="$(docker exec "$VPS" docker inspect hostit-edge-caddy-1 --format '{{(index .NetworkSettings.Networks "hostit-app-notes").IPAddress}}')"
expect_ok "Caddy is on the app's network, to pass requests on" test -n "$CADDY_ON_NOTES"
expect_fail "an app cannot ask Caddy for another app, by name" docker exec "$VPS" docker exec hostit-app-notes wget -q -T 4 -O /dev/null --header "Host: echo.example.test" http://caddy/
expect_fail "or by Caddy's address on the app's own network" docker exec "$VPS" docker exec hostit-app-notes wget -q -T 4 -O /dev/null --header "Host: echo.example.test" "http://$CADDY_ON_NOTES/"
expect_fail "an app has no way out unless it asks" docker exec "$VPS" docker exec hostit-app-notes sh -c 'ip route | grep -q default'
expect_ok "an app that asks gets a way out" docker exec "$VPS" docker exec hostit-app-echo sh -c 'ip route | grep -q default'
vps hostit deploy --no-fetch >"$W/deploy2.log" 2>&1
expect_fail "a second deploy changes nothing" grep -F 'change:' "$W/deploy2.log"
vps hostit app status >"$W/app-status.log" 2>&1
expect_grep "hostit app status lists the apps" '^walk +healthy' "$W/app-status.log"
expect_grep "and asks each one by its own name" '^echo +healthy' "$W/app-status.log"
# A change to the routes alone: Caddy keeps its networks, so nothing starts it
# again but the restart that loads the site files.
printf 'http://also.{$HOSTIT_DOMAIN} {\n\timport hostit_app notes 80\n}\n' >"$I/caddy/sites/also.caddy"
push_instance "test: one more name for notes"
vps hostit deploy --no-fetch >"$W/deploy-route.log" 2>&1
expect_grep "a change to the routes alone restarts Caddy" 'change: restarted Caddy' "$W/deploy-route.log"
expect_fail "and the edge stack did not start it a second time" grep -F 'the edge stack started Caddy again' "$W/deploy-route.log"
expect_ok "the new route works" via_caddy also.example.test /
expect_fail "deploy waits for the restarted Caddy before it runs the checks" grep -F 'caddy is not healthy' "$W/deploy-route.log"
rm "$I/caddy/sites/also.caddy"

say "apps: a bad commit is refused before anything changes"
refused() { # NAME PATTERN: commit what is in $W/inst, expect deploy to refuse it
	push_instance "test: $1"
	vps hostit deploy --no-fetch >"$W/refused.log" 2>&1
	if grep -Eq -- "$2" "$W/refused.log" && grep -Fq 'Nothing was changed' "$W/refused.log"; then ok "$1"; else
		bad "$1"
		tail -n 4 "$W/refused.log"
	fi
}
cp "$I/apps/notes/app.conf" "$W/notes.keep"
sed -i 's/@sha256:[0-9a-f]*//' "$I/apps/notes/app.conf"
refused "an image that is not pinned by digest is refused" 'notes: HOSTIT_APP_IMAGE'
cp "$W/notes.keep" "$I/apps/notes/app.conf"
sed -i 's/DISPOSABLE="yes"/DISPOSABLE="no"/' "$I/apps/notes/app.conf"
refused "data that is not disposable is refused until backups exist" 'backups do not exist yet'
cp "$W/notes.keep" "$I/apps/notes/app.conf"
printf 'http://broken.{$HOSTIT_DOMAIN} {\n\tno_such_directive\n}\n' >"$I/caddy/sites/broken.caddy"
refused "a site file Caddy cannot load is refused" 'site files do not load'
rm "$I/caddy/sites/broken.caddy"
cp "$I/caddy/sites/site.caddy" "$W/site.keep"
sed -i '/\*\.public/d' "$I/caddy/sites/site.caddy"
refused "a public app whose route nothing imports is refused" 'walk: no route in the site files sends requests to walk:80'
cp "$W/site.keep" "$I/caddy/sites/site.caddy"
cp "$I/caddy/sites/notes.caddy" "$W/notes-site.keep"
sed -i 's/hostit_app notes 80/hostit_app notes 81/' "$I/caddy/sites/notes.caddy"
refused "a site file that sends requests to the wrong port is refused" 'notes: no route in the site files sends requests to notes:80'
cp "$W/notes-site.keep" "$I/caddy/sites/notes.caddy"
expect_ok "the apps kept running through the refusals" via_caddy notes.example.test /

say "apps: break things on purpose"
push_instance "test: back to three good apps"
vps hostit deploy --no-fetch >"$W/deploy3.log" 2>&1
expect_grep "the good commit is deployed, not refused" '^notes +healthy' "$W/deploy3.log"
expect_fail "the extra name from before is gone" via_caddy also.example.test /
f="$(server_fails)"
[ -z "${f// /}" ] && ok "with the good commit back, the checks pass" || bad "with the good commit back, the checks pass ($f)"
docker exec "$VPS" docker network connect hostit-app-echo hostit-app-notes
f="$(server_fails)"
case "$f" in *42-app-networks*) ok "an app joined to another app's network: caught by the network check" ;; *) bad "an app joined to another app's network: caught ($f)" ;; esac
docker exec "$VPS" docker network disconnect hostit-app-echo hostit-app-notes
docker exec "$VPS" docker stop hostit-app-walk >/dev/null
f="$(server_fails)"
case "$f" in *46-apps*) ok "a stopped app: caught by the apps check" ;; *) bad "a stopped app: caught ($f)" ;; esac
docker exec "$VPS" docker start hostit-app-walk >/dev/null
# Caddy told to listen everywhere again, as it did before it was limited to
# the tunnel side. The signature check fails too, since the file was edited.
docker exec "$VPS" sed -i '/default_bind/d' /opt/hostit/stacks/edge/Caddyfile
docker exec "$VPS" docker restart hostit-edge-caddy-1 >/dev/null
sleep 3
f="$(server_fails)"
case "$f" in *42-app-networks*) ok "Caddy listening on the app networks: caught by the network check" ;; *) bad "Caddy listening on the app networks: caught ($f)" ;; esac
docker exec "$VPS" git -C /opt/hostit checkout -q -- stacks/edge/Caddyfile
docker exec "$VPS" docker restart hostit-edge-caddy-1 >/dev/null
sleep 3
f="$(server_fails)"
[ -z "${f// /}" ] && ok "after putting the apps back, the checks pass again" || bad "after putting the apps back, the checks pass again ($f)"

say "apps: removing an app keeps its data"
rm -r "$I/apps/notes" "$I/caddy/sites/notes.caddy"
push_instance "test: remove notes"
vps hostit deploy --no-fetch >"$W/deploy4.log" 2>&1
expect_fail "the removed app's container is gone" docker exec "$VPS" docker inspect hostit-app-notes
expect_fail "its network is gone" docker exec "$VPS" docker network inspect hostit-app-notes
expect_ok "its data was moved aside, not deleted" docker exec "$VPS" bash -c 'ls -d /srv/hostit/data/.removed/notes-* >/dev/null && [ ! -e /srv/hostit/data/notes ]'
expect_fail "its name no longer routes anywhere" via_caddy notes.example.test /
expect_ok "the other apps are untouched" via_caddy example.test /walk/

say "reboot the server"
docker restart "$VPS" >/dev/null
sleep 12
expect_ok "the firewall table is loaded at boot" docker exec "$VPS" nft list table inet hostit
expect_ok "secrets were decrypted before Docker started" docker exec "$VPS" bash -c '[ "$(systemctl show -p ActiveEnterTimestampMonotonic --value hostit-secrets.service)" -lt "$(systemctl show -p ActiveEnterTimestampMonotonic --value docker.service)" ]'
expect_fail "SSH on the public address is still closed" tcp_from_home "$VPS_IP" 22
back=1
for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
	if over_wg true >/dev/null 2>&1; then
		back=0
		break
	fi
	sleep 5
done
[ "$back" -eq 0 ] && ok "SSH over the tunnel comes back within a minute" || bad "SSH over the tunnel comes back within a minute"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
