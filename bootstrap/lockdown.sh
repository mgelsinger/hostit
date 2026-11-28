#!/usr/bin/env bash
# hostit lockdown, stage 2: the firewall.
#
# Drops all inbound traffic except WireGuard, allows SSH only through the
# tunnel, and fences containers off from the tunnel. Run it only after
# bootstrap.sh, and only once SSH over WireGuard works.
#
# Two guards protect you from locking yourself out:
#   1. It refuses to run unless this session arrived over WireGuard and a
#      peer completed a handshake in the last three minutes.
#   2. After applying the rules it waits for you to prove a NEW connection
#      works. Without your confirmation the rules are removed on their own.
#
# Usage:
#   sudo ./lockdown.sh [--check] [--from-console] [--no-confirm] [SETTINGS_FILE]
#
#   --check          Change nothing. Exit 0 if nothing would change, 3 if so.
#   --from-console   Skip guard 1's session test. Use on the VNC console.
#   --no-confirm     Skip guard 2. For automation and rebuild tests only.
#
# Way back in if this goes wrong: the VNC console in the RackNerd panel, then
#   nft delete table inet hostit && systemctl disable hostit-firewall.service

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

FILES="$SCRIPT_DIR/files"
RULES="$HOSTIT_ETC/firewall.nft"
ROLLBACK_UNIT=hostit-firewall-rollback
CONFIRM_SECONDS=180

FROM_CONSOLE=0
NO_CONFIRM=0
CONF=""

parse_args() {
	while [ "$#" -gt 0 ]; do
		case "$1" in
		--check) CHECK_ONLY=1 ;;
		--from-console) FROM_CONSOLE=1 ;;
		--no-confirm) NO_CONFIRM=1 ;;
		-h | --help)
			sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
			exit 0
			;;
		-*) die "unknown option: $1" ;;
		*) CONF="$1" ;;
		esac
		shift
	done
}

find_conf() {
	if [ -z "$CONF" ]; then
		[ -r "$HOSTIT_ETC/paths.conf" ] || die "run bootstrap.sh first, or give the path to instance.conf"
		# shellcheck disable=SC1091
		CONF="$(. "$HOSTIT_ETC/paths.conf" && printf '%s' "$HOSTIT_INSTANCE_DIR")/instance.conf"
	fi
}

# The address this terminal session came from, or empty if it cannot be told.
# sudo drops SSH_CONNECTION from the environment, so when it is missing here
# this walks up the process tree to the login shell that still has it.
session_source() {
	local pid="$$" val
	if [ -n "${SSH_CONNECTION:-}" ]; then
		printf '%s' "${SSH_CONNECTION%% *}"
		return 0
	fi
	while [ "${pid:-1}" -gt 1 ]; do
		val="$(tr '\0' '\n' <"/proc/$pid/environ" 2>/dev/null |
			sed -n 's/^SSH_CONNECTION=\([^ ]*\) .*/\1/p' | head -n 1)"
		if [ -n "$val" ]; then
			printf '%s' "$val"
			return 0
		fi
		pid="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')"
	done
	return 0
}

preflight() {
	local src newest now
	command -v nft >/dev/null 2>&1 || die "nft is missing; run bootstrap.sh first"
	command -v wg >/dev/null 2>&1 || die "wg is missing; run bootstrap.sh first"

	if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep '^Status: active' >/dev/null; then
		die "ufw is active. Run 'ufw disable' first, so two firewalls do not fight."
	fi
	if systemctl is-active -q nftables.service 2>/dev/null; then
		die "nftables.service is active with its own rules. Stopping it flushes every rule on the box, Docker's included, so sort that out by hand before lockdown."
	fi

	[ "$CHECK_ONLY" -eq 1 ] && return 0

	if [ "$FROM_CONSOLE" -eq 0 ]; then
		src="$(session_source)"
		if ! valid_ipv4 "$src" || ! ipv4_in_cidr "$src" "$HOSTIT_WG_SERVER_ADDR"; then
			die "this session did not arrive over WireGuard (source: ${src:-unknown}). Connect with 'ssh $HOSTIT_ADMIN_USER@$HOSTIT_WG_SERVER_IP' and run it again, or use --from-console on the VNC console."
		fi
	fi

	newest="$(wg show wg0 latest-handshakes 2>/dev/null | awk '{ if ($2 > m) m = $2 } END { print m + 0 }')"
	now="$(date +%s)"
	if [ "${newest:-0}" -eq 0 ] || [ $((now - newest)) -gt 180 ]; then
		die "no WireGuard peer has completed a handshake in the last three minutes. Bring the tunnel up on your device first."
	fi
}

rules_loaded() {
	nft list table inet hostit >/dev/null 2>&1
}

