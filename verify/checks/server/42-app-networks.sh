#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: every app sits on a network of its own, shared only with Caddy, and
# Caddy takes no requests from those networks. Apps trust the identity header
# Caddy sets, so an app that could reach another app, directly or by asking
# Caddy for it, could pretend to be anyone.
run_check() {
	local nets ids caddy net app json members id name allowed n=0 edge_ip listen addr label
	need docker
	need jq
	nets="$(docker network ls --filter label=hostit.app --format '{{.Name}}' 2>/dev/null)" || fail "cannot talk to Docker"
	ids="$(docker ps -q --filter label=hostit.app 2>/dev/null)"
	[ -n "$nets$ids" ] || skip "no apps are deployed"
	caddy="$(docker ps --filter label=com.docker.compose.project=hostit-edge \
		--filter label=com.docker.compose.service=caddy --format '{{.Names}}' | head -n 1)"

	for id in $ids; do
		n=$((n + 1))
		json="$(docker inspect "$id" | jq '.[0]')"
		name="$(jq -r '.Name | ltrimstr("/")' <<<"$json")"
		app="$(jq -r '.Config.Labels["hostit.app"]' <<<"$json")"
		[ "$name" = "hostit-app-$app" ] || problem "$name carries the label of app $app"
		for net in $(jq -r '.NetworkSettings.Networks | keys[]' <<<"$json"); do
			case "$net" in
			"hostit-app-$app" | "hostit-app-$app-out")
				# Looked at below, whether or not it carries the label.
				case " $nets " in
				*" $net "*) ;;
				*) nets="$nets $net" ;;
				esac
				;;
			*) problem "$name is on $net" ;;
			esac
		done
	done

	# shellcheck disable=SC2086
	for net in $(printf '%s\n' $nets | sort -u); do
		json="$(docker network inspect "$net" | jq '.[0]')"
		label="$(jq -r '.Labels["hostit.app"] // ""' <<<"$json")"
		members="$(jq -r '[.Containers[]?.Name] | sort | join(" ")' <<<"$json")"
		if [ -z "$label" ]; then
			problem "$net is used by an app but was not made by hostit"
			continue
		fi
		if [ "$net" = "hostit-app-$label" ]; then
			jq -e '.Internal == true' <<<"$json" >/dev/null || problem "$net has a way out"
			allowed=" hostit-app-$label $caddy "
		elif [ "$net" = "hostit-app-$label-out" ]; then
			allowed=" hostit-app-$label "
		else
			problem "$net carries an app label but not an app network's name"
			continue
		fi
		for name in $members; do
			case "$allowed" in
			*" $name "*) ;;
			*) problem "$name is on $net" ;;
			esac
		done
	done

	if [ -n "$caddy" ]; then
		json="$(docker inspect "$caddy" | jq '.[0]')"
		for net in $(jq -r '.NetworkSettings.Networks | keys[]' <<<"$json"); do
			case "$net" in
			*-out) problem "Caddy is on $net, which has a way out" ;;
			esac
		done
		# Caddy must listen only on loopback and on its address in the
		# tunnel-side network. 127.0.0.11 is Docker's own name service.
		edge_ip="$(jq -r '.NetworkSettings.Networks["hostit-edge_proxy"].IPAddress // ""' <<<"$json")"
		listen="$(docker exec "$caddy" netstat -ltn 2>/dev/null | awk '$1 ~ /^tcp/ { print $4 }')" || listen=""
		if [ -z "$edge_ip" ]; then
			problem "Caddy is not on the tunnel-side network"
		elif [ -z "$listen" ]; then
			problem "cannot list what Caddy listens on"
		else
			for addr in $listen; do
				case "$addr" in
				127.0.0.1:* | 127.0.0.11:* | "$edge_ip":*) ;;
				*) problem "Caddy listens on $addr, where an app can send it requests" ;;
				esac
			done
		fi
	fi
	finish "$n app(s): each on its own network, shared only with Caddy, and Caddy listens only on the tunnel side"
}
