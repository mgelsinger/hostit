#!/usr/bin/env bash
# shellcheck shell=bash
# Helpers for hostit verify checks. Sourced by verify.sh, never run.
#
# A check is a file that defines run_check. It runs in its own subshell and
# must end by calling exactly one of pass, fail or skip.

pass() {
	printf 'PASS\t%s\n' "$*"
	exit 0
}

fail() {
	printf 'FAIL\t%s\n' "$*"
	exit 0
}

skip() {
	printf 'SKIP\t%s\n' "$*"
	exit 0
}

note() {
	# note TEXT: progress for the person watching. Not part of the result.
	printf '      %s\n' "$*" >&3
}

need() {
	# need TOOL [HINT]: fail the check when a tool is missing.
	command -v "$1" >/dev/null 2>&1 || fail "$1 is not installed${2:+ ($2)}"
}

tcp_open() {
	# tcp_open HOST PORT [SECONDS]: true when a TCP connection succeeds.
	timeout "${3:-6}" bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null
}

# Collect several findings and report them as one failure.
PROBLEMS=""
problem() {
	PROBLEMS="${PROBLEMS:+$PROBLEMS; }$*"
}
finish() {
	# finish "what passed": fail if any problem was recorded, else pass.
	if [ -n "$PROBLEMS" ]; then
		fail "$PROBLEMS"
	fi
	pass "$*"
}
