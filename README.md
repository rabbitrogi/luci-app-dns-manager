# luci-app-dns-manager

A unified LuCI application for managing DNS split-routing on OpenWrt, powered by [dnscrypt-proxy2](https://github.com/DNSCrypt/dnscrypt-proxy) and [AdGuardHome](https://github.com/AdguardTeam/AdGuardHome), with the optional dnssplitter-ng package as an alternative split engine.

## Architecture

The China split can live in one of two places, selected by `split_mode`.

**Plan C (default, `split_mode=dnssplitter-ng`)** — the dnssplitter-ng engine routes by domain name:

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

**Plan C (`split_mode=dnssplitter-ng`)** — the dnssplitter-ng package routes, AdGuardHome has one upstream:

```
Client
  │
  ▼
AdGuardHome (:53)            ← ad blocking + DNS cache + query log, LAN names as above
  │                             one upstream only, no per-domain rules, no upstream file
  └─ everything
         │
         ▼  tcp://127.0.0.1:5353
      dnssplitter-ng (mosdns) ← stateless forwarder on loopback, HTTP API on 127.0.0.1:5354
      ├─ China list ────────→ china_dns of dnssplitter-ng (default 223.5.5.5:53, 223.6.6.6:53)
      └─ everything else ───→ foreign_dns of dnssplitter-ng (default tcp://127.0.0.1:9053)
                                  │
                                  ▼
                               dnscrypt-proxy

dnsmasq                      ← DHCP only; its DNS listener and upstream forwarding are disabled
```

The two packages stay separate and talk only through configuration files, the command line and the DNS port: this one wires AdGuardHome and runs the self-check, dnssplitter-ng owns its own service, China list and updater.

## Design rules

1. **The resolvers handed out by the WAN (PPPoE / DHCP) are never used implicitly.** Nothing in this chain falls back to them, even when `china_dns` and every encrypted resolver are down: dnsmasq gets `port=0` and `noresolv=1`, dnscrypt-proxy runs with `ignore_system_dns = true`, and AdGuardHome has no fallback resolvers and does not use the system resolver for private reverse lookups. If you *want* a WAN-assigned resolver (for example the company DNS inside an intranet), list it in `china_dns` yourself. `dns-manager check` verifies all of this.
2. **AdGuardHome does the split routing, dnscrypt-proxy only carries the foreign traffic.** dnscrypt-proxy matches its forwarding rules by scanning the whole list for every query that is not cached (about 0.9 ms of CPU per query for 112,000 rules on x86_64, and 33 MB of memory), never caches a forwarded answer and cannot fail over between the servers of one rule. AdGuardHome keeps the list in a map, tries the next listed China server when one is down, and the China queries skip one hop: measured on x86_64, 0.6 ms of CPU per uncached China query instead of 1.4 ms, with zero failures while one of the two servers was unreachable. In plan C this moves to dnssplitter-ng (see below).
3. **AdGuardHome is configured through its HTTP API**, never by rewriting its config file, and an existing configuration is never replaced. Works with AdGuardHome 0.107.x and 1.0.x. The admin password is generated at install time and stored in `/etc/dns-manager/agh.password` (root only).
4. **Nothing reaches AdGuardHome unvalidated.** Domains must look like domains, resolvers must be IP literals, and a list is rejected when it is too short or mostly garbage (error pages, captive portals). A new upstream list is handed to AdGuardHome through its API, and when AdGuardHome rejects it the previous list goes back at once: after a rejected reconfiguration AdGuardHome stops answering. `dns-manager check` also asks for one China name and one foreign name and proves where each went — in plan B from the AdGuardHome query log, in plan C from the counters of dnssplitter-ng — because the settings alone do not show what is in use.
5. **LAN host names are answered by AdGuardHome** — this router, its DHCP clients and `/etc/hosts`. Unknown names under the local domain are answered inside the LAN instead of being sent to a public resolver.
6. **AdGuardHome is never left without upstreams.** In plan C the dnssplitter-ng service has to answer before AdGuardHome is pointed at it, and the plan-B upstream file is deleted only after AdGuardHome runs with the plan C settings and they have been read back: while `upstream_dns_file` names a file AdGuardHome cannot load, it has no upstreams at all.

## Routing modes

| `split_mode` | Who routes | AdGuardHome upstream | China list lives in |
|---|---|---|---|
| `agh` (default; also when unset) | AdGuardHome, one `[/domain/]` entry per China domain and server | `tcp://127.0.0.1:9053` + the upstream file | this package (`chinalist_url`, `custom_domains`, `/etc/dns-manager/custom-chinalist.txt`) |
| `dnssplitter-ng` | the dnssplitter-ng package (mosdns v5.3.4 as a stateless forwarder) | `tcp://127.0.0.1:5353` only, no upstream file | dnssplitter-ng (its own `chinalist_url`, `custom_domains`, `/etc/dnssplitter-ng/custom-chinalist.txt`) |

Anything else in `split_mode` counts as `agh`: `dns-manager setup` warns and runs plan B, `dns-manager check` reports `FAIL` for `split_mode`.

### Plan C: what it changes, and what it needs

Plan B keeps 112,000 per-domain upstream rules inside AdGuardHome (224,000 lines for two resolvers), which costs it 113 MB of RSS (measured). The dnssplitter-ng package does the same split in a separate, stateless mosdns process that measured 29 MB of RSS on the same router; AdGuardHome then only caches, filters and forwards. Both packages are maintained together but shipped separately, so plan C needs the **dnssplitter-ng** package installed (it is not a dependency of this one):

```sh
apk add dnssplitter-ng        # or opkg, or build it from the same feed
```

In plan C AdGuardHome is held to these settings: `upstream_dns` is exactly `["tcp://127.0.0.1:5353"]` (the `listen` address of dnssplitter-ng, always over TCP for the same reason as the China resolvers in plan B), `upstream_dns_file` is empty, `fallback_dns` is empty, `use_private_ptr_resolvers` is false, `bootstrap_dns` as in plan B. `/etc/adguardhome/agh-upstreams.txt` is removed once that is in effect. The settings of this package that are plan-B only — `chinalist_url`, `custom_domains`, `/etc/dns-manager/custom-chinalist.txt` — are unused in plan C; the China list, its download URL and the custom entries are configured in dnssplitter-ng. The LuCI **Custom China Domains** editor is nevertheless shared by both modes: it simply targets dnssplitter-ng's file in plan C.

### Switching between the modes

Switch to plan C:

```sh
uci set dns-manager.main.split_mode=dnssplitter-ng
uci commit dns-manager
dns-manager setup
```

Switch back to plan B:

```sh
uci set dns-manager.main.split_mode=agh
uci commit dns-manager
dns-manager setup
```

`dns-manager setup` is safe to repeat and does the whole switch in the right order. To plan C it enables and starts the dnssplitter-ng service, generates `/etc/dnssplitter-ng/china.list` from the cached base list when it is missing (with `dnssplitter-ng rules`), waits until the listener answers, and only then reconfigures AdGuardHome and removes the upstream file. To plan B it regenerates the upstream file, makes AdGuardHome load it, and leaves dnssplitter-ng running (stop it yourself if you no longer want it: `/etc/init.d/dnssplitter-ng stop`). If dnssplitter-ng is not installed or does not answer, the switch stops before AdGuardHome is touched and says so; AdGuardHome keeps its previous upstreams.

In LuCI the same happens after **Save & Apply** on the `split_mode` field (see below).

### What `dns-manager check` verifies in each mode

| Check | Plan B | Plan C |
|---|---|---|
| dnsmasq, DHCP option 6, dnscrypt-proxy, router resolver, local names | same in both modes | same in both modes |
| `split_mode` | — (only an unknown value fails) | — (only an unknown value fails) |
| `upstreams` | the upstream file exists and every line is well-formed | replaced by `dnssplitter-ng`: package installed, service running as a procd instance, listener answers on its address, `china.list` has at least 1000 entries, and `dnssplitter-ng check --no-live` has no `FAIL` (its first `[FAIL]` line becomes the reason) |
| `adguardhome` | `upstream tcp://127.0.0.1:9053`, China upstream file in use, no fallback resolvers, system resolvers unused | `upstream tcp://127.0.0.1:5353 (dnssplitter-ng)`, no China upstream file, no fallback resolvers, system resolvers unused |
| `routing` | one China name and one foreign name are asked through `:53` and the AdGuardHome query log shows which upstream answered each | the same two probes, then the `mosdns_forward_query_total` counters of dnssplitter-ng must go up by the number of China upstreams (`forward_china`) and by one (`forward_foreign`) respectively; the query log is useless here (AdGuardHome has one upstream) and nothing is blackholed (AdGuardHome caches SERVFAIL). An unreachable metrics API is a `WARN`. A zero counter delta is a `FAIL`; nonzero but inexact deltas are sampled up to three times to tolerate background DNS traffic before a `WARN` explains how to recheck and repair |
| `china_dns` | `china_dns` of this package; resolvers also handed out by the WAN are named as such in the OK line | `china_dns` of dnssplitter-ng, reported as `china_dns (dnssplitter-ng)`, with the same note for WAN-assigned resolvers |

The summary line `ok=N warn=N fail=N` and the exit code (0 when nothing failed) are the same in both modes.

## Requirements

- OpenWrt 23.05 or later (tested on 25.12.6)
- `dnscrypt-proxy2`, `adguardhome`, `curl`, `bind-dig`, `ucode`
- for plan C only: `dnssplitter-ng` (which pulls in `mosdns`)

## Installation

Build the package inside the OpenWrt build tree (or as a feed package) and install it; the setup runs automatically on first boot and after every upgrade. To run or repeat it by hand:

```sh
dns-manager setup
```

The setup is idempotent: it only changes what differs from the design above.

### First boot

On a fresh first boot the setup runs before any network interface exists, too early for AdGuardHome to start, so it runs in two phases:

1. **Early boot.** If AdGuardHome has no configuration yet, a temporary AdGuardHome instance generates it through its install API and takes the DNS settings (upstream `tcp://127.0.0.1:9053` — or `tcp://127.0.0.1:5353` in plan C — no fallback resolvers, system resolver unused for private reverse lookups) before the file is put in place. The real AdGuardHome is enabled but not started, and `/etc/dns-manager/agh.pending` records that the setup is incomplete. For a fresh install the marker holds `fresh`, which makes the second phase try to subscribe the initial filter lists (AdGuard DNS filter, Anti-AD).
2. **Network up.** When an interface comes up, a hotplug script waits 15 seconds and runs the rest in the background: the normal AdGuardHome setup, a resync of the LAN host names and the self-check. It tries up to three times, 15 seconds apart; the marker is removed only when an attempt succeeds. Subscribing the two filter lists is best effort: when the WAN is not ready or a download fails, the setup only logs a warning, which blocks neither the DNS setup nor the removal of the marker. Add the lists later in the AdGuardHome web interface if that happens.

While the marker exists, `dns-manager check` reports `FAIL` for AdGuardHome (`setup is still pending from the first boot`). This is normal right after a fresh flash and clears by itself. If it does not, run `dns-manager setup` by hand: it runs the second phase and removes the marker. On a system that is already up and running there is nothing to defer: both phases run at once and no marker is written.

## Usage

Open **Services → DNS Manager** in LuCI. The page shows the routing mode in effect, the service state, the result of the self-check, the actions (update the domain list, extract the top domains, warm the cache, restart the services), the custom domain list and the settings. Sessions with write access to DNS Manager also get an **Open AdGuardHome** button, which opens AdGuardHome in a new tab and signs you in automatically (see below).

The **Routing Mode** setting (`split_mode`) is the first field of the form. Changing it and pressing **Save & Apply** runs the whole `dns-manager setup` for the new mode — the page says so next to the field, since this reconfigures AdGuardHome: in plan C AdGuardHome is switched to the single dnssplitter-ng upstream and the plan-B upstream file is removed, in plan B the upstream file is regenerated and loaded. The **China DNS** field is used in both modes: it is saved as this package's `china_dns` in plan B and as `china_dns` of dnssplitter-ng in plan C, whose service is reloaded after **Save & Apply**; its value carries over when the routing mode is switched. Only **Chinalist URL** is shown in plan B alone, because in plan C dnssplitter-ng downloads its own list. The same **Custom China Domains** editor remains available in both modes; in plan C it writes dnssplitter-ng's custom list and rebuilds its China list. The status area names the mode the router is actually running, which may lag behind an unsaved change in the form. The **Update Domain List** button and `dns-manager update` / `rules` go to dnssplitter-ng in plan C.

Command line:

| Command | Effect |
|---|---|
| `dns-manager check` | verify that no path leads to the WAN-assigned resolvers and that China and foreign names take the routes they should |
| `dns-manager setup` | apply the whole setup (safe to repeat); this is also the mode switch |
| `dns-manager update` | plan B: download the China domain list and regenerate the AdGuardHome upstreams; plan C: `dnssplitter-ng update` |
| `dns-manager rules` | plan B: regenerate the AdGuardHome upstreams from the cached list and make AdGuardHome reload them; plan C: `dnssplitter-ng rules` |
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
| `split_mode` | `dnssplitter-ng` | `dnssplitter-ng` (default): the dnssplitter-ng package routes (plan C, needs that package); `agh`: AdGuardHome routes by domain name (plan B). Any other value is treated as `agh` with a warning from `setup` and a `FAIL` from `check` |
| `china_dns` | `223.5.5.5:53, 223.6.6.6:53` | both modes: comma separated `IP[:port]` list. The LuCI **China DNS** field is the same in both modes and keeps its value when the routing mode is switched; where it is stored differs. Plan B: this option, one `tcp://` upstream entry per domain and server in AdGuardHome. Plan C: `china_dns` of dnssplitter-ng (queried over UDP), whose service is reloaded after **Save & Apply**; this option is not written in plan C |
| `chinalist_url` | pexcn/daily on GitHub | plan B only: `http://` or `https://` URL of the China domain list. In plan C dnssplitter-ng downloads its own list |
| `min_domains` | `10000` | a downloaded list with fewer valid domains is rejected |
| `custom_domains` | `cn com.cn net.cn org.cn gov.cn edu.cn` | plan B only: written into the custom list when that file does not exist yet |
| `top_domains_count` | `300` | size of the warmup list (also used by the nightly refresh) |
| `warmup_batch` | `20` | parallel queries while warming the cache |
| `warmup_enabled` | `1` | warm the cache when the WAN comes up |
| `local_names` | `1` | answer LAN host names from AdGuardHome |
| `dnscrypt_proxy` | empty | optional: route the primary dnscrypt-proxy through a loopback SOCKS5 proxy, for example `socks5://127.0.0.1:19053` (that listener is supplied by geo-split's DNS出口 service). Applied with `force_tcp = true` on every setup run, because dnscrypt-proxy's SOCKS proxying covers TCP only. Only loopback addresses (`127.x.x.x`, `::1`) are accepted. Empty (the default) keeps the direct primary and disables any active `proxy` line, so the primary is never left pointing at a removed listener |

### Choosing `china_dns`

Every entry must be an IP literal (optionally with a port). In plan B every server additionally has to answer on TCP/53 (119.29.29.29 does not from many networks); plan C asks them over UDP, so that restriction does not apply there.

In plan B AdGuardHome asks these servers over TCP, and has to: its plain UDP upstreams only receive answers up to the size the client advertised in EDNS0 (512 bytes for a client without EDNS), and fail without a retry when a server sends more ([AdguardTeam/dnsproxy#524](https://github.com/AdguardTeam/dnsproxy/issues/524); the fix, PR #548, is not merged as of November 2026). 223.5.5.5 does send such answers — 1176 bytes for `google.com TXT` — so over UDP every answer above 512 bytes would break for clients without EDNS. Over TCP any size arrives. The price is one more round trip per uncached China query; the cache hides it for every repeat.

Each listed server becomes one upstream entry per domain, so two servers give failover between them and roughly double the memory AdGuardHome needs for the list (about 65 MB per 112,000 domains and per server). On a device with little RAM, list one server — or use plan C, where AdGuardHome carries no list at all.

Inside a company network the internal resolvers are usually the right choice, because only they resolve the intranet names; the **China DNS** field takes them in both modes (a WAN-assigned resolver listed there is reported as such by `dns-manager check`, not as a warning), and the intranet names go into the custom domain list (in plan C: `/etc/dnssplitter-ng/custom-chinalist.txt`). On a residential line, do not use the carrier resolvers unless you have a reason: many carriers silently drop non-A queries (TXT, HTTPS/TYPE65).

## What is stored where

| Path | Content |
|---|---|
| `/etc/config/dns-manager` | settings |
| `/etc/dns-manager/custom-chinalist.txt` | your custom domains (one per line) |
| `/etc/dns-manager/chinalist.txt` | cached copy of the China domain list |
| `/etc/dns-manager/agh.password` | AdGuardHome admin credentials: user name on line 1, password on line 2 (`0600`, root only) |
| `/etc/dns-manager/agh.pending` | only while the deferred first-boot setup of AdGuardHome is incomplete; removed once it completes |
| `agh-upstreams.txt` next to the AdGuardHome configuration (`/etc/adguardhome/` on OpenWrt 25.12) | plan B: the generated upstream list AdGuardHome loads (`upstream_dns_file`): the encrypted upstream first, then one entry per China domain and server; regenerated by `dns-manager rules`. Removed by the switch to plan C |
| `/etc/dns-warmup/top-domains.txt` | the warmup list |

The files of plan C belong to dnssplitter-ng (`/etc/config/dnssplitter-ng`, `/etc/dnssplitter-ng/china.list`, `/etc/dnssplitter-ng/custom-chinalist.txt`); see its README.

## Notes and limitations

- Reverse lookups (PTR) of LAN addresses are not answered locally; devices without a DHCP hostname and no `/etc/hosts` entry are reachable by IP only.
- A new DHCP client becomes resolvable by name within a minute.
- Unknown names under the local domain get AdGuardHome's blocked response (`0.0.0.0`) instead of leaving the LAN.
- When LuCI is served over HTTPS the browser blocks the embedded AdGuardHome view (plain HTTP); use the link instead.
- AdGuardHome answers no AAAA records (`aaaa_disabled`), as before.
- The upstream list lives next to the AdGuardHome configuration because on OpenWrt 25.12 AdGuardHome runs in a procd jail that only sees that directory (and its work directory). While the file is set, AdGuardHome ignores its `upstream_dns` setting entirely; the general upstream therefore has to be the first non-comment line of the file.
- dnscrypt-proxy drops every answer larger than 4096 bytes (`MaxDNSPacketSize` in 2.1.15), so foreign names with bigger answers get none — for example the TXT records of `microsoft.com` (4.7 KB). That is a dnscrypt-proxy limit and independent of the split routing.
- In plan C the self-check proves routing with dnssplitter-ng's global counters, which also count queries from the boot-time cache warmup and other clients. Nonzero but inexact deltas are retried with fresh random names up to three times, one second apart. If a `WARN` remains, wait a few seconds and run `dns-manager check`; no settings usually need changing. If it repeats while the network is quiet, run `dns-manager setup`, then check again so AdGuardHome's single-upstream invariants are restored.

## Open issues

Known problems that are not fixed yet, listed here so that they are not forgotten:

1. **DHCP hands out no DNS server.** dnsmasq only sends DHCP option 6 by default while it listens on port 53, and the setup does not add the option after disabling that listener (`port=0`). On a stock configuration IPv4-only clients therefore get no resolver; dual-stack clients are fine because odhcpd still advertises the router over IPv6, which hides the problem. The self-check does not flag a missing option 6 either. Fix: add `dhcp_option '6,<LAN address>'` to every DHCP section and make `dns-manager check` fail when it is missing.
2. **Anonymous DHCP sections are ignored.** `dm_dhcp_sections` in `common.sh` matches named sections only (`config dhcp 'lan'`), not the anonymous ones LuCI creates through "Set up DHCP Server". Those networks get no option 6 check, and the router name is not synced for them.
3. **The cron jobs are not recreated at boot.** The LAN-name sync (every minute) and the nightly extraction exist only in the crontab, which `setup.sh` writes once. Whenever the crontab is replaced — a container that restores `/etc` when it starts, an old backup — they vanish silently, and new DHCP clients stop being resolvable by name. Fix: add them from an init script at boot, or replace the one-minute cron with dnsmasq lease events.
4. **The `server_names` list needs a re-test.** From a China Mobile line, `dnscry.pt-taipeh-ipv4` did not answer at all while the other 14 resolvers did. A dead server in the `p5` pool costs a timeout whenever it is picked. Test again and prune the list in `setup-dnscrypt.sh`.
5. **dnscrypt-proxy drops every answer larger than 4096 bytes** (see the limitation above). Upstream considers the limit intentional ([DNSCrypt/dnscrypt-proxy#2833](https://github.com/DNSCrypt/dnscrypt-proxy/issues/2833)), but it drops such answers without a reply and without a log line. Until that changes, the way out is a build with a raised `MaxDNSPacketSize`. A report about the silent drop is written but could not be filed: the upstream repository only accepts issues from prior contributors.

## Upgrading from 0.4.x / 0.5.x

- Plan C is now the default for new installs and for an unset `split_mode`; an existing explicit `split_mode=agh` keeps plan B, so upgrades do not silently change a chosen routing mode. If dnssplitter-ng is not installed, `setup` warns and falls back to plan B for that run instead of leaving AdGuardHome without upstreams.
- `split_mode` selects where the China split lives (see "Routing modes"). Plan C needs the dnssplitter-ng package; the switch is `uci set dns-manager.main.split_mode=dnssplitter-ng; uci commit dns-manager; dns-manager setup`, back is the same with `agh`.
- `dns-manager update` and `dns-manager rules` go to dnssplitter-ng in plan C; `chinalist_url`, `custom_domains` and `/etc/dns-manager/custom-chinalist.txt` are plan-B settings then.
- The LuCI page gets the **Routing Mode** field and a mode indicator. The **Custom China Domains** editor stays in the same place in both modes: in plan C it writes dnssplitter-ng's `custom-chinalist.txt` and runs `dnssplitter-ng rules`, so users do not need a second configuration UI.

## Upgrading from 0.3.x

- The China split moves from dnscrypt-proxy's forwarding rules to AdGuardHome. The setup generates the upstream list, makes AdGuardHome load it, disables `forwarding_rules` in `dnscrypt-proxy.toml` (the line stays as a comment), restarts dnscrypt-proxy and deletes the obsolete `forwarding-rules.txt`. `dns-manager check` reports a failure while `forwarding_rules` is still active.
- AdGuardHome asks the `china_dns` servers over TCP itself, with one upstream entry per domain and server.
- A missing custom list is seeded from `custom_domains` again (0.3.0 had lost this).
- `upstream_timeout` of AdGuardHome is 15 seconds in plan C when the optional DoT tier is on (`dnssplitter-ng.main.dot_enabled=1`), 8 seconds otherwise. With the tier the engine's foreign fallback chain is 9053 -> 9054 -> 9055: a hung 9053 can burn 5s and the nested outer threshold of 12000ms lets 9054 burn another 5s before the third tier is even asked, which then needs its own response budget - 8s would expire before 9055 answers and AdGuardHome would cache a SERVFAIL first. Without the tier the 8 seconds still wait out the 5s hung primary plus the 6000ms fallback threshold. Plan B keeps 3 seconds so that a dead China server costs at most one short stall before the next one is tried.

## Upgrading from 0.2.x

- dnsmasq moves from port 54 to no DNS listener at all.
- An AdGuardHome instance still on the default password `admin/admin123` (or `admin/admin`) gets a random password on the first run; it is stored in `/etc/dns-manager/agh.password`.
- AdGuardHome 1.0.x is supported (0.2.x silently lost split routing on it).
- `china_dns` must be a list of `IP[:port]`; the `forwarding_rules` option is gone (the path is fixed).

## Credits

- **[dnscrypt-proxy2](https://github.com/DNSCrypt/dnscrypt-proxy)** by Frank Denis
- **[AdGuardHome](https://github.com/AdguardTeam/AdGuardHome)** by AdGuard
- **dnssplitter-ng** around **mosdns** — the plan C split engine (optional, a separate package)
- **[pexcn/daily](https://github.com/pexcn/daily)** — China domain lists
- **[anti-AD](https://anti-ad.net)** — Chinese ad blocking list

## License

GPL-2.0
