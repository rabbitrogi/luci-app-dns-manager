#!/bin/sh

PATH="/usr/sbin:/usr/bin:/sbin:/bin"

DM_DIR="/etc/dns-manager"
DM_LIB="/usr/share/dns-manager"
DM_RUN="/tmp/dns-manager"
DM_BASE_LIST="$DM_DIR/chinalist.txt"
DM_CUSTOM_FILE="$DM_DIR/custom-chinalist.txt"
DM_TOP_FILE="/etc/dns-warmup/top-domains.txt"
DM_LEGACY_RULES_FILE="/etc/dnscrypt-proxy2/forwarding-rules.txt"
DM_UPSTREAMS_NAME="agh-upstreams.txt"
DM_DNCRYPT_CONF="/etc/dnscrypt-proxy2/dnscrypt-proxy.toml"
DM_DNCRYPT_BIN="/usr/sbin/dnscrypt-proxy"
DM_DNCRYPT_INIT="/etc/init.d/dnscrypt-proxy"
DM_AGH_BIN="/usr/bin/AdGuardHome"
DM_AGH_INIT="/etc/init.d/adguardhome"
DM_CRED_FILE="$DM_DIR/agh.password"
DM_DEFAULT_CHINA_DNS="223.5.5.5:53, 223.6.6.6:53"
DM_DEFAULT_URL="https://raw.githubusercontent.com/pexcn/daily/gh-pages/chinalist/chinalist.txt"
DM_AGH_UPSTREAM="tcp://127.0.0.1:9053"
# Plan C (split_mode=dnssplitter-ng): the dnssplitter-ng package does the China split
# and AdGuardHome sends everything to it.  The two packages only talk through these
# paths, the CLI and the DNS port.
DM_SPLIT_MODE="agh"
DM_AGH_TIMEOUT=3
DM_SPLIT_BIN="/usr/bin/dnssplitter-ng"
DM_SPLIT_INIT="/etc/init.d/dnssplitter-ng"
DM_SPLIT_LIST="/etc/dnssplitter-ng/china.list"
DM_SPLIT_CUSTOM_FILE="/etc/dnssplitter-ng/custom-chinalist.txt"
DM_SPLIT_UPSTREAM="tcp://127.0.0.1:5353"
DM_SPLIT_API="127.0.0.1:5354"
DM_SPLIT_CHINA_DNS=""
DM_NAMES_BEGIN="# dns-manager:local-names begin"
DM_NAMES_END="# dns-manager:local-names end"
DM_PENDING="$DM_DIR/agh.pending"
DM_BOOTSTRAP="${DM_BOOTSTRAP:-0}"

DM_CHINA_DNS=""
DM_DNS=""
DM_DNS_ERROR=""
DM_URL=""
DM_PROXY=""
DM_PROXY_ERROR=""
DM_MIN_DOMAINS=10000
DM_TOP_COUNT=300
DM_WARMUP_BATCH=20
DM_WARMUP_ENABLED=1
DM_LOCAL_NAMES=1
DM_VALID_COUNT=0
DM_INVALID_COUNT=0
DM_TMP=""
AGH_USER="admin"
AGH_PASS=""
AGH_PORT="3000"
AGH_HTTP="000"
RES_HOST=""
RES_PORT=53

DM_AWK_DOMAIN='
function valid_domain(d,    n, i, l) {
	if (d == "" || length(d) > 253) return 0
	n = split(d, p, /\./)
	for (i = 1; i <= n; i++) {
		l = p[i]
		if (l == "" || length(l) > 63) return 0
		if (l ~ /^-/ || l ~ /[^a-z0-9_-]/) return 0
	}
	return 1
}'

dm_say() { printf '%s\n' "$*"; }
dm_warn() { printf 'Warning: %s\n' "$*" >&2; }
dm_err() { printf 'Error: %s\n' "$*" >&2; }
dm_die() { dm_err "$*"; exit 1; }

