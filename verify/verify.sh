#!/usr/bin/env bash
# hostit verify: every gate as a check you can run again after any change.
#
# Usage:
#   verify.sh --on-server [SETTINGS_FILE]
#       Run on the server, as root. Checks listeners, SSH settings, the
#       firewall, containers, the container fence, signatures and more.
#
#   verify.sh --from-outside [--quick] SETTINGS_FILE
#       Run from your own machine (Linux or WSL), with WireGuard connected.
#       Checks what the internet can see. --quick scans only the most common
#       1000 ports; the full scan takes several minutes and is the real gate.
#
#   verify.sh --record-baseline SETTINGS_FILE
#       Save the nameservers of the domains this work must not touch, so the
#       outside check can prove they are unchanged. Run it before you start.
#
# Each check prints PASS, FAIL or SKIP with one line of detail. The exit
# status is 1 if any check failed. No output contains a secret.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../bootstrap/lib/common.sh
. "$SCRIPT_DIR/../bootstrap/lib/common.sh"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

MODE=""
QUICK=0
CONF=""

while [ "$#" -gt 0 ]; do
	case "$1" in
	--on-server) MODE=server ;;
	--from-outside) MODE=outside ;;
	--record-baseline) MODE=baseline ;;
	--quick) QUICK=1 ;;
	-h | --help)
		sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
		exit 0
		;;
	-*) die "unknown option: $1" ;;
	*) CONF="$1" ;;
	esac
	shift
done

[ -n "$MODE" ] || die "choose --on-server, --from-outside or --record-baseline (see --help)"

if [ -z "$CONF" ]; then
	if [ "$MODE" = server ] && [ -r "$HOSTIT_ETC/paths.conf" ]; then
		# shellcheck disable=SC1091
		CONF="$(. "$HOSTIT_ETC/paths.conf" && printf '%s' "$HOSTIT_INSTANCE_DIR")/instance.conf"
	else
		die "give the path to instance.conf"
	fi
fi

load_conf "$CONF"
if [ "$MODE" = baseline ]; then
	# Recording the baseline comes before the rest of the settings exist.
	HOSTIT_INSTANCE_SUBDIR="${HOSTIT_INSTANCE_SUBDIR:-instance}"
	HOSTIT_WG_SERVER_ADDR="${HOSTIT_WG_SERVER_ADDR:-10.77.0.1/24}"
else
	command -v ssh-keygen >/dev/null 2>&1 || die "ssh-keygen is required (install openssh-client)"
	validate_conf
fi
set_paths

# In the outside modes the instance folder is wherever the settings file is.
if [ "$MODE" != server ]; then
	HOSTIT_INSTANCE_DIR="$(cd "$(dirname "$CONF")" && pwd)"
fi
BASELINE_DIR="$HOSTIT_INSTANCE_DIR/baseline"
export QUICK BASELINE_DIR

ns_records() {
	# ns_records DOMAIN: its nameservers, sorted, one per line.
	dig +short +time=5 +tries=2 NS "$1" | tr '[:upper:]' '[:lower:]' | sed 's/\.$//' | sort
}

if [ "$MODE" = baseline ]; then
	command -v dig >/dev/null 2>&1 || die "dig is not installed (apt install dnsutils)"
	[ -n "${HOSTIT_UNTOUCHED_DOMAINS:-}" ] || die "HOSTIT_UNTOUCHED_DOMAINS is empty, nothing to record"
	mkdir -p "$BASELINE_DIR"
	for d in $HOSTIT_UNTOUCHED_DOMAINS; do
		valid_domain "$d" || die "not a domain name: $d"
		out="$(ns_records "$d")"
		[ -n "$out" ] || die "no nameservers found for $d"
		printf '%s\n' "$out" >"$BASELINE_DIR/$d.ns"
		info "recorded $(wc -l <"$BASELINE_DIR/$d.ns") nameserver(s) for $d in $BASELINE_DIR/$d.ns"
	done
	info "commit the baseline folder so the check can be repeated later"
	exit 0
fi

if [ "$MODE" = server ]; then
	require_root
fi

passed=0
failed=0
skipped=0
exec 3>&2

for file in "$SCRIPT_DIR/checks/$MODE"/*.sh; do
	[ -e "$file" ] || continue
	name="$(basename "$file" .sh)"
	unset -f run_check
	# shellcheck disable=SC1090
	. "$file"
	result="$( (
		set +e
		PROBLEMS=""
		run_check
		fail "the check ended without a result"
	) 2>&1 | tail -n 1)"
	status="${result%%$'\t'*}"
	detail="${result#*$'\t'}"
	case "$status" in
	PASS) passed=$((passed + 1)) ;;
	SKIP) skipped=$((skipped + 1)) ;;
	FAIL) failed=$((failed + 1)) ;;
	*)
		status=FAIL
		detail="the check crashed: $result"
		failed=$((failed + 1))
		;;
	esac
	printf '%-4s  %-28s %s\n' "$status" "$name" "$detail"
done

printf '\n%d passed, %d failed, %d skipped\n' "$passed" "$failed" "$skipped"
[ "$failed" -eq 0 ]
