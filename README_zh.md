# luci-app-dns-manager

一个统一的 LuCI 应用，用于在 OpenWrt 上管理 DNS 分流，基于 [dnscrypt-proxy2](https://github.com/DNSCrypt/dnscrypt-proxy) 和 [AdGuardHome](https://github.com/AdguardTeam/AdGuardHome)。

## 架构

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

## 设计原则

1. **绝不隐式使用 WAN（PPPoE / DHCP）下发的解析器。** 即使 `china_dns` 和所有加密解析器全部失效，整条链路也不会退回到它们：dnsmasq 设为 `port=0`、`noresolv=1`，dnscrypt-proxy 以 `ignore_system_dns = true` 运行，AdGuardHome 不配置 fallback，也不使用系统解析器做私网反向解析。如果你确实需要某个 WAN 下发的解析器（比如公司内网），请自己把它填进 `china_dns`。`dns-manager check` 会逐项验证。
2. **分流由 AdGuardHome 完成，dnscrypt-proxy 只承载国外流量。** dnscrypt-proxy 每遇到一个未缓存的查询都要把转发规则从头扫到尾（x86_64 上 11 万条规则约 0.9 ms CPU、33 MB 内存），转发结果从不缓存，同一条规则里的多台服务器之间也没有故障转移。AdGuardHome 把名单放在 map 里，一台国内 DNS 挂了就换下一台，国内查询还少走一跳：x86_64 上实测每个未命中的国内查询 0.6 ms CPU（原为 1.4 ms），两台服务器中一台不可达期间失败数为 0。
3. **AdGuardHome 只通过 HTTP API 配置**，不改写它的配置文件，也绝不替换已有配置。兼容 AdGuardHome 0.107.x 与 1.0.x。管理密码在安装时随机生成，保存在 `/etc/dns-manager/agh.password`（仅 root 可读）。
4. **进入 AdGuardHome 的一切都经过校验。** 域名必须像域名，解析器必须是 IP 字面量；过短或大部分是垃圾内容的列表（错误页、认证门户页）会被拒绝。新的上游列表经 AdGuardHome 的 API 交给它加载；一旦被拒绝，立刻换回上一份——AdGuardHome 在一次被拒绝的重配置之后会停止应答。`dns-manager check` 还会各查询一个国内名字和一个国外名字，再从查询日志读回它们各自交给了哪个上游：光看设置看不出实际在用什么。
5. **局域网主机名由 AdGuardHome 应答**——本机、DHCP 客户端和 `/etc/hosts`。本地域名下未知的名字只在局域网内应答，不会发给公共解析器。

## 系统要求

- OpenWrt 23.05 或更高版本（已在 25.12.6 上测试）
- `dnscrypt-proxy2`、`adguardhome`、`curl`、`bind-dig`、`ucode`

## 安装

在 OpenWrt 编译环境（或 feed）中构建并安装本软件包；首次开机和每次升级后会自动完成设置。手动执行或重复执行：

```sh
dns-manager setup
```

设置是幂等的，只会改动与上述设计不一致的部分。

### 首次开机

首次开机时，设置在网络接口出现之前就运行了，这时 AdGuardHome 还无法启动，因此分成两个阶段：

1. **开机早期。** 如果 AdGuardHome 还没有配置文件，先由一个临时 AdGuardHome 实例通过安装 API 生成配置，并在文件就位前写入 DNS 设置（上游 `tcp://127.0.0.1:9053`、不配置 fallback、私网反向解析不使用系统解析器）。真正的 AdGuardHome 只启用、不启动，`/etc/dns-manager/agh.pending` 记录设置尚未完成。全新安装时标记内容为 `fresh`，第二个阶段据此尝试订阅初始过滤列表（AdGuard DNS filter、Anti-AD）。
2. **网络就绪。** 任一接口上线后，hotplug 脚本等待 15 秒，在后台完成剩余部分：常规的 AdGuardHome 设置、重新同步局域网主机名、自检。最多尝试三次，每次间隔 15 秒，只有成功才会删除标记。订阅这两个过滤列表是尽力而为：WAN 未就绪或下载失败时只会记录一条警告，既不会阻塞 DNS 设置，也不会阻止删除标记；遇到这种情况可以稍后在 AdGuardHome 网页界面里手动添加。

标记存在期间，`dns-manager check` 对 AdGuardHome 报告 `FAIL`（`setup is still pending from the first boot`）。刚刷完机时出现属于正常现象，会自行消失。如果一直不消失，手动执行 `dns-manager setup`：它会跑完第二个阶段并删除标记。在已经运行起来的系统上安装时没有需要延后的部分，两个阶段一次完成，不会产生标记。

## 使用

在 LuCI 中打开 **服务 → DNS Manager**。页面显示服务状态、自检结果、操作按钮（更新域名列表、提取热门域名、预热缓存、重启服务）、自定义域名列表和设置项。拥有 DNS Manager 写权限的会话还会在 AdGuardHome 区块看到 **打开 AdGuardHome** 按钮，它会在新标签页打开 AdGuardHome 并自动登录（见下文）。

命令行：

| 命令 | 作用 |
|---|---|
| `dns-manager check` | 验证没有任何路径通向 WAN 下发的解析器，且国内、国外名字各走各的路 |
| `dns-manager setup` | 应用全部设置（可重复执行） |
| `dns-manager update` | 下载中国域名列表并重新生成 AdGuardHome 上游 |
| `dns-manager rules` | 用缓存的列表重新生成 AdGuardHome 上游并让它重新加载 |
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
| `china_dns` | `223.5.5.5:53, 223.6.6.6:53` | 逗号分隔的 `IP[:端口]`；中国域名列表中的每个域名、每台列出的服务器各生成一条 `tcp://` 上游 |
| `chinalist_url` | GitHub 上的 pexcn/daily | 中国域名列表的 `http://` 或 `https://` 地址 |
| `min_domains` | `10000` | 下载的列表有效域名少于此数即被拒绝 |
| `custom_domains` | `cn com.cn net.cn org.cn gov.cn edu.cn` | 自定义列表文件还不存在时写入其中 |
| `top_domains_count` | `300` | 预热列表大小（每日刷新同样使用） |
| `warmup_batch` | `20` | 预热时的并发查询数 |
| `warmup_enabled` | `1` | WAN 就绪后预热缓存 |
| `local_names` | `1` | 由 AdGuardHome 应答局域网主机名 |

### 如何选择 `china_dns`

每一项都必须是 IP 字面量（可带端口），而且每台服务器都必须应答 TCP/53（119.29.29.29 在多数网络不可达）。

AdGuardHome 经 TCP 访问这些服务器，而且必须如此：它的普通 UDP 上游只能收到不超过客户端在 EDNS0 里宣告的大小的应答（不带 EDNS 的客户端是 512 字节），服务器发来更大的应答就直接失败、不重试（[AdguardTeam/dnsproxy#524](https://github.com/AdguardTeam/dnsproxy/issues/524)，修复 PR #548 截至 2026 年 11 月尚未合并）。223.5.5.5 恰恰会发这种应答——`google.com TXT` 实测 1176 字节——走 UDP 的话，所有超过 512 字节的应答都会让不带 EDNS 的客户端解析失败。走 TCP 则任何大小都能完整到达；代价是每个未命中的国内查询多一个往返，命中缓存的重复查询则完全不受影响。

每台列出的服务器都会成为每个域名的一条上游：两台服务器即具备故障转移，代价是 AdGuardHome 为名单占用的内存大致翻倍（每 11 万个域名、每台服务器约 65 MB）。内存紧张的设备只填一台。

在公司网络里通常应选内网解析器——只有它们能解析内网域名，并把内网域名加进自定义列表。家庭宽带上除非有特别理由，不要用运营商解析器：不少运营商的解析器会悄悄丢弃非 A 类型查询（TXT、HTTPS/TYPE65）。

## 文件位置

| 路径 | 内容 |
|---|---|
| `/etc/config/dns-manager` | 设置 |
| `/etc/dns-manager/custom-chinalist.txt` | 自定义域名（每行一个） |
| `/etc/dns-manager/chinalist.txt` | 中国域名列表的缓存 |
| `/etc/dns-manager/agh.password` | AdGuardHome 管理账号与密码：第一行用户名，第二行密码（`0600`，仅 root 可读） |
| `/etc/dns-manager/agh.pending` | 仅在首次开机延后的 AdGuardHome 设置尚未完成时存在，完成后删除 |
| AdGuardHome 配置文件旁的 `agh-upstreams.txt`（OpenWrt 25.12 上是 `/etc/adguardhome/`） | 生成的、由 AdGuardHome 加载的上游列表（`upstream_dns_file`）：先是加密上游，然后每个国内域名、每台服务器各一条；由 `dns-manager rules` 重新生成 |
| `/etc/dns-warmup/top-domains.txt` | 预热列表 |

## 说明与限制

- 局域网地址的反向解析（PTR）不做本地应答；既没有 DHCP 主机名、也不在 `/etc/hosts` 里的设备只能用 IP 访问。
- 新接入的 DHCP 客户端最迟一分钟内可按名字解析。
- 本地域名下未知的名字会得到 AdGuardHome 的拦截应答（`0.0.0.0`），不会离开局域网。
- LuCI 通过 HTTPS 访问时，浏览器会拦截以明文 HTTP 嵌入的 AdGuardHome 页面，请使用链接。
- 和之前一样，AdGuardHome 不应答 AAAA 记录（`aaaa_disabled`）。
- 上游列表放在 AdGuardHome 配置文件旁边，因为 OpenWrt 25.12 上的 AdGuardHome 运行在 procd jail 里，只能看到该目录（以及它的工作目录）。只要设置了这个文件，AdGuardHome 就完全无视 `upstream_dns` 设置，所以通用上游必须是文件里第一条非注释行。
- dnscrypt-proxy 会丢弃所有超过 4096 字节的应答（2.1.15 的 `MaxDNSPacketSize`），因此应答更大的国外名字得不到回答，例如 `microsoft.com` 的 TXT 记录（4.7 KB）。这是 dnscrypt-proxy 的限制，与分流无关。

## 待修复的已知问题

尚未修复、记在这里以免遗忘的问题：

1. **DHCP 不下发 DNS 服务器。** dnsmasq 只有在监听 53 端口时才默认下发 DHCP option 6，而设置在关掉这个监听（`port=0`）之后并不添加该选项。因此在原始配置上，纯 IPv4 客户端拿不到解析器；双栈客户端不受影响，因为 odhcpd 仍会通过 IPv6 广播本路由器，这把问题掩盖了。自检也不会报告缺少 option 6。修复方向：给每个 DHCP 段添加 `dhcp_option '6,<局域网地址>'`，并让 `dns-manager check` 在缺失时报失败。
2. **匿名的 DHCP 段被忽略。** `common.sh` 里的 `dm_dhcp_sections` 只匹配具名段（`config dhcp 'lan'`），不匹配 LuCI 通过"设置 DHCP 服务器"创建的匿名段。这些网段既不做 option 6 检查，路由器主机名也不同步。
3. **cron 任务开机后不会重建。** 局域网主机名同步（每分钟）和每日提取只存在于 crontab 里，而 `setup.sh` 只写一次。只要 crontab 被替换——启动时还原 `/etc` 的容器、一份旧备份——它们就悄悄消失，新接入的 DHCP 客户端也不再能按名字解析。修复方向：开机时由 init 脚本补上，或用 dnsmasq 的租约事件取代每分钟的 cron。
4. **`server_names` 列表需要重新测试。** 在一条移动线路上，`dnscry.pt-taipeh-ipv4` 完全不应答，其余 14 台都正常。`p5` 池里有一台死服务器，选中它时就要等一次超时。重新测试后精简 `setup-dnscrypt.sh` 里的列表。
5. **dnscrypt-proxy 丢弃所有超过 4096 字节的应答**（见上面的限制）。上游认为这个上限是有意为之（[DNSCrypt/dnscrypt-proxy#2833](https://github.com/DNSCrypt/dnscrypt-proxy/issues/2833)），但丢弃时既不回应答也不记日志。在上游改变之前，出路只有自己编译并调大 `MaxDNSPacketSize`。关于静默丢弃的报告已经写好，但提不上去：上游仓库只接受已有贡献者的账号提交 issue。

## 从 0.3.x 升级

- 中国域名分流从 dnscrypt-proxy 的转发规则搬到 AdGuardHome：设置会生成上游列表并让 AdGuardHome 加载，禁用 `dnscrypt-proxy.toml` 里的 `forwarding_rules`（该行保留为注释），重启 dnscrypt-proxy，并删除已无用的 `forwarding-rules.txt`。`forwarding_rules` 仍生效期间 `dns-manager check` 会报失败。
- 国内 DNS 服务器由 AdGuardHome 直接经 TCP 访问，每个域名、每台服务器各一条上游。
- 自定义列表不存在时重新用 `custom_domains` 写入（0.3.0 丢掉了这一步）。
- AdGuardHome 的 `upstream_timeout` 设为 3 秒：一台国内 DNS 挂掉时，最多短暂卡一次就换下一台。

## 从 0.2.x 升级

- dnsmasq 从 54 端口改为完全不监听 DNS。
- 仍在使用默认口令 `admin/admin123`（或 `admin/admin`）的 AdGuardHome 会在首次运行时换成随机密码，保存在 `/etc/dns-manager/agh.password`。
- 支持 AdGuardHome 1.0.x（0.2.x 在它上面会悄悄失去分流功能）。
- `china_dns` 必须是 `IP[:端口]` 列表；`forwarding_rules` 选项已移除（路径固定）。

## 致谢

- **[dnscrypt-proxy2](https://github.com/DNSCrypt/dnscrypt-proxy)** by Frank Denis
- **[AdGuardHome](https://github.com/AdguardTeam/AdGuardHome)** by AdGuard
- **[pexcn/daily](https://github.com/pexcn/daily)** — 中国域名列表
- **[anti-AD](https://anti-ad.net)** — 中文广告过滤列表

## 许可证

GPL-2.0
