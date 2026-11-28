# luci-app-dns-manager

一个统一的 LuCI 应用，用于在 OpenWrt 上管理 DNS 分流，基于 [dnscrypt-proxy2](https://github.com/DNSCrypt/dnscrypt-proxy) 和 [AdGuardHome](https://github.com/AdguardTeam/AdGuardHome)。

## 架构

```
客户端
  │
  ▼
AdGuardHome (:53)            ← 广告过滤 + DNS 缓存 + 查询日志
  │                             同时自己应答局域网主机名（路由器、DHCP 客户端、/etc/hosts）
  │
  ▼  tcp://127.0.0.1:9053
dnscrypt-proxy               ← 加密 DNS + 中国域名分流
  ├─ 中国域名 → China DNS（china_dns，如 223.5.5.5:53, 223.6.6.6:53）
  └─ 其它域名  → 加密 DoH / DNSCrypt 解析器

dnsmasq                      ← 只保留 DHCP；DNS 监听与上游转发均已关闭
```

## 设计原则

1. **绝不隐式使用 WAN（PPPoE / DHCP）下发的解析器。** 即使 `china_dns` 和所有加密解析器全部失效，整条链路也不会退回到它们：dnsmasq 设为 `port=0`、`noresolv=1`，dnscrypt-proxy 以 `ignore_system_dns = true` 运行，AdGuardHome 不配置 fallback，也不使用系统解析器做私网反向解析。如果你确实需要某个 WAN 下发的解析器（比如公司内网），请自己把它填进 `china_dns`。`dns-manager check` 会逐项验证。
2. **AdGuardHome 只通过 HTTP API 配置**，不改写它的配置文件，也绝不替换已有配置。兼容 AdGuardHome 0.107.x 与 1.0.x。管理密码在安装时随机生成，保存在 `/etc/dns-manager/agh.password`（仅 root 可读）。
3. **进入 dnscrypt-proxy 的一切都经过校验。** 域名必须像域名，解析器必须是 IP 字面量；过短或大部分是垃圾内容的列表（错误页、认证门户页）会被拒绝；新规则在替换旧规则之前，会先由一个临时 dnscrypt-proxy 实例试加载。
4. **局域网主机名由 AdGuardHome 应答**——本机、DHCP 客户端和 `/etc/hosts`。本地域名下未知的名字只在局域网内应答，不会发给公共解析器。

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
| `dns-manager check` | 验证没有任何路径通向 WAN 下发的解析器 |
| `dns-manager setup` | 应用全部设置（可重复执行） |
| `dns-manager update` | 下载中国域名列表并重新生成转发规则 |
| `dns-manager rules` | 用缓存的列表重新生成转发规则 |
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
| `china_dns` | `223.5.5.5:53, 223.6.6.6:53` | 逗号分隔的 `IP[:端口]`，用于中国域名列表中的所有域名 |
| `chinalist_url` | GitHub 上的 pexcn/daily | 中国域名列表的 `http://` 或 `https://` 地址 |
| `min_domains` | `10000` | 下载的列表有效域名少于此数即被拒绝 |
| `custom_domains` | `cn com.cn net.cn org.cn gov.cn edu.cn` | 首次开机时写入自定义列表 |
| `top_domains_count` | `300` | 预热列表大小（每日刷新同样使用） |
| `warmup_batch` | `20` | 预热时的并发查询数 |
| `warmup_enabled` | `1` | WAN 就绪后预热缓存 |
| `local_names` | `1` | 由 AdGuardHome 应答局域网主机名 |

### 如何选择 `china_dns`

每一项都必须是 IP 字面量（可带端口），dnscrypt-proxy 不接受其它写法。在公司网络里通常应选内网解析器——只有它们能解析内网域名，并把内网域名加进自定义列表。家庭宽带上除非有特别理由，不要用运营商解析器：不少运营商的解析器会悄悄丢弃非 A 类型查询（TXT、HTTPS/TYPE65）。AdGuardHome 经 TCP 访问 dnscrypt-proxy，转发也走 TCP，所以列出的每台服务器都必须应答 TCP/53（119.29.29.29 在多数网络不可达）。

## 文件位置

| 路径 | 内容 |
|---|---|
| `/etc/config/dns-manager` | 设置 |
| `/etc/dns-manager/custom-chinalist.txt` | 自定义域名（每行一个） |
| `/etc/dns-manager/chinalist.txt` | 中国域名列表的缓存 |
| `/etc/dns-manager/agh.password` | AdGuardHome 管理账号与密码：第一行用户名，第二行密码（`0600`，仅 root 可读） |
| `/etc/dns-manager/agh.pending` | 仅在首次开机延后的 AdGuardHome 设置尚未完成时存在，完成后删除 |
| `/etc/dnscrypt-proxy2/forwarding-rules.txt` | 生成的转发规则 |
| `/etc/dns-warmup/top-domains.txt` | 预热列表 |

## 说明与限制

- 局域网地址的反向解析（PTR）不做本地应答；既没有 DHCP 主机名、也不在 `/etc/hosts` 里的设备只能用 IP 访问。
- 新接入的 DHCP 客户端最迟一分钟内可按名字解析。
- 本地域名下未知的名字会得到 AdGuardHome 的拦截应答（`0.0.0.0`），不会离开局域网。
- LuCI 通过 HTTPS 访问时，浏览器会拦截以明文 HTTP 嵌入的 AdGuardHome 页面，请使用链接。
- 和之前一样，AdGuardHome 不应答 AAAA 记录（`aaaa_disabled`）。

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
