#!/bin/sh
set -u

. /usr/share/dns-manager/common.sh

DM_FORCE="${DM_FORCE:-0}"
DM_HOSTNAME=""
DM_DOMAIN=""

dm_emit() {
	case "$1" in
	*:*) dm_valid_ipv6 "$1" || return 0 ;;
	*) dm_valid_ipv4 "$1" || return 0 ;;
	esac
	dm_valid_label "$2" || dm_valid_domain "$2" || return 0
	printf '%s %s\n' "$1" "$(printf '%s' "$2" | tr 'A-Z' 'a-z')"
}

names_router() {
	local cfg="$1" net ip ignore
	ignore=$(uci -q get "dhcp.$cfg.ignore")
	[ "$ignore" = 1 ] && return 0
	net=$(uci -q get "dhcp.$cfg.interface")
	[ -n "$net" ] || return 0
	for ip in $(dm_interface_ips "$net"); do
		dm_emit "$ip" "$DM_HOSTNAME.$DM_DOMAIN"
		dm_emit "$ip" "$DM_HOSTNAME"
		dm_emit "$ip" "$DM_DOMAIN"
	done
	return 0
}

names_leases() {
	local leasefile expiry mac ip name rest f cfg
	leasefile=$(uci -q get dhcp.@dnsmasq[0].leasefile)
	[ -n "$leasefile" ] || leasefile=/tmp/dhcp.leases
	if [ -r "$leasefile" ]; then
		while read -r expiry mac ip name rest; do
			[ -n "$name" ] && [ "$name" != "*" ] || continue
			dm_valid_label "$name" || continue
			dm_emit "$ip" "$name.$DM_DOMAIN"
			dm_emit "$ip" "$name"
		done < "$leasefile"
	fi
	for f in /tmp/hosts/*; do
		[ -r "$f" ] || continue
		while read -r ip name rest; do
			[ -n "$name" ] || continue
			dm_valid_label "$name" || continue
			dm_emit "$ip" "$name"
			dm_emit "$ip" "$name.$DM_DOMAIN"
		done < "$f"
	done
}

collect() {
	DM_HOSTNAME=$(uci -q get system.@system[0].hostname)
	dm_valid_label "$DM_HOSTNAME" || DM_HOSTNAME="OpenWrt"
	DM_DOMAIN=$(uci -q get dhcp.@dnsmasq[0].domain)
	dm_valid_domain "$DM_DOMAIN" || DM_DOMAIN="lan"
	for cfg in $(dm_dhcp_sections dhcp); do
		names_router "$cfg"
	done
	names_leases
}

build_rules() {
	awk -v begin="$DM_NAMES_BEGIN" -v end="$DM_NAMES_END" -v domain="$DM_DOMAIN" '
		BEGIN { print begin; print "||" domain "^"; have_domain = 0 }
		{
			ip = $1
			name = $2
			if (name == domain) {
				if (!have_domain) { print "/^" domain "$/$dnsrewrite=" ip; have_domain = 1 }
				next
			}
			if (index(name, ".")) print "||" name "^$dnsrewrite=" ip
			else print ip " " name
		}
		END { print end }'
}

run() {
	local sum count enabled
	dm_config
	[ "$DM_LOCAL_NAMES" = 1 ] || exit 0
	dm_tmpdir || dm_die "cannot create a temporary directory"
	collect > "$DM_TMP/entries.raw"
	sort -u "$DM_TMP/entries.raw" > "$DM_TMP/entries"
	count=$(wc -l < "$DM_TMP/entries")
	sum=$(md5sum < "$DM_TMP/entries")
	if [ "$DM_FORCE" != 1 ] && [ "$sum" = "$(cat "$DM_RUN/names.md5" 2>/dev/null)" ]; then
		exit 0
	fi
	AGH_PORT=$(dm_agh_port)
	dm_agh_creds || { dm_warn "AdGuardHome password unknown; local names not synced"; exit 1; }
	dm_agh_wait_api 5 || { dm_warn "AdGuardHome is not reachable; local names not synced"; exit 1; }
	dm_agh_login_ok || { dm_warn "stored AdGuardHome password does not work; local names not synced"; exit 1; }
	dm_agh_api GET /control/filtering/status || { dm_warn "cannot read the AdGuardHome rules (HTTP $AGH_HTTP)"; exit 1; }
	enabled=$(ucode -e 'import { readfile } from "fs"; print(json(readfile("/dev/stdin")).enabled ?? "");' < "$DM_TMP/agh.body" 2>/dev/null)
	[ "$enabled" != false ] || dm_warn "filtering protection is disabled in AdGuardHome; local-name rules stay inactive"
	build_rules < "$DM_TMP/entries" > "$DM_TMP/rules"
	ucode -D begin="$DM_NAMES_BEGIN" -D end="$DM_NAMES_END" -D newrules="$(cat "$DM_TMP/rules")" -e '
		import { readfile } from "fs";
		let cur = json(readfile("/dev/stdin"));
		let out = [];
		let skip = false;
		let rules = cur.user_rules ?? [];
		for (r in rules) {
			if (r == begin) { skip = true; continue; }
			if (r == end) { skip = false; continue; }
			if (!skip) push(out, r);
		}
		for (r in split(newrules, "\n")) {
			if (length(r) > 0) push(out, r);
		}
		print(sprintf("%J", { rules: out }));
	' < "$DM_TMP/agh.body" > "$DM_TMP/body.json"
	dm_agh_api POST /control/filtering/set_rules "$DM_TMP/body.json" || { dm_err "AdGuardHome rejected the local-name rules (HTTP $AGH_HTTP)"; exit 1; }
	echo "$sum" > "$DM_RUN/names.md5"
	dm_say "local names: $count entries synced to AdGuardHome"
}

if [ "${1:-}" = "--locked" ]; then
	run
else
	dm_lock_run names "$0" --locked
fi
