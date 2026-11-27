#!/bin/sh
set -u

. /usr/share/dns-manager/common.sh

SKIP_DOWNLOAD="${SKIP_DOWNLOAD:-0}"
DRY_RUN="${DRY_RUN:-0}"

fetch_list() {
	local rc
	curl -fsSL --proto '=http,https' --connect-timeout 5 --max-time 60 --max-filesize 33554432 \
		-o "$DM_TMP/remote.raw" "$DM_URL" 2>"$DM_TMP/curl.err"
	rc=$?
	[ "$rc" -eq 0 ] && return 0
	dm_warn "download failed (curl rc=$rc): $(tr -d '\n' < "$DM_TMP/curl.err" | cut -c1-160)"
	rm -f "$DM_TMP/remote.raw"
	return 1
}

list_accepted() {
	[ "$1" -ge "$DM_MIN_DOMAINS" ] && [ "$2" -le $(($1 / 100)) ]
}

list_usable() {
	[ -s "$1" ] && [ "$(wc -l < "$1")" -ge "$DM_MIN_DOMAINS" ]
}

rules_selftest() {
	local port pid i up=0
	port=$(dm_free_port 19553) || port=19553
	cat > "$DM_TMP/selftest.toml" <<EOF
listen_addresses = ['127.0.0.1:$port']
server_names = ['dns-manager-selftest']
netprobe_timeout = 0
timeout = 1000
cache = false
forwarding_rules = '$1'

[static.'dns-manager-selftest']
stamp = '$DM_SELFTEST_STAMP'
EOF
	"$DM_DNCRYPT_BIN" -config "$DM_TMP/selftest.toml" -logfile "$DM_TMP/selftest.log" >/dev/null 2>&1 &
	pid=$!
	( sleep 20; kill "$pid" 2>/dev/null ) >/dev/null 2>&1 &
	i=0
	while [ "$i" -lt 3 ]; do
		kill -0 "$pid" 2>/dev/null || break
		sleep 1
		i=$((i + 1))
	done
	if kill -0 "$pid" 2>/dev/null; then
		up=1
		kill "$pid" 2>/dev/null
	fi
	wait "$pid" 2>/dev/null
	[ "$up" = 1 ] && return 0
	[ -f "$DM_TMP/selftest.log" ] && grep -m1 -E 'FATAL|CRITICAL' "$DM_TMP/selftest.log" >&2
	return 1
}

install_rules() {
	local total="$1" had_prev=0
	if cmp -s "$DM_TMP/rules" "$DM_RULES_FILE"; then
		dm_say "Rules unchanged ($total lines); dnscrypt-proxy not restarted"
		return 0
	fi
	[ -f "$DM_RULES_FILE" ] && cp -p "$DM_RULES_FILE" "$DM_TMP/rules.prev" && had_prev=1
	dm_install_file "$DM_TMP/rules" "$DM_RULES_FILE" || dm_die "cannot write $DM_RULES_FILE"
	"$DM_DNCRYPT_INIT" restart >/dev/null 2>&1
	if dm_wait_running dnscrypt-proxy 10; then
		dm_say "Rules: $total lines; dnscrypt-proxy restarted"
		return 0
	fi
	if [ "$had_prev" = 1 ]; then
		dm_install_file "$DM_TMP/rules.prev" "$DM_RULES_FILE"
		"$DM_DNCRYPT_INIT" restart >/dev/null 2>&1
		dm_wait_running dnscrypt-proxy 10
		dm_die "dnscrypt-proxy did not start with the new rules; previous rules restored"
	fi
	dm_die "dnscrypt-proxy is not running after the restart - check: logread | grep dnscrypt-proxy"
}

run() {
	local base_src="" new_base=0 china_dns total

	dm_config
	dm_normalize_dns "$DM_CHINA_DNS" || dm_die "$DM_DNS_ERROR"
	china_dns="$DM_DNS"
	case "$DM_URL" in
		http://*|https://*) ;;
		*) dm_die "chinalist_url must start with http:// or https://" ;;
	esac
	dm_tmpdir || dm_die "cannot create a temporary directory"

	if [ "$SKIP_DOWNLOAD" != 1 ] || ! list_usable "$DM_BASE_LIST"; then
		dm_say "Downloading chinalist..."
		if fetch_list; then
			dm_clean_list "$DM_TMP/remote.raw" "$DM_TMP/remote.clean" /dev/null
			if list_accepted "$DM_VALID_COUNT" "$DM_INVALID_COUNT"; then
				base_src="$DM_TMP/remote.clean"
				new_base=1
				dm_say "Downloaded $DM_VALID_COUNT domains"
			else
				dm_warn "downloaded list rejected ($DM_VALID_COUNT valid, $DM_INVALID_COUNT invalid lines); keeping the existing list"
			fi
		fi
	fi

	if [ -z "$base_src" ]; then
		list_usable "$DM_BASE_LIST" || dm_die "no usable chinalist: download failed and $DM_BASE_LIST is missing or too short"
		dm_clean_list "$DM_BASE_LIST" "$DM_TMP/base.clean" /dev/null
		list_accepted "$DM_VALID_COUNT" "$DM_INVALID_COUNT" || dm_die "existing chinalist is unusable ($DM_VALID_COUNT valid, $DM_INVALID_COUNT invalid lines)"
		base_src="$DM_TMP/base.clean"
		dm_say "Using cached chinalist ($DM_VALID_COUNT domains)"
	fi

	if [ -s "$DM_CUSTOM_FILE" ]; then
		dm_clean_list "$DM_CUSTOM_FILE" "$DM_TMP/custom.clean" "$DM_TMP/custom.rejected"
		[ -s "$DM_TMP/custom.rejected" ] && dm_warn "ignored invalid custom entries: $(tr '\n' ' ' < "$DM_TMP/custom.rejected" | cut -c1-200)"
		dm_say "Custom domains: $DM_VALID_COUNT"
	fi

	{
		cat "$base_src"
		[ -s "$DM_TMP/custom.clean" ] && cat "$DM_TMP/custom.clean"
		true
	} | sort -u | awk -v dns="$china_dns" '{ print $0 "  " dns }' > "$DM_TMP/rules"
	total=$(wc -l < "$DM_TMP/rules")

	rules_selftest "$DM_TMP/rules" || dm_die "dnscrypt-proxy rejected the new rules; existing rules left untouched"

	if [ "$DRY_RUN" = 1 ]; then
		if cmp -s "$DM_TMP/rules" "$DM_RULES_FILE"; then
			dm_say "DRY RUN: rules are up to date ($total lines)"
		else
			dm_say "DRY RUN: rules would change ($total lines); nothing installed, dnscrypt-proxy not restarted"
		fi
		return 0
	fi

	install_rules "$total" || return 1

	if [ "$new_base" = 1 ]; then
		dm_install_file "$DM_TMP/remote.clean" "$DM_BASE_LIST" || dm_warn "could not update $DM_BASE_LIST"
	fi
	dm_say "DONE"
}

if [ "${1:-}" = "--locked" ]; then
	shift
	run
else
	dm_lock_run rules "$0" --locked "$@"
fi