confirm_or_rollback() {
	local answer=""
	# If nobody confirms, this timer removes the table and access returns.
	systemctl reset-failed "$ROLLBACK_UNIT.service" "$ROLLBACK_UNIT.timer" 2>/dev/null || true
	systemd-run --quiet --unit "$ROLLBACK_UNIT" --on-active="$CONFIRM_SECONDS" \
		/usr/sbin/nft delete table inet hostit

	cat <<EOF

The firewall is live, but not permanent yet.

This terminal proves nothing, because connections that were already open
are always allowed. Test a NEW one:

  1. Open another terminal on your own machine.
  2. Run: ssh $HOSTIT_ADMIN_USER@$HOSTIT_WG_SERVER_IP
  3. If that logs in, come back here, type KEEP and press Enter.

Anything else, or no answer in $((CONFIRM_SECONDS / 60)) minutes, removes the rules again.

EOF
	if { : </dev/tty; } 2>/dev/null; then
		read -r -t "$((CONFIRM_SECONDS - 15))" -p "Type KEEP to make the firewall permanent: " answer </dev/tty || true
	else
		warn "there is no terminal to ask on, so this run cannot be confirmed"
	fi
	if [ "$answer" = "KEEP" ]; then
		systemctl stop "$ROLLBACK_UNIT.timer" 2>/dev/null || true
		if ! rules_loaded; then
			die "the rollback timer fired before you confirmed, so the rules are gone. Run lockdown again."
		fi
		return 0
	fi
	nft delete table inet hostit 2>/dev/null || true
	systemctl stop "$ROLLBACK_UNIT.timer" 2>/dev/null || true
	die "not confirmed. The firewall rules were removed and nothing was made permanent."
}

main() {
	local rendered rules_changed unit_changed
	require_root
	find_conf
	load_conf "$CONF"
	command -v ssh-keygen >/dev/null 2>&1 || die "ssh-keygen is required (install openssh-client)"
	validate_conf
	set_paths
	preflight

	rendered="$(mktemp)"
	sed "s/@WG_PORT@/$HOSTIT_WG_PORT/" "$FILES/firewall.nft.tmpl" >"$rendered"
	nft -c -f "$rendered" || {
		rm -f "$rendered"
		die "the generated firewall rules failed nft's syntax check; nothing was changed"
	}

	# The stock unit's config starts with "flush ruleset". Masking it stops
	# anyone starting it by accident and wiping hostit's and Docker's rules.
	case "$(systemctl is-enabled nftables.service 2>/dev/null || true)" in
	masked | masked-runtime | not-found | "") ;;
	*) change "mask the stock nftables.service" systemctl mask -q nftables.service ;;
	esac

	ensure_dir "$HOSTIT_ETC" 755 root:root
	ensure_file "$RULES" 644 root:root <"$rendered"
	rules_changed="$LAST_CHANGED"
	rm -f "$rendered"
	ensure_file /etc/systemd/system/hostit-firewall.service 644 root:root <"$FILES/hostit-firewall.service"
	unit_changed="$LAST_CHANGED"

	if [ "$CHECK_ONLY" -eq 1 ]; then
		rules_loaded || {
			CHANGES=$((CHANGES + 1))
			info "would change: load the firewall table"
		}
		systemctl is-enabled -q hostit-firewall.service 2>/dev/null || {
			CHANGES=$((CHANGES + 1))
			info "would change: enable the firewall at boot"
		}
		info "check finished: $CHANGES change(s) needed"
		[ "$CHANGES" -eq 0 ] || exit 3
		exit 0
	fi

	if [ "$unit_changed" -eq 1 ]; then
		systemctl daemon-reload
	fi

	if [ "$rules_changed" -eq 1 ] || ! rules_loaded; then
		change "load the firewall table" nft -f "$RULES"
		if [ "$NO_CONFIRM" -eq 0 ]; then
			confirm_or_rollback
		fi
	fi

	if ! systemctl is-enabled -q hostit-firewall.service 2>/dev/null; then
		change "enable the firewall at boot" systemctl enable -q hostit-firewall.service
	fi
	# Mark the unit active without reloading rules that are already in place.
	systemctl is-active -q hostit-firewall.service || systemctl start hostit-firewall.service

	cat <<EOF

[hostit] lockdown finished: $CHANGES change(s) made

Inbound is now dropped except WireGuard on UDP $HOSTIT_WG_PORT. SSH answers only
on the tunnel at $HOSTIT_WG_SERVER_IP.

Still to do by hand:
  - Mirror the same rule in the RackNerd panel firewall, as a second layer:
    allow UDP $HOSTIT_WG_PORT in, drop everything else in.

If you are ever locked out, use the VNC console in the RackNerd panel and run:
  nft delete table inet hostit && systemctl disable hostit-firewall.service
EOF
}

# Run only when executed, so tests can source this file and call its functions.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	parse_args "$@"
	main
fi
