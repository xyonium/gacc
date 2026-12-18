# 把 Antigravity 的登录关进指定账户环境

目标：Antigravity（Google 的 IDE）点「Sign in with Google」时，登录页**只能**落在
`gacc` 的某个 profile 里，账号会话不出现在系统其他浏览器中。

## 为什么必须跑在 WSL 里

Antigravity 是 Electron 应用，登录走 `shell.openExternal()` → 系统默认浏览器。
如果它跑在 **Windows** 上，「默认浏览器」由 Windows 决定，WSL 侧的 `xdg-settings` 管不到；
而且它的 OAuth 回调是 `http://127.0.0.1:<端口>` 的 **loopback**，在 WSL 的 NAT 网络下
WSL 里的浏览器根本连不上 Windows 的那个端口。

跑进 WSL 之后链路就闭环了：

```
Antigravity(WSL) ──openExternal──▶ xdg 默认浏览器 ──▶ gacc 的 profile
                                         │
                    回调 http://127.0.0.1:<port> 仍在 WSL 内部
```

不需要 `networkingMode=mirrored`。

## 安装

```bash
./bin/install-antigravity.sh                       # 默认装到 ~/opt/antigravity
ANTIGRAVITY_DIR=~/apps/ag ./bin/install-antigravity.sh   # 换位置
./bin/install-antigravity.sh arm                   # ARM64
```

脚本做的事（也就是官方的全部流程）：

1. 从 <https://antigravity.google/download> 解析当前版本的
   `.../antigravity-hub/<build>/linux-x64/Antigravity.tar.gz`；
2. 解压（官方**只发 tar.gz**，没有 `.deb`、没有官方 apt 源）；
3. `apt install` 运行时依赖（`libnss3` `libnspr4` 等，要 sudo）；
4. `chrome-sandbox` 设 `root:root` + `4755`（Electron 在 Linux 的标准步骤，
   VS Code 的 deb 也是 postinst 做的）；
5. 写 `.desktop`，让它在应用菜单 / WSLg 开始菜单里出现。

**不要用第三方 APT 源**（社区确实有打包好的源）：这套工具的价值在「环境可控」，
为它引入第三方签名源等于把信任链交出去。官方 tarball 解压即用，一样的体积。

## 升级 Antigravity GUI / agy CLI

GUI 和 agy CLI 跟便携版 Firefox 一样都不归 apt/snap 管。统一用
`./bin/update-gacc.sh` 升级（一个脚本、一个桌面图标「Update gacc」同时升三套）：

```bash
./bin/update-gacc.sh --check          # Firefox / GUI / agy CLI 当前 vs 最新
./bin/update-gacc.sh --auto           # 先关 Firefox 和所有 agsw 槽位，再升级
./bin/update-gacc.sh --only gui,agy   # 只升其中几个（ff / gui / agy）
./bin/update-gacc.sh --rollback       # 回滚到 .prev
./bin/update-gacc.sh --make-shortcut  # 桌面「Update gacc」图标（替代 Update Firefox）
```

- **GUI**：当前版本读 `resources/app.asar` 里的 `package.json.version`；最新版从
  <https://antigravity.google/download> 解析 `antigravity-hub/<build>/linux-x64/Antigravity.tar.gz`。
  官方不提供 tarball 的 SHA256 清单，脚本用 GCS 对象的 size + CRC32C（`x-goog-hash`）校验；
  解压后核对 `app.asar` 版本，再整体替换 `Antigravity-x64`（旧目录留作 `.prev`）。
  新版 tar 里的 `chrome-sandbox` 是普通 0755 文件，脚本会把旧目录里 `root:root 4755`
  的那份搬进新目录，避免升级后沙箱失效；若二进制内容有变会提示用 sudo 重设。
- **agy CLI**：版本来自 `agy --version`；最新版和 SHA512 来自官方自动更新 manifest
  (`.../manifests/linux_amd64.json`)；下载 tar.gz 校验 SHA512、核对版本后原子替换
  `~/.local/bin/agy`，旧文件留作 `agy.prev`。