dm_uint() {
	case "$1" in ''|*[!0-9]*) printf '%s\n' "$2"; return ;; esac
	if [ "$1" -gt "$3" ]; then printf '%s\n' "$2"; else printf '%s\n' "$1"; fi
}

dm_get() {
	local v
	v=$(uci -q get "dns-manager.main.$1")
	printf '%s\n' "${v:-$2}"
}

# split_mode defaults to dnssplitter-ng; anything other than agh or dnssplitter-ng
# counts as agh and is warned about here (check.sh reports it as a failure on the raw value).
dm_split_mode() {
	local v
	v=$(dm_get split_mode dnssplitter-ng)
	case "$v" in
		agh|dnssplitter-ng) DM_SPLIT_MODE="$v" ;;
		*) DM_SPLIT_MODE="agh"; dm_warn "unknown split_mode '$v', using agh (expected agh or dnssplitter-ng)" ;;
	esac
}

# AdGuardHome's upstream timeout, decided once by the split mode.  Plan C waits 8s:
# the engine's mosdns forward holds a hung primary (9053) for 5s before its foreign
# fallback (threshold 6000ms) answers, so 3s would return and cache SERVFAIL first.
# With the optional DoT tier (dnssplitter-ng.main.dot_enabled=1) the chain is
# 9053 -> 9054 -> 9055: the nested outer threshold is 12000ms, so 9054 can burn another
# 5s before the third tier is even asked, and 9055 then needs its own response budget
# on top.  8s would expire before 9055 answers and cache a SERVFAIL, so the timeout
# goes to 15s.  Plan B keeps 3s so a dead China server costs at most one short stall
# before the next one.
dm_agh_timeout() {
	local dot
	case "$DM_SPLIT_MODE" in
		dnssplitter-ng)
			DM_AGH_TIMEOUT=8
			dot=$(dm_get_split dot_enabled 0)
			[ "$dot" = 1 ] && DM_AGH_TIMEOUT=15
			;;
		*) DM_AGH_TIMEOUT=3 ;;
	esac
}

# The engine's listen address as AdGuardHome has to spell it: always tcp://, because
# dnsproxy reads a UDP reply into a buffer sized by the client's advertised EDNS size
# (dnsproxy#524), the same reason plan B forces tcp for its general upstream.
dm_split_upstream() {
	local listen
	listen=$(uci -q get dnssplitter-ng.main.listen)
	DM_SPLIT_UPSTREAM="tcp://${listen:-127.0.0.1:5353}"
}

# Falls back to plan B for one setup when the engine is absent: an unset or default
# split_mode of dnssplitter-ng must never leave AdGuardHome without a working upstream.
dm_split_use_agh() {
	DM_SPLIT_MODE="agh"
	dm_agh_timeout
	DM_UPSTREAMS_WANTED=""
	DM_AGH_UPSTREAM="tcp://127.0.0.1:9053"
}

dm_config() {
	DM_CHINA_DNS=$(dm_get china_dns "$DM_DEFAULT_CHINA_DNS")
	DM_URL=$(dm_get chinalist_url "$DM_DEFAULT_URL")
	DM_PROXY=$(dm_get dnscrypt_proxy "")
	dm_normalize_proxy "$DM_PROXY"
	DM_MIN_DOMAINS=$(dm_uint "$(dm_get min_domains 10000)" 10000 100000000)
	DM_TOP_COUNT=$(dm_uint "$(dm_get top_domains_count 300)" 300 5000)
	DM_WARMUP_BATCH=$(dm_uint "$(dm_get warmup_batch 20)" 20 500)
	DM_WARMUP_ENABLED=$(dm_get warmup_enabled 1)
	DM_LOCAL_NAMES=$(dm_get local_names 1)
	dm_split_mode
	dm_agh_timeout
	DM_SPLIT_CHINA_DNS=$(dm_get_split china_dns "$DM_DEFAULT_CHINA_DNS")
	DM_SPLIT_API=$(uci -q get dnssplitter-ng.main.api_listen)
	DM_SPLIT_API="${DM_SPLIT_API:-127.0.0.1:5354}"
	DM_AGH_UPSTREAM="tcp://127.0.0.1:9053"
	[ "$DM_SPLIT_MODE" = dnssplitter-ng ] && dm_split_upstream && DM_AGH_UPSTREAM="$DM_SPLIT_UPSTREAM"
	return 0
}

