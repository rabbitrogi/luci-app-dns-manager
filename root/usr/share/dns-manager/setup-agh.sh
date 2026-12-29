#!/bin/sh
set -u

. /usr/share/dns-manager/common.sh

DM_ROTATE=0
DM_UPSTREAMS_FILE=""
DM_UPSTREAMS_WANTED=""

# The DNS settings of a fresh install, applied through the API.  The upstream file belongs
# to them only once it exists: pointed at a missing file, AdGuardHome cannot load upstreams.
# In plan C there is no upstream file at all and the single upstream is dnssplitter-ng.
agh_first_defaults() {
	printf '{"upstream_dns":["%s"],"bootstrap_dns":["223.5.5.5","223.6.6.6"],"fallback_dns":[],"use_private_ptr_resolvers":false,"disable_ipv6":true,"cache_size":33554432,"cache_ttl_min":600,"cache_ttl_max":86400,"cache_optimistic":true,"ratelimit":2000,"upstream_timeout":%s' "$DM_AGH_UPSTREAM" "$DM_AGH_TIMEOUT"
	[ -z "$DM_UPSTREAMS_WANTED" ] || printf ',"upstream_dns_file":"%s"' "$DM_UPSTREAMS_WANTED"
	printf '}\n'
}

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

agh_add_filters() {
	agh_add_filter "AdGuardDNSFilter/filters/filter.txt" "https://adguardteam.github.io/HostlistsRegistry/assets/filter_1.txt" "AdGuard DNS filter"
	agh_add_filter "anti-ad.net" "https://anti-ad.net/adguard.txt" "Anti-AD"
}

# stdin: dns_info of a fresh install; prints the default settings that are not in effect
agh_first_defaults_ok() {
	ucode -D ufile="$DM_UPSTREAMS_WANTED" -e '
		import { readfile } from "fs";
		let d = json(readfile("/dev/stdin"));
		let bad = [];
		if (d.disable_ipv6 !== true) push(bad, "disable_ipv6");
		if (d.cache_optimistic !== true) push(bad, "cache_optimistic");
		if (d.cache_size !== 33554432) push(bad, "cache_size");
		if (d.ratelimit !== 2000) push(bad, "ratelimit");
		if (d.use_private_ptr_resolvers !== false) push(bad, "use_private_ptr_resolvers");
		if (length(d.bootstrap_dns ?? []) !== 2 || index(d.bootstrap_dns ?? [], "223.6.6.6") < 0) push(bad, "bootstrap_dns");
		if (length(ufile) > 0 && (d.upstream_dns_file ?? "") != ufile) push(bad, "upstream_dns_file");
		for (b in bad) print(b, " ");
		exit(length(bad) ? 1 : 0);
	'
}

agh_fresh_install() {
	local conf bad
	dm_agh_creds || { dm_agh_store_creds admin "$(dm_random_password)"; dm_agh_creds || dm_die "cannot generate the AdGuardHome password"; }
	AGH_PORT=3000
	agh_first_defaults > "$DM_TMP/first.json"
	dm_agh_temp_configure "$AGH_PASS" 0.0.0.0 3000 0.0.0.0 53 "$DM_TMP/agh" "$DM_TMP/first.json" || return 1
	bad=$(dm_agh_invariants_ok "$DM_UPSTREAMS_WANTED" < "$DM_TMP/agh.body" 2>/dev/null) || { dm_err "the temporary AdGuardHome did not take the DNS invariants: ${bad:-unreadable dns_info}"; return 1; }
	bad=$(agh_first_defaults_ok < "$DM_TMP/agh.body" 2>/dev/null) || { dm_err "the temporary AdGuardHome did not take the default DNS settings: ${bad:-unreadable dns_info}"; return 1; }
	grep -qF -- "$DM_AGH_UPSTREAM" "$DM_TMP/agh/AdGuardHome.yaml" || { dm_err "the generated AdGuardHome configuration has no $DM_AGH_UPSTREAM"; return 1; }
	conf=$(dm_agh_conf)
	mkdir -p "$(dirname "$conf")"
	( umask 077; cat "$DM_TMP/agh/AdGuardHome.yaml" > "$conf" )
	chown "$(dm_agh_user):$(dm_agh_group)" "$conf"
	chmod 0600 "$conf"
	dm_say "AdGuardHome: installed with a random admin password stored in $DM_CRED_FILE"
	[ "$DM_BOOTSTRAP" = 1 ] && return 0
	# Only a terminal gets the password: through a pipe this output ends up in the syslog.
	[ -t 1 ] && dm_say "AdGuardHome: web interface login: username '$AGH_USER', password '$AGH_PASS'"
	"$DM_AGH_INIT" enable >/dev/null 2>&1
	"$DM_AGH_INIT" restart >/dev/null 2>&1
	dm_wait_running adguardhome 20 || { dm_err "AdGuardHome did not start - check: logread | grep AdGuardHome"; return 1; }
	AGH_PORT=$(dm_agh_port)
	dm_agh_wait_api 30 || { dm_err "AdGuardHome web interface is not reachable"; return 1; }
	dm_agh_api GET /control/dns_info || { dm_warn "AdGuardHome did not report its DNS settings (HTTP $AGH_HTTP)"; return 1; }
	agh_first_defaults_ok < "$DM_TMP/agh.body" > "$DM_TMP/first.missing" && dm_say "AdGuardHome: default DNS settings applied and verified" || dm_warn "AdGuardHome did not take these default settings: $(cat "$DM_TMP/first.missing")"
	agh_add_filters
}