- GUI 内置的 electron-updater 只跟 AppImage/deb 的 manifest 匹配，对 tarball 安装不适用，
  所以不要依赖它的「检查更新」。

> agy 1.5.26 修了磁盘满时写 `transcript*.jsonl` 失败留下截断 JSON 碎片的问题，
> 1.5.31 降低了写放大；最新 1.5.32（2026-12-16）。多个槽位共用同一个 `agy` 二进制，
> 因此 `agy-acc` 给槽位默认注入 `AGY_CLI_DISABLE_AUTO_UPDATE=true`（agy 只认字面量
> `true`，设 `1`/`TRUE` 无效），由 `update-gacc.sh` 统一升级；要恢复 agy 自更新请显式设
> `AGY_CLI_DISABLE_AUTO_UPDATE=false`。

## 让登录弹窗进指定 profile

```bash
./bin/install-shortcuts.sh --accounts "1 2 3" --as-default 1
xdg-settings get default-web-browser     # 应为 gacc-acc01.desktop
xdg-open https://example.com             # 应当开在 acc01 里
```

用完还原：`./bin/install-shortcuts.sh --revert-default`。

**只对 Linux 侧的应用有效**。Windows 上的程序调的是 Windows 默认浏览器，这套够不着。

## 那个点不动的 Verify 按钮

Antigravity 的验证页在 DOM 里就是一条外链：

```html
<a href="https://accounts.google.com/v3/signin/continue?...
          &continue=https://developers.google.com/gemini-code-assist/auth/auth_success_gemini"
   target="_blank">Verify</a>
```

`target="_blank"` 被主进程的 `setWindowOpenHandler` 接走，转成
`shell.openExternal()` → Linux 上就是 `xdg-open` → `gacc N <url>`。

问题在于**Firefox 不会把 URL 交给「同一 profile 已运行的实例」**。这不是配置问题，本环境实测过：

| 变量 | 结果 |
|---|---|
| 去掉 `--no-remote` | 仍然新起实例（并弹出 "already running"） |
| 加 / 不加 `--class` | 都一样 |
| `-profile <路径>` vs `-P <名字>`（注册进 profiles.ini） | 都一样 |
| 有 / 没有 D-Bus session bus（`dbus-run-session`） | 都一样 |

所以「点按钮 → 已经开着的窗口里弹出验证页」在这个环境里做不到。两条可用的路：

**路 A：点之前先关掉那个账户**

```bash
./bin/gacc 1 --stop
```

然后点 Verify——`xdg-open` 会重新拉起浏览器并**直接带着 URL 启动**，验证页正常出现。
标签页有会话恢复，关掉不会丢。

**路 B：让 URL 自动进剪贴板**（`install-antigravity.sh` 默认会装 `xclip`）

```bash
sudo apt install xclip        # 已经装过就跳过
```

之后点 Verify 会在终端打印提示、并把 URL 放进剪贴板，切到窗口 `Ctrl+T` 粘贴回车即可。

`gacc` 现在的行为是：检测到实例已在运行且带着 URL 时，**不再启动第二个实例**
（那样只会抢 profile 锁并弹 "already running"），而是按上面两条给出提示。


## 多账号槽位（实验性，`bin/agsw`）

Antigravity 本体只保存**一个**登录态。要同时挂多个账号，就得给它不同的配置根目录：
Electron 的 `--user-data-dir` 决定 userData，单实例锁也按它隔离，所以多个槽位可以**同时运行**。

```bash
./bin/agsw list                 # 槽位 + 运行状态
./bin/agsw login 2              # 一步到位：槽位 2 + 登录弹窗指向 gacc 2 号
./bin/agsw new work             # 新建槽位（名字可以是 2 这样的纯数字）
./bin/agsw run work             # 用 work 槽位启动
./bin/agsw run work --gacc 2    # 同时把登录弹窗指向 gacc 的 2 号账户
./bin/agsw stop work
./bin/agsw rm work              # 会二次确认，删前先 stop
./bin/agsw run work --dry-run   # 只打印将要执行的命令
```

