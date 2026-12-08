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
# Then backups: it sets up who can read them, makes sets, pulls them to a
# vault on the home machine over WireGuard, lets an app keep data that
# matters, breaks the backups in each way the check knows, restores the app's
# data from the vault, feeds the restore an archive it must refuse, and cuts a
# run short while an app is slow to stop.
#
# What it cannot prove, because a container is not a VPS:
#   - containers coming back after a reboot (the test server's Docker storage
#     is memory only, so the reboot here starts with no containers)
#   - with that, "hostit backup recover" starting an app at boot. It is shown
#     starting one on the running server, and at boot only that the unit runs
#   - the nightly timer firing by itself. The unit it starts is run by hand
#   - a vault on a network share, and the home scripts in Git Bash on Windows
#   - "hostit deploy" fetching from GitHub, and with it the step that puts the
#     checkout back after a refused commit. Deploys here use --no-fetch
#   - the Cloudflare side (no tunnel, no Access), so cloudflared never turns
#     healthy and the two Access checks are not run
#   - kernel WireGuard (it uses the userspace implementation)
#   - swap and time sync (both are skipped through HOSTIT_TEST_CONTAINER)
#
# Needs: docker, git, ssh-keygen, wg, age, tar. Takes about a quarter of an
# hour.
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
HOME_IMG=hostit-test-home-image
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
expect_rc() { # NAME STATUS COMMAND...: the command must end with exactly this status
	local name="$1" want="$2" rc=0
	shift 2
	"$@" >/dev/null 2>&1 || rc=$?
	if [ "$rc" -eq "$want" ]; then ok "$name"; else bad "$name (status $rc, not $want)"; fi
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
# The home machine gets age on top of what the server image has. The server
# does not, so that bootstrap is the one to install it there.
docker build -q --target server -t "$IMG" "$ROOT/test/integration" >/dev/null &&
	docker build -q --target home -t "$HOME_IMG" "$ROOT/test/integration" >/dev/null || {
	echo "could not build the test images"
	exit 1
}
docker pull -q "${CADDY%@*}" >/dev/null 2>&1
docker pull -q "${CFD%@*}" >/dev/null 2>&1
docker rm -f "$VPS" "$HOME_BOX" >/dev/null 2>&1
RUN=(--privileged --cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw --tmpfs /run --tmpfs /run/lock --tmpfs /tmp)
docker run -d --name "$VPS" --hostname vps "${RUN[@]}" --tmpfs /var/lib/docker:exec --tmpfs /var/lib/containerd:exec "$IMG" >/dev/null
docker run -d --name "$HOME_BOX" --hostname home "${RUN[@]}" "$HOME_IMG" >/dev/null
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
# The nightly backup is set half a day away, so the timer never fires in the
# middle of this test and takes the lock from a step that expects to get it.
BACKUP_HOUR="$(date -u -d '12 hours' +%H)"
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
HOSTIT_BACKUP_ONCALENDAR="*-*-* $BACKUP_HOUR:30:00"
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
expect_ok "the nightly backup timer is enabled and waiting" docker exec "$VPS" bash -c 'systemctl is-enabled -q hostit-backup.timer && systemctl is-active -q hostit-backup.timer'
expect_ok "it fires when the instance says" docker exec "$VPS" grep -qx "OnCalendar=\*-\*-\* $BACKUP_HOUR:30:00" /etc/systemd/system/hostit-backup.timer
expect_ok "the unit that starts apps a backup left stopped is enabled for boot" docker exec "$VPS" systemctl is-enabled -q hostit-backup-recover.service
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
expect_grep "nine server checks pass, and three have nothing to check yet" '^9 passed, 1 failed, 3 skipped$' "$W/verify-server.log"
expect_grep "the one failure is edge health" '^FAIL +45-edge-health' "$W/verify-server.log"
expect_grep "the backup check is skipped: backups are off and no app keeps data that matters" '^SKIP +47-backups +backups are not configured and no app keeps data that matters' "$W/verify-server.log"
expect_grep "with the backup units installed, nothing is left to change" '^PASS +80-nothing-left-to-change' "$W/verify-server.log"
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
printf 'http://echo.example.test {\n\trespond "user=[{http.request.header.X-Hostit-User}]"\n}\nhttp://open.example.test {\n\trespond "open=[{http.request.header.X-Hostit-User}]"\n}\n:80 {\n\trespond "wrong name" 421\n}\n' >"$W/echo.Caddyfile"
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
expect_grep "apps whose data is disposable leave the backup check skipped" '^SKIP +47-backups' "$W/deploy1.log"
expect_grep "so eleven checks pass, one fails and one is skipped" '^11 passed, 1 failed, 1 skipped$' "$W/deploy1.log"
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
refused "data that is not disposable is refused while the instance lists no key for backups" 'notes: keeps data in /srv/notes and backups are not ready: backup/recipients.txt holds no key'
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

say "apps: a public app moves from a path to a name of its own"
# What the move takes on the server. The other half is at Cloudflare, where
# the login is switched off for that one name, and this test cannot reach it.
sed -i 's|^HOSTIT_APP_PUBLIC_PATH="/walk"$|HOSTIT_APP_PUBLIC_NAME="yes"|' "$I/apps/walk/app.conf"
rm "$I/caddy/sites/walk.public"
printf 'http://walk.{$HOSTIT_DOMAIN} {\n\timport hostit_app walk 80\n}\n' >"$I/caddy/sites/walk.caddy"
refused "a public app whose route is the one for apps behind the login is refused" "walk: a public app's site file must use the public route"
expect_ok "and it is still served at its path, as before" via_caddy example.test /walk/
printf 'http://walk.{$HOSTIT_DOMAIN} {\n\timport hostit_open walk 80\n}\n' >"$I/caddy/sites/walk.caddy"
# A second name for echo over the public route, to see from the app's side
# what the route passes on.
printf 'http://open.{$HOSTIT_DOMAIN} {\n\timport hostit_open echo 80\n}\n' >"$I/caddy/sites/open.caddy"
push_instance "test: walk at a name of its own"
vps hostit deploy --no-fetch >"$W/deploy-open.log" 2>&1
expect_grep "the app is healthy when asked by its own name" '^walk +healthy' "$W/deploy-open.log"
expect_ok "caddy routes the public name to the app" via_caddy walk.example.test /
expect_fail "and the path under the bare domain is gone" via_caddy example.test /walk/
via_caddy example.test / >"$W/bare2.out" 2>&1
expect_grep "the public page is still at the bare domain" 'The public page' "$W/bare2.out"
via_caddy open.example.test / "X-Hostit-User: forged@example.test" >"$W/open-a.out" 2>&1
expect_grep "the public route throws away an identity header sent by the client" '^open=\[\]$' "$W/open-a.out"
via_caddy open.example.test / "Cf-Access-Authenticated-User-Email: forged@example.test" >"$W/open-b.out" 2>&1
expect_grep "and never makes one from the login's own header" '^open=\[\]$' "$W/open-b.out"
via_caddy echo.example.test / "Cf-Access-Authenticated-User-Email: pat@example.test" >"$W/echo-c.out" 2>&1
expect_grep "an app behind the login is still told who signed in" '^user=\[pat@example\.test\]$' "$W/echo-c.out"
f="$(server_fails)"
[ -z "${f// /}" ] && ok "the server checks pass with a public app at its own name" || bad "the server checks pass with a public app at its own name ($f)"
rm "$I/caddy/sites/open.caddy"

say "backups: off until the instance says who can read them"
B=/var/lib/hostit/backup
D=/srv/hostit/data
PULL=(/root/hostit/home/backup-pull.sh --server tester@10.77.0.1 --vault /root/vault)
RESTORE=(/root/hostit/home/backup-restore.sh --vault /root/vault --key /root/backup-age.key)
vsh() { # SCRIPT [ARG...]: a line of bash on the server, which sees $B, $D and the arguments
	local script="$1"
	shift
	docker exec -e "B=$B" -e "D=$D" "$VPS" bash -c "$script" _ "$@"
}
over_wg_in() { docker exec -i "$HOME_BOX" ssh -o BatchMode=yes -o ConnectTimeout=10 tester@10.77.0.1 "$@"; }
logged() { # FILE COMMAND...: runs the command, keeps what it said, returns its status
	local file="$1"
	shift
	"$@" >"$file" 2>&1
}
stamp() { date -u ${1:+-d "$1"} +%Y%m%dT%H%M%SZ; } # [WHEN]: a moment written the way a set is named
answers() { # HOST: waits up to half a minute for an app to answer through Caddy
	local _
	for _ in 1 2 3 4 5 6 7 8 9 10; do
		via_caddy "$1" / >/dev/null 2>&1 && return 0
		sleep 3
	done
	return 1
}
verify_now() { vps hostit verify --on-server >"$W/verify-now.log" 2>&1; }
fails_now() { awk '$1 == "FAIL" && $2 != "45-edge-health" { print $2 }' "$W/verify-now.log" | tr '\n' ' '; }
backup_check_fails() { # NAME PATTERN: runs the server checks. The backup check must fail and say this
	verify_now
	if grep -Eq -- "^FAIL +47-backups .*$2" "$W/verify-now.log"; then ok "$1"; else
		bad "$1"
		grep -F 47-backups "$W/verify-now.log" | cut -c1-300
	fi
}
started_at() { docker exec "$VPS" docker inspect --format '{{.State.StartedAt}}' "hostit-app-$1" 2>/dev/null; }

vps hostit backup run >"$W/backup-off.log" 2>&1
expect_grep "with no key listed, a backup run says so and does nothing" 'backups are not configured: backup/recipients\.txt holds no key\. Nothing to do' "$W/backup-off.log"
expect_ok "the nightly unit ends well all the same" docker exec "$VPS" systemctl start hostit-backup.service
expect_ok "neither left a set or a record of a run" vsh '[ -z "$(ls -A "$B/sets")" ] && [ ! -e "$B/last-run" ]'

age-keygen -o "$W/backup-age.key" 2>/dev/null
BACKUP_PUB="$(age-keygen -y "$W/backup-age.key")"
{
	printf '%s\n' "$BACKUP_PUB"
	docker exec "$VPS" age-keygen -y /etc/hostit/age.key
} >"$I/backup/recipients.txt"
refused "a backup key list that names the server's own key is refused" "backups: backup/recipients\.txt line 2 is this server's own key"
printf '%s\nnot a key\n' "$BACKUP_PUB" >"$I/backup/recipients.txt"
refused "a backup key list with a line that is not a key is refused" 'backups: backup/recipients\.txt line 2 is not an age public key'
backup_check_fails "while that commit is checked out, the backup check fails" 'backup/recipients\.txt line 2 is not an age public key'
vps hostit backup run >"$W/backup-broken.log" 2>&1
expect_grep "and a backup run refuses to encrypt to such a list" 'refused: backup/recipients\.txt line 2 is not an age public key' "$W/backup-broken.log"

printf '# The owner. A key made for this test.\n%s\n' "$BACKUP_PUB" >"$I/backup/recipients.txt"
sample_app journal 10104 'HOSTIT_APP_DATA="/srv/journal"'
printf 'http://journal.{$HOSTIT_DOMAIN} {\n\timport hostit_app journal 80\n}\n' >"$I/caddy/sites/journal.caddy"
refused "with a key listed but no set in the vault, data that matters is still refused" 'journal: keeps data in /srv/journal and backups are not ready: no backup set has been pulled to the vault and opened there yet'
mkdir "$W/journal.keep"
mv "$I/apps/journal" "$W/journal.keep/app"
mv "$I/caddy/sites/journal.caddy" "$W/journal.keep/journal.caddy"
push_instance "test: backups are configured"
vps hostit deploy --no-fetch >"$W/deploy-backups-on.log" 2>&1
expect_grep "the commit that lists a key is deployed" '^echo +healthy' "$W/deploy-backups-on.log"
expect_grep "and from then on the backup check fails until a set exists" '^FAIL +47-backups .*there is no complete backup set yet\. Run: sudo hostit backup run' "$W/deploy-backups-on.log"

say "backups: the first set, and the pull that proves it opens"
vps hostit backup run >"$W/backup-run1.log" 2>&1
expect_grep "the first run makes a whole set with no app in it" 'backup set [0-9TZ]+ is complete: 0 app\(s\)' "$W/backup-run1.log"
vps hostit backup list >"$W/backup-list1.log" 2>/dev/null
SET1="$(awk 'NR == 1 { print $1 }' "$W/backup-list1.log")"
expect_grep "the set holds the canary alone and waits for the vault" '^[0-9]{8}T[0-9]{6}Z waiting 1 [0-9]+$' "$W/backup-list1.log"
expect_ok "its manifest lists the canary and ends with end" vsh 'grep -Eq "^file hostit-canary\.tar\.gz\.age [0-9]+ [0-9a-f]{64}$" "$B/sets/$1/manifest" && [ "$(tail -n 1 "$B/sets/$1/manifest")" = end ]' "$SET1"
expect_ok "the state folder and the set are for root alone" vsh '[ "$(stat -c "%a %U" "$B")" = "700 root" ] && [ "$(stat -c "%a %U" "$B/sets/$1")" = "700 root" ]' "$SET1"
expect_fail "the server's own key does not open a set the server made" vsh 'age -d -i /etc/hostit/age.key -o /dev/null "$B/sets/$1/hostit-canary.tar.gz.age"' "$SET1"

home mkdir -p /root/vault /root/not-a-vault
docker cp "$W/backup-age.key" "$HOME_BOX:/root/backup-age.key" >/dev/null
home chown root:root /root/backup-age.key
home chmod 600 /root/backup-age.key
home bash -c 'age-keygen -o /root/other-age.key 2>/dev/null'
expect_fail "the pull refuses a folder that was never made a vault" home /root/hostit/home/backup-pull.sh --server tester@10.77.0.1 --vault /root/not-a-vault
expect_ok "a vault is made once, with --init" home /root/hostit/home/backup-pull.sh --vault /root/vault --init
expect_fail "a pull with a key that does not open the set fails" logged "$W/pull-other-key.log" home "${PULL[@]}" --verify-key /root/other-age.key
expect_grep "it says why" "refused $SET1: a file in it does not open with the key given" "$W/pull-other-key.log"
expect_fail "the set was not taken into the vault" home test -e "/root/vault/sets/$SET1"
expect_ok "and the server was told nothing" vsh '[ -z "$(ls -A "$B/acked")" ]'
expect_ok "the pull over WireGuard, with the right key, ends well" logged "$W/pull1.log" home "${PULL[@]}" --verify-key /root/backup-age.key
sed 's/^/      /' "$W/pull1.log" | cut -c1-150
expect_grep "it took the set" "pulled $SET1: 1 file\(s\)" "$W/pull1.log"
expect_grep "and told the server the set was opened" "told the server that the vault holds $SET1 and opened it" "$W/pull1.log"
sum_vps="$(vsh 'sha256sum <"$B/sets/$1/hostit-canary.tar.gz.age"' "$SET1")"
sum_home="$(home bash -c 'sha256sum <"/root/vault/sets/$1/hostit-canary.tar.gz.age"' _ "$SET1")"
[ -n "$sum_vps" ] && [ "$sum_vps" = "$sum_home" ] && ok "the vault's copy is the server's, byte for byte" || bad "the vault's copy is the server's, byte for byte"
expect_ok "the vault notes the outcome of its last pull" home grep -Eq "^[0-9TZ]+ ok $SET1\$" /root/vault/last-pull
expect_ok "the server has it on record that the vault opened the set" vsh 'grep -Eq "^[0-9]{8}T[0-9]{6}Z opened$" "$B/acked/$1"' "$SET1"
vps hostit backup list >"$W/backup-list1b.log" 2>/dev/null
expect_grep "the list shows the set as held by the vault" "^$SET1 acked 1 [0-9]+\$" "$W/backup-list1b.log"

say "backups: an app may now keep data that matters"
mv "$W/journal.keep/app" "$I/apps/journal"
mv "$W/journal.keep/journal.caddy" "$I/caddy/sites/journal.caddy"
push_instance "test: an app that keeps data"
vps hostit deploy --no-fetch >"$W/deploy-journal.log" 2>&1
sed 's/^/      /' "$W/deploy-journal.log" | cut -c1-150 | tail -n 22
expect_grep "with a set pulled and opened, the app deploys" '^journal +healthy' "$W/deploy-journal.log"
expect_grep "the apps check accepts data that is backed up" '^PASS +46-apps +3 app' "$W/deploy-journal.log"
expect_grep "the backup check excuses the new app until the next set" "^PASS +47-backups +the newest set, $SET1, holds 0 app\(s\); the vault holds $SET1" "$W/deploy-journal.log"
expect_grep "twelve checks pass, edge health fails, none is skipped" '^12 passed, 1 failed, 0 skipped$' "$W/deploy-journal.log"
expect_ok "deploy noted since when the app keeps data" vsh 'grep -Eq "^[0-9]{8}T[0-9]{6}Z$" "$B/since/journal"'
vsh 'printf "first\n" >"$D/journal/known.txt" && chown 10104:10104 "$D/journal/known.txt"'

started="$(started_at journal)"
expect_ok "the nightly unit runs a backup to its end" docker exec "$VPS" systemctl start hostit-backup.service
vps hostit backup list >"$W/backup-list2.log" 2>/dev/null
SET2="$(awk 'END { print $1 }' "$W/backup-list2.log")"
[ -n "$SET2" ] && [ "$SET2" != "$SET1" ] && ok "it made a second set" || bad "it made a second set"
expect_grep "the new set holds the app and the canary" "^$SET2 waiting 2 [0-9]+\$" "$W/backup-list2.log"
now="$(started_at journal)"
[ -n "$started" ] && [ -n "$now" ] && [ "$now" != "$started" ] && ok "the app was stopped for the copy and started again" || bad "the app was stopped for the copy and started again"
expect_ok "it answers again" answers journal.example.test
expect_ok "no app is left marked as stopped" vsh '[ -z "$(ls -A "$B/stopped")" ]'
expect_ok "the run is on record as good" vsh 'grep -Eq "^[0-9TZ]+ ok $1\$" "$B/last-run"' "$SET2"
expect_fail "the server cannot open the app's backup either" vsh 'age -d -i /etc/hostit/age.key -o /dev/null "$B/sets/$1/journal.tar.gz.age"' "$SET2"

expect_ok "a pull with no key at hand takes the new set too" logged "$W/pull2.log" home "${PULL[@]}"
expect_grep "it took only the new set" "pulled $SET2: 2 file\(s\)" "$W/pull2.log"
expect_fail "and did not fetch the first one again" grep -F "pulled $SET1" "$W/pull2.log"
expect_ok "the server has the set on record as held, not as opened" vsh 'grep -Eq " plain\$" "$B/acked/$1"' "$SET2"
verify_now
expect_grep "the backup check passes: the app is in the newest set and the vault holds it" "^PASS +47-backups +the newest set, $SET2, holds 1 app\(s\); the vault holds $SET2, 0 hour\(s\) old" "$W/verify-now.log"
f="$(fails_now)"
[ -z "${f// /}" ] && ok "and so does every other check" || bad "and so does every other check ($f)"
expect_ok "backup-restore.sh --check opens the app's backup at home" logged "$W/restore-check.log" home "${RESTORE[@]}" --check --server tester@10.77.0.1 journal
expect_grep "it counts what the backup holds" "it opens: the backup of journal in set $SET2 holds [0-9]+ entries" "$W/restore-check.log"
expect_ok "and the server now has that set on record as opened" vsh 'grep -Eq " opened\$" "$B/acked/$1"' "$SET2"
expect_ok "with no app named, --check opens the canary" logged "$W/restore-canary.log" home "${RESTORE[@]}" --check
expect_grep "which names its set" "the canary of set $SET2 decrypts with that key and names its set" "$W/restore-canary.log"
expect_fail "--check fails with a key that does not open the backup" home /root/hostit/home/backup-restore.sh --vault /root/vault --key /root/other-age.key --check journal
vps hostit backup status >"$W/backup-status.log" 2>&1
expect_grep "hostit backup status shows the newest set" "^newest set +$SET2 " "$W/backup-status.log"
expect_grep "and the app it holds" '^ +holds +journal$' "$W/backup-status.log"
over_wg sudo hostit backup status --line >"$W/backup-status-line.log" 2>/dev/null
expect_grep "status --line is one line for the home script" "^configured ok $SET2 $SET2\$" "$W/backup-status-line.log"
expect_rc "send refuses a file name that climbs out of the set" 2 over_wg sudo hostit backup send "$SET2" ../../last-run
expect_rc "send has a status of its own for a set that is not there" 3 over_wg sudo hostit backup send 20200101T000000Z manifest

say "backups: break things on purpose, and the backup check must notice"
# An app that a copy stopped and never started again.
vsh 'date -u +%Y%m%dT%H%M%SZ >"$B/stopped/journal" && docker stop -t 5 hostit-app-journal >/dev/null'
backup_check_fails "an app left stopped, with its marker: caught" 'journal was stopped for a backup or a restore and is still marked as stopped'
vps hostit backup recover >"$W/recover.log" 2>&1
expect_grep "hostit backup recover starts the app" 'change: started journal' "$W/recover.log"
expect_ok "and takes the marker away" vsh '[ ! -e "$B/stopped/journal" ]'
expect_ok "the app answers again" answers journal.example.test

docker exec "$VPS" systemctl disable -q --now hostit-backup.timer
backup_check_fails "the nightly timer turned off: caught" 'the nightly backup timer is not enabled'
f="$(fails_now)"
case "$f" in *80-nothing-left-to-change*) ok "and bootstrap would turn it on again" ;; *) bad "and bootstrap would turn it on again ($f)" ;; esac
docker exec "$VPS" systemctl enable -q --now hostit-backup.timer

