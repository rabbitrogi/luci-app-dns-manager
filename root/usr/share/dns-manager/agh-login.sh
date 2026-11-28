#!/bin/sh
set -u

# Prints {"session":"...","port":N} on success, {} when no credentials are known.
. /usr/share/dns-manager/common.sh

dm_tmpdir || exit 1
dm_agh_creds || { printf '{}\n'; exit 0; }

AGH_PORT=$(dm_agh_port)
printf '%s\n%s\n' "$AGH_USER" "$AGH_PASS" | ucode -e '
	import { readfile } from "fs";
	let l = split(rtrim(readfile("/dev/stdin"), "\n"), "\n");
	print(sprintf("%J", { name: l[0], password: l[1] }));
' > "$DM_TMP/login.json"

AGH_HTTP=$(curl -s -m 10 -o /dev/null -D "$DM_TMP/login.hdr" -w '%{http_code}' -X POST \
	-H 'Content-Type: application/json' -d @"$DM_TMP/login.json" "http://127.0.0.1:$AGH_PORT/control/login")
DM_AGH_SESSION=$(sed -nE 's/^[Ss]et-[Cc]ookie: agh_session=([^;]*).*/\1/p' "$DM_TMP/login.hdr" | head -n 1)

if [ "$AGH_HTTP" != 200 ] || [ -z "$DM_AGH_SESSION" ]; then
	printf '{}\n'
	exit 1
fi

ucode -D s="$DM_AGH_SESSION" -D p="$AGH_PORT" -e 'print(sprintf("%J", { session: s, port: +p }))'