槽位名用账户号最省事：`agsw login 2` 等于 `agsw new 2` + `--as-default 2` + `agsw run 2`。
登录成功后再次启动就不用带 `--gacc` 了（登录态已经存在槽位里）：

```bash
./bin/agsw run 2
```

槽位数据在 `~/.local/share/agsw/slots/<名字>/`，和现有的 `~/.config/Antigravity` 完全隔离。

**注意：只换 `--user-data-dir` 是不够的。** Antigravity 把登录态放在 `$HOME/.gemini`
（`oauth_creds.json`、`google_accounts.json`、`antigravity/`），那不属于 Electron 的
userData，所以 `agsw` 连 `HOME` 一起换成 `<槽位>/home`。实测：新槽位首次启动显示
"Welcome to Antigravity!"（未登录），而 `~/.gemini` 的时间戳不变。

**改成独立 HOME 后还要补一步**：`xdg-open` 是按 `$HOME/.config/mimeapps.list` +
`$HOME/.local/share/applications/` 找默认浏览器的。槽位是空的，点登录就会落到 WSL 的兜底
（打开 Windows 浏览器）。所以 `agsw` 每次启动前会把当前的默认浏览器 `.desktop` 复制进槽位，
并写一份槽位自己的 `mimeapps.list`。验证：

```bash
env HOME=~/.local/share/agsw/slots/2/home xdg-mime query default x-scheme-handler/https
# 应输出 gacc-acc02.desktop
```

想强制指定：`AGSW_DEFAULT_BROWSER=gacc-acc03.desktop ./bin/agsw run 2`。

**先别直接用于正式环境**，用独立的根目录试（这也是验证它不会越界的最快方式）：

```bash
AGSW_HOME=/tmp/agsw-test ./bin/agsw new t1
AGSW_HOME=/tmp/agsw-test ./bin/agsw run t1 --no-browser-switch
AGSW_HOME=/tmp/agsw-test ./bin/agsw list
AGSW_HOME=/tmp/agsw-test ./bin/agsw stop t1
```

- `--no-browser-switch`：不改系统默认浏览器（`--gacc N` 才需要改）。
- 在受限 shell（带 `PR_SET_NO_NEW_PRIVS`，比如被别的沙箱套住）里启动 Chromium 会报
  `Zygote process exited prematurely`，这时加 `-- --no-sandbox`。普通终端不需要。

> 已知：这个脚本的管理功能（建/列/停/删/状态检测、`--user-data-dir` 隔离）已验证；
> **GUI 的实际启动没能在开发环境里跑通**（沙箱挡住了 `/dev/shm` 和 setuid helper），
> 你在自己的终端里跑才作数。

## 启动日志里那些"看起来像错误"的行

| 日志 | 判断 |
|---|---|
| `Failed to connect to the bus: /run/user/1000/bus: No such file or directory` | WSL 没有 user session bus。**无害**（不再影响外链，因为外链走的是 `xdg-open` 而不是 portal） |
| `APPIMAGE env is not defined, current application is not an AppImage` | 无害，自动更新检查跳过（我们也不想让它自动更新） |
| `[IDE Wizard] ~/.gemini/antigravity not found — user was not migrated` | 无害，首次运行没有旧配置可迁移 |
| `failed to get cs path: cs path /usr/bin/cs invalid` | 无害，可选的外部工具没装 |

### 要不要把 user bus 永久修好

可以做（`sudo install -d -m700 -o $USER /run/user/1000` 再起一个 `dbus-daemon`），
但**不建议**，代价是：

1. `/run` 是 tmpfs，`wsl --shutdown` 后消失，要开机自动重建 → 得配 systemd user unit
   或 `/etc/profile.d`，多一层配置面；
2. 有了 session bus，应用会开始尝试 `xdg-desktop-portal`，而 WSL 里通常没有 portal 服务，
   文件选择框这类操作会**卡住等待**，比现在直接失败更难排查；
3. 与 systemd-logind 潜在冲突：一旦 logind 真的接管，会重建目录和权限；
4. 对浏览器指纹没有任何影响（这一点和隔离无关）。

