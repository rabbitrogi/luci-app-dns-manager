#!/bin/sh
set -u

. /usr/share/dns-manager/common.sh

extract() {
	local topn="$1" workdir log
	workdir=$(uci -q get adguardhome.config.work_dir)
	[ -n "$workdir" ] || workdir=$(uci -q get adguardhome.config.workdir)
	[ -n "$workdir" ] || workdir=/var/lib/adguardhome
	log="$workdir/data/querylog.json"
	if [ ! -r "$log" ]; then
		dm_err "query log not found: $log"
		exit 1
	fi
	grep -v '"IsFiltered":true' "$log" 2>/dev/null \
		| grep -o '"QH":"[^"]*"' \
		| cut -d'"' -f4 \
		| awk "$DM_AWK_DOMAIN"' index($0, ".") > 0 && $0 !~ /\.(in-addr|ip6)\.arpa$/ && $0 !~ /^(localhost|ip6-|broadcast)/ && valid_domain($0)' \
		| sort | uniq -c | sort -rn | head -n "$topn" | awk '{ print $2 }' > "$DM_TMP/top"
	if [ ! -s "$DM_TMP/top" ]; then
		dm_err "the query log has no usable names"
		exit 1
	fi
	mkdir -p "$(dirname "$DM_TOP_FILE")"
	dm_install_file "$DM_TMP/top" "$DM_TOP_FILE" || { dm_err "cannot write $DM_TOP_FILE"; exit 1; }
	dm_say "[extract] $(wc -l < "$DM_TOP_FILE") domains -> $DM_TOP_FILE"
}

run() {
	local topn="${1:-}"
	dm_config
	[ -n "$topn" ] || topn="$DM_TOP_COUNT"
	topn=$(dm_uint "$topn" "$DM_TOP_COUNT" 5000)
	dm_tmpdir || dm_die "cannot create a temporary directory"
	extract "$topn"
}

if [ "${1:-}" = "--locked" ]; then
	run
else
	dm_lock_run extract "$0" --locked
fi
