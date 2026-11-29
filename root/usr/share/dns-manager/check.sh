#!/bin/sh
set -u

. /usr/share/dns-manager/common.sh

MODE="${1:---text}"
DM_LIVE="${DM_LIVE:-0}"
DM_OK=0
DM_NWARN=0
DM_FAIL=0
DM_MY_IPS=""
DM_UPSTREAMS_FILE=$(dm_upstreams_file)
DM_UPSTREAMS_WANTED=""
[ -s "$DM_UPSTREAMS_FILE" ] && DM_UPSTREAMS_WANTED="$DM_UPSTREAMS_FILE"

report() {
	printf '[%s] %s: %s\n' "$1" "$2" "$3" >> "$DM_TMP/report"
	case "$1" in
		OK) DM_OK=$((DM_OK + 1)) ;;
		WARN) DM_NWARN=$((DM_NWARN + 1)) ;;
		FAIL) DM_FAIL=$((DM_FAIL + 1)) ;;
	esac
}

wan_dns() {
	awk '$1 == "nameserver" && $2 !~ /^127\./ && $2 != "::1" { print $2 }' /tmp/resolv.conf.d/resolv.conf.auto 2>/dev/null
}

toml_line() {
	grep -E "^[[:space:]]*$1[[:space:]]*=" "$DM_DNCRYPT_CONF" 2>/dev/null | head -1
}

check_dnsmasq() {
	local port noresolv servers
	port=$(uci -q get dhcp.@dnsmasq[0].port)
	noresolv=$(uci -q get dhcp.@dnsmasq[0].noresolv)
	servers=$(uci -q get dhcp.@dnsmasq[0].server)
	if [ "$port" = 0 ]; then
		report OK "dnsmasq" "DNS listener disabled (port=0), DHCP only"
	else
		report FAIL "dnsmasq" "DNS listener on port $port can forward to WAN-assigned resolvers - run: dns-manager setup"
	fi
	[ -z "$servers" ] || report WARN "dnsmasq" "explicit 'server' entries present ($servers); inert while port=0"
	if [ "$port" != 0 ] && [ "$noresolv" != 1 ]; then
		report FAIL "dnsmasq" "noresolv is not set: dnsmasq would query the WAN-assigned resolvers"
	fi
	[ "$(uci -q get dhcp.@dnsmasq[0].cachelocal)" != 0 ] || report FAIL "dhcp" "cachelocal=0 hands out WAN-assigned DNS servers to DHCP clients"
}

check_dhcp_section() {
	local cfg="$1" opts item ip rest a mine
	opts=$(dm_dhcp_options "$cfg")
	for item in $opts; do
		case "$item" in
			6,*) ;;
			*) continue ;;
		esac
		rest="${item#6,}"
		while [ -n "$rest" ]; do
			ip="${rest%%,*}"
			if [ "$ip" = "$rest" ]; then rest=""; else rest="${rest#*,}"; fi
			mine=0
			for a in $DM_MY_IPS; do
				[ "$a" = "$ip" ] && mine=1
			done
			[ "$mine" = 1 ] || report WARN "dhcp[$cfg]" "option 6 hands out $ip, a DNS server outside this router"
		done
	done
	return 0
}

check_dhcp_options() {
	local cfg
	DM_MY_IPS=$(ip -4 -o addr 2>/dev/null | awk '{ print $4 }' | cut -d/ -f1)
	for cfg in $(dm_dhcp_sections dhcp); do
		check_dhcp_section "$cfg"
	done
	true
}

check_dnscrypt() {
	local v
	if [ ! -f "$DM_DNCRYPT_CONF" ]; then
		report FAIL "dnscrypt-proxy" "$DM_DNCRYPT_CONF not found"
		return 0
	fi
	v=$(toml_line listen_addresses)
	case "$v" in
		*127.0.0.1:9053*) report OK "dnscrypt-proxy" "listens on 127.0.0.1:9053" ;;
		*) report FAIL "dnscrypt-proxy" "listen_addresses has no 127.0.0.1:9053" ;;
	esac
	v=$(toml_line ignore_system_dns)
	case "$v" in
		*true*) report OK "dnscrypt-proxy" "ignore_system_dns = true" ;;
		*) report FAIL "dnscrypt-proxy" "ignore_system_dns is not true: system resolvers may be used" ;;
	esac
	v=$(toml_line bootstrap_resolvers)
	case "$v" in
		*8.8.8.8*|*1.1.1.1*) report WARN "dnscrypt-proxy" "bootstrap resolvers are the stock ones: ${v##*=}" ;;
	esac
	v=$(toml_line forwarding_rules)
	[ -z "$v" ] || report FAIL "dnscrypt-proxy" "forwarding_rules is active again ($v): China routing belongs to AdGuardHome - run: dns-manager setup"
	if dm_running dnscrypt-proxy; then
		report OK "dnscrypt-proxy" "running"
	else
		report FAIL "dnscrypt-proxy" "not running"
	fi
}