一次性登录不值得。真需要时用 `dbus-run-session -- <程序>` 给单个进程兜住即可——
注意它和 Electron 的单实例锁会打架：**必须先退出旧实例**，否则新进程只是把参数转给旧的然后退出，
看起来就像"什么都没弹出来"。

## 把槽位交给 agy CLI / DSH 子代理（`bin/agy-acc`）

`agsw` 管的是 **Antigravity 图形界面**的槽位；`agy`（官方 CLI）是另一个进程，它只读
`$HOME/.gemini` 和环境变量，所以只要**换 HOME + 换代理**就能让它在同一个槽位里跑。

```bash
./bin/agy-acc list                 # 槽位 / 登录态 / 出口端口
./bin/agy-acc 4 login              # 一次性登录（弹窗指向 gacc 4 号）
./bin/agy-acc 4 usage              # 查额度
./bin/agy-acc 4 -p "hi" --output-format json
./bin/agy-acc 4 --check            # 只看环境，不启动
./bin/agy-acc 4 --env              # 输出 HOME/代理，供 DSH 插件抄
```

槽位号即账户号：`slot N ↔ runtime/accNN/relay.port`，非数字槽位用 `--gacc N`。

**两条实测结论（agy 1.5.25 / 2026-12-05）：**

1. **agy 不认图形界面的登录态。** 槽位里有 `oauth_creds.json`、`jetski-standalone-oauth-token`
   时，`agy usage` 依然报 `Please sign in`；它要自己的 `~/.gemini/antigravity-cli/` 凭据。
   所以每个槽位要单独跑一次 `agy-acc <槽位> login`。
2. **代理变量用 `socks5`。** agy 是 Go 程序，`ProxyFromEnvironment` 不认 `socks5h`；
   gacc 的 relay 两种都支持，出口 IP 一致（实测 21004 → 同一地址）。

给 DeepSeek Harness 当子代理时，把 `--env` 的输出塞进插件的账号配置即可；
MCP 走 agy 自己的 `$HOME/.gemini/config/mcp_config.json`（或工作区 `.agents/mcp_config.json`），
不需要插件转发。
### 端到端验证记录（2026-12-05，槽位 2）

```bash
./bin/agy-acc 2 acp --login     # 终端授权：开链接 → 贴回 code
# Logged in as xu1142507@gmail.com
./bin/agy-acc 2 usage           # Weekly 93% / Five-hour 100%
./bin/agy-acc 2 -p "Reply with exactly: PONG" --output-format json
# {"status":"SUCCESS","response":"PONG","duration_seconds":2.59}
```

让 agy 自己执行 `curl https://api.ipify.org`，返回 `129.146.247.77`，与
`curl -x socks5h://127.0.0.1:21002` 一致 —— 说明 HOME 与代理都确实作用到了 agy 进程。

接 DSH 子智能体插件的冒烟验证（不装进 profile 也能跑）：

```bash
git clone --depth 1 https://github.com/PipeDream941/dsh-subagent-antigravity /tmp/dsh-sub
ln -s "$(npm root -g 2>/dev/null || echo)/@deepseek-ai/schemastery" /tmp/dsh-sub/node_modules/@deepseek-ai/ 2>/dev/null || true
AGY_SLOT=2 npm --prefix /tmp/dsh-sub run smoke -- --command "$PWD/bin/agy-acc" \
  --model gemini-4-hydrogen-medium --json
# {"ok":true,"version":"1.5.25","answer":"PONG","durationMs":8626}
```

注意：`agy-acc 2 acp --login` 才是登录入口；裸 `agy-acc 2 login` 等价于 `--slot-login`。

## MCP：模板化，换槽位自动生成

agy 只读 `$HOME/.gemini/config/mcp_config.json`，而每个槽位一个 HOME，所以「换槽位」会换掉整份
MCP 配置。gacc 用一个模板解决：**模板是唯一的源，槽位里的文件是生成物**。

### 第一次启用（三步）