# Ages are read from the names of sets and from what the markers hold, so
# the test can make any of them old or new by writing a name.
#
# A newer set that holds the canary alone, as if the app had been left out.
NEWER="$(stamp)"
vsh 'cp -a "$B/sets/$1" "$B/sets/$2" && sed -i "s/^set .*/set $2/" "$B/sets/$2/manifest"' "$SET1" "$NEWER"
backup_check_fails "an app that is not in the newest set: caught" 'journal keeps data that matters and is not in the newest backup set'
vsh 'cp "$B/since/journal" /root/since.keep && printf "%s\n" "$1" >"$B/since/journal"' "$(stamp '1 hour')"
verify_now
expect_grep "unless deploy first saw the app after that set was made" "^PASS +47-backups +the newest set, $NEWER, holds 0 app" "$W/verify-now.log"
vsh 'cp /root/since.keep "$B/since/journal" && rm -rf "$B/sets/$1"' "$NEWER"

OLD="$(stamp '31 hours ago')"
vsh 'mv "$B/sets" "$B/sets.keep" && install -d -m 700 "$B/sets" && cp -a "$B/sets.keep/$1" "$B/sets/$2" && sed -i "s/^set .*/set $2/" "$B/sets/$2/manifest"' "$SET2" "$OLD"
backup_check_fails "a newest set made 31 hours ago: caught" "the newest backup set, $OLD, is older than 30 hours"
vsh 'rm -rf "$B/sets" && mv "$B/sets.keep" "$B/sets"'

