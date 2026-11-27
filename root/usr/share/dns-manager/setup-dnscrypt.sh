#!/bin/sh
set -u

. /usr/share/dns-manager/common.sh

MARKER="$DM_DIR/.dnscrypt-configured"
DM_SERVER_NAMES='["nextdns-ultralow", "nextdns", "dns.sb", "adguard-dns-unfiltered-doh", "cloudflare", "controld-unfiltered", "controld-uncensored", "rethinkdns-doh", "mullvad-doh", "wikimedia", "quad9-doh-ip4-port443-nofilter-pri", "quad9-doh-ip4-port443-nofilter-ecs-pri", "dnscry.pt-taipeh-ipv4", "cs-singapore", "cs-tokyo"]'

line_of() {
	grep -nE "^[[:space:]]*#?[[:space:]]*$1[[:space:]]*=" "$DM_DNCRYPT_CONF" | head -1 | cut -d: -f1
}

dm_toml_get() {
	grep -E "^[[:space:]]*$1[[:space:]]*=" "$DM_DNCRYPT_CONF" | head -1 | sed "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//; s/[[:space:]]*#.*$//"
}

set_key() {
	local line
	line=$(line_of "$1")
	if [ -n "$line" ]; then
		sed -i "${line}s|.*|$1 = $2|" "$DM_DNCRYPT_CONF"
	else
		printf '\n%s = %s\n' "$1" "$2" >> "$DM_DNCRYPT_CONF"
	fi
}

run() {
	local before first=0
	[ -f "$DM_DNCRYPT_CONF" ] || dm_die "$DM_DNCRYPT_CONF not found - is dnscrypt-proxy2 installed?"
	before=$(md5sum < "$DM_DNCRYPT_CONF")

	if [ ! -f "$MARKER" ]; then
		first=1
		[ -f "$DM_DNCRYPT_CONF.dns-manager-orig" ] || cp -p "$DM_DNCRYPT_CONF" "$DM_DNCRYPT_CONF.dns-manager-orig"
		set_key listen_addresses "['127.0.0.1:9053']"
		if grep -qE "^[[:space:]]*#[[:space:]]*server_names[[:space:]]*=.*scaleway-fr" "$DM_DNCRYPT_CONF"; then
			set_key server_names "$DM_SERVER_NAMES"
		fi
		if grep -qE "^[[:space:]]*#[[:space:]]*lb_strategy[[:space:]]*=" "$DM_DNCRYPT_CONF"; then
			set_key lb_strategy '"p5"'
		fi
		set_key forwarding_rules "\"$DM_RULES_FILE\""
		[ "$(dm_toml_get cache_size)" = 4096 ] && set_key cache_size 16384
		case "$(dm_toml_get bootstrap_resolvers)" in
			*223.5.5.5*) ;;
			*) set_key bootstrap_resolvers '["223.5.5.5:53", "223.6.6.6:53"]' ;;
		esac
		mkdir -p "$DM_DIR"
		touch "$MARKER"
	fi

	[ "$(dm_toml_get ignore_system_dns)" = true ] || set_key ignore_system_dns true
	[ "$(dm_toml_get forwarding_rules | sed "s/[\"']//g")" = "$DM_RULES_FILE" ] || set_key forwarding_rules "\"$DM_RULES_FILE\""

	[ "$(md5sum < "$DM_DNCRYPT_CONF")" = "$before" ] && { [ "$first" = 1 ] && dm_say "dnscrypt-proxy: configuration already compliant"; return 1; }
	dm_say "dnscrypt-proxy: configuration written"
	return 0
}

run