```bash
./bin/agy-acc mcp init                     # 复制 etc/agy-mcp.example.json → etc/agy-mcp.json
cp etc/agy-mcp.env.example etc/agy-mcp.env # 填真实地址与 token，然后 chmod 600
./bin/agy-acc mcp sync all && ./bin/agy-acc mcp status
```

模板里的 `${VAR}` 就是 `etc/agy-mcp.env` 的键；环境变量优先于文件，所以也能临时覆盖：
`RANCHER_R_TOKEN=xxx ./bin/agy-acc 2 -p "hi"`。缺键时 `mcp sync` 会列出全部缺的键和下一步。

不想用 MCP：不跑 `mcp init`（或 `rm etc/agy-mcp.json`、`export AGY_MCP_SYNC=0`），
`agy` 继续用它自己的 `mcp_config.json`。

| 路径 | 作用 | 是否提交 |
|---|---|---|
| `etc/agy-mcp.example.json` | 模板样例，支持 `{{SLOT}}` `{{HOME}}` `{{GACC_ROOT}}` 和 `${VAR}` | ✅ |
| `etc/agy-mcp.json` | 本机启用后的模板（`mcp init` 复制来的；要加 server 改这个） | ❌ gitignore |
| `etc/agy-mcp.env` | 上面 `${VAR}` 的取值（地址、token） | ❌ gitignore |
| `etc/agy-acc.env` | 本地私有变量，如 `AGY_NO_PROXY_EXTRA=.example.com` | ❌ gitignore |
| `etc/no-proxy.txt` | 共享直连域名（Firefox 与 agy-acc 共用，一行一个） | ✅ |
| `<槽位>/home/.gemini/config/mcp_config.json` | 生成物，每次 run/login/shell 前按模板覆盖 | — |

```bash
./bin/agy-acc mcp                       # 各槽位状态：已同步 / 待同步 / 渲染失败
./bin/agy-acc mcp show 2                # 渲染结果（token 类字段默认打码）
./bin/agy-acc mcp show 2 --reveal       # 明文（--reveal 放前放后都行）
./bin/agy-acc mcp diff 2                # 与槽位现有文件的差异，两边都打码
./bin/agy-acc mcp diff 2 --reveal       # 明文的差异
./bin/agy-acc mcp sync 2 | all          # 手动同步；有 agy 在跑的槽位会跳过
```

自动同步发生在 run / login / shell 三条路径上，内容一致时不写文件；`AGY_MCP_SYNC=0` 关闭。
同步失败时：槽位已有可用配置就沿用并告警，没有可用配置就拒绝启动（避免静默以「无 MCP」状态跑任务）。

**模板拥有槽位文件**：手改槽位里的 `mcp_config.json`、或用 `agy mcp add`，都会在下次运行时被覆盖；
覆盖前旧文件会备份成同目录的 `mcp_config.json.bak`，模板之外的 server 会在 stderr 单独告警。
要长期加 server 就改模板。

字段形状（`agy 1.5.25` 实测，`agy mcp add` 写出的就是这两种）：

```json
{"mcpServers": {"name": {"serverUrl": "https://…", "headers": {"K": "V"}, "disabled": false}}}
{"mcpServers": {"name": {"command": "codegraph", "args": ["serve", "--mcp"], "disabled": false}}}
```

`agy mcp add` 没有 `timeoutSeconds` / `tools.eager` 这类字段，模板里也不要写。

### 代理：内网 MCP 要直连，模型流量走 relay

`agy` 是 Go 程序，`net/http` 的 `ProxyFromEnvironment`：

- `socks5h` 不认，只认 `socks5`（DNS 在本地解析）；
- `NO_PROXY` 在 **DNS 解析之前**按 URL 里的 host 字面量匹配：域名/后缀匹配主机名，网段只匹配
  直接写 IP 的 URL，域名解析到 10.x **不会**因此绕过代理；
- 前导点 `.example.com` 只匹配子域，不匹配裸域（所以裸域和 `.子域` 要一起写）。

