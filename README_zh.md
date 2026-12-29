# luci-app-dns-manager

一个统一的 LuCI 应用，用于在 OpenWrt 上管理 DNS 分流，基于 [dnscrypt-proxy2](https://github.com/DNSCrypt/dnscrypt-proxy) 和 [AdGuardHome](https://github.com/AdguardTeam/AdGuardHome)，并可选地以 dnssplitter-ng 软件包作为另一种分流引擎。

## 架构

中国域名分流放在哪里，由 `split_mode` 决定，有两种选择。

**方案 C（默认，`split_mode=dnssplitter-ng`）**——由 dnssplitter-ng 软件包按域名分流：

```
客户端
  │
  ▼
AdGuardHome (:53)            ← 广告过滤 + DNS 缓存 + 查询日志
  │                             同时自己应答局域网主机名（路由器、DHCP 客户端、/etc/hosts）
  │                             并按域名分流（upstream_dns_file）
  ├─ 中国域名 → 经 TCP 发往 China DNS（china_dns，如 223.5.5.5:53, 223.6.6.6:53），
  │             一台不可用时自动换下一台
  └─ 其它域名
         │
         ▼  tcp://127.0.0.1:9053
      dnscrypt-proxy          ← 加密 DoH / DNSCrypt 解析器，不带任何转发规则

dnsmasq                      ← 只保留 DHCP；DNS 监听与上游转发均已关闭
```

**方案 C（`split_mode=dnssplitter-ng`）**——由 dnssplitter-ng 软件包分流，AdGuardHome 只有一个上游：

```
客户端
  │
  ▼
AdGuardHome (:53)            ← 广告过滤 + DNS 缓存 + 查询日志，局域网主机名同上
  │                             只有一个上游，没有逐域名规则，没有上游文件
  └─ 全部查询
         │
         ▼  tcp://127.0.0.1:5353
      dnssplitter-ng (mosdns) ← 只监听回环地址的无状态转发器，HTTP API 在 127.0.0.1:5354
      ├─ 中国列表 ─────────→ dnssplitter-ng 的 china_dns（默认 223.5.5.5:53, 223.6.6.6:53）
      └─ 其余域名 ─────────→ dnssplitter-ng 的 foreign_dns（默认 tcp://127.0.0.1:9053）
                                  │
                                  ▼
                               dnscrypt-proxy

dnsmasq                      ← 只保留 DHCP；DNS 监听与上游转发均已关闭
```

两个软件包保持独立，只通过配置文件、命令行和 DNS 端口衔接：本包负责接好 AdGuardHome 并运行自检，dnssplitter-ng 自己管理它的服务、中国列表和更新器。

## 设计原则

1. **绝不隐式使用 WAN（PPPoE / DHCP）下发的解析器。** 即使 `china_dns` 和所有加密解析器全部失效，整条链路也不会退回到它们：dnsmasq 设为 `port=0`、`noresolv=1`，dnscrypt-proxy 以 `ignore_system_dns = true` 运行，AdGuardHome 不配置 fallback，也不使用系统解析器做私网反向解析。如果你确实需要某个 WAN 下发的解析器（比如公司内网），请自己把它填进 `china_dns`。`dns-manager check` 会逐项验证。
2. **分流由 AdGuardHome 完成，dnscrypt-proxy 只承载国外流量。** dnscrypt-proxy 每遇到一个未缓存的查询都要把转发规则从头扫到尾（x86_64 上 11 万条规则约 0.9 ms CPU、33 MB 内存），转发结果从不缓存，同一条规则里的多台服务器之间也没有故障转移。AdGuardHome 把名单放在 map 里，一台国内 DNS 挂了就换下一台，国内查询还少走一跳：x86_64 上实测每个未命中的国内查询 0.6 ms CPU（原为 1.4 ms），两台服务器中一台不可达期间失败数为 0。方案 C 把这件事交给 dnssplitter-ng（见下文）。
3. **AdGuardHome 只通过 HTTP API 配置**，不改写它的配置文件，也绝不替换已有配置。兼容 AdGuardHome 0.107.x 与 1.0.x。管理密码在安装时随机生成，保存在 `/etc/dns-manager/agh.password`（仅 root 可读）。
4. **进入 AdGuardHome 的一切都经过校验。** 域名必须像域名，解析器必须是 IP 字面量；过短或大部分是垃圾内容的列表（错误页、认证门户页）会被拒绝。新的上游列表经 AdGuardHome 的 API 交给它加载；一旦被拒绝，立刻换回上一份——AdGuardHome 在一次被拒绝的重配置之后会停止应答。`dns-manager check` 还会各查询一个国内名字和一个国外名字并证明它们各去了哪里——方案 B 读 AdGuardHome 的查询日志，方案 C 读 dnssplitter-ng 的计数器：光看设置看不出实际在用什么。
5. **局域网主机名由 AdGuardHome 应答**——本机、DHCP 客户端和 `/etc/hosts`。本地域名下未知的名字只在局域网内应答，不会发给公共解析器。
6. **AdGuardHome 绝不会没有上游。** 方案 C 里必须先等 dnssplitter-ng 服务应答，才把 AdGuardHome 指向它；方案 B 的上游文件只在 AdGuardHome 已经按方案 C 运行、并且读回确认之后才删除：只要 `upstream_dns_file` 指向一个 AdGuardHome 加载不了的文件，它就完全没有上游。

## 分流模式

| `split_mode` | 谁来分流 | AdGuardHome 的上游 | 中国列表放在 |
|---|---|---|---|
| `agh`（默认；未设置时亦然） | AdGuardHome，每个国内域名、每台服务器各一条 `[/domain/]` | `tcp://127.0.0.1:9053` 加上游文件 | 本包（`chinalist_url`、`custom_domains`、`/etc/dns-manager/custom-chinalist.txt`） |
| `dnssplitter-ng` | dnssplitter-ng 软件包（mosdns v5.3.4 作为无状态转发器） | 只有 `tcp://127.0.0.1:5353`，没有上游文件 | dnssplitter-ng（它自己的 `chinalist_url`、`custom_domains`、`/etc/dnssplitter-ng/custom-chinalist.txt`） |

`split_mode` 填其它任何值都按 `agh` 处理：`dns-manager setup` 给出警告并运行方案 B，`dns-manager check` 对 `split_mode` 报告 `FAIL`。

### 方案 C：改了什么，需要什么

方案 B 让 AdGuardHome 自己带着 11 万条逐域名上游规则（两台解析器就是 22 万行），实测占用 113 MB RSS。dnssplitter-ng 软件包用一个独立的、无状态的 mosdns 进程完成同样的分流，在同一台路由器上实测 29 MB RSS；AdGuardHome 于是只负责缓存、过滤和转发。两个软件包由同一人维护、但分开打包，所以方案 C 需要另外安装 **dnssplitter-ng** 软件包（它不是本包的依赖）：

```sh
apk add dnssplitter-ng        # 或 opkg，或从同一个 feed 自行构建
```

方案 C 里 AdGuardHome 被固定在这些设置上：`upstream_dns` 恰好是 `["tcp://127.0.0.1:5353"]`（即 dnssplitter-ng 的 `listen` 地址；和方案 B 的国内解析器一样，始终走 TCP），`upstream_dns_file` 为空，`fallback_dns` 为空，`use_private_ptr_resolvers` 为 false，`bootstrap_dns` 与方案 B 相同。这些生效之后才删除 `/etc/adguardhome/agh-upstreams.txt`。本包里只属于方案 B 的设置——`chinalist_url`、`custom_domains`、`/etc/dns-manager/custom-chinalist.txt`——在方案 C 里不再使用；中国列表、下载地址和自定义条目都在 dnssplitter-ng 里配置。不过 LuCI 的 **自定义中国域名** 标签在两种模式下共用：方案 C 时它只是把保存目标换成 dnssplitter-ng 的文件。

### 在两种模式之间切换

切到方案 C：

```sh
uci set dns-manager.main.split_mode=dnssplitter-ng
uci commit dns-manager
dns-manager setup
```

切回方案 B：

```sh
uci set dns-manager.main.split_mode=agh
uci commit dns-manager
dns-manager setup
```

`dns-manager setup` 可以重复执行，它会按正确的顺序完成整个切换。切到方案 C 时：启用并启动 dnssplitter-ng 服务，`/etc/dnssplitter-ng/china.list` 不存在时用缓存的基线列表生成（`dnssplitter-ng rules`），等到监听端应答后才重新配置 AdGuardHome 并删除上游文件。切到方案 B 时：重新生成上游文件、让 AdGuardHome 加载它，dnssplitter-ng 保持运行（不想再留着就自己停掉：`/etc/init.d/dnssplitter-ng stop`）。如果 dnssplitter-ng 没有安装或者不应答，切换会在碰 AdGuardHome 之前停下并说明原因；AdGuardHome 保留原来的上游。

在 LuCI 里对 `split_mode` 字段 **保存并应用** 效果相同（见下文）。

### `dns-manager check` 在两种模式下各验证什么

| 检查项 | 方案 B | 方案 C |
|---|---|---|
| dnsmasq、DHCP option 6、dnscrypt-proxy、路由器解析器、局域网主机名 | 两种模式相同 | 两种模式相同 |
| `split_mode` | ——（只有未知值才失败） | ——（只有未知值才失败） |
| `upstreams` | 上游文件存在且每一行格式正确 | 换成 `dnssplitter-ng`：软件包已安装、服务作为 procd 实例运行、监听端在其地址上应答、`china.list` 至少 1000 条、`dnssplitter-ng check --no-live` 没有 `FAIL`（其第一条 `[FAIL]` 行作为原因） |
| `adguardhome` | `upstream tcp://127.0.0.1:9053`、使用中国上游文件、不配置 fallback、不使用系统解析器 | `upstream tcp://127.0.0.1:5353 (dnssplitter-ng)`、没有中国上游文件、不配置 fallback、不使用系统解析器 |
| `routing` | 经 `:53` 各查询一个国内名字和一个国外名字，从 AdGuardHome 查询日志看各自交给了哪个上游 | 同样的两个探测，然后 dnssplitter-ng 的 `mosdns_forward_query_total` 计数器必须分别增加“国内上游条数”（`forward_china`，并发查询每台国内上游）和 1（`forward_foreign`）；这里查询日志派不上用场（AdGuardHome 只有一个上游），也不能黑洞任何地址（AdGuardHome 会缓存 SERVFAIL）。指标 API 读不到是 `WARN`；任一计数没有增加是 `FAIL`；两个计数都有增加但数值不精确时，最多采样三轮以容忍并发 DNS 流量，仍有出入才给出带重查和修复方法的 `WARN` |
| `china_dns` | 本包的 `china_dns`；其中由 WAN 下发的解析器会在 OK 行里注明 | dnssplitter-ng 的 `china_dns`，报告为 `china_dns (dnssplitter-ng)`，WAN 下发的解析器同样在 OK 行里注明 |

汇总行 `ok=N warn=N fail=N` 和退出码（没有 FAIL 即为 0）在两种模式下相同。

## 系统要求

- OpenWrt 23.05 或更高版本（已在 25.12.6 上测试）
- `dnscrypt-proxy2`、`adguardhome`、`curl`、`bind-dig`、`ucode`
- 仅方案 C 需要：`dnssplitter-ng`（它会带上 `mosdns`）

## 安装

在 OpenWrt 编译环境（或 feed）中构建并安装本软件包；首次开机和每次升级后会自动完成设置。手动执行或重复执行：

```sh
dns-manager setup
```

设置是幂等的，只会改动与上述设计不一致的部分。

### 首次开机

首次开机时，设置在网络接口出现之前就运行了，这时 AdGuardHome 还无法启动，因此分成两个阶段：

1. **开机早期。** 如果 AdGuardHome 还没有配置文件，先由一个临时 AdGuardHome 实例通过安装 API 生成配置，并在文件就位前写入 DNS 设置（上游 `tcp://127.0.0.1:9053`——方案 C 下是 `tcp://127.0.0.1:5353`——不配置 fallback、私网反向解析不使用系统解析器）。真正的 AdGuardHome 只启用、不启动，`/etc/dns-manager/agh.pending` 记录设置尚未完成。全新安装时标记内容为 `fresh`，第二个阶段据此尝试订阅初始过滤列表（AdGuard DNS filter、Anti-AD）。
2. **网络就绪。** 任一接口上线后，hotplug 脚本等待 15 秒，在后台完成剩余部分：常规的 AdGuardHome 设置、重新同步局域网主机名、自检。最多尝试三次，每次间隔 15 秒，只有成功才会删除标记。订阅这两个过滤列表是尽力而为：WAN 未就绪或下载失败时只会记录一条警告，既不会阻塞 DNS 设置，也不会阻止删除标记；遇到这种情况可以稍后在 AdGuardHome 网页界面里手动添加。

标记存在期间，`dns-manager check` 对 AdGuardHome 报告 `FAIL`（`setup is still pending from the first boot`）。刚刷完机时出现属于正常现象，会自行消失。如果一直不消失，手动执行 `dns-manager setup`：它会跑完第二个阶段并删除标记。在已经运行起来的系统上安装时没有需要延后的部分，两个阶段一次完成，不会产生标记。

## 使用

在 LuCI 中打开 **服务 → DNS Manager**。页面显示当前生效的分流模式、服务状态、自检结果、操作按钮（更新域名列表、提取热门域名、预热缓存、重启服务）、自定义域名列表和设置项。拥有 DNS Manager 写权限的会话还会在 AdGuardHome 区块看到 **打开 AdGuardHome** 按钮，它会在新标签页打开 AdGuardHome 并自动登录（见下文）。

**分流模式** 设置（`split_mode`）是表单的第一个字段。修改它并 **保存并应用**，会为新模式运行一遍完整的 `dns-manager setup`——字段旁会写明这一点，因为这会重新配置 AdGuardHome：切到方案 C 时 AdGuardHome 被换成唯一的 dnssplitter-ng 上游并删除方案 B 的上游文件，切到方案 B 时重新生成并加载上游文件。**中国 DNS** 字段在两种模式下都使用：方案 B 保存为本包的 `china_dns`，方案 C 保存为 dnssplitter-ng 的 `china_dns` 并在 **保存并应用** 后重新加载它的服务；切换分流模式时这个值会跟着过去。只有 **中国域名列表地址** 仅在方案 B 下显示，因为方案 C 里 dnssplitter-ng 下载自己的列表。**自定义中国域名**编辑器在两种模式下都保留在原位置；方案 C 下它直接写入 dnssplitter-ng 的自定义列表并重建中国域名列表。状态区显示的是路由器实际运行的模式，它可能落后于表单里尚未保存的修改。方案 C 下 **更新域名列表** 按钮以及 `dns-manager update` / `rules` 都转给 dnssplitter-ng。

命令行：

| 命令 | 作用 |
|---|---|
| `dns-manager check` | 验证没有任何路径通向 WAN 下发的解析器，且国内、国外名字各走各的路 |
| `dns-manager setup` | 应用全部设置（可重复执行）；它也是模式切换 |
| `dns-manager update` | 方案 B：下载中国域名列表并重新生成 AdGuardHome 上游；方案 C：`dnssplitter-ng update` |
| `dns-manager rules` | 方案 B：用缓存的列表重新生成 AdGuardHome 上游并让它重新加载；方案 C：`dnssplitter-ng rules` |
| `dns-manager local-names` | 把局域网主机名重新同步到 AdGuardHome |
| `dns-manager warmup` | 立即预热 DNS 缓存 |
| `dns-manager extract [N]` | 从 AdGuardHome 查询日志刷新预热列表 |
| `adguardhome-chpasswd <密码>` | 设置新的 AdGuardHome 管理密码，存入 `/etc/dns-manager/agh.password` 并重启 AdGuardHome |

### AdGuardHome 管理密码

管理用户是 `admin`。密码在首次设置 AdGuardHome 时生成，发现仍在使用旧默认密码（`admin123` 或 `admin`）时也会重新生成。在终端上执行的全新安装会把登录信息打印一次（`AdGuardHome: web interface login: ...`），除此之外密码不会出现在任何地方：非终端运行、首次开机和系统日志里都只写明保存它的文件路径，替换默认密码得到的新密码则从不打印。获取方式：

- **LuCI**：**服务 → DNS Manager** 页面的 AdGuardHome 区块中有 **打开 AdGuardHome** 按钮。它会在新标签页打开 AdGuardHome 并自动登录，密码本身不会显示在页面上。只读会话无法自动登录（上面的链接仍会打开 AdGuardHome 的登录页）。
- **文件**：`/etc/dns-manager/agh.password`，仅 root 可读。第一行是用户名，第二行是密码。
- **忘记密码，或在 AdGuardHome 界面里改过密码**：用 `adguardhome-chpasswd <新密码>` 交出一个新密码（至少 8 个字符；不带参数运行时会提示输入），新密码存入同一个文件，并重启 AdGuardHome。之后执行一次 `dns-manager setup`，补上之前跳过的设置。

不知道密码时，本应用不会改动 AdGuardHome：`dns-manager check` 会报告密码未知、DNS 设置未验证。

## 配置

| 选项 | 默认值 | 含义 |
|---|---|---|
| `split_mode` | `dnssplitter-ng` | `dnssplitter-ng`（默认）：由 dnssplitter-ng 软件包分流（方案 C，需要安装该软件包）；`agh`：由 AdGuardHome 按域名分流（方案 B）。其它任何值都按 `agh` 处理：`setup` 给出警告，`check` 报告 `FAIL` |
| `china_dns` | `223.5.5.5:53, 223.6.6.6:53` | 两种模式都使用：逗号分隔的 `IP[:端口]`。LuCI 的 **中国 DNS** 字段在两种模式下是同一个，切换分流模式时它的值会跟着过去；区别只在于存到哪里。方案 B：本选项，中国域名列表中的每个域名、每台列出的服务器各生成一条 `tcp://` 上游。方案 C：dnssplitter-ng 的 `china_dns`（经 UDP 查询），**保存并应用**后自动重新加载它的服务；方案 C 下不写入本选项 |
| `chinalist_url` | GitHub 上的 pexcn/daily | 仅方案 B：中国域名列表的 `http://` 或 `https://` 地址。方案 C 由 dnssplitter-ng 下载自己的列表 |
| `min_domains` | `10000` | 下载的列表有效域名少于此数即被拒绝 |
| `custom_domains` | `cn com.cn net.cn org.cn gov.cn edu.cn` | 仅方案 B：自定义列表文件还不存在时写入其中 |
| `top_domains_count` | `300` | 预热列表大小（每日刷新同样使用） |
| `warmup_batch` | `20` | 预热时的并发查询数 |
| `warmup_enabled` | `1` | WAN 就绪后预热缓存 |
| `local_names` | `1` | 由 AdGuardHome 应答局域网主机名 |
| `dnscrypt_proxy` | 空 | 可选：让主 dnscrypt-proxy 经回环 SOCKS5 代理转发，例如 `socks5://127.0.0.1:19053`（该监听由 geo-split 的 DNS出口 服务提供）。每次运行 setup 时都会连同 `force_tcp = true` 一起写入，因为 dnscrypt-proxy 的 SOCKS 代理只覆盖 TCP。仅接受回环地址（`127.x.x.x`、`::1`）。为空（默认）时保持主直连，并停用任何已生效的 `proxy` 行，主上游绝不会指向已经消失的监听 |

### 如何选择 `china_dns`

每一项都必须是 IP 字面量（可带端口）。方案 B 下每台服务器还必须应答 TCP/53（119.29.29.29 在多数网络不可达）；方案 C 经 UDP 查询，没有这个限制。

方案 B 下 AdGuardHome 经 TCP 访问这些服务器，而且必须如此：它的普通 UDP 上游只能收到不超过客户端在 EDNS0 里宣告的大小的应答（不带 EDNS 的客户端是 512 字节），服务器发来更大的应答就直接失败、不重试（[AdguardTeam/dnsproxy#524](https://github.com/AdguardTeam/dnsproxy/issues/524)，修复 PR #548 截至 2026 年 11 月尚未合并）。223.5.5.5 恰恰会发这种应答——`google.com TXT` 实测 1176 字节——走 UDP 的话，所有超过 512 字节的应答都会让不带 EDNS 的客户端解析失败。走 TCP 则任何大小都能完整到达；代价是每个未命中的国内查询多一个往返，命中缓存的重复查询则完全不受影响。

每台列出的服务器都会成为每个域名的一条上游：两台服务器即具备故障转移，代价是 AdGuardHome 为名单占用的内存大致翻倍（每 11 万个域名、每台服务器约 65 MB）。内存紧张的设备只填一台——或者改用方案 C，那里 AdGuardHome 根本不带名单。

在公司网络里通常应选内网解析器——只有它们能解析内网域名。**中国 DNS** 字段在两种模式下都可以填它们（`dns-manager check` 会注明其中有 WAN 下发的解析器，而不会报警告），内网域名则加进自定义列表（方案 C 下是 `/etc/dnssplitter-ng/custom-chinalist.txt`）。家庭宽带上除非有特别理由，不要用运营商解析器：不少运营商的解析器会悄悄丢弃非 A 类型查询（TXT、HTTPS/TYPE65）。

## 文件位置

| 路径 | 内容 |
|---|---|
| `/etc/config/dns-manager` | 设置 |
| `/etc/dns-manager/custom-chinalist.txt` | 自定义域名（每行一个） |
| `/etc/dns-manager/chinalist.txt` | 中国域名列表的缓存 |
| `/etc/dns-manager/agh.password` | AdGuardHome 管理账号与密码：第一行用户名，第二行密码（`0600`，仅 root 可读） |
| `/etc/dns-manager/agh.pending` | 仅在首次开机延后的 AdGuardHome 设置尚未完成时存在，完成后删除 |
| AdGuardHome 配置文件旁的 `agh-upstreams.txt`（OpenWrt 25.12 上是 `/etc/adguardhome/`） | 方案 B：生成的、由 AdGuardHome 加载的上游列表（`upstream_dns_file`）：先是加密上游，然后每个国内域名、每台服务器各一条；由 `dns-manager rules` 重新生成。切到方案 C 时删除 |
| `/etc/dns-warmup/top-domains.txt` | 预热列表 |

方案 C 的文件属于 dnssplitter-ng（`/etc/config/dnssplitter-ng`、`/etc/dnssplitter-ng/china.list`、`/etc/dnssplitter-ng/custom-chinalist.txt`），见它的 README。

## 说明与限制

- 局域网地址的反向解析（PTR）不做本地应答；既没有 DHCP 主机名、也不在 `/etc/hosts` 里的设备只能用 IP 访问。
- 新接入的 DHCP 客户端最迟一分钟内可按名字解析。
- 本地域名下未知的名字会得到 AdGuardHome 的拦截应答（`0.0.0.0`），不会离开局域网。
- LuCI 通过 HTTPS 访问时，浏览器会拦截以明文 HTTP 嵌入的 AdGuardHome 页面，请使用链接。
- 和之前一样，AdGuardHome 不应答 AAAA 记录（`aaaa_disabled`）。
- 上游列表放在 AdGuardHome 配置文件旁边，因为 OpenWrt 25.12 上的 AdGuardHome 运行在 procd jail 里，只能看到该目录（以及它的工作目录）。只要设置了这个文件，AdGuardHome 就完全无视 `upstream_dns` 设置，所以通用上游必须是文件里第一条非注释行。
- dnscrypt-proxy 会丢弃所有超过 4096 字节的应答（2.1.15 的 `MaxDNSPacketSize`），因此应答更大的国外名字得不到回答，例如 `microsoft.com` 的 TXT 记录（4.7 KB）。这是 dnscrypt-proxy 的限制，与分流无关。
- 方案 C 下自检用 dnssplitter-ng 的全局计数器证明分流，而开机后的缓存预热和其他客户端的查询也会改变计数。两个探针都有增量、但数值不精确时，自检会换新的随机域名最多重试三轮，每轮间隔 1 秒。仍有 `WARN` 时通常不需要改设置，等几秒再运行 `dns-manager check` 即可；如果在网络安静时仍反复出现，运行 `dns-manager setup` 后再检查，以恢复 AdGuardHome 的单上游配置。

## 待修复的已知问题

尚未修复、记在这里以免遗忘的问题：

1. **DHCP 不下发 DNS 服务器。** dnsmasq 只有在监听 53 端口时才默认下发 DHCP option 6，而设置在关掉这个监听（`port=0`）之后并不添加该选项。因此在原始配置上，纯 IPv4 客户端拿不到解析器；双栈客户端不受影响，因为 odhcpd 仍会通过 IPv6 广播本路由器，这把问题掩盖了。自检也不会报告缺少 option 6。修复方向：给每个 DHCP 段添加 `dhcp_option '6,<局域网地址>'`，并让 `dns-manager check` 在缺失时报失败。
2. **匿名的 DHCP 段被忽略。** `common.sh` 里的 `dm_dhcp_sections` 只匹配具名段（`config dhcp 'lan'`），不匹配 LuCI 通过"设置 DHCP 服务器"创建的匿名段。这些网段既不做 option 6 检查，路由器主机名也不同步。
3. **cron 任务开机后不会重建。** 局域网主机名同步（每分钟）和每日提取只存在于 crontab 里，而 `setup.sh` 只写一次。只要 crontab 被替换——启动时还原 `/etc` 的容器、一份旧备份——它们就悄悄消失，新接入的 DHCP 客户端也不再能按名字解析。修复方向：开机时由 init 脚本补上，或用 dnsmasq 的租约事件取代每分钟的 cron。
4. **`server_names` 列表需要重新测试。** 在一条移动线路上，`dnscry.pt-taipeh-ipv4` 完全不应答，其余 14 台都正常。`p5` 池里有一台死服务器，选中它时就要等一次超时。重新测试后精简 `setup-dnscrypt.sh` 里的列表。
5. **dnscrypt-proxy 丢弃所有超过 4096 字节的应答**（见上面的限制）。上游认为这个上限是有意为之（[DNSCrypt/dnscrypt-proxy#2833](https://github.com/DNSCrypt/dnscrypt-proxy/issues/2833)），但丢弃时既不回应答也不记日志。在上游改变之前，出路只有自己编译并调大 `MaxDNSPacketSize`。关于静默丢弃的报告已经写好，但提不上去：上游仓库只接受已有贡献者的账号提交 issue。

## 从 0.4.x / 0.5.x 升级

- 新安装和未显式设置 `split_mode` 时默认使用方案 C；已经显式写为 `agh` 的配置继续保留方案 B，不会在升级时悄悄改变你选定的分流模式。如果未安装 dnssplitter-ng，`setup` 会告警并回退方案 B，而不是让 AdGuardHome 失去上游。
- `split_mode` 决定中国域名分流放在哪里（见"分流模式"）。方案 C 需要 dnssplitter-ng 软件包；切换命令是 `uci set dns-manager.main.split_mode=dnssplitter-ng; uci commit dns-manager; dns-manager setup`，切回时把值换成 `agh` 即可。
- 方案 C 下 `dns-manager update` 和 `dns-manager rules` 转给 dnssplitter-ng；`chinalist_url`、`custom_domains` 和 `/etc/dns-manager/custom-chinalist.txt` 此时是方案 B 的设置。
- LuCI 页面新增 **分流模式** 字段和模式指示；**自定义中国域名** 编辑器在两种模式下都保留在原位置：方案 C 下写入 dnssplitter-ng 的 `custom-chinalist.txt` 并执行 `dnssplitter-ng rules`，用户不需要换一套配置界面。

## 从 0.3.x 升级

- 中国域名分流从 dnscrypt-proxy 的转发规则搬到 AdGuardHome：设置会生成上游列表并让 AdGuardHome 加载，禁用 `dnscrypt-proxy.toml` 里的 `forwarding_rules`（该行保留为注释），重启 dnscrypt-proxy，并删除已无用的 `forwarding-rules.txt`。`forwarding_rules` 仍生效期间 `dns-manager check` 会报失败。
- 国内 DNS 服务器由 AdGuardHome 直接经 TCP 访问，每个域名、每台服务器各一条上游。
- 自定义列表不存在时重新用 `custom_domains` 写入（0.3.0 丢掉了这一步）。
- 方案 C 下启用可选 DoT 层（`dnssplitter-ng.main.dot_enabled=1`）时 AdGuardHome 的 `upstream_timeout` 为 15 秒，否则为 8 秒。启用后引擎的国外回退链为 9053 -> 9054 -> 9055：挂死的 9053 最多耗 5 秒，嵌套的外层阈值 12000ms 又允许 9054 再耗 5 秒，然后才轮到第三层应答，而第三层自身还需要响应预算——8 秒会在 9055 应答前到期，AdGuardHome 会先缓存 SERVFAIL。未启用时 8 秒仍够等完 5 秒的主上游加 6000ms 的回退阈值。方案 B 保持 3 秒：一台国内 DNS 挂掉时，最多短暂卡一次就换下一台。

## 从 0.2.x 升级

- dnsmasq 从 54 端口改为完全不监听 DNS。
- 仍在使用默认口令 `admin/admin123`（或 `admin/admin`）的 AdGuardHome 会在首次运行时换成随机密码，保存在 `/etc/dns-manager/agh.password`。
- 支持 AdGuardHome 1.0.x（0.2.x 在它上面会悄悄失去分流功能）。
- `china_dns` 必须是 `IP[:端口]` 列表；`forwarding_rules` 选项已移除（路径固定）。

## 致谢

- **[dnscrypt-proxy2](https://github.com/DNSCrypt/dnscrypt-proxy)** by Frank Denis
- **[AdGuardHome](https://github.com/AdguardTeam/AdGuardHome)** by AdGuard
- 围绕 **mosdns** 的 **dnssplitter-ng**——方案 C 的分流引擎（可选，独立软件包）
- **[pexcn/daily](https://github.com/pexcn/daily)** — 中国域名列表
- **[anti-AD](https://anti-ad.net)** — 中文广告过滤列表

## 许可证

GPL-2.0
