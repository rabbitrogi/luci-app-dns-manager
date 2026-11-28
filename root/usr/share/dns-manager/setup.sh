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

step_dnscrypt() {
	local changed=0
	/usr/share/dns-manager/setup-dnscrypt.sh && changed=1
	[ -s "$DM_RULES_FILE" ] || SKIP_DOWNLOAD=1 /usr/share/dns-manager/generate-rules.sh || dm_warn "could not generate the forwarding rules"
	if [ "$changed" = 1 ] || ! dm_running dnscrypt-proxy; then
		"$DM_DNCRYPT_INIT" enable >/dev/null 2>&1
		"$DM_DNCRYPT_INIT" restart >/dev/null 2>&1
		if dm_wait_running dnscrypt-proxy 15; then
			dm_say "dnscrypt-proxy: (re)started"
		else
			dm_err "dnscrypt-proxy did not start - check: logread | grep dnscrypt-proxy"
		fi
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
		agh) /usr/share/dns-manager/setup-agh.sh ;;
		names) DM_FORCE=1 /usr/share/dns-manager/local-names.sh ;;
		warmup) step_warmup ;;
		cron) step_cron ;;
		all)
			step_dnsmasq
			step_dnscrypt
			/usr/share/dns-manager/setup-agh.sh || dm_warn "AdGuardHome setup incomplete"
			[ "$DM_BOOTSTRAP" = 1 ] || { [ "$DM_LOCAL_NAMES" = 1 ] && DM_FORCE=1 /usr/share/dns-manager/local-names.sh; }
			step_warmup
			step_cron
			[ "$DM_BOOTSTRAP" = 1 ] || /usr/share/dns-manager/check.sh --brief
			;;
		*) dm_die "usage: setup.sh [all|dnsmasq|dnscrypt|agh|names|warmup|cron]" ;;
	esac
}

run "$@"
