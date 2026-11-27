# luci-app-dns-manager

A unified LuCI application for managing DNS split-routing on OpenWrt, powered by [dnscrypt-proxy2](https://github.com/DNSCrypt/dnscrypt-proxy) and [AdGuardHome](https://github.com/AdguardTeam/AdGuardHome).

## Architecture

```
Client
  │
  ▼
AdGuardHome (:53)            ← ad blocking + DNS cache + query log
  │                             also answers LAN names itself (router, DHCP clients, /etc/hosts)
  │
  ▼  tcp://127.0.0.1:9053
dnscrypt-proxy               ← encrypted DNS + China domain split routing
  ├─ China domains → China DNS (china_dns, e.g. 223.5.5.5:53, 223.6.6.6:53)
  └─ Other domains  → encrypted DoH / DNSCrypt resolvers

dnsmasq                      ← DHCP only; its DNS listener and upstream forwarding are disabled
```

## Design rules

1. **The resolvers handed out by the WAN (PPPoE / DHCP) are never used implicitly.** Nothing in this chain falls back to them, even when `china_dns` and every encrypted resolver are down: dnsmasq gets `port=0` and `noresolv=1`, dnscrypt-proxy runs with `ignore_system_dns = true`, and AdGuardHome has no fallback resolvers and does not use the system resolver for private reverse lookups. If you *want* a WAN-assigned resolver (for example the company DNS inside an intranet), list it in `china_dns` yourself. `dns-manager check` verifies all of this.
2. **AdGuardHome is configured through its HTTP API**, never by rewriting its config file, and an existing configuration is never replaced. Works with AdGuardHome 0.107.x and 1.0.x. The admin password is generated at install time and stored in `/etc/dns-manager/agh.password` (root only).
3. **Nothing reaches dnscrypt-proxy unvalidated.** Domains must look like domains, resolvers must be IP literals, a list is rejected when it is too short or mostly garbage (error pages, captive portals), and new rules are test-loaded by a throwaway dnscrypt-proxy instance before they replace the old ones.
4. **LAN host names are answered by AdGuardHome** — this router, its DHCP clients and `/etc/hosts`. Unknown names under the local domain are answered inside the LAN instead of being sent to a public resolver.

## Requirements

- OpenWrt 23.05 or later (tested on 25.12.6)
- `dnscrypt-proxy2`, `adguardhome`, `curl`, `bind-dig`, `ucode`

## Installation

Build the package inside the OpenWrt build tree (or as a feed package) and install it; the setup runs automatically on first boot and after every upgrade. To run or repeat it by hand:

```sh
dns-manager setup
```

The setup is idempotent: it only changes what differs from the design above.

## Usage

Open **Services → DNS Manager** in LuCI. The page shows the service state, the result of the self-check, the actions (update the domain list, extract the top domains, warm the cache, restart the services), the custom domain list and the settings.

Command line:

| Command | Effect |
|---|---|
| `dns-manager check` | verify that no path leads to the WAN-assigned resolvers |
| `dns-manager setup` | apply the whole setup (safe to repeat) |
| `dns-manager update` | download the China domain list and regenerate the forwarding rules |
| `dns-manager rules` | regenerate the forwarding rules from the cached list |
| `dns-manager local-names` | resync the LAN host names into AdGuardHome |
| `dns-manager warmup` | warm the DNS cache now |
| `dns-manager extract [N]` | refresh the warmup list from the AdGuardHome query log |
| `adguardhome-chpasswd <password>` | set a new AdGuardHome admin password |

## Configuration

| Option | Default | Meaning |
|---|---|---|
| `china_dns` | `223.5.5.5:53, 223.6.6.6:53` | comma separated `IP[:port]` list used for every domain in the China list |
| `chinalist_url` | pexcn/daily on GitHub | `http://` or `https://` URL of the China domain list |
| `min_domains` | `10000` | a downloaded list with fewer valid domains is rejected |
| `custom_domains` | `cn com.cn net.cn org.cn gov.cn edu.cn` | seeds the custom list on first boot |
| `top_domains_count` | `300` | size of the warmup list (also used by the nightly refresh) |
| `warmup_batch` | `20` | parallel queries while warming the cache |
| `warmup_enabled` | `1` | warm the cache when the WAN comes up |
| `local_names` | `1` | answer LAN host names from AdGuardHome |

### Choosing `china_dns`

Every entry must be an IP literal (optionally with a port) — dnscrypt-proxy rejects anything else. Inside a company network the internal resolvers are usually the right choice, because only they resolve the intranet names; add those names to the custom domain list. On a residential line, do not use the carrier resolvers unless you have a reason: many carriers silently drop non-A queries (TXT, HTTPS/TYPE65). AdGuardHome reaches dnscrypt-proxy over TCP, so forwarded queries use TCP too: every server you list must answer on TCP/53 (119.29.29.29 does not from many networks).

## What is stored where

| Path | Content |
|---|---|
| `/etc/config/dns-manager` | settings |
| `/etc/dns-manager/custom-chinalist.txt` | your custom domains (one per line) |
| `/etc/dns-manager/chinalist.txt` | cached copy of the China domain list |
| `/etc/dns-manager/agh.password` | AdGuardHome admin credentials (user and password, `0600`) |
| `/etc/dnscrypt-proxy2/forwarding-rules.txt` | the generated forwarding rules |
| `/etc/dns-warmup/top-domains.txt` | the warmup list |

## Notes and limitations

- Reverse lookups (PTR) of LAN addresses are not answered locally; devices without a DHCP hostname and no `/etc/hosts` entry are reachable by IP only.
- A new DHCP client becomes resolvable by name within a minute.
- Unknown names under the local domain get AdGuardHome's blocked response (`0.0.0.0`) instead of leaving the LAN.
- When LuCI is served over HTTPS the browser blocks the embedded AdGuardHome view (plain HTTP); use the link instead.
- AdGuardHome answers no AAAA records (`aaaa_disabled`), as before.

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
