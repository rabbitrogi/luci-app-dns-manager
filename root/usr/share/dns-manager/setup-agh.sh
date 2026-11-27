#!/bin/sh
set -u

. /usr/share/dns-manager/common.sh

DM_ROTATE=0
DM_FIRST_DEFAULTS='{"upstream_dns":["tcp://127.0.0.1:9053"],"bootstrap_dns":["223.5.5.5","223.6.6.6"],"fallback_dns":[],"use_private_ptr_resolvers":false,"disable_ipv6":true,"cache_size":33554432,"cache_ttl_min":600,"cache_ttl_max":86400,"cache_optimistic":true,"ratelimit":2000}'

agh_add_filter() {
	local attempt
	for attempt in 1 2 3; do
		dm_agh_api GET /control/filtering/status || { dm_warn "cannot read the AdGuardHome filter list"; return 0; }
		if grep -qF -e "$2" -e "$1" "$DM_TMP/agh.body"; then
			[ "$attempt" = 1 ] || dm_say "AdGuardHome: filter $3 subscribed"
			return 0
		fi
		printf '{"name":"%s","url":"%s","whitelist":false}' "$3" "$2" > "$DM_TMP/filter.json"
		dm_agh_api POST /control/filtering/add_url "$DM_TMP/filter.json" 120 && return 0
		sleep 10
	done
	dm_warn "could not subscribe filter $3 (HTTP $AGH_HTTP): $(head -c 160 "$DM_TMP/agh.body" | tr -d '\n')"
	dm_warn "add it later in the AdGuardHome web interface"
}

agh_fresh_install() {
	local conf
	dm_agh_creds || { dm_agh_store_creds admin "$(dm_random_password)"; dm_agh_creds || dm_die "cannot generate the AdGuardHome password"; }
	AGH_PORT=3000
	dm_agh_temp_configure "$AGH_PASS" 0.0.0.0 3000 0.0.0.0 53 "$DM_TMP/agh" || return 1
	conf=$(dm_agh_conf)
	mkdir -p "$(dirname "$conf")"
	( umask 077; cat "$DM_TMP/agh/AdGuardHome.yaml" > "$conf" )
	chown "$(dm_agh_user):$(dm_agh_group)" "$conf"
	chmod 0600 "$conf"
	"$DM_AGH_INIT" enable >/dev/null 2>&1
	"$DM_AGH_INIT" restart >/dev/null 2>&1
	dm_wait_running adguardhome 20 || { dm_err "AdGuardHome did not start - check: logread | grep AdGuardHome"; return 1; }
	AGH_PORT=$(dm_agh_port)
	dm_agh_wait_api 30 || { dm_err "AdGuardHome web interface is not reachable"; return 1; }
	printf '%s' "$DM_FIRST_DEFAULTS" > "$DM_TMP/first.json"
	dm_agh_api POST /control/dns_config "$DM_TMP/first.json" || dm_warn "AdGuardHome rejected the default DNS settings (HTTP $AGH_HTTP)"
	dm_agh_api GET /control/dns_info || return 1
	ucode -e '
		import { readfile } from "fs";
		let d = json(readfile("/dev/stdin"));
		let bad = [];
		if (d.disable_ipv6 !== true) push(bad, "disable_ipv6");
		if (d.cache_optimistic !== true) push(bad, "cache_optimistic");
		if (d.cache_size !== 33554432) push(bad, "cache_size");
		if (d.ratelimit !== 2000) push(bad, "ratelimit");
		if (d.use_private_ptr_resolvers !== false) push(bad, "use_private_ptr_resolvers");
		if (length(d.bootstrap_dns ?? []) !== 2 || index(d.bootstrap_dns ?? [], "223.6.6.6") < 0) push(bad, "bootstrap_dns");
		for (b in bad) print(b, " ");
		exit(length(bad) ? 1 : 0);
	' < "$DM_TMP/agh.body" > "$DM_TMP/first.missing" && dm_say "AdGuardHome: default DNS settings applied and verified" || dm_warn "AdGuardHome did not take these default settings: $(cat "$DM_TMP/first.missing")"
	agh_add_filter "AdGuardDNSFilter/filters/filter.txt" "https://adguardteam.github.io/HostlistsRegistry/assets/filter_1.txt" "AdGuard DNS filter"
	agh_add_filter "anti-ad.net" "https://anti-ad.net/adguard.txt" "Anti-AD"
	dm_say "AdGuardHome: installed with a random admin password stored in $DM_CRED_FILE"
}

agh_apply_invariants() {
	dm_agh_api GET /control/dns_info || { dm_err "cannot read the AdGuardHome DNS settings (HTTP $AGH_HTTP)"; return 1; }
	ucode -D upstream="$DM_AGH_UPSTREAM" -e '
		import { readfile } from "fs";
		let d = json(readfile("/dev/stdin"));
		let up = [ upstream ];
		let specific = filter(d.upstream_dns ?? [], (u) => index(u, "[/") == 0);
		for (u in specific) push(up, u);
		print(sprintf("%J", { upstream_dns: up, fallback_dns: [], use_private_ptr_resolvers: false }));
	' < "$DM_TMP/agh.body" > "$DM_TMP/invariants.json"
	dm_agh_api POST /control/dns_config "$DM_TMP/invariants.json" || { dm_err "AdGuardHome rejected the DNS settings (HTTP $AGH_HTTP): $(head -c 200 "$DM_TMP/agh.body" | tr -d '\n')"; return 1; }
	dm_agh_api GET /control/dns_info || return 1
	dm_agh_invariants_ok < "$DM_TMP/agh.body" || { dm_err "AdGuardHome DNS settings could not be enforced"; return 1; }
}

agh_resolve_creds() {
	DM_ROTATE=0
	if dm_agh_creds && dm_agh_login_ok; then return 0; fi
	for AGH_PASS in admin123 admin; do
		if dm_agh_login_ok; then DM_ROTATE=1; return 0; fi
	done
	AGH_PASS=""
	return 1
}

run() {
	local conf pw
	[ -x "$DM_AGH_BIN" ] || dm_die "$DM_AGH_BIN not found - is adguardhome installed?"
	mkdir -p "$DM_RUN"
	dm_tmpdir || dm_die "cannot create a temporary directory"
	conf=$(dm_agh_conf)

	if [ ! -s "$conf" ]; then
		if dm_running adguardhome; then
			dm_die "AdGuardHome is running without $conf - check /etc/config/adguardhome"
		fi
		agh_fresh_install || return 1
	elif ! dm_running adguardhome; then
		"$DM_AGH_INIT" restart >/dev/null 2>&1
		dm_wait_running adguardhome 20 || dm_die "AdGuardHome is installed but not running - check: logread | grep AdGuardHome"
	fi

	AGH_PORT=$(dm_agh_port)
	dm_agh_wait_api 30 || dm_die "AdGuardHome web interface is not reachable on 127.0.0.1:$AGH_PORT"

	if ! agh_resolve_creds; then
		dm_warn "AdGuardHome uses a password this app does not know; its settings were left untouched"
		dm_warn "hand it over (and change it) with: adguardhome-chpasswd <new-password>"
		return 0
	fi
	agh_apply_invariants || return 1

	if [ "$DM_ROTATE" = 1 ]; then
		pw=$(dm_random_password)
		dm_agh_set_password "$pw" || dm_die "could not replace the default AdGuardHome password"
		dm_say "AdGuardHome: default password replaced; the new one is stored in $DM_CRED_FILE"
	fi
	dm_say "AdGuardHome: upstream $DM_AGH_UPSTREAM enforced, no fallback resolvers"
}

run
