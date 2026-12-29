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
	local line sec
	line=$(line_of "$1")
	if [ -n "$line" ]; then
		sed -i "${line}s|.*|$1 = $2|" "$DM_DNCRYPT_CONF"
	# A key that exists nowhere must not land inside the first [section]: insert it above.
	elif sec=$(grep -nE '^\[' "$DM_DNCRYPT_CONF" | head -1 | cut -d: -f1) && [ -n "$sec" ]; then
		awk -v sec="$sec" -v key="$1 = $2" 'NR == sec { print key } { print }' "$DM_DNCRYPT_CONF" > "$DM_DNCRYPT_CONF.tmp" && mv "$DM_DNCRYPT_CONF.tmp" "$DM_DNCRYPT_CONF"
	else
		printf '\n%s = %s\n' "$1" "$2" >> "$DM_DNCRYPT_CONF"
	fi
}

# $1: key that has to stay unused.  Its active line becomes a comment that keeps the value,
# because a deleted line would be back as soon as anything sets the key again.  The key
# stays right behind the # so that line_of finds it again when the key is re-enabled.
comment_key() {
	local line reason="${2:-China routing lives in AdGuardHome}"
	line=$(grep -nE "^[[:space:]]*$1[[:space:]]*=" "$DM_DNCRYPT_CONF" | head -1 | cut -d: -f1)
	[ -n "$line" ] || return 0
	sed -i "${line}s|^[[:space:]]*$1[[:space:]]*=[[:space:]]*\(.*\)$|#$1 = \1 # dns-manager: disabled, $reason|" "$DM_DNCRYPT_CONF"
}

run() {
	local before first=0
	[ -f "$DM_DNCRYPT_CONF" ] || dm_die "$DM_DNCRYPT_CONF not found - is dnscrypt-proxy2 installed?"
	dm_config
	[ -z "$DM_PROXY_ERROR" ] || dm_die "$DM_PROXY_ERROR"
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
		[ "$(dm_toml_get cache_size)" = 4096 ] && set_key cache_size 16384
		case "$(dm_toml_get bootstrap_resolvers)" in
			*223.5.5.5*) ;;
			*) set_key bootstrap_resolvers '["223.5.5.5:53", "223.6.6.6:53"]' ;;
		esac
		mkdir -p "$DM_DIR"
		touch "$MARKER"
	fi

	[ "$(dm_toml_get ignore_system_dns)" = true ] || set_key ignore_system_dns true
	# 0.3.x split the China domains here; AdGuardHome does that now, and a second split
	# in dnscrypt-proxy would send the same query to the China resolvers twice.
	[ -z "$(dm_toml_get forwarding_rules)" ] || comment_key forwarding_rules

	# The optional SOCKS route of the primary, applied on every run so a changed or
	# removed dnscrypt_proxy cannot leave stale settings behind.  The listener comes
	# from geo-split (dnscrypt-primary at 127.0.0.1:19053, proxy DNS出口).  Both keys
	# go together: the SOCKS dialer carries TCP only and dnscrypt-proxy resets its
	# protocol to UDP unless force_tcp is set.
	if [ -n "$DM_PROXY" ]; then
		set_key proxy "'$DM_PROXY'"
		[ "$(dm_toml_get force_tcp)" = true ] || set_key force_tcp true
	else
		comment_key proxy "no dnscrypt_proxy is configured"
	fi

	[ "$(md5sum < "$DM_DNCRYPT_CONF")" = "$before" ] && { [ "$first" = 1 ] && dm_say "dnscrypt-proxy: configuration already compliant"; return 1; }
	dm_say "dnscrypt-proxy: configuration written"
	return 0
}

run
