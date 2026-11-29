# luci-app-dns-manager

A unified LuCI application for managing DNS split-routing on OpenWrt, powered by [dnscrypt-proxy2](https://github.com/DNSCrypt/dnscrypt-proxy) and [AdGuardHome](https://github.com/AdguardTeam/AdGuardHome).

## Architecture

```
Client
  │
  ▼
AdGuardHome (:53)            ← ad blocking + DNS cache + query log
  │                             also answers LAN names itself (router, DHCP clients, /etc/hosts)
  │                             and routes by domain name (upstream_dns_file)
  ├─ China domains → China DNS over TCP (china_dns, e.g. 223.5.5.5:53, 223.6.6.6:53),
  │                  falling back from one listed server to the next
  └─ Other domains
        │
        ▼  tcp://127.0.0.1:9053
     dnscrypt-proxy          ← encrypted DoH / DNSCrypt resolvers, no forwarding rules

dnsmasq                      ← DHCP only; its DNS listener and upstream forwarding are disabled
```

## Design rules

1. **The resolvers handed out by the WAN (PPPoE / DHCP) are never used implicitly.** Nothing in this chain falls back to them, even when `china_dns` and every encrypted resolver are down: dnsmasq gets `port=0` and `noresolv=1`, dnscrypt-proxy runs with `ignore_system_dns = true`, and AdGuardHome has no fallback resolvers and does not use the system resolver for private reverse lookups. If you *want* a WAN-assigned resolver (for example the company DNS inside an intranet), list it in `china_dns` yourself. `dns-manager check` verifies all of this.
2. **AdGuardHome does the split routing, dnscrypt-proxy only carries the foreign traffic.** dnscrypt-proxy matches its forwarding rules by scanning the whole list for every query that is not cached (about 0.9 ms of CPU per query for 112,000 rules on x86_64, and 33 MB of memory), never caches a forwarded answer and cannot fail over between the servers of one rule. AdGuardHome keeps the list in a map, tries the next listed China server when one is down, and the China queries skip one hop: measured on x86_64, 0.6 ms of CPU per uncached China query instead of 1.4 ms, with zero failures while one of the two servers was unreachable.
3. **AdGuardHome is configured through its HTTP API**, never by rewriting its config file, and an existing configuration is never replaced. Works with AdGuardHome 0.107.x and 1.0.x. The admin password is generated at install time and stored in `/etc/dns-manager/agh.password` (root only).
4. **Nothing reaches AdGuardHome unvalidated.** Domains must look like domains, resolvers must be IP literals, and a list is rejected when it is too short or mostly garbage (error pages, captive portals). A new upstream list is handed to AdGuardHome through its API, and when AdGuardHome rejects it the previous list goes back at once: after a rejected reconfiguration AdGuardHome stops answering. `dns-manager check` also asks for one China name and one foreign name and reads back from the query log which upstream answered each, because the settings alone do not show what is in use.
5. **LAN host names are answered by AdGuardHome** — this router, its DHCP clients and `/etc/hosts`. Unknown names under the local domain are answered inside the LAN instead of being sent to a public resolver.

## Requirements

- OpenWrt 23.05 or later (tested on 25.12.6)
- `dnscrypt-proxy2`, `adguardhome`, `curl`, `bind-dig`, `ucode`

## Installation

Build the package inside the OpenWrt build tree (or as a feed package) and install it; the setup runs automatically on first boot and after every upgrade. To run or repeat it by hand:

```sh
dns-manager setup
```

The setup is idempotent: it only changes what differs from the design above.

### First boot

On a fresh first boot the setup runs before any network interface exists, too early for AdGuardHome to start, so it runs in two phases:

1. **Early boot.** If AdGuardHome has no configuration yet, a temporary AdGuardHome instance generates it through its install API and takes the DNS settings (upstream `tcp://127.0.0.1:9053`, no fallback resolvers, system resolver unused for private reverse lookups) before the file is put in place. The real AdGuardHome is enabled but not started, and `/etc/dns-manager/agh.pending` records that the setup is incomplete. For a fresh install the marker holds `fresh`, which makes the second phase try to subscribe the initial filter lists (AdGuard DNS filter, Anti-AD).
2. **Network up.** When an interface comes up, a hotplug script waits 15 seconds and runs the rest in the background: the normal AdGuardHome setup, a resync of the LAN host names and the self-check. It tries up to three times, 15 seconds apart; the marker is removed only when an attempt succeeds. Subscribing the two filter lists is best effort: when the WAN is not ready or a download fails, the setup only logs a warning, which blocks neither the DNS setup nor the removal of the marker. Add the lists later in the AdGuardHome web interface if that happens.

While the marker exists, `dns-manager check` reports `FAIL` for AdGuardHome (`setup is still pending from the first boot`). This is normal right after a fresh flash and clears by itself. If it does not, run `dns-manager setup` by hand: it runs the second phase and removes the marker. On a system that is already up and running there is nothing to defer: both phases run at once and no marker is written.

## Usage

Open **Services → DNS Manager** in LuCI. The page shows the service state, the result of the self-check, the actions (update the domain list, extract the top domains, warm the cache, restart the services), the custom domain list and the settings. Sessions with write access to DNS Manager also get an **Open AdGuardHome** button, which opens AdGuardHome in a new tab and signs you in automatically (see below).

Command line:

| Command | Effect |
|---|---|
| `dns-manager check` | verify that no path leads to the WAN-assigned resolvers and that China and foreign names take the routes they should |
| `dns-manager setup` | apply the whole setup (safe to repeat) |
| `dns-manager update` | download the China domain list and regenerate the AdGuardHome upstreams |
| `dns-manager rules` | regenerate the AdGuardHome upstreams from the cached list and make AdGuardHome reload them |
| `dns-manager local-names` | resync the LAN host names into AdGuardHome |
| `dns-manager warmup` | warm the DNS cache now |
| `dns-manager extract [N]` | refresh the warmup list from the AdGuardHome query log |
| `adguardhome-chpasswd <password>` | set a new AdGuardHome admin password, store it in `/etc/dns-manager/agh.password` and restart AdGuardHome |

### AdGuardHome admin password

The admin user is `admin`. Its password is generated when AdGuardHome is first set up, and again when an old default password (`admin123` or `admin`) is found. A fresh setup run from a terminal prints the login once (`AdGuardHome: web interface login: ...`); nowhere else does the password appear. Without a terminal, on the first boot and in the system log only the file that holds it is named, and a replaced default password is never printed at all. Ways to get it:

- **LuCI**: **Services → DNS Manager** has an **Open AdGuardHome** button in the AdGuardHome block. It opens AdGuardHome in a new tab and signs you in; the password itself is never shown. Sessions with read-only access do not get the button's sign-in (the link above still opens the AdGuardHome login page).
- **File**: `/etc/dns-manager/agh.password`, readable by root only. The user name is on the first line, the password on the second.
- **Forgotten, or changed inside AdGuardHome**: `adguardhome-chpasswd <new-password>` sets a new password (8 characters or more; it prompts when called without one), stores it in the same file and restarts AdGuardHome. Run `dns-manager setup` afterwards to apply what the setup had to skip.

Without the password this app leaves AdGuardHome untouched: `dns-manager check` then reports the password as unknown and the DNS settings as unverified.

## Configuration

| Option | Default | Meaning |
|---|---|---|
| `china_dns` | `223.5.5.5:53, 223.6.6.6:53` | comma separated `IP[:port]` list; every domain in the China list gets one `tcp://` upstream entry per listed server |
| `chinalist_url` | pexcn/daily on GitHub | `http://` or `https://` URL of the China domain list |
| `min_domains` | `10000` | a downloaded list with fewer valid domains is rejected |
| `custom_domains` | `cn com.cn net.cn org.cn gov.cn edu.cn` | written into the custom list when that file does not exist yet |
| `top_domains_count` | `300` | size of the warmup list (also used by the nightly refresh) |
| `warmup_batch` | `20` | parallel queries while warming the cache |
| `warmup_enabled` | `1` | warm the cache when the WAN comes up |
| `local_names` | `1` | answer LAN host names from AdGuardHome |

### Choosing `china_dns`

Every entry must be an IP literal (optionally with a port), and every server has to answer on TCP/53 (119.29.29.29 does not from many networks).

AdGuardHome asks these servers over TCP, and has to: its plain UDP upstreams only receive answers up to the size the client advertised in EDNS0 (512 bytes for a client without EDNS), and fail without a retry when a server sends more ([AdguardTeam/dnsproxy#524](https://github.com/AdguardTeam/dnsproxy/issues/524); the fix, PR #548, is not merged as of November 2026). 223.5.5.5 does send such answers — 1176 bytes for `google.com TXT` — so over UDP every answer above 512 bytes would break for clients without EDNS. Over TCP any size arrives. The price is one more round trip per uncached China query; the cache hides it for every repeat.

Each listed server becomes one upstream entry per domain, so two servers give failover between them and roughly double the memory AdGuardHome needs for the list (about 65 MB per 112,000 domains and per server). On a device with little RAM, list one server.

Inside a company network the internal resolvers are usually the right choice, because only they resolve the intranet names; add those names to the custom domain list. On a residential line, do not use the carrier resolvers unless you have a reason: many carriers silently drop non-A queries (TXT, HTTPS/TYPE65).

## What is stored where

| Path | Content |
|---|---|
| `/etc/config/dns-manager` | settings |
| `/etc/dns-manager/custom-chinalist.txt` | your custom domains (one per line) |
| `/etc/dns-manager/chinalist.txt` | cached copy of the China domain list |
| `/etc/dns-manager/agh.password` | AdGuardHome admin credentials: user name on line 1, password on line 2 (`0600`, root only) |
| `/etc/dns-manager/agh.pending` | only while the deferred first-boot setup of AdGuardHome is incomplete; removed once it completes |
| `agh-upstreams.txt` next to the AdGuardHome configuration (`/etc/adguardhome/` on OpenWrt 25.12) | the generated upstream list AdGuardHome loads (`upstream_dns_file`): the encrypted upstream first, then one entry per China domain and server; regenerated by `dns-manager rules` |
| `/etc/dns-warmup/top-domains.txt` | the warmup list |

## Notes and limitations

- Reverse lookups (PTR) of LAN addresses are not answered locally; devices without a DHCP hostname and no `/etc/hosts` entry are reachable by IP only.
- A new DHCP client becomes resolvable by name within a minute.
- Unknown names under the local domain get AdGuardHome's blocked response (`0.0.0.0`) instead of leaving the LAN.
- When LuCI is served over HTTPS the browser blocks the embedded AdGuardHome view (plain HTTP); use the link instead.
- AdGuardHome answers no AAAA records (`aaaa_disabled`), as before.
- The upstream list lives next to the AdGuardHome configuration because on OpenWrt 25.12 AdGuardHome runs in a procd jail that only sees that directory (and its work directory). While the file is set, AdGuardHome ignores its `upstream_dns` setting entirely; the general upstream therefore has to be the first non-comment line of the file.
- dnscrypt-proxy drops every answer larger than 4096 bytes (`MaxDNSPacketSize` in 2.1.15), so foreign names with bigger answers get none — for example the TXT records of `microsoft.com` (4.7 KB). That is a dnscrypt-proxy limit and independent of the split routing.

## Open issues

Known problems that are not fixed yet, listed here so that they are not forgotten:

1. **DHCP hands out no DNS server.** dnsmasq only sends DHCP option 6 by default while it listens on port 53, and the setup does not add the option after disabling that listener (`port=0`). On a stock configuration IPv4-only clients therefore get no resolver; dual-stack clients are fine because odhcpd still advertises the router over IPv6, which hides the problem. The self-check does not flag a missing option 6 either. Fix: add `dhcp_option '6,<LAN address>'` to every DHCP section and make `dns-manager check` fail when it is missing.
2. **Anonymous DHCP sections are ignored.** `dm_dhcp_sections` in `common.sh` matches named sections only (`config dhcp 'lan'`), not the anonymous ones LuCI creates through "Set up DHCP Server". Those networks get no option 6 check, and the router name is not synced for them.
3. **The cron jobs are not recreated at boot.** The LAN-name sync (every minute) and the nightly extraction exist only in the crontab, which `setup.sh` writes once. Whenever the crontab is replaced — a container that restores `/etc` when it starts, an old backup — they vanish silently, and new DHCP clients stop being resolvable by name. Fix: add them from an init script at boot, or replace the one-minute cron with dnsmasq lease events.
4. **The `server_names` list needs a re-test.** From a China Mobile line, `dnscry.pt-taipeh-ipv4` did not answer at all while the other 14 resolvers did. A dead server in the `p5` pool costs a timeout whenever it is picked. Test again and prune the list in `setup-dnscrypt.sh`.
5. **dnscrypt-proxy drops every answer larger than 4096 bytes** (see the limitation above). Upstream considers the limit intentional ([DNSCrypt/dnscrypt-proxy#2833](https://github.com/DNSCrypt/dnscrypt-proxy/issues/2833)), but it drops such answers without a reply and without a log line. Until that changes, the way out is a build with a raised `MaxDNSPacketSize`. A report about the silent drop is written but could not be filed: the upstream repository only accepts issues from prior contributors.

## Upgrading from 0.3.x

- The China split moves from dnscrypt-proxy's forwarding rules to AdGuardHome. The setup generates the upstream list, makes AdGuardHome load it, disables `forwarding_rules` in `dnscrypt-proxy.toml` (the line stays as a comment), restarts dnscrypt-proxy and deletes the obsolete `forwarding-rules.txt`. `dns-manager check` reports a failure while `forwarding_rules` is still active.
- AdGuardHome asks the `china_dns` servers over TCP itself, with one upstream entry per domain and server.
- A missing custom list is seeded from `custom_domains` again (0.3.0 had lost this).
- `upstream_timeout` of AdGuardHome is set to 3 seconds so that a dead China server costs at most one short stall before the next one is tried.

## Upgrading from 0.2.x

- dnsmasq moves from port 54 to no DNS listener at all.
- An AdGuardHome instance still on the default password `admin/admin123` (or `admin/admin`) gets a random password on the first run; it is stored in `/etc/dns-manager/agh.password`.
- AdGuardHome 1.0.x is supported (0.2.x silently lost split routing on it).
- `china_dns` must be a list of `IP[:port]`; the `forwarding_rules` option is gone (the path is fixed).

## Credits

- **[dnscrypt-proxy2](https://github.com/DNSCrypt/dnscrypt-proxy)** by Frank Denis
- **[AdGuardHome](https://github.com/AdguardTeam/AdGuardHome)** by AdGuard
- **[pexcn/daily](https://github.com/pexcn/daily)** — China domain lists
- **[anti-AD](https://anti-ad.net)** — Chinese ad blocking list

## License

GPL-2.0
