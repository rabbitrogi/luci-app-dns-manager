#!/bin/sh
set -u

. /usr/share/dns-manager/common.sh

SKIP_DOWNLOAD="${SKIP_DOWNLOAD:-0}"
DRY_RUN="${DRY_RUN:-0}"
DM_UPSTREAMS_FILE=$(dm_upstreams_file)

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

# stdin: one domain per line; $1: the China resolvers as tcp:// addresses.  This is the
# upstream_dns_file of AdGuardHome.  While that file is set, AdGuardHome ignores its
# upstream_dns setting altogether, so the general upstream has to be in here too: without
# any general entry it silently uses its built-in default resolver for foreign domains.
build_upstreams() {
	awk -v general="$DM_AGH_UPSTREAM" -v resolvers="$1" '
		BEGIN {
			print "# dns-manager: generated - China domains -> " resolvers ", everything else -> " general
			print general
			n = split(resolvers, r, " ")
		}
		{ for (i = 1; i <= n; i++) print "[/" $0 "/]" r[i] }
	'
}

# $1: upstream file, $2: domain count.  Returns 1 after any failure; the previous file
# goes back only when AdGuardHome rejected the new one: a rejected reconfiguration leaves
# AdGuardHome without upstreams, so it has to be given working ones again at once.
install_upstreams() {
	local file="$1" total="$2" had_prev=0 rc
	if cmp -s "$DM_TMP/upstreams" "$file"; then
		dm_say "Upstreams unchanged ($total domains); AdGuardHome not reloaded"
		return 0
	fi
	[ -s "$file" ] && cp -p "$file" "$DM_TMP/upstreams.prev" && had_prev=1
	mkdir -p "$(dirname "$file")"
	dm_install_file "$DM_TMP/upstreams" "$file" || dm_die "cannot write $file"
	dm_say "Upstreams: $total domains -> $file"
	dm_agh_reload_upstreams "$file"
	rc=$?
	if [ "$rc" = 0 ]; then
		dm_say "AdGuardHome reloaded"
		return 0
	fi
	if [ "$rc" = 2 ]; then
		if [ "$had_prev" = 1 ]; then
			dm_install_file "$DM_TMP/upstreams.prev" "$file"
			dm_agh_reload_upstreams "$file"
		else
			rm -f "$file"
			printf '{"upstream_dns_file":""}' > "$DM_TMP/upstreams.json"
			dm_agh_api POST /control/dns_config "$DM_TMP/upstreams.json"
		fi
		dm_err "previous upstreams restored"
		return 1
	fi
	dm_warn "the file is in place; the running AdGuardHome keeps its current upstreams until it is reloaded"
	dm_warn "run: dns-manager setup"
	return 1
}

run() {
	local base_src="" new_base=0 total resolvers

	dm_config
	dm_normalize_dns "$DM_CHINA_DNS" || dm_die "$DM_DNS_ERROR"
	resolvers=$(printf '%s\n' "$DM_DNS" | tr -d ' ' | tr ',' '\n' | sed 's|^|tcp://|' | tr '\n' ' ')
	resolvers=${resolvers% }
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
	} | sort -u > "$DM_TMP/domains"
	total=$(wc -l < "$DM_TMP/domains")
	build_upstreams "$resolvers" < "$DM_TMP/domains" > "$DM_TMP/upstreams" || dm_die "cannot build the upstream list"

	if [ "$DRY_RUN" = 1 ]; then
		if cmp -s "$DM_TMP/upstreams" "$DM_UPSTREAMS_FILE"; then
			dm_say "DRY RUN: upstreams are up to date ($total domains)"
		else
			dm_say "DRY RUN: upstreams would change ($total domains, $(wc -l < "$DM_TMP/upstreams") lines); nothing installed, AdGuardHome not reloaded"
		fi
		return 0
	fi

	install_upstreams "$DM_UPSTREAMS_FILE" "$total" || return 1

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