# $1: option of dnssplitter-ng.main, $2: default.
dm_get_split() {
	local v
	v=$(uci -q get "dnssplitter-ng.main.$1")
	[ -n "$v" ] || v="$2"
	printf '%s\n' "$v"
}

# The dnssplitter-ng package is installed: its CLI and its init script.
dm_split_installed() { [ -x "$DM_SPLIT_BIN" ] && [ -x "$DM_SPLIT_INIT" ]; }

# Plan C: enable and start the dnssplitter-ng service, generate its list when missing
# (mosdns refuses to start without one) and wait until the listener answers.  Every
# caller that points AdGuardHome at the engine goes through here first.
dm_split_ready() {
	dm_split_installed || { dm_err "dnssplitter-ng is not installed ($DM_SPLIT_BIN, $DM_SPLIT_INIT) - install it or set split_mode=agh"; return 1; }
	"$DM_SPLIT_INIT" enable >/dev/null 2>&1
	dm_running dnssplitter-ng || "$DM_SPLIT_INIT" start >/dev/null 2>&1
	[ -s "$DM_SPLIT_LIST" ] || "$DM_SPLIT_BIN" rules
	dm_split_answers && { dm_say "dnssplitter-ng: answering on ${DM_SPLIT_UPSTREAM#tcp://}"; return 0; }
	dm_err "dnssplitter-ng did not start answering on ${DM_SPLIT_UPSTREAM#tcp://} - check: logread | grep dnssplitter-ng"
	return 1
}

# The engine's listener answers a query on its listen address (any rcode counts).
# Bounded wait, integer seconds: BusyBox sleep has no fractions.
dm_split_answers() {
	local listen host port i=0
	listen="${DM_SPLIT_UPSTREAM#tcp://}"
	host="${listen%:*}"
	port="${listen##*:}"
	host="${host#[}"
	host="${host%}"
	while [ "$i" -lt "${1:-15}" ]; do
		dig @"$host" -p "$port" -q localhost A +time=1 +tries=1 >/dev/null 2>&1 && return 0
		i=$((i + 1))
		sleep 1
	done
	return 1
}

dm_dhcp_sections() {
	uci -q show dhcp | sed -n "s/^dhcp\.\([A-Za-z0-9_]*\)=$1$/\1/p"
}

dm_dhcp_options() {
	uci -q show "dhcp.$1.dhcp_option" | sed -e "s/^dhcp\.[^.]*\.dhcp_option=//" -e "s/'//g"
}

dm_interface_ips() {
	local status
	status=$(ubus call "network.interface.$1" status 2>/dev/null)
	[ -n "$status" ] || return 0
	printf '%s' "$status" | ucode -e '
		import { readfile } from "fs";
		let d = json(readfile("/dev/stdin"));
		let addrs = d["ipv4-address"] ?? [];
		for (a in addrs) print(a.address, "\n");
	'
}

dm_valid_domain() {
	local d="$1" label rest
	case "$d" in ''|.*|*.|*..*) return 1 ;; esac
	[ "${#d}" -le 253 ] || return 1
	rest="$d"
	while [ -n "$rest" ]; do
		label="${rest%%.*}"
		if [ "$label" = "$rest" ]; then rest=""; else rest="${rest#*.}"; fi
		case "$label" in ''|-*|*[!a-zA-Z0-9_-]*) return 1 ;; esac
		[ "${#label}" -le 63 ] || return 1
	done
	return 0
}

dm_valid_label() {
	case "$1" in ''|-*|*.*|*[!a-zA-Z0-9_-]*) return 1 ;; esac
	[ "${#1}" -le 63 ]
}

