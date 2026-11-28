#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: swap, the journal cap, automatic security updates, the weekly reboot
# window and time sync are in place.
run_check() {
	# HOSTIT_TEST_CONTAINER: see bootstrap.sh. Swap and time sync cannot exist
	# inside the integration test's container.
	local in_test="${HOSTIT_TEST_CONTAINER:-0}"
	if [ "$in_test" != "1" ]; then
		[ -n "$(swapon --noheadings --show=NAME 2>/dev/null)" ] || problem "no swap is active"
	fi
	[ "$(cat /proc/sys/vm/swappiness 2>/dev/null)" = "10" ] || problem "vm.swappiness is not 10"
	grep -x 'SystemMaxUse=200M' /etc/systemd/journald.conf.d/90-hostit.conf >/dev/null 2>&1 ||
		problem "the journald size cap is missing"
	apt-config dump 2>/dev/null | grep -F 'APT::Periodic::Unattended-Upgrade "1";' >/dev/null ||
		problem "unattended upgrades are not switched on"
	systemctl is-enabled -q unattended-upgrades 2>/dev/null || problem "the unattended-upgrades service is not enabled"
	systemctl is-active -q hostit-reboot.timer 2>/dev/null || problem "the weekly reboot window timer is not running"
	if [ "$in_test" != "1" ]; then
		[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = "yes" ] || problem "the clock is not synchronized"
	fi
	docker info --format '{{.LiveRestoreEnabled}} {{.LoggingDriver}}' 2>/dev/null | grep -x 'true local' >/dev/null ||
		problem "Docker is not running with the hostit daemon settings"
	if [ "$in_test" = "1" ]; then
		finish "journal capped at 200M, security updates automatic, weekly reboot window set, Docker settings active (swap and clock not checked in the test container)"
	fi
	finish "swap on, journal capped at 200M, security updates automatic, weekly reboot window set, clock in sync, Docker settings active"
}
