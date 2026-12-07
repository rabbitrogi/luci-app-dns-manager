# AGENTS.md

本仓库是 `luci-app-dns-manager`，负责 AdGuardHome、dnscrypt-proxy、LAN 主机名、缓存预热和两种分流模式。与它配套的引擎项目在私有仓库 `rabbitrogi/dnssplitter-ng`；改方案 C 前先读那个仓库的 `AGENTS.md` 和 `README.md`。

## 两种模式

- `split_mode=dnssplitter-ng`（默认，方案 C）：AdGuardHome 只有一个上游 `tcp://<dnssplitter-ng listen>`，没有上游文件和 fallback；中国列表与分流由 dnssplitter-ng 负责。
- `split_mode=agh`（显式选择时，方案 B）：AdGuardHome 使用 `agh-upstreams.txt`，内含一个通用上游和每个中国域名/服务器的规则。

方案 C 已在 `.180` 验证并运行；当前自检为 `ok=16 warn=0 fail=0`。若某台机器未安装 dnssplitter-ng，`setup` 会告警并回退方案 B，不会把 AdGuardHome 留在没有上游的状态。

## 关键文件

- `root/usr/share/dns-manager/common.sh`：模式、路径、AGH API、dnssplitter-ng 状态和不变量。
- `setup.sh`：各步骤的编排；`setup.sh all` 可重复执行。
- `setup-agh.sh`：AGH 首次安装、API 配置、恢复路径和方案 C 的上游切换。
- `generate-rules.sh`：方案 B 的国内列表下载与 AGH 上游文件生成。
- `check.sh`：两种模式的自检。
- `root/usr/libexec/rpcd/dns-manager` 和 `htdocs/.../overview.js`：LuCI 后端和视图。
- `README.md` / `README_zh.md`：使用、切换和回滚说明。

## 不能破坏的行为

1. AGH 被拒绝重配置后会没有上游，恢复路径必须立即写回当前模式的单个上游。
2. 方案 C 的顺序：引擎运行并应答 -> 写 AGH 不变量 -> 验证 -> 删除旧上游文件。
3. 方案 B 的 AGH 查询日志可以证明分流；方案 C 不行，因为 AGH 只看到一个上游。
4. 方案 C 的常规检查用 mosdns 计数器，不用黑洞（AGH 会缓存 SERVFAIL）。国内查询会让每个 `china_*` 各加一，因此期望增量是中国上游条数 `k`，不是 1。两个探针都有增量但数值不精确时，多半是开机预热或客户端并发查询；自检最多采样三轮（间隔 1 秒），仍不一致才给出带重查和修复命令的 WARN。任一计数为零仍是 FAIL。
5. 方案 C 的列表设置属于 dnssplitter-ng，不再使用 dns-manager 自己的 `chinalist_url`、`custom_domains` 和 `custom-chinalist.txt`。但 LuCI 的“自定义中国域名”标签在两种模式下都保留：后端按模式选择目标文件并执行相应的重建命令，用户不需要换界面。`china_dns` 同理：方案 C 下 LuCI 字段直接读写 `dnssplitter-ng.main.china_dns`（唯一存储，不镜像到本包）；写入目标按表单里正在保存的模式决定，所以切换模式时值会跟着过去。为此 ACL 必须同时授予 `dnssplitter-ng` 的 uci 读写；rpcd 的 `reload_split` 在应用后重新加载引擎并等待它重新应答。
6. 方案 C 是默认策略，但缺引擎时 `setup` 回退方案 B；显式写 `agh` 的配置始终保留方案 B。

## 修改和验证

所有 shell 遵循 POSIX sh / BusyBox ash；改完跑 `sh -n` 和 `dash -n`，视图跑 `node --check`，ACL/菜单做 JSON 校验。

已修过的两个容易复发的错误：

- `split_mode` 下拉必须使用 `form.ListValue`；`form.ListOption` 不是 LuCI 的 CBI 值类，会让页面报 `Class must be a descendant of CBIAbstractValue`。
- `printf '%s' '<JSON>' "$var"` 不会替换 JSON 内的 `%s`，只会把 JSON 和变量依次打印。JSON 内的占位符必须用 JSON 本身作 printf 格式串。首启 AGH 配置缺失且 AGH 正在运行时，setup 会先停掉 AGH 再重新生成配置。
- 修复 LuCI 视图后，浏览器可能继续使用同 URL 的旧 JS 缓存；先强制刷新或清站点缓存，再判断问题是否仍存在。

在测试路由器上验证两个方向：

```sh
# 切到方案 C
uci set dns-manager.main.split_mode=dnssplitter-ng
uci commit dns-manager
dns-manager setup
dns-manager check                 # 预期 ok=16 warn=0 fail=0

# 回滚方案 B
uci set dns-manager.main.split_mode=agh
uci commit dns-manager
dns-manager setup
dns-manager check                 # 预期 ok=13 warn=0 fail=0
```

方案 C 整栈验收在 dnssplitter-ng 仓库：`tools/router-verify-stack.sh`。

## 提交与远端

- 英文 conventional commit，沿用现有 Sisyphus trailer。
- 当前工作分支是 `audit-fixes`，发布到 GitHub 时用 `git push origin audit-fixes:main`。
- 不要把 AGH 密码、会话 token、API key 或内部凭据提交进仓库。