dm_clean_list() {
	awk -v reject="${3:-/dev/null}" -v badfile="$2.bad" "$DM_AWK_DOMAIN"'
		{
			line = $0
			sub(/\r$/, "", line)
			gsub(/^[ \t]+|[ \t]+$/, "", line)
			if (line == "" || line ~ /^#/) next
			line = tolower(line)
			if (valid_domain(line)) print line
			else { bad++; print $0 > reject }
		}
		END { print bad + 0 > badfile }' "$1" > "$2"
	DM_VALID_COUNT=$(wc -l < "$2")
	DM_INVALID_COUNT=$(cat "$2.bad" 2>/dev/null || echo 0)
}

dm_valid_ipv4() {
	local IFS=. n
	case "$1" in ''|*[!0-9.]*) return 1 ;; esac
	set -- $1
	[ $# -eq 4 ] || return 1
	for n in "$@"; do
		case "$n" in ''|*[!0-9]*) return 1 ;; esac
		[ "${#n}" -le 3 ] && [ "$n" -le 255 ] || return 1
	done
	return 0
}

dm_valid_ipv6() {
	case "$1" in ''|*[!0-9A-Fa-f:.]*) return 1 ;; esac
	case "$1" in *:*) return 0 ;; esac
	return 1
}

dm_parse_resolver() {
	local host rest
	RES_HOST=""
	RES_PORT=53
	case "$1" in
	\[*)
		host="${1#\[}"
		host="${host%%\]*}"
		rest="${1#*\]}"
		case "$rest" in '') ;; :*) RES_PORT="${rest#:}" ;; *) return 1 ;; esac
		dm_valid_ipv6 "$host" || return 1
		RES_HOST="[$host]"
		;;
		*)
			host="${1%%:*}"
			rest="${1#*:}"
			RES_PORT=53
			if [ "$host" = "$1" ]; then
				dm_valid_ipv4 "$host" || return 1
				RES_HOST="$host"
			elif dm_valid_ipv4 "$host"; then
				RES_HOST="$host"
				RES_PORT="$rest"
			else
				dm_valid_ipv6 "$1" || return 1
				RES_HOST="[$1]"
			fi
			;;
	esac
	[ -n "$RES_PORT" ] || return 1
	case "$RES_PORT" in ''|*[!0-9]*) return 1 ;; esac
	[ "$RES_PORT" -ge 1 ] && [ "$RES_PORT" -le 65535 ] || return 1
	return 0
}

# $1: value of dns-manager.main.dnscrypt_proxy.  Parsed once at the boundary into
# DM_PROXY / DM_PROXY_ERROR: only a loopback socks5 URL survives into DM_PROXY, so a
# broken or hostile value can never reach the TOML as prose.  Empty keeps the direct
# primary.  Only TCP rides a SOCKS dialer, and dnscrypt-proxy resets its protocol to
# UDP unless force_tcp is set, so setup writes force_tcp = true alongside the proxy.
dm_normalize_proxy() {
	local rest userinfo host port
	DM_PROXY=""
	DM_PROXY_ERROR=""
	case "$1" in
		'') return 0 ;;
		socks5://*) rest="${1#socks5://}" ;;
		*) DM_PROXY_ERROR="dnscrypt_proxy must be empty or a socks5:// URL"; return 1 ;;
	esac
	userinfo="${rest%%@*}"
	if [ "$userinfo" != "$rest" ]; then
		rest="${rest#*@}"
		case "$userinfo" in
			''|*[!A-Za-z0-9._~%:]*) DM_PROXY_ERROR="dnscrypt_proxy: invalid characters in the proxy credentials"; return 1 ;;
		esac
	fi
	case "$rest" in
		\[*\]:*)
			host="${rest%%\]:*}"
			host="${host#\[}"
			port="${rest#*\]:}"
			;;
		\[*)
			DM_PROXY_ERROR="dnscrypt_proxy needs a port, e.g. socks5://127.0.0.1:19053"; return 1 ;;
		*)
			host="${rest%%:*}"
			port="${rest#*:}"
			[ "$port" != "$rest" ] || { DM_PROXY_ERROR="dnscrypt_proxy needs a port, e.g. socks5://127.0.0.1:19053"; return 1; }
			;;
	esac
	if [ "$host" = "::1" ]; then
		:
	elif [ "${host#127.}" != "$host" ] && dm_valid_ipv4 "$host"; then
		:
	else
		DM_PROXY_ERROR="dnscrypt_proxy: only loopback proxies (127.x.x.x, ::1) are allowed, got '$host'"; return 1
	fi
	case "$port" in
		''|*[!0-9]*) DM_PROXY_ERROR="dnscrypt_proxy: invalid port '$port'"; return 1 ;;
	esac
	[ "$port" -ge 1 ] && [ "$port" -le 65535 ] || { DM_PROXY_ERROR="dnscrypt_proxy: port '$port' is out of range"; return 1; }
	DM_PROXY="$1"
	return 0
}