OLD="$(stamp '55 hours ago')"
vsh 'mv "$B/acked" "$B/acked.keep" && install -d -m 700 "$B/acked" && printf "%s opened\n" "$1" >"$B/acked/$1"' "$OLD"
backup_check_fails "a vault whose newest set is 55 hours old: caught" "the newest set the vault says it holds, $OLD, is older than 54 hours"
vsh 'rm -f "$B/acked/"* && printf "%s plain\n" "$1" >"$B/acked/$1"' "$SET2"
backup_check_fails "a vault that holds sets but never opened one: caught" 'no backup has been opened with a key yet'
f="$(fails_now)"
case "$f" in *46-apps*) ok "and the apps check says the app's data is not covered" ;; *) bad "and the apps check says the app's data is not covered ($f)" ;; esac
vsh 'rm -rf "$B/acked" && mv "$B/acked.keep" "$B/acked"'

vsh 'cp "$B/last-run" /root/last-run.keep && printf "%s failed - the disk was full\n" "$1" >"$B/last-run"' "$(stamp)"
backup_check_fails "a nightly run that failed: caught, with its reason" 'the last backup run failed: the disk was full'
vsh 'cp /root/last-run.keep "$B/last-run"'

vsh 'chmod 755 "$B"'
backup_check_fails "a state folder that others can look into: caught" 'is not mode 700 owned by root'
vsh 'chmod 700 "$B"'
f="$(server_fails)"
[ -z "${f// /}" ] && ok "after putting the backups back, the checks pass again" || bad "after putting the backups back, the checks pass again ($f)"

