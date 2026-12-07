#!/bin/sh
set -u

. /usr/share/dns-manager/common.sh

step_dnsmasq() {
	local changed=0
	[ "$(uci -q get dhcp.@dnsmasq[0].port)" = 0 ] || { uci set dhcp.@dnsmasq[0].port=0; changed=1; }
	[ "$(uci -q get dhcp.@dnsmasq[0].noresolv)" = 1 ] || { uci set dhcp.@dnsmasq[0].noresolv=1; changed=1; }
	[ "$changed" = 1 ] || return 0
	uci commit dhcp
	/etc/init.d/dnsmasq restart >/dev/null 2>&1
	dm_wait_running dnsmasq 15 || dm_err "dnsmasq did not restart - DHCP may be down"
	dm_say "dnsmasq: DNS listener disabled, DHCP kept (port=0, noresolv=1)"
}

step_seeds() {
	local seeds
	[ -e "$DM_CUSTOM_FILE" ] && return 0
	seeds=$(dm_get custom_domains "")
	[ -n "$seeds" ] || return 0
	mkdir -p "$DM_DIR"
	# Unquoted on purpose: the option is a space separated list.
	printf '%s\n' $seeds > "$DM_CUSTOM_FILE"
	dm_say "custom domains: seeded with $seeds"
}

step_upstreams() {
	SKIP_DOWNLOAD=1 /usr/share/dns-manager/generate-rules.sh
}

step_split() {
	dm_split_ready
}

step_dnscrypt() {
	local changed=0
	/usr/share/dns-manager/setup-dnscrypt.sh && changed=1
	if [ "$changed" = 1 ] || ! dm_running dnscrypt-proxy; then
		"$DM_DNCRYPT_INIT" enable >/dev/null 2>&1
		"$DM_DNCRYPT_INIT" restart >/dev/null 2>&1
		if dm_wait_running dnscrypt-proxy 15; then
			dm_say "dnscrypt-proxy: (re)started"
		else
			dm_err "dnscrypt-proxy did not start - check: logread | grep dnscrypt-proxy"
		fi
	fi
	# left over from 0.3.x, read by nothing now
	if [ -z "$(grep -E "^[[:space:]]*forwarding_rules[[:space:]]*=" "$DM_DNCRYPT_CONF")" ] && [ -f "$DM_LEGACY_RULES_FILE" ]; then
		rm -f "$DM_LEGACY_RULES_FILE"
		dm_say "dnscrypt-proxy: obsolete forwarding-rules.txt removed"
	fi
}

step_warmup() {
	local legacy
	legacy=$(uci -q get dns-warmup.main.enabled)
	if [ "$legacy" = 0 ] && [ "$(uci -q get dns-manager.main.warmup_enabled)" != 0 ]; then
		uci set dns-manager.main.warmup_enabled=0
		uci commit dns-manager
	fi
	if [ ! -s "$DM_TOP_FILE" ] && [ -s /etc/dns-warmup/top-domains.default ]; then
		mkdir -p "$(dirname "$DM_TOP_FILE")"
		cp /etc/dns-warmup/top-domains.default "$DM_TOP_FILE"
	fi
	/etc/init.d/dns-warmup enable >/dev/null 2>&1
}

step_cron() {
	local tmp
	tmp=$(mktemp /tmp/dns-manager.cron.XXXXXX) || return 1
	{
		crontab -l 2>/dev/null | grep -v -e 'dns-extract-top.sh' -e 'local-names.sh'
		echo "0 4 * * * /usr/bin/dns-extract-top.sh >/dev/null 2>&1 # dns-manager"
		echo "* * * * * /usr/share/dns-manager/local-names.sh >/dev/null 2>&1 # dns-manager"
	} > "$tmp"
	crontab "$tmp"
	rm -f "$tmp"
}

run() {
	mkdir -p "$DM_RUN"
	dm_config
	case "${1:-all}" in
		dnsmasq) step_dnsmasq ;;
		dnscrypt) step_dnscrypt ;;
		upstreams)
			if [ "$DM_SPLIT_MODE" = dnssplitter-ng ]; then
				dm_split_installed || dm_die "dnssplitter-ng is not installed - install it or set split_mode=agh"
				exec "$DM_SPLIT_BIN" rules
			fi
			step_upstreams
			;;
		split) step_split ;;
		agh) /usr/share/dns-manager/setup-agh.sh ;;
		names) DM_FORCE=1 /usr/share/dns-manager/local-names.sh ;;
		warmup) step_warmup ;;
		cron) step_cron ;;
		all)
			step_dnsmasq
			# The default is plan C, but a missing engine must not strand a fresh install:
			# fall back to plan B instead of leaving AdGuardHome without working upstreams.
			if [ "$DM_SPLIT_MODE" = dnssplitter-ng ] && ! dm_split_installed; then
				dm_warn "split_mode=dnssplitter-ng needs the dnssplitter-ng package; using agh for this setup"
				dm_split_use_agh
			fi
			if [ "$DM_SPLIT_MODE" = dnssplitter-ng ]; then
				# AdGuardHome is switched to the engine only once it answers; the early
				# boot phase starts nothing, it only writes what the deferred setup needs.
				if [ "$DM_BOOTSTRAP" != 1 ]; then
					step_split || { dm_err "split_mode=dnssplitter-ng needs the dnssplitter-ng service; AdGuardHome was left as it is"; exit 1; }
				fi
				step_dnscrypt
				/usr/share/dns-manager/setup-agh.sh || dm_warn "AdGuardHome setup incomplete"
			else
				step_seeds
				# AdGuardHome takes over the China domains first; only then do the
				# forwarding rules leave dnscrypt-proxy, which needs a restart.
				step_upstreams || dm_warn "could not install the China upstreams"
				step_dnscrypt
				/usr/share/dns-manager/setup-agh.sh || dm_warn "AdGuardHome setup incomplete"
			fi
			[ "$DM_BOOTSTRAP" = 1 ] || { [ "$DM_LOCAL_NAMES" = 1 ] && DM_FORCE=1 /usr/share/dns-manager/local-names.sh; }
			step_warmup
			step_cron
			[ "$DM_BOOTSTRAP" = 1 ] || /usr/share/dns-manager/check.sh --brief
			;;
		*) dm_die "usage: setup.sh [all|dnsmasq|dnscrypt|upstreams|split|agh|names|warmup|cron]" ;;
	esac
}

run "$@"