公共域名（例如 `codebuddy.ai`）放在仓库内的 `etc/no-proxy.txt`，`git pull` 即可同步给其他人；
同一个文件也会写进 Firefox 每个带代理 profile 的 `network.proxy.no_proxies_on`
（下次启动生效），所以浏览器和 agy CLI 的直连名单只有一份。

```bash
# etc/no-proxy.txt（提交在仓库里）
codebuddy.ai
.codebuddy.ai
```

默认值同时给了 loopback、私有网段和内部后缀；私有/内网域名不要写进公开的 `etc/no-proxy.txt`，
放在 `etc/agy-acc.env`：

```bash
# etc/agy-acc.env（gitignore）
AGY_NO_PROXY_EXTRA=.example.com
```

`AGY_NO_PROXY` 整体替换默认值（包括 `etc/no-proxy.txt`）；`AGY_NO_PROXY_EXTRA` 追加。
实测结果：`*.example.com` 直连、`api.ipify.org` 与 Google 端点仍走 relay 出口。
注意：`etc/no-proxy.txt` 里的域名会从本机直连，不再走账户的 relay 出口。

### 中继不在 = 槽位没网（2026-12-07 实测）

槽位的出口不是自己的进程，而是 `gacc` 起的那条本地中继：`slot 4 ↔ runtime/acc04/relay.port`。
中继不会随开机回来，而 `ALL_PROXY=socks5://127.0.0.1:21004` 是**启动时写死**的，于是出现：

```
Antigravity 界面能打开 → 登录/对话一直转圈或「无法连接」
Firefox 同账户同样打不开网页（但它至少会报 Unable to connect）
```

这次的直接原因是 `gacc` 的一个 bug：重启后 `relay.pid` 里的 PID（1451）被别的进程线程复用了，
`kill -0` 返回 0，`ensure_relay` 误判「中继在跑」而跳过启动。已修（判据改成
`/proc/<pid>/cmdline` 必须是 `socks-relay.py` + 端口真的在监听）。

现在的行为：

```bash
./bin/gacc 4 --relay          # 只拉中继，不开浏览器；中继在就复用
./bin/agy-acc list            # 出口端口列带 ✅/❌，一眼看出哪个槽位没网
./bin/agy-acc 4 --check       # relay 端口 : 21004 ✅ 在听
```

`agy-acc run` / `login` / `shell` 在启动前都会先调一次 `gacc <acc> --relay`，
把中继拉起来；失败只告警不挡启动（直连或免认证账户本来就没有中继）。

### 槽位串行锁

同一槽位同一时间只允许一个 `agy`：`bin/agy-acc <槽位> ...` 与 `login` 都走 `flock`，排队上限
`AGY_SLOT_LOCK_WAIT`（默认 300 秒），超时直接报错而不是无限等。`AGY_SLOT_LOCK=0` 关闭。

只读查询（`usage` / `models` / `--version`）用短超时 `AGY_SLOT_LOCK_WAIT_META`（默认 5 秒）快速失败，
否则一次长时间委派期间查额度会白等五分钟。判定**只看第一个参数**——提示词里出现 "usage" 这类词
不会误判成只读查询。

默认一个槽位同时只跑 **1** 个 `agy`。要并发，设 `AGY_SLOT_LOCK_PER_SLOT=N`（锁文件变成
`.agy.lock`、`.agy.lock.2` …，第 N 个之后才排队）：

```bash
AGY_SLOT_LOCK_PER_SLOT=3 ./bin/agy-acc 2 -p "..."   # 同一账号最多 3 个并发
```

代价要说清：同一个账号并发 N 个会更快消耗 5 小时/周额度，而且多个 `agy` 共享 backend 时，
后启动会话的 MCP/目录配置可能不生效。真要高并发，正解是**多开槽位（多账号）**，而不是把
单账号的并发拉高。`--check` 会显示当前并发上限。

锁用 `flock -o`（运行命令前关掉锁 fd），因此 `agy` 及其拉起的 MCP/工具子进程不会继承锁 fd；
否则残留的孙进程会让锁永远不释放。并发委派多个槽位互不影响。