agh_defer() {
	"$DM_AGH_INIT" enable >/dev/null 2>&1
	dm_say "AdGuardHome: start deferred until the network is up; $DM_PENDING holds the setup to complete"
}

agh_apply_invariants() {
	dm_agh_api GET /control/dns_info || { dm_err "cannot read the AdGuardHome DNS settings (HTTP $AGH_HTTP)"; return 1; }
	# Plan B keeps the per-domain entries of the upstream file; plan C has no use for them.
	ucode -D upstream="$DM_AGH_UPSTREAM" -D ufile="$DM_UPSTREAMS_WANTED" -D split="$DM_SPLIT_MODE" -D timeout="$DM_AGH_TIMEOUT" -e '
		import { readfile } from "fs";
		let d = json(readfile("/dev/stdin"));
		let up = [ upstream ];
		if (split != "dnssplitter-ng") {
			let specific = filter(d.upstream_dns ?? [], (u) => index(u, "[/") == 0);
			for (u in specific) push(up, u);
		}
		print(sprintf("%J", { upstream_dns: up, upstream_dns_file: ufile, fallback_dns: [], use_private_ptr_resolvers: false, upstream_timeout: +timeout }));
	' < "$DM_TMP/agh.body" > "$DM_TMP/invariants.json"
	if ! dm_agh_api POST /control/dns_config "$DM_TMP/invariants.json"; then
		dm_err "AdGuardHome rejected the DNS settings (HTTP $AGH_HTTP): $(head -c 200 "$DM_TMP/agh.body" | tr -d '\n')"
		# A rejected reconfiguration leaves AdGuardHome without usable upstreams: put the
		# upstream of this mode back at once, without the China split, rather than leave it dead.
		printf '{"upstream_dns":["%s"],"upstream_dns_file":"","fallback_dns":[],"use_private_ptr_resolvers":false,"upstream_timeout":%s}' "$DM_AGH_UPSTREAM" "$DM_AGH_TIMEOUT" > "$DM_TMP/recover.json"
		dm_agh_api POST /control/dns_config "$DM_TMP/recover.json" && dm_warn "AdGuardHome runs with $DM_AGH_UPSTREAM for every domain until this is fixed" || dm_err "AdGuardHome DNS settings could not be restored"
		return 1
	fi
	dm_agh_api GET /control/dns_info || return 1
	dm_agh_invariants_ok "$DM_UPSTREAMS_WANTED" < "$DM_TMP/agh.body" || { dm_err "AdGuardHome DNS settings could not be enforced"; return 1; }
}

# Only once AdGuardHome runs with the plan C invariants: while upstream_dns_file points at
# a file AdGuardHome cannot load, it has no upstreams at all, so the file must never go first.
agh_retire_upstreams_file() {
	local file="$1"
	[ -n "$file" ] || return 0
	dm_agh_api GET /control/dns_info || { dm_warn "cannot read the AdGuardHome DNS settings (HTTP $AGH_HTTP); $file kept"; return 1; }
	dm_agh_invariants_ok "" < "$DM_TMP/agh.body" > /dev/null || { dm_warn "AdGuardHome is not on the plan C upstreams yet; $file kept"; return 1; }
	rm -f "$file"
	dm_say "AdGuardHome: $file removed, dnssplitter-ng does the China split now"
}