say "backups: restore an app's data from the vault"
vsh 'printf "second\n" >"$D/journal/known.txt" && printf "x\n" >"$D/journal/extra.txt" && chown 10104:10104 "$D/journal/extra.txt"'
expect_fail "a set that does not hold the app cannot be named for its restore" home "${RESTORE[@]}" --server tester@10.77.0.1 --set "$SET1" journal
expect_ok "backup-restore.sh sends the app's data back over WireGuard" logged "$W/restore.log" home "${RESTORE[@]}" --server tester@10.77.0.1 journal
sed 's/^/      /' "$W/restore.log" | cut -c1-150
expect_grep "it says which set it uses before it sends anything" "using set $SET2, made [0-9-]+ [0-9:]+ UTC: journal\.tar\.gz\.age, [0-9]+ bytes" "$W/restore.log"
expect_grep "the server waits for the app to answer on the restored data" 'journal is healthy on the restored data' "$W/restore.log"
expect_ok "the content from the backup is back, and what came after it is gone" vsh '[ "$(cat "$D/journal/known.txt")" = first ] && [ ! -e "$D/journal/extra.txt" ]'
expect_ok "the folder and what is in it belong to the app's user" vsh '[ "$(stat -c "%a %u:%g" "$D/journal")" = "700 10104:10104" ] && [ "$(stat -c "%u:%g" "$D/journal/known.txt")" = "10104:10104" ]'
expect_ok "the running app sees the restored folder" docker exec "$VPS" docker exec hostit-app-journal grep -qx first /srv/journal/known.txt
expect_ok "the folder from before is kept, with what it held" vsh '[ "$(cat "$D"/.replaced/journal-*/known.txt)" = second ] && [ -e "$D"/.replaced/journal-*/extra.txt ] && [ "$(stat -c "%a %U" "$D/.replaced")" = "700 root" ]'
expect_ok "nothing of the restore is left lying beside the data" vsh '[ -z "$(ls -d "$D"/.restore-* 2>/dev/null)" ] && [ ! -e "$B/stopped/journal" ]'
expect_ok "the app answers" answers journal.example.test
f="$(server_fails)"
[ -z "${f// /}" ] && ok "after the restore, the checks pass" || bad "after the restore, the checks pass ($f)"

