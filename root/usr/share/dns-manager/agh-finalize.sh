#!/bin/sh
set -u

. /usr/share/dns-manager/common.sh

# Runs once the network is up, so never in bootstrap mode, whatever the caller has exported.
unset DM_BOOTSTRAP

finalize() {
	local attempt rc=1
	for attempt in 1 2 3; do
		/usr/share/dns-manager/setup-agh.sh
		rc=$?
		if [ "$rc" = 0 ] && [ ! -f "$DM_PENDING" ]; then
			DM_FORCE=1 /usr/share/dns-manager/local-names.sh
			dm_say "AdGuardHome deferred setup completed (attempt $attempt)"
			/usr/share/dns-manager/check.sh --brief
			return 0
		fi
		# rc 0 with the marker kept means the password is unknown; another round cannot change
		# that and its failed logins count towards the AdGuardHome block after 5 attempts
		[ "$rc" -ne 0 ] && [ "$attempt" -lt 3 ] || break
		dm_warn "AdGuardHome deferred setup attempt $attempt failed (rc=$rc); retrying in 15s"
		sleep 15
	done
	dm_err "AdGuardHome deferred setup not completed after $attempt attempt(s) (rc=$rc); $DM_PENDING kept"
	return 1
}

[ -f "$DM_PENDING" ] || exit 0
if [ "${1:-}" = "--locked" ]; then
	finalize
else
	dm_lock_run finalize "$0" --locked
fi