dm_normalize_dns() {
	local rest="$1" item
	DM_DNS=""
	DM_DNS_ERROR=""
	while [ -n "$rest" ]; do
		item="${rest%%,*}"
		if [ "$item" = "$rest" ]; then rest=""; else rest="${rest#*,}"; fi
		item=$(printf '%s' "$item" | tr -d ' \t')
		[ -n "$item" ] || continue
		if ! dm_parse_resolver "$item"; then
			DM_DNS_ERROR="invalid resolver '$item' in china_dns (expected IP[:port])"
			return 1
		fi
		DM_DNS="$DM_DNS${DM_DNS:+, }$RES_HOST:$RES_PORT"
	done
	[ -n "$DM_DNS" ] || { DM_DNS_ERROR="china_dns is empty"; return 1; }
	return 0
}

dm_lock_run() {
	local name="$1" dir owner rc
	shift
	mkdir -p "$DM_RUN"
	dir="$DM_RUN/lock-$name"
	while ! mkdir "$dir" 2>/dev/null; do
		owner=$(cat "$dir/pid" 2>/dev/null)
		if [ -n "$owner" ] && kill -0 "$owner" 2>/dev/null; then
			dm_err "another dns-manager '$name' operation is already running; try again in a moment"
			return 75
		fi
		rm -rf "$dir"
	done
	echo "$$" > "$dir/pid"
	"$@"
	rc=$?
	rm -rf "$dir"
	return $rc
}

dm_tmpdir() {
	mkdir -p "$DM_RUN"
	DM_TMP=$(mktemp -d "$DM_RUN/tmp.XXXXXX") || return 1
	trap 'rm -rf "$DM_TMP"' EXIT
	trap 'exit 1' HUP INT TERM
	return 0
}

dm_running() { /etc/init.d/"$1" running >/dev/null 2>&1; }

dm_wait_running() {
	local i=0
	while [ "$i" -lt "${2:-10}" ]; do
		dm_running "$1" && return 0
		i=$((i + 1))
		sleep 1
	done
	return 1
}

dm_port_free() { ! netstat -tln 2>/dev/null | grep -q ":$1 "; }

dm_free_port() {
	local p="$1"
	while [ "$p" -le $(($1 + 20)) ]; do
		dm_port_free "$p" && { printf '%s\n' "$p"; return 0; }
		p=$((p + 1))
	done
	return 1
}

dm_install_file() {
	cat "$1" > "$2.tmp.$$" && chmod 0644 "$2.tmp.$$" && mv "$2.tmp.$$" "$2"
}

dm_agh_conf() {
	local conf
	conf=$(uci -q get adguardhome.config.config_file) || conf=$(uci -q get adguardhome.config.config) || conf=/etc/adguardhome.yaml
	printf '%s\n' "$conf"
}

dm_agh_user() { uci -q get adguardhome.config.user || printf 'adguardhome\n'; }
dm_agh_group() { uci -q get adguardhome.config.group || printf 'adguardhome\n'; }