say "backups: an archive that reaches outside the app's folder is refused"
mkdir -p "$W/bad/journal"
printf 'third\n' >"$W/bad/journal/known.txt"
printf 'x\n' >"$W/bad/escape"
tar -C "$W/bad" -P -czf "$W/bad-dots.tar.gz" journal journal/../escape 2>/dev/null
tar -C "$W/bad" -czf "$W/bad-outside.tar.gz" journal escape
expect_ok "the first test archive does hold an entry with .. in its path" bash -c 'tar -tzf "$1" | grep -qxF journal/../escape' _ "$W/bad-dots.tar.gz"
started="$(started_at journal)"
before="$(vsh 'ls -A "$D" "$D/.replaced"')"
expect_fail "sent the way a restore arrives, it is turned down" logged "$W/restore-bad1.log" over_wg_in sudo hostit backup restore journal <"$W/bad-dots.tar.gz"
expect_grep "the server says which entry and that nothing changed" 'refused: entry [0-9]+ is outside journal/ or has a \.\. in its path\. Nothing was changed' "$W/restore-bad1.log"
logged "$W/restore-bad2.log" docker exec -i "$VPS" hostit backup restore journal <"$W/bad-outside.tar.gz"
expect_grep "an entry beside the app's folder is refused" 'refused: entry [0-9]+ is outside journal/ or has a \.\. in its path\. Nothing was changed' "$W/restore-bad2.log"
printf 'not an archive\n' | logged "$W/restore-bad3.log" docker exec -i "$VPS" hostit backup restore journal
expect_grep "input that is no archive is refused" 'refused: it is not a gzip-compressed tar archive, or it is cut short\. Nothing was changed' "$W/restore-bad3.log"
[ -n "$started" ] && [ "$(started_at journal)" = "$started" ] && ok "the app was never stopped for any of them" || bad "the app was never stopped for any of them"
expect_ok "its data is as it was" vsh '[ "$(cat "$D/journal/known.txt")" = first ]'
[ "$(vsh 'ls -A "$D" "$D/.replaced"')" = "$before" ] && ok "and nothing was added or set aside" || bad "and nothing was added or set aside"