check_upstreams() {
	local key res bad info
	if [ ! -s "$DM_UPSTREAMS_FILE" ]; then
		report FAIL "upstreams" "$DM_UPSTREAMS_FILE is missing (run: dns-manager rules)"
		return 0
	fi
	key="$(date -r "$DM_UPSTREAMS_FILE" +%s) $(wc -c < "$DM_UPSTREAMS_FILE")"
	res=$(cat "$DM_RUN/upstreams.scan" 2>/dev/null)
	if [ "${res%%|*}" != "$key" ]; then
		bad=$(awk -v general="$DM_AGH_UPSTREAM" '
			/^#/ || NF == 0 { next }
			/^\[\/[a-z0-9._-]+\/\]tcp:\/\/(\[[0-9a-fA-F:]+\]|[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+):[0-9]+$/ { next }
			$0 == general { gen++; next }
			{ bad++ }
			END { printf "%d %d", bad + 0, gen + 0 }' "$DM_UPSTREAMS_FILE")
		res="$key|$bad"
		echo "$res" > "$DM_RUN/upstreams.scan"
	fi
	res="${res#*|}"
	bad=${res%% *}
	if [ "$bad" = 0 ] && [ "${res##* }" = 1 ]; then
		info=$(dm_upstreams_info "$DM_UPSTREAMS_FILE")
		report OK "upstreams" "$(printf '%s\n' "$info" | sed -n 1p) China domains -> $(printf '%s\n' "$info" | sed -n 2p) ($DM_UPSTREAMS_FILE), all lines well-formed"
	else
		report FAIL "upstreams" "$bad malformed lines, ${res##* } general entries instead of 1, in $DM_UPSTREAMS_FILE (run: dns-manager rules)"
	fi
}

check_agh() {
	local legacy
	[ -f "$DM_PENDING" ] && report FAIL "adguardhome" "setup is still pending from the first boot ($DM_PENDING); it completes once the network is up"
	if dm_running adguardhome; then
		report OK "adguardhome" "running"
	else
		report FAIL "adguardhome" "not running"
		return 0
	fi
	AGH_PORT=$(dm_agh_port)
	dm_wait_http "$AGH_PORT" 3 || { report FAIL "adguardhome" "web interface not reachable on 127.0.0.1:$AGH_PORT"; return 0; }
	for legacy in admin123 admin; do
		AGH_PASS=$legacy
		if dm_agh_login_ok; then
			report FAIL "adguardhome" "still uses the default password admin/$legacy"
			break
		fi
	done
	if dm_agh_creds && dm_agh_login_ok; then
		if ! dm_agh_api GET /control/dns_info; then
			report WARN "adguardhome" "cannot read the DNS settings (HTTP $AGH_HTTP)"
		elif dm_agh_invariants_ok "$DM_UPSTREAMS_WANTED" < "$DM_TMP/agh.body" > "$DM_TMP/inv.err"; then
			report OK "adguardhome" "upstream $DM_AGH_UPSTREAM, China upstream file in use, no fallback resolvers, system resolvers unused"
		else
			report FAIL "adguardhome" "$(tr '\n' ';' < "$DM_TMP/inv.err")"
		fi
	else
		report WARN "adguardhome" "password unknown, DNS settings unverified (adguardhome-chpasswd <new-password> takes it over)"
	fi
}

# Asks AdGuardHome for one name under a China domain and one foreign name, then reads
# from its query log which upstream answered each: the settings alone do not show that.
# The random labels defeat the cache, a cached answer would report an older upstream.
check_routing() {
	local first cn_probe fx_probe res cn_up fx_up expected u ok_cn=0
	[ -n "$DM_UPSTREAMS_WANTED" ] && dm_running adguardhome || return 0
	dm_config
	dm_agh_creds && dm_agh_login_ok || return 0
	dm_normalize_dns "$DM_CHINA_DNS" || return 0
	first=$(awk '/^\[\// { d = $0; sub(/^\[\//, "", d); sub(/\/\].*$/, "", d); print d; exit }' "$DM_UPSTREAMS_FILE")
	[ -n "$first" ] || return 0
	cn_probe="dm-check-$RANDOM.$first"
	fx_probe="dm-check-$RANDOM.example"
	dig @127.0.0.1 -p 53 -q "$cn_probe" A +time=3 +tries=1 >/dev/null 2>&1
	dig @127.0.0.1 -p 53 -q "$fx_probe" A +time=5 +tries=1 >/dev/null 2>&1
	sleep 1
	dm_agh_api GET "/control/querylog?limit=40" || { report WARN "routing" "cannot read the AdGuardHome query log (HTTP $AGH_HTTP)"; return 0; }
	res=$(ucode -D cn="$cn_probe" -D fx="$fx_probe" -e '
		import { readfile } from "fs";
		let d = json(readfile("/dev/stdin"));
		let r = { cn: "", fx: "" };
		for (e in (d.data ?? [])) {
			let n = lc((e.question ?? {}).name ?? "");
			if (n == cn) r.cn = e.upstream ?? "";
			if (n == fx) r.fx = e.upstream ?? "";
		}
		print(r.cn, "\n", r.fx, "\n");
	' < "$DM_TMP/agh.body" 2>/dev/null) || { report WARN "routing" "query log format not recognized, routing unverified"; return 0; }
	cn_up=$(printf '%s\n' "$res" | sed -n 1p)
	fx_up=$(printf '%s\n' "$res" | sed -n 2p)
	if [ -z "$cn_up" ] || [ -z "$fx_up" ]; then
		report WARN "routing" "the probes are not in the AdGuardHome query log (disabled?), routing unverified"
		return 0
	fi
	expected=$(printf '%s\n' "$DM_DNS" | tr -d ' ' | tr ',' '\n' | sed 's|^|tcp://|')
	for u in $expected; do
		[ "$u" = "$cn_up" ] && ok_cn=1
	done
	[ "$ok_cn" = 1 ] || report FAIL "routing" "a China domain went to $cn_up instead of a China resolver - run: dns-manager setup"
	[ "$fx_up" = "$DM_AGH_UPSTREAM" ] || report FAIL "routing" "a foreign domain went to $fx_up instead of $DM_AGH_UPSTREAM - run: dns-manager setup"
	[ "$ok_cn" = 1 ] && [ "$fx_up" = "$DM_AGH_UPSTREAM" ] && report OK "routing" "China domains -> $cn_up, everything else -> $fx_up"
	return 0
}

check_china_dns() {
	local w overlap=""
	dm_config
	if ! dm_normalize_dns "$DM_CHINA_DNS"; then
		report FAIL "china_dns" "$DM_DNS_ERROR"
		return 0
	fi
	report OK "china_dns" "$DM_DNS"
	for w in $(wan_dns); do
		case ", $DM_DNS," in
			*", $w:"*|*", [$w]"*) overlap="$overlap $w" ;;
		esac
	done
	[ -z "$overlap" ] || report WARN "china_dns" "contains WAN-assigned resolvers ($overlap ): fine only when configured on purpose"
}

check_resolv() {
	if grep -qE '^nameserver[[:space:]]+(127\.0\.0\.1|::1)[[:space:]]*$' /etc/resolv.conf 2>/dev/null; then
		report OK "router resolver" "/etc/resolv.conf points to this router"
	else
		report FAIL "router resolver" "/etc/resolv.conf does not use 127.0.0.1: the router itself would bypass AdGuardHome"
	fi
}

check_names() {
	[ "$DM_LOCAL_NAMES" = 1 ] || return 0
	if dm_agh_creds && dm_agh_login_ok && dm_agh_api GET /control/filtering/status; then
		if grep -qF "$DM_NAMES_BEGIN" "$DM_TMP/agh.body"; then
			report OK "local names" "synced to AdGuardHome"
		else
			report WARN "local names" "not synced to AdGuardHome (run: dns-manager local-names)"
		fi
	else
		report WARN "local names" "not synced since boot (run: dns-manager local-names)"
	fi
}

check_live() {
	local d
	for d in www.baidu.com github.com; do
		if dig @127.0.0.1 -p 53 -q "$d" A +time=3 +tries=1 2>/dev/null | grep -q 'status: NOERROR'; then
			report OK "live lookup" "$d resolves through 127.0.0.1:53"
		else
			report WARN "live lookup" "$d does not resolve through 127.0.0.1:53 right now"
		fi
	done
}

run() {
	mkdir -p "$DM_RUN"
	dm_tmpdir || dm_die "cannot create a temporary directory"
	: > "$DM_TMP/report"
	check_dnsmasq
	check_dhcp_options
	check_dnscrypt
	check_upstreams
	check_agh
	check_routing
	check_china_dns
	check_resolv
	check_names
	[ "$MODE" = --text ] && [ "$DM_LIVE" != 0 ] && check_live
	printf 'ok=%d warn=%d fail=%d\n' "$DM_OK" "$DM_NWARN" "$DM_FAIL" > "$DM_TMP/summary"
	if [ "$MODE" = --brief ]; then
		cat "$DM_TMP/summary"
		grep -E '^\[(WARN|FAIL)\]' "$DM_TMP/report"
	else
		cat "$DM_TMP/report" "$DM_TMP/summary"
	fi
	[ "$DM_FAIL" -eq 0 ]
}

run
