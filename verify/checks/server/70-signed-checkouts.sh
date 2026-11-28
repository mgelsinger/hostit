#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: both checkouts sit on commits signed by a key in the signer list.
run_check() {
	local pair name dir
	need git
	[ -s "$HOSTIT_SIGNERS" ] || fail "the signer list $HOSTIT_SIGNERS is missing or empty"
	for pair in "product:$HOSTIT_PRODUCT_DIR" "instance:$HOSTIT_INSTANCE_REPO_DIR"; do
		name="${pair%%:*}"
		dir="${pair#*:}"
		if [ ! -d "$dir/.git" ]; then
			problem "the $name repo is not cloned at $dir"
		elif ! verify_commit "$dir" HEAD; then
			problem "the $name checkout is not on a commit signed by a listed key"
		elif [ -n "$(git -C "$dir" status --porcelain 2>/dev/null)" ]; then
			problem "the $name checkout has local changes that no signature covers"
		fi
	done
	finish "product and instance checkouts are on signed commits with no local changes"
}