say "backups: a run cut short while it waits for an app to stop"
# The app is told to take ten seconds over a stop, through the admin address
# Caddy keeps on loopback inside its container. The setting is gone when the
# container starts again. The nightly unit is then stopped the way a shutdown
# stops it: a TERM to the run and to the "docker stop" it waits on. Docker
# goes on with the stop all the same, so the app still reads as running when
# the run's exit path comes to start it.
docker exec "$VPS" docker exec hostit-app-journal wget -q -O /dev/null --header 'Content-Type: application/json' --post-data 10000000000 http://127.0.0.1:2019/config/apps/http/shutdown_delay >/dev/null 2>&1
expect_ok "the app is set to take ten seconds over a stop" docker exec "$VPS" docker exec hostit-app-journal sh -c '[ "$(wget -q -O - http://127.0.0.1:2019/config/apps/http/shutdown_delay)" = 10000000000 ]'
started="$(started_at journal)"
docker exec "$VPS" systemctl start --no-block hostit-backup.service
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
	vsh '[ -e "$B/stopped/journal" ]' && break
	sleep 1
done
sleep 2
expect_ok "the run has marked the app and is waiting for it to stop" vsh '[ -e "$B/stopped/journal" ] && [ "$(docker inspect --format "{{.State.Status}}" hostit-app-journal)" = running ]'
docker exec "$VPS" systemctl stop hostit-backup.service >/dev/null 2>&1
now="$(started_at journal)"
[ -n "$started" ] && [ -n "$now" ] && [ "$now" != "$started" ] && ok "the app was started again once its stop had run its course" || bad "the app was started again once its stop had run its course"
expect_ok "it runs, and no app is left marked as stopped" vsh '[ "$(docker inspect --format "{{.State.Status}}" hostit-app-journal)" = running ] && [ -z "$(ls -A "$B/stopped")" ]'
expect_ok "it answers again" answers journal.example.test
expect_ok "the run is on record as cut short, and its half-made set is gone" vsh 'grep -Eq "^[0-9TZ]+ failed [0-9TZ]+ the run stopped early\$" "$B/last-run" && [ "$(echo $(ls "$B/sets"))" = "$1 $2" ]' "$SET1" "$SET2"
backup_check_fails "until the next good run, the backup check says so" 'the last backup run failed: the run stopped early'