dm_agh_port() {
	local conf port
	conf=$(dm_agh_conf)
	port=$(awk '$1 == "address:" && inhttp { print $2; exit } /^http:/ { inhttp = 1 }' "$conf" 2>/dev/null)
	port="${port##*:}"
	printf '%s\n' "${port:-3000}"
}

# AdGuardHome reads the China upstream list itself, so it has to live where the
# (jailed) AdGuardHome process can see it: next to its configuration file.
dm_upstreams_file() {
	printf '%s/%s\n' "$(dirname "$(dm_agh_conf)")" "$DM_UPSTREAMS_NAME"
}

# Prints three lines for the upstream file ($1): domain count, resolvers in china_dns
# notation, number of general entries.  Resolvers are read from the entries of the first
# domain (every domain has one entry per resolver).  Cached by mtime and size: 200k+ lines.
dm_upstreams_info() {
	local file="$1" cache="$DM_RUN/upstreams.info" key res rest
	if [ ! -s "$file" ]; then
		printf '0\n\n0\n'
		return 0
	fi
	mkdir -p "$DM_RUN"
	key="$(date -r "$file" +%s) $(wc -c < "$file")"
	res=$(cat "$cache" 2>/dev/null)
	if [ "${res%%|*}" != "$key" ]; then
		res="$key|$(awk '
			/^#/ || NF == 0 { next }
			!/^\[/ { general++; next }
			{
				s = $0
				sub(/^\[[^][]*\]/, "", s)
				total++
				if (r == 0) {
					if (n > 0 && s == a[0]) r = n
					else a[n++] = s
				}
			}
			END {
				if (r == 0) r = n
				for (i = 0; i < r; i++) {
					t = a[i]
					sub(/^tcp:\/\//, "", t)
					out = out (i ? ", " : "") t
				}
				printf "%d %s %d", (r ? total / r : 0), out, general
			}' "$file")"
		echo "$res" > "$cache"
	fi
	res="${res#*|}"
	rest="${res#* }"
	printf '%s\n' "${res%% *}" "${rest% *}" "${res##* }"
}

dm_agh_creds() {
	AGH_USER="admin"
	AGH_PASS=""
	[ -s "$DM_CRED_FILE" ] || return 1
	{
		read -r AGH_USER
		read -r AGH_PASS
	} < "$DM_CRED_FILE"
	[ -n "$AGH_USER" ] && [ -n "$AGH_PASS" ]
}

dm_agh_store_creds() {
	local tmp="$DM_CRED_FILE.tmp.$$"
	( umask 077; printf '%s\n%s\n' "$1" "$2" > "$tmp" ) && mv "$tmp" "$DM_CRED_FILE"
	chmod 0600 "$DM_CRED_FILE"
}

dm_agh_api() {
	local timeout="${4:-20}"
	AGH_HTTP="000"
	[ -n "$DM_TMP" ] || return 1
	if [ -n "${3:-}" ]; then
		AGH_HTTP=$(curl -s -m "$timeout" -o "$DM_TMP/agh.body" -w '%{http_code}' -u "$AGH_USER:$AGH_PASS" \
			-X "$1" -H 'Content-Type: application/json' -d @"$3" "http://127.0.0.1:$AGH_PORT$2")
	else
		AGH_HTTP=$(curl -s -m "$timeout" -o "$DM_TMP/agh.body" -w '%{http_code}' -u "$AGH_USER:$AGH_PASS" \
			-X "$1" -H 'Content-Type: application/json' "http://127.0.0.1:$AGH_PORT$2")
	fi
	[ "$AGH_HTTP" != 000 ] || return 1
	case "$AGH_HTTP" in 2*) return 0 ;; esac
	return 1
}

dm_agh_login_ok() {
	[ -n "$AGH_PASS" ] || return 1
	[ "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -u "$AGH_USER:$AGH_PASS" "http://127.0.0.1:$AGH_PORT/control/status")" = 200 ]
}

dm_wait_http() {
	local i=0
	while [ "$i" -lt "${2:-30}" ]; do
		[ "$(curl -s -m 2 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$1/")" != 000 ] && return 0
		i=$((i + 1))
		sleep 1
	done
	return 1
}

dm_agh_wait_api() { dm_wait_http "$AGH_PORT" "${1:-30}"; }

# $1: upstream file.  Makes the running AdGuardHome read it again through its API and
# report it back.  Returns 1 when AdGuardHome cannot be reached with the stored password
# (it keeps running with the upstreams it has), 2 when it rejected the file or did not
# report it.  Needs dm_tmpdir.
dm_agh_reload_upstreams() {
	local file="$1"
	[ -n "$DM_TMP" ] || return 1
	AGH_PORT=$(dm_agh_port)
	dm_agh_wait_api 5 || { dm_err "AdGuardHome web interface is not reachable on 127.0.0.1:$AGH_PORT"; return 1; }
	dm_agh_creds && dm_agh_login_ok || { dm_err "AdGuardHome password unknown (adguardhome-chpasswd <new-password> takes it over)"; return 1; }
	printf '{"upstream_dns_file":"%s"}' "$file" > "$DM_TMP/upstreams.json"
	dm_agh_api POST /control/dns_config "$DM_TMP/upstreams.json" || { dm_err "AdGuardHome rejected the upstream file (HTTP $AGH_HTTP): $(head -c 200 "$DM_TMP/agh.body" | tr -d '\n')"; return 2; }
	dm_agh_api GET /control/dns_info || return 2
	ucode -D file="$file" -e '
		import { readfile } from "fs";
		let d = json(readfile("/dev/stdin"));
		exit((d.upstream_dns_file ?? "") == file ? 0 : 1);
	' < "$DM_TMP/agh.body" || { dm_err "AdGuardHome did not take $file as its upstream file"; return 2; }
	return 0
}

dm_random_password() {
	local pw="" i=0
	while [ "${#pw}" -lt 12 ] && [ "$i" -lt 10 ]; do
		pw=$(tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | head -c 16)
		i=$((i + 1))
	done
	printf '%s\n' "$pw"
}

# $7 (optional): DNS settings applied through the API of the same temporary instance once the
# install is done; the instance then listens on web port $3 and its dns_info stays in $DM_TMP/agh.body
dm_agh_temp_configure() {
	local wport pid ok=0
	[ -n "$DM_TMP" ] || return 1
	wport=$(dm_free_port 39482) || return 1
	mkdir -p "$6"
	"$DM_AGH_BIN" -c "$6/AdGuardHome.yaml" -w "$6" --web-addr 127.0.0.1:$wport --no-check-update >/dev/null 2>&1 &
	pid=$!
	if dm_wait_http "$wport" 30; then
		dm_json_configure "$1" "$2" "$3" "$4" "$5" > "$DM_TMP/configure.json"
		AGH_HTTP=$(curl -s -m 30 -o "$DM_TMP/configure.out" -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
			-d @"$DM_TMP/configure.json" "http://127.0.0.1:$wport/control/install/configure")
		if [ "$AGH_HTTP" = 200 ] && [ -s "$6/AdGuardHome.yaml" ]; then
			ok=1
		else
			dm_err "AdGuardHome install/configure failed (HTTP $AGH_HTTP): $(head -c 200 "$DM_TMP/configure.out" | tr -d '\n')"
		fi
	else
		dm_err "AdGuardHome setup instance did not start"
	fi
	if [ "$ok" = 1 ] && [ -n "${7:-}" ]; then
		AGH_PORT=$3
		AGH_USER="admin"
		AGH_PASS=$1
		if ! dm_agh_wait_api 30; then
			ok=0
			dm_err "AdGuardHome setup instance did not move to web port $3"
		elif ! dm_agh_api POST /control/dns_config "$7"; then
			ok=0
			dm_err "AdGuardHome setup instance rejected the DNS settings (HTTP $AGH_HTTP): $(head -c 200 "$DM_TMP/agh.body" | tr -d '\n')"
		elif ! dm_agh_api GET /control/dns_info; then
			ok=0
			dm_err "AdGuardHome setup instance did not report its DNS settings (HTTP $AGH_HTTP)"
		fi
	fi
	kill "$pid" 2>/dev/null
	wait "$pid" 2>/dev/null
	[ "$ok" = 1 ]
}

dm_agh_set_password() {
	local pass="$1" conf hash line webport dnsport
	conf=$(dm_agh_conf)
	[ -s "$conf" ] || { dm_err "$conf not found"; return 1; }
	[ -n "$DM_TMP" ] || dm_tmpdir || return 1
	webport=$(dm_free_port 39484) || return 1
	dnsport=$(dm_free_port 39586) || return 1
	rm -rf "$DM_TMP/agh-hash"
	hash=$(dm_agh_temp_configure "$pass" 127.0.0.1 "$webport" 127.0.0.1 "$dnsport" "$DM_TMP/agh-hash" 2>/dev/null && awk '$1 == "password:" { print $2; exit }' "$DM_TMP/agh-hash/AdGuardHome.yaml")
	[ -n "$hash" ] || { dm_err "could not generate a password hash"; return 1; }
	line=$(grep -nE "^[[:space:]]*password:" "$conf" | head -1 | cut -d: -f1)
	[ -n "$line" ] || { dm_err "no password entry in $conf"; return 1; }
	sed -i "${line}s|^\([[:space:]]*password:\).*|\1 $hash|" "$conf"
	chown "$(dm_agh_user):$(dm_agh_group)" "$conf"
	chmod 0600 "$conf"
	dm_agh_store_creds admin "$pass"
	AGH_PASS="$pass"
	"$DM_AGH_INIT" restart >/dev/null 2>&1
	dm_wait_running adguardhome 20 || { dm_err "AdGuardHome did not restart"; return 1; }
	dm_agh_wait_api 30 || return 1
	dm_agh_login_ok
}

dm_json_configure() {
	printf '%s\n%s\n%s\n%s\n%s\n' "$1" "$2" "$3" "$4" "$5" | ucode -e '
		import { readfile } from "fs";
		let l = split(rtrim(readfile("/dev/stdin")), "\n");
		print(sprintf("%J", { web: { ip: l[1], port: +l[2] }, dns: { ip: l[3], port: +l[4] }, username: "admin", password: l[0] }));
	'
}

# $1: the upstream file AdGuardHome has to use, "" when there is none.  stdin: dns_info.
# In plan C the per-domain entries are gone altogether: AdGuardHome has exactly one
# upstream, the dnssplitter-ng listener, and no upstream file.
dm_agh_invariants_ok() {
	ucode -D upstream="$DM_AGH_UPSTREAM" -D ufile="${1:-}" -D split="$DM_SPLIT_MODE" -D timeout="$DM_AGH_TIMEOUT" -e '
		import { readfile } from "fs";
		let d = json(readfile("/dev/stdin"));
		let bad = [];
		let ups = d.upstream_dns ?? [];
		let general = filter(ups, (u) => index(u, "[/") != 0);
		if (length(general) != 1 || general[0] != upstream) push(bad, "general upstreams are " + sprintf("%J", general));
		if (split == "dnssplitter-ng" && length(ups) != 1) push(bad, "per-domain upstream entries are still in place: " + sprintf("%J", filter(ups, (u) => index(u, "[/") == 0)));
		if ((d.upstream_timeout ?? 0) != +timeout) push(bad, "upstream_timeout is " + sprintf("%J", d.upstream_timeout ?? null));
		if (length(d.fallback_dns ?? []) > 0) push(bad, "fallback_dns is " + sprintf("%J", d.fallback_dns));
		if (d.use_private_ptr_resolvers) push(bad, "use_private_ptr_resolvers is true");
		if ((d.upstream_dns_file ?? "") != ufile) push(bad, "upstream_dns_file is " + sprintf("%J", d.upstream_dns_file ?? ""));
		for (b in bad) print(b, "\n");
		exit(length(bad) ? 1 : 0);
	'
}