# Plan C only: the dnssplitter-ng listener answers before AdGuardHome is pointed at it.
agh_split_ready() {
	[ "$DM_SPLIT_MODE" = dnssplitter-ng ] || return 0
	if ! dm_split_installed; then
		dm_warn "split_mode=dnssplitter-ng needs the dnssplitter-ng package; using agh for this setup"
		dm_split_use_agh
		return 0
	fi
	dm_split_ready || { dm_err "AdGuardHome was left as it is"; return 1; }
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
	local conf pw i
	[ -x "$DM_AGH_BIN" ] || dm_die "$DM_AGH_BIN not found - is adguardhome installed?"
	mkdir -p "$DM_RUN"
	dm_tmpdir || dm_die "cannot create a temporary directory"
	dm_config
	[ "$DM_BOOTSTRAP" = 1 ] && : > "$DM_PENDING"
	conf=$(dm_agh_conf)
	DM_UPSTREAMS_FILE=$(dm_upstreams_file)
	[ -s "$DM_UPSTREAMS_FILE" ] && [ "$DM_SPLIT_MODE" = agh ] && DM_UPSTREAMS_WANTED="$DM_UPSTREAMS_FILE"

	if [ ! -s "$conf" ]; then
		if dm_running adguardhome; then
			# A failed first boot can leave the stock AGH running with no config at all.
			# Stop it so the fresh-install path can actually write and verify the config.
			dm_warn "AdGuardHome is running without $conf; stopping it to complete the first-boot setup"
			"$DM_AGH_INIT" stop >/dev/null 2>&1
			i=0
			while dm_running adguardhome && [ "$i" -lt 15 ]; do
				i=$((i + 1))
				sleep 1
			done
			dm_running adguardhome && dm_die "could not stop AdGuardHome to repair $conf"
		fi
		agh_fresh_install || return 1
		[ "$DM_BOOTSTRAP" = 1 ] && printf 'fresh\n' > "$DM_PENDING"
	elif [ "$DM_BOOTSTRAP" != 1 ] && ! dm_running adguardhome; then
		"$DM_AGH_INIT" restart >/dev/null 2>&1
		dm_wait_running adguardhome 20 || dm_die "AdGuardHome is installed but not running - check: logread | grep AdGuardHome"
	fi
	if [ "$DM_BOOTSTRAP" = 1 ]; then
		agh_defer
		return 0
	fi

	AGH_PORT=$(dm_agh_port)
	dm_agh_wait_api 30 || dm_die "AdGuardHome web interface is not reachable on 127.0.0.1:$AGH_PORT"

	if ! agh_resolve_creds; then
		dm_warn "AdGuardHome uses a password this app does not know; its settings were left untouched"
		dm_warn "hand it over (and change it) with: adguardhome-chpasswd <new-password>"
		return 0
	fi
	agh_split_ready || return 1
	agh_apply_invariants || return 1

	if [ "$DM_ROTATE" = 1 ]; then
		pw=$(dm_random_password)
		dm_agh_set_password "$pw" || dm_die "could not replace the default AdGuardHome password"
		dm_say "AdGuardHome: default password replaced; the new one is stored in $DM_CRED_FILE"
	fi
	[ "$(cat "$DM_PENDING" 2>/dev/null)" = fresh ] && agh_add_filters
	if [ "$DM_SPLIT_MODE" = dnssplitter-ng ]; then
		agh_retire_upstreams_file "$DM_UPSTREAMS_FILE"
		dm_say "AdGuardHome: everything via $DM_AGH_UPSTREAM (dnssplitter-ng does the China split), no China upstream file, no fallback resolvers"
	elif [ -n "$DM_UPSTREAMS_WANTED" ]; then
		dm_say "AdGuardHome: China domains from $DM_UPSTREAMS_WANTED, everything else via $DM_AGH_UPSTREAM, no fallback resolvers"
	else
		dm_say "AdGuardHome: upstream $DM_AGH_UPSTREAM enforced, no fallback resolvers (no China upstream file - run: dns-manager rules)"
	fi
	rm -f "$DM_PENDING"
}

run