say "backups: one lock keeps a deploy, a backup and a restore apart"
# Something holds the lock, as a backup or a restore in progress would.
docker exec -d "$VPS" flock "$B/lock" sleep 86399
sleep 2
record="$(vsh 'cat "$B/last-run"')"
vps hostit deploy --no-fetch >"$W/deploy-locked.log" 2>&1
expect_grep "deploy refuses while the backup lock is held" 'a backup or restore is running, try again in a minute\. Nothing was changed' "$W/deploy-locked.log"
expect_fail "and changes nothing" grep -F 'change:' "$W/deploy-locked.log"
vps hostit backup run >"$W/backup-locked.log" 2>&1
expect_grep "a backup run does not start either" 'a deploy, a restore or another backup is running\. Nothing was done' "$W/backup-locked.log"
[ "$(vsh 'cat "$B/last-run"')" = "$record" ] && ok "a run that never got the lock leaves no record" || bad "a run that never got the lock leaves no record"
tar -C "$W/bad" -czf - journal | logged "$W/restore-locked.log" docker exec -i "$VPS" hostit backup restore journal
expect_grep "nor does a restore, however good its archive" 'Try again in a minute\. Nothing was changed' "$W/restore-locked.log"
expect_ok "the data is still what the restore before put back" vsh '[ "$(cat "$D/journal/known.txt")" = first ]'
# The nightly run waits for the lock. Let go of it a few seconds in.
(
	sleep 8
	docker exec "$VPS" pkill -f 'sleep 86399'
) &
vps hostit backup run --wait 120 >"$W/backup-wait.log" 2>&1
wait
expect_grep "a run told to wait gets its turn when the lock is let go" 'backup set [0-9TZ]+ is complete: 1 app\(s\)' "$W/backup-wait.log"
SET3="$(vps hostit backup list 2>/dev/null | awk 'END { print $1 }')"
expect_ok "the last pull, with the key and a report file, ends well" logged "$W/pull3.log" home "${PULL[@]}" --verify-key /root/backup-age.key --report /root/pull-report.txt
expect_grep "it took the newest set" "pulled $SET3: 2 file\(s\)" "$W/pull3.log"
expect_ok "the report for the owner says ok" home grep -qx ok /root/pull-report.txt
expect_ok "the vault holds all three sets: nothing is thinned out before there are 30 days of them" home bash -c '[ "$(echo $(ls /root/vault/sets))" = "$1 $2 $3" ]' _ "$SET1" "$SET2" "$SET3"
# Thinning goes by days, and every set of a kept day stays. The three sets are
# from today, or from two days if this test ran over midnight UTC. A fourth,
# made here from a copy and named three days back, is the only one on an
# older day. Told to keep as many days as the three sets span, the pull must
# remove that one and no other.
OLDSET="$(stamp '3 days ago')"
home bash -c 'cp -a "/root/vault/sets/$1" "/root/vault/sets/$2" && sed -i "s/^set .*/set $2/" "/root/vault/sets/$2/manifest"' _ "$SET1" "$OLDSET"
KEEP_DAYS="$(printf '%s\n' "${SET1:0:8}" "${SET2:0:8}" "${SET3:0:8}" | sort -u | wc -l)"
expect_ok "a pull told to keep only the newest days ends well" logged "$W/pull4.log" home "${PULL[@]}" --keep "$KEEP_DAYS" --keep-monthly 0
expect_grep "it names the set it removes" "removed $OLDSET: past the $KEEP_DAYS day" "$W/pull4.log"
expect_ok "and every set of a kept day stays, the earlier ones of the day too" home bash -c '[ "$(echo $(ls /root/vault/sets))" = "$1 $2 $3" ]' _ "$SET1" "$SET2" "$SET3"
vps hostit deploy --no-fetch >"$W/deploy-after-backups.log" 2>&1
expect_grep "with the lock free, deploy runs again" '^journal +healthy' "$W/deploy-after-backups.log"
expect_fail "and finds nothing to change" grep -F 'change:' "$W/deploy-after-backups.log"
expect_grep "the backup check passes at the end of it" "^PASS +47-backups +the newest set, $SET3, holds 1 app\(s\); the vault holds $SET3" "$W/deploy-after-backups.log"
# A marker for the reboot below: a copy that the reboot cut short.
vsh 'date -u +%Y%m%dT%H%M%SZ >"$B/stopped/journal"'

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
expect_ok "the nightly backup timer is still enabled and waiting" docker exec "$VPS" bash -c 'systemctl is-enabled -q hostit-backup.timer && systemctl is-active -q hostit-backup.timer'
# Docker's storage did not survive, so the app that was marked as stopped has
# no container to start. The unit that runs at boot must still have looked.
gone=1
for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
	if vsh '[ ! -e "$B/stopped/journal" ]'; then
		gone=0
		break
	fi
	sleep 5
