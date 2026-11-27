#!/bin/sh
set -u

. /usr/share/dns-manager/common.sh

MAX_WAIT="${WARMUP_MAX_WAIT:-120}"

resolves() {
	dig @127.0.0.1 -p 53 -q "$1" A +time=2 +tries=1 2>/dev/null | grep -q 'status: NOERROR'
}

run() {
	local total count=0 batch domain waited=0 ready=0
	dm_config
	batch="$DM_WARMUP_BATCH"
	[ -s "$DM_TOP_FILE" ] || { dm_say "[warmup] no domain list"; exit 0; }
	dm_tmpdir || dm_die "cannot create a temporary directory"
	awk "$DM_AWK_DOMAIN"' valid_domain($0)' "$DM_TOP_FILE" > "$DM_TMP/list"
	if [ ! -s "$DM_TMP/list" ]; then
		dm_say "[warmup] nothing to warm"
		exit 0
	fi
	while [ "$waited" -lt "$MAX_WAIT" ]; do
		if resolves www.baidu.com || resolves github.com; then
			ready=1
			break
		fi
		sleep 5
		waited=$((waited + 5))
	done
	if [ "$ready" != 1 ]; then
		dm_warn "DNS did not resolve anything within ${MAX_WAIT}s; nothing warmed"
		exit 1
	fi
	total=$(wc -l < "$DM_TMP/list")
	dm_say "[warmup] starting ($total domains, batch=$batch)"
	while read -r domain; do
		dig @127.0.0.1 -p 53 -q "$domain" A +short +time=2 +tries=1 >/dev/null 2>&1 &
		count=$((count + 1))
		[ $((count % batch)) -eq 0 ] && wait
	done < "$DM_TMP/list"
	wait
	mkdir -p "$DM_RUN"
	touch "$DM_RUN/warmup.done"
	dm_say "[warmup] done ($count domains queried)"
}

if [ "${1:-}" = "--locked" ]; then
	run
else
	dm_lock_run warmup "$0" --locked
fi
