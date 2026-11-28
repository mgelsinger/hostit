#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: no container publishes a port or mounts the Docker socket, and every
# container runs with the hostit baseline.
run_check() {
	local ids id json name
	need docker
	need jq
	ids="$(docker ps -q 2>/dev/null)" || fail "cannot talk to Docker"
	[ -n "$ids" ] || skip "no containers are running yet"
	for id in $ids; do
		json="$(docker inspect "$id" | jq '.[0]')"
		name="$(jq -r '.Name | ltrimstr("/")' <<<"$json")"
		jq -e '[.NetworkSettings.Ports // {} | to_entries[] | select(.value != null)] | length == 0' <<<"$json" >/dev/null ||
			problem "$name publishes a port"
		jq -e '(.HostConfig.PortBindings // {}) | length == 0' <<<"$json" >/dev/null ||
			problem "$name has port bindings"
		jq -e '[.Mounts[]? | select(.Source | test("docker\\.sock"))] | length == 0' <<<"$json" >/dev/null ||
			problem "$name mounts the Docker socket"
		jq -e '.HostConfig.Privileged == false and .HostConfig.NetworkMode != "host"' <<<"$json" >/dev/null ||
			problem "$name is privileged or on the host network"
		jq -e '.Config.User as $u | ($u != "" and $u != "0" and $u != "root" and ($u | startswith("0:") | not) and ($u | startswith("root:") | not))' <<<"$json" >/dev/null ||
			problem "$name runs as root"
		jq -e '.HostConfig.ReadonlyRootfs == true' <<<"$json" >/dev/null ||
			problem "$name has a writable root filesystem"
		jq -e '(.HostConfig.CapDrop // []) | map(ascii_upcase) | index("ALL") != null' <<<"$json" >/dev/null ||
			problem "$name does not drop all capabilities"
		jq -e '(.HostConfig.CapAdd // []) | length == 0' <<<"$json" >/dev/null ||
			problem "$name adds capabilities back"
		jq -e '[.HostConfig.SecurityOpt[]? | select(startswith("no-new-privileges"))] | length > 0' <<<"$json" >/dev/null ||
			problem "$name lacks no-new-privileges"
		jq -e '.HostConfig.Memory > 0 and .HostConfig.PidsLimit > 0' <<<"$json" >/dev/null ||
			problem "$name has no memory or process limit"
		jq -e '.Config.Image | contains("@sha256:")' <<<"$json" >/dev/null ||
			problem "$name is not pinned to an image digest"
	done
	finish "$(wc -w <<<"$ids") container(s): no published ports, no Docker socket, non-root, read-only, capabilities dropped, limits set, digests pinned"
}