done
if [ "$gone" -eq 0 ]; then ok "at boot, the marker of an app a backup left stopped was dealt with"; else
	bad "at boot, the marker of an app a backup left stopped was dealt with"
	docker exec "$VPS" journalctl -b -u hostit-backup-recover.service --no-pager 2>&1 | tail -n 6 | cut -c1-200
fi
expect_ok "and the unit that did it ended well" docker exec "$VPS" bash -c '[ "$(systemctl show -p Result --value hostit-backup-recover.service)" = success ] && [ "$(systemctl show -p ExecMainStatus --value hostit-backup-recover.service)" = 0 ]'
# With no containers, this is also what a rebuilt server looks like before
# its first deploy: the data folders are there and nothing runs.
vps hostit backup run >"$W/backup-no-container.log" 2>&1
expect_grep "a backup run copies the data of an app that has no container" 'backup set [0-9TZ]+ is complete: 1 app\(s\)' "$W/backup-no-container.log"
expect_ok "and marks nothing as stopped" vsh '[ -z "$(ls -A "$B/stopped")" ]'
tar -C "$W/bad" -czf - journal | logged "$W/restore-no-container.log" docker exec -i "$VPS" hostit backup restore journal
expect_grep "a restore refuses an app that has no container yet, and names the order to work in" 'journal has no container on this server yet\. Nothing was changed\. On a rebuilt server the order is' "$W/restore-no-container.log"
expect_ok "the data it would have replaced is untouched, and nothing is marked" vsh '[ "$(cat "$D/journal/known.txt")" = first ] && [ -z "$(ls -A "$B/stopped")" ] && [ -z "$(ls -d "$D"/.restore-* 2>/dev/null)" ]'

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
