# gacc

**一个账户 = 一个浏览器 profile = 一套稳定的指纹特征。**

在 WSL2 / Linux 上把多个账号的登录环境彻底分开：cookie、存储、缓存、代理各自独立，
每个账号还有自己的时区、语言、CPU 核数、DPR 和字体列表。

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/platform-WSL2%20%7C%20Linux-lightgrey)]()
[![Shell](https://img.shields.io/badge/shell-bash%204%2B-4EAA25)]()

```
$ ./bin/gacc list
账户 代理                     核心  时区               语言
01    direct                     8       America/Denver       en-US
02    socks5://127.0.0.1:1082    8       America/Los_Angeles  en-US
03    direct                     4       America/Phoenix      en-US
```

---

## 快速开始

```bash
git clone https://github.com/xyonium/gacc && cd gacc

bash deploy-gacc.sh                  # 装到 ./gacc-install，默认 3 个账户
cd gacc-install && ./bin/gacc 1      # 启动第 1 个账户
```

`deploy-gacc.sh` 会下载便携版 Firefox、校验 SHA256、补缺失的 `.so`（不需要 root）、
写配置、建账户，最后跑一次渲染自检。**不碰系统里已有的 Firefox。**

校验是**默认拒绝**的：拿不到 Mozilla 的 `SHA256SUMS`、或哈希对不上，就不装。
镜像站没提供 sums 时有两条不降级的路：`--sha256 <64位hex>`（你手上有官方哈希）或
`--sums-url <官方 SHA256SUMS 地址>`；都没有才用 `--allow-unverified` 显式降级
（**哈希不匹配时它也不放行**）。解压在目标目录内的暂存目录里完成、校验成员路径后才替换，
失败会保留原目录；同一时间只允许一个部署进程（`flock`）。

**前置条件**：`bash 4+`、`curl`、`tar`、`awk`、`sed`；Debian/Ubuntu 系还要 `dpkg`
（用来解包缺失的 `.so`，不需要 root）。WSL2 需要 WSLg（`DISPLAY` 非空）才有窗口，纯 SSH 环境只能装、不能用。
另推荐 `sudo apt install xclip`：实例已在运行时，`gacc` 会把链接放进剪贴板（可选，不装也能用）。

已经有装好的一份？直接：

```bash
./bin/gacc 1                        # 启动账户 1（编号=序号，对应 profiles/acc01）
./bin/gacc 2 --proxy socks5://127.0.0.1:1082
./bin/gacc list                     # 账户 / 代理 / 人设
./bin/gacc 1 --fp                   # 看这一号的指纹人设
./bin/gacc 1 --doctor               # 体检
./bin/gacc 1 --stop
```

### 可选：给 agy 配 MCP

`agy` 的 MCP 配置跟着 `$HOME` 走，所以每个槽位要各自一份。gacc 用「模板 + 一条命令」解决：

```bash
./bin/agy-acc mcp init                     # 复制 etc/agy-mcp.example.json → etc/agy-mcp.json
cp etc/agy-mcp.env.example etc/agy-mcp.env # 填 MCP 地址与 token（已 gitignore）
chmod 600 etc/agy-mcp.env
./bin/agy-acc mcp sync all                 # 渲染进每个槽位
./bin/agy-acc mcp status                   # 全是「已同步」即为成功
```

不想用 MCP 也没关系：不跑 `mcp init` 就行（或 `rm etc/agy-mcp.json`、或 `export AGY_MCP_SYNC=0`），
`agy` 会用它自己已有的配置。缺变量时命令会直接列出缺哪些键、下一步该跑什么。
细节见 [`docs/antigravity.md`](docs/antigravity.md#mcp模板化换槽位自动生成)。

> 槽位的出口是 `gacc` 那条本地中继（`slot 4 ↔ runtime/acc04/relay.port`）。中继不随开机回来，
> 所以 `agy-acc run/login/shell` 启动前会先把它拉起来；`./bin/agy-acc list` 的端口列带 ✅/❌，
> 一眼能看出哪个槽位现在没网。

## 它是什么 / 不是什么

| 能做到 | 怎么做到 |
|---|---|
| 账号之间互相看不见 | 一个账号一个 profile 目录 + 独立进程，cookie/storage/cache 物理隔离 |
| 每个账号的网络出口不同 | 每个 profile 一份 `proxy.conf`，Firefox 原生 per-profile 代理 |
| 每个账号的指纹特征不同 | 时区、Accept-Language、`hardwareConcurrency`、`devicePixelRatio`、可见字体子集 |
| 一键启动 | `./bin/gacc N`，或生成开始菜单 / 桌面快捷方式 |

| 做不到 | 原因 |
|---|---|
| 隐藏出口 IP | 只提供 per-profile 代理配置，IP 得你自己给 |
| 改 Canvas / WebGL / GPU / TLS 指纹 | 同一个二进制、同一台机器，prefs 动不了这些 |
| 让同一台机器在对方眼里变成"不同的人" | 对方还有非浏览器信号：恢复手机号、验证设备、登录节奏、行为模式 |
| 伪造硬件 | 本工具只做真实值的差异化，不做伪装 |

**一句话**：它保证「账号之间不互相泄漏」，并降低低层信号的一致性，但它不是隐身工具。

## 设计要点

### 为什么用 profile，不用 Multi-Account Containers

- 官方 MAC **没有** per-container 代理，`network.proxy.*` 是全浏览器全局的；
- 容器共享进程、prefs 和代理，profile 是全套独立，隔离强度更高。

MAC 仍然会被装上（企业策略强制 + 预置 G1–G4），但只作为「一个窗口开多账号」的便利功能。

### 为什么不用 `privacy.resistFingerprinting`

RFP 会把**所有**账户抹成同一组值（时区强制 UTC、语言强制 en-US、窗口取整）。
对「账户之间要有差异」这件事是负收益，还会破坏美西时区设定。已显式设为 `false`。

### 为什么人设取主流值

4/8/12 核、DPR 1/1.25，而不是 16 核 + DPR 2。
稀有组合会缩小你的匿名集，反而更好被认出来——**看起来普通比看起来独特更重要**。

### 人设是稳定的

`persona.conf` 首次生成后固化，`user.js` 每次启动按它重新渲染。
只有显式 `--new-fp` 才会重掷。**指纹稳定性比多样性更重要**：同一账号今天一套明天一套，本身就是异常。

### 给单个账户配代理（最简）

```bash
./bin/gacc 2 --set-proxy 'socks5://user:pass@server:port'
./bin/gacc 2 --set-proxy direct        # 取消代理，回到直连
./bin/gacc 2 --doctor                  # 验证：显示掩码 + 连通性 + 出口时区
```

`--set-proxy` 只写配置并渲染 `user.js`，**不会启动浏览器**，下次 `./bin/gacc 2` 时生效。
支持 `socks5://`、`socks4://`、`http://`、`https://`、`direct`；用户名密码可选。

带认证的 SOCKS5：Firefox 原生不支持用户名/密码，`gacc` 会在本机起一条免认证中继
（`Firefox → 127.0.0.1:210NN → 中继 → 你的 SOCKS5`），随浏览器启动、随 `--stop` 结束。
只想拉中继、不开浏览器：

```bash
./bin/gacc 4 --relay    # ✔ acc04 中继就绪：127.0.0.1:21004 → socks5://…@…
```

> 密码别写在命令行（会进 `~/.bash_history` 和 `ps`）。用 `assign-proxies.sh` 的环境变量方式，
> 或事后清 history。写进 `proxy.conf` / `user.js` 的密码文件权限是 `600`。

### 给每个账户批量绑定固定代理

一个账户长期固定一个出口，是这套方案里**唯一真正影响风控**的配置（比指纹重要得多）。

```bash
# 环境变量方式：host + 端口范围 + 可选账号密码
GACC_PX_HOST=1.2.3.4 GACC_PX_PORTS=1080-1089 \
GACC_PX_USER=alice GACC_PX_PASS=secret \
./bin/assign-proxies.sh --accounts 1-5

# 先看分配方案（不写文件）
./bin/assign-proxies.sh --accounts 1-5 --host 1.2.3.4 --ports 1080-1089 --dry-run

# 分配 + 逐个测连通性 + 检测出口是否在轮换
./bin/assign-proxies.sh --accounts 1-5 --check

# 分配 + 按出口 IP 把时区也对齐
./bin/assign-proxies.sh --accounts 1-5 --sync-tz
```

分配规则是 round-robin：账户号 `i` 取第 `(i-1) % 端口数` 个端口。
凭据写进 `profiles/accNN/proxy.conf`（权限 `600`）。Firefox 没有 SOCKS5 用户名/密码支持，
所以带凭据时由 `gacc` 起一条 loopback 中继，浏览器只连中继
（`Firefox → 127.0.0.1:210NN → 中继 → 你的 SOCKS5`）。

`--check` 默认对每个代理采样 6 次（间隔 1 秒，可用 `GACC_PX_SAMPLES` / `GACC_PX_INTERVAL` 调整）：
连不通直接标红；**同一代理返回多个不同 IP 会告警"出口在轮换"**——这正是最容易被 Google
判为账号异常的配置。

> 盲区：默认采样窗口只有几秒，只能发现"按连接随机"的轮换；**分钟级/会话级的切换测不到**。
> 想覆盖就把 `GACC_PX_INTERVAL` 调大（例如 60，采样 10 次 = 10 分钟）。最可靠的做法仍是
> 直接看代理客户端的分组策略是不是 load-balance / url-test。

**密码别写在命令行**：`--pass secret` 会进 `~/.bash_history`，也会出现在 `ps` 里。
用环境变量（`GACC_PX_PASS=... ./bin/assign-proxies.sh`）或者事后清 history。
`--check` 内部用 `ALL_PROXY` 环境变量传代理，密码不会出现在 curl 的命令行参数里。

### 快捷方式只做桌面（开始菜单为什么没有）

WSLg 的「开始菜单」只收录 `/usr/share/applications` 里的**系统级**条目，用户级
`~/.local/share/applications/` 不会出现在里面（用 `--system` 装到系统目录才行，需要 sudo）。
桌面上的 `.lnk` 由脚本末尾的 PowerShell 段生成，不受这个限制——所以默认只保证桌面图标可用。

### 快捷方式不会被重复生成

你可以把自己生成的 `gacc-accNN.desktop` 改名（比如 `工作.desktop`）方便记忆，再跑安装脚本
**不会**又冒出一个同账户的图标。

判据：目标目录里已存在**调用 `gacc <同一个账户号>`** 的 `.desktop` 就跳过（`--force` 强制重建）。
只改文件名 / `Name` / `Comment` 都不影响识别；`gacc 01` 这种前导零也认。
不调用 `gacc` 的程序（哪怕 Comment 里正好有数字）不会被误判——这一点很重要，否则
`--as-default` 有可能把别的程序设成默认浏览器。

Windows 的 `.lnk` 同理：按 `Arguments` 里的 `-e <path>/gacc <N>` 判重，`--force` 也生效。

### 一键升级：Firefox + Antigravity GUI + agy CLI

gacc 管着三套各自独立的运行时，都不归 apt/snap 管。用**一个脚本、一个桌面图标**
「Update gacc」统一升级：

```bash
./bin/update-gacc.sh --check          # 三套组件的当前版本 vs 最新（只看，不改）
./bin/update-gacc.sh --dry-run        # 下载+校验+解压+验版本，不替换
./bin/update-gacc.sh --auto           # 一键升级全部：先关 Firefox / Antigravity 槽位
./bin/update-gacc.sh --only gui,agy   # 只升指定组件（ff / gui / agy，逗号分隔）
./bin/update-gacc.sh --rollback       # 回滚到上一版（有 .prev 的组件）
./bin/update-gacc.sh --proxy socks5h://127.0.0.1:21001   # 下载慢时走代理
./bin/update-gacc.sh --make-shortcut  # 生成桌面「Update gacc」统一升级图标
```

桌面上的「Update gacc」图标就是跑 `--auto`。`--make-shortcut` 会覆盖旧的
`Update Firefox.lnk` / `update-firefox.desktop`（后者会被删掉，只留统一入口）。
`./bin/update-firefox.sh` 仍然保留，专管 Firefox；`--make-shortcut` 已转调统一入口。

| 组件 | 位置 | 最新版来源 | 校验 | 回滚点 |
|---|---|---|---|---|
| Firefox 便携版 | `firefox/` | Mozilla `firefox_versions.json` | 官方 `SHA256SUMS` | `firefox.prev/` |
| Antigravity GUI | `~/opt/antigravity/Antigravity-x64` | 官网下载页解析出的 tarball | GCS 元数据的 size + CRC32C | `Antigravity-x64.prev/` |
| agy CLI | `~/.local/bin/agy` | 官方自动更新 manifest | manifest 里的 SHA512 | `~/.local/bin/agy.prev` |

Firefox 部分直接委托 `./bin/update-firefox.sh`（Mozilla 官方便携 tarball，
`apt / snap` 管不到；Ubuntu 22.04 的 `apt install firefox` 只是 snap 转换包）。
升级只替换 `firefox/` 目录，`profiles/` 与登录态完全不受影响。

`--auto` 会先关掉所有浏览器（标签页有会话恢复）和 Antigravity 槽位，再挑一个
正在监听的中继做下载代理，然后走完整流程；下载期间又有人启动程序会拒绝替换。
GUI 的 `chrome-sandbox` 需要 `root:root 4755`，升级时会把旧目录里那份保留进新目录
（官方 tarball 里是不带 setuid 的普通文件），所以一般不需要再 sudo；若新版 helper
内容有变化，脚本会提示 `sudo chown root:root` + `chmod 4755` 换新的。

**agy 写盘 bug 与自更新**：agy 1.5.26 修了「磁盘满时写 `transcript*.jsonl` 失败留下
截断 JSON 碎片、污染后续记录和 `/fork`」的问题，1.5.31 又降了磁盘写放大；
当前最新是 1.5.32（2026-12-16 发布）。`agy-acc` 现在默认给槽位带上
`AGY_CLI_DISABLE_AUTO_UPDATE=true`：因为多个槽位共用同一个 `agy` 二进制，
让它自己后台换文件会绕过统一的版本管理和回滚点。升级统一走 `update-gacc.sh`；
要恢复 agy 自更新，显式设 `AGY_CLI_DISABLE_AUTO_UPDATE=false`（agy 只认字面量
`true` 才禁用，设成 `1`/`TRUE` 实测无效，脚本里已归一到 `true`）。

**为什么 Firefox 默认关掉自动更新**：`user.js` 里 `app.update.auto/enabled=false`。
因为所有账户共用一份 `firefox/`，任何一个 profile 触发自更新都会在别的实例运行时
替换二进制；而且升级会改变 UA，属于"该由你决定何时变"的事情。

### 权限模型（哪些要 sudo）

| 步骤 | 要不要 root | 说明 |
|---|---|---|
| `bash deploy-gacc.sh` | **不要** | Firefox 走官方便携包；缺共享库时用 `apt-get download` + `dpkg -x` 解到 `libs/`，不动系统 |
| 桌面 / 开始菜单项 | **不要** | 写到 `~/.local/share/applications/` |
| 装 `xclip`（可选） | 要 | deploy 结束时会**问一句**，答 y 就当场 `sudo apt install`，密码提示出现在这一步 |
| `./bin/install-antigravity.sh` | 依赖/沙箱那两步要 | 先 `dpkg -s` 查缺哪些包，只装缺的；不缺就完全不调 sudo。**不要 `sudo ./脚本`**，否则 `HOME=/root` 会装错地方 |
| `./bin/agsw` | 不要 | 只设置 `XDG_*` 后启动 |

开关：`deploy-gacc.sh --with-xclip`（不问直接装）/ `--no-xclip`（不问也不装）；
`install-antigravity.sh --check` 只看依赖齐不齐，不下载、不动系统。

## 命令参考

| 命令 | 作用 |
|---|---|
| `./bin/gacc <N>` | 启动账户 N |
| `./bin/gacc <N> --proxy <url>` | 设置并启动（`socks5://` `socks4://` `http://` `direct`） |
| `./bin/gacc <N> --direct` | 改回直连 |
| `./bin/gacc <N> --fp` | 显示该账户的指纹人设 |
| `./bin/gacc <N> --new-fp` | 重掷人设（下次启动生效） |
| `./bin/gacc <N> --fonts` / `--no-fonts` | 开启 / 关闭字体子集 |
| `./bin/gacc <N> --doctor` | 体检：代理、人设、沙箱、登录态 |
| `./bin/gacc <N> --stop` | 关闭该账户 |
| `./bin/gacc list` | 列出所有账户 |
| `./bin/gen-fonts.sh <N> --show` | 重新生成字体子集并打印可见家族 |
| `./bin/install-shortcuts.sh --accounts "1 2 3" --with-fonts` | 生成开始菜单 + 桌面快捷方式 |
| `./bin/update-gacc.sh --check` | 查看 Firefox / Antigravity GUI / agy CLI 三套版本 |
| `./bin/update-gacc.sh --auto` | 一键升级三套组件（先关闭运行中的程序） |

## 每账户的策略

### 代理

一行 `profiles/accNN/proxy.conf`。`--proxy` 写文件后下次启动生效（每次启动重新渲染 `user.js`）。

**有些域名不走代理**：写在 `etc/no-proxy.txt`（一行一个，仓库内文件，`git pull` 会同步给
其他人；裸域和 `.子域` 都写才能覆盖 apex + 子域）。它同时作用于：

- Firefox 每个带代理 profile 的 `network.proxy.no_proxies_on`（下次启动生效）；
- `agy-acc` 槽位环境的 `NO_PROXY` / `no_proxy`（见 [`docs/antigravity.md`](docs/antigravity.md)）。

注意：列在这里的域名会从本机直连，不再走该账户的代理出口，多个账户会共享这个本地出口。
私有/内网域名不要写进这个公开文件，仍然放 `etc/agy-acc.env` 的 `AGY_NO_PROXY_EXTRA`。

> **WSL2 注意**：WSL 里的 `127.0.0.1` 不是 Windows 的 `127.0.0.1`。Windows 上的代理要么监听
> `0.0.0.0` 后用网关 IP（`ip route | awk '/default/{print $3}'`），要么在 `.wslconfig` 里开
> `networkingMode=mirrored`。

### 字体子集

```bash
./bin/gacc 3 --fonts
```

`FONTCONFIG_FILE` 指向本账户的 `fonts.conf`，只暴露一个精选子集：

- 基础字体强制包含（DejaVu 三族 + Noto CJK + emoji），保证不缺字；
- 其余从「普通桌面常见字体」白名单里取，候选池按序号分成 4 组，账户只从自己那组取 6~9 个；
- 与其它账户比对签名，避免碰撞。

实测：同一段 JS 在系统配置下量出 `200 / 345.17 / 409.5` 三个宽度，在子集配置下**全部塌成 350**
——确认浏览器真的只看得见子集。四个账户两两相差 6~11 个家族，CJK 始终完整。

### 加账户：改个数字就行

**不需要手动初始化**。第一次执行 `./bin/gacc N`（或第一次点那个改了数字的快捷方式）时，会自动生成：

```
profiles/accNN/  proxy.conf      ← 默认 direct
                 persona.conf    ← 随机分配一套美西人设（避开已用的时区）
                 user.js         ← 每次启动按上面两个文件渲染
runtime/accNN/   home/ config/ cache/ data/ run/   ← 这个账户独立的 HOME 和缓存
```

Firefox 自己再补 `prefs.js`、`cookies.sqlite`、`places.sqlite` 等。
字体子集是**按需**的：只有加 `--fonts` 才生成 `fonts.conf`，不加就用系统全部字体。

所以「4 号」不存在时，`./bin/gacc 4` 就等于「创建并启动 4 号」；快捷方式里的
`Exec=... gacc 1 %u` 改成 `gacc 4` 也一样，点一下就把 4 号建好并打开。

### 桌面 / 开始菜单入口

```bash
./bin/install-shortcuts.sh --accounts "1 2 3 4" --with-fonts
```

生成两套：

1. `~/.local/share/applications/gacc-accNN.desktop` → **WSLg 自动收进 Windows 开始菜单**；
2. Windows 桌面 `.lnk` → `wsl.exe -d <发行版> -e <gacc> <N>`，最小化启动。

### 让第三方应用的登录弹窗进指定账户

跑在 WSL / Linux 里的应用（例如 Google Antigravity）调用「系统默认浏览器」时，可以把它固定到某个账户：

```bash
./bin/install-shortcuts.sh --accounts 1 --as-default 1
xdg-settings get default-web-browser    # 应为 gacc-acc01.desktop
```

Windows 上的程序不受影响（它调的是 Windows 默认浏览器）。
完整流程（含多账号槽位 `bin/agsw`）见 [docs/antigravity.md](docs/antigravity.md)。

### 默认不伪造硬件相关维度

DPR、CPU 核数、字体集默认**都不改**：真实机器只有一台，伪造这几项会把匿名集缩小而不是扩大
（详见 [docs/AUDIT-summary.md](docs/AUDIT-summary.md)）。需要时显式开启：

```bash
echo 'force_dpr=1'   >> profiles/acc02/persona.conf   # 恢复强制 DPR
echo 'force_cores=1' >> profiles/acc02/persona.conf   # 恢复强制核数
echo 'fonts=on'      >> profiles/acc02/persona.conf   # 恢复字体子集
```

## 沙箱与那条黄条

Firefox 的内容沙箱要写 `/proc/self/uid_map`。某些环境（容器、或把终端套进别的文件沙箱里）
会拒绝这个写入，结果是内容进程 SIGSEGV、页面全白。`gacc` 每次启动探测：

- 探测通过 → 保持沙箱开启，**不会有黄条**（实测内容进程全部存活、零崩溃）；
- 探测失败 → 自动关闭沙箱，页面正常但地址栏下常驻一条
  「The security sandbox is disabled」。

这条**压不掉**：`security.sandbox.warn=false` 实测无效，`security.sandbox.content.level` 取 1/2/3
也全部崩溃（不存在"降级可用"的中间态）。它只影响你本机的安全——**对方看不到**。

## 排障

| 症状 | 原因 | 处理 |
|---|---|---|
| 窗口起来但全白 | 内容沙箱把进程打崩 | 看 `profiles/accNN/firefox.log` 有无 `uid_map: EACCES` / `signal 11` |
| 启动几秒后消失，profile 里只有 3–4 个文件 | `$HOME` 不可写，Firefox 卡在早期初始化 | `gacc` 已把 `HOME`/`XDG_*` 重定向到 `runtime/` |
| `already running` / 抢锁 | 同一 profile 开了两个实例 | `./bin/gacc N --stop` 再启 |
| 关终端浏览器就没了 | 进程跟着会话被杀 | 已用 `setsid --fork` 双重脱离 |
| 中文显示成方块 | 缺 CJK 字体 | `sudo apt install fonts-noto-cjk` |
| `.lnk` 双击没反应 | gacc 路径搬家了 | 重跑 `install-shortcuts.sh` |
| PowerShell 脚本报乱码/语法错 | PS 5.1 需要 UTF-8 BOM | 仓库里的 `gacc.ps1` 已带 BOM |

## 目录结构

```
gacc/
├── bin/gacc                  启动器
├── bin/gen-fonts.sh          字体子集生成
├── bin/install-shortcuts.sh  开始菜单 / 桌面快捷方式
├── bin/update-gacc.sh        一键升级 Firefox + Antigravity GUI + agy CLI
├── bin/update-firefox.sh     便携版 Firefox 升级器（被 update-gacc.sh 调用）
├── etc/user.js.tmpl          prefs 模板（@PROXY@ / @PERSONA@ / @SANDBOX@）
├── etc/user.js.tmpl          指纹 + 隐私 prefs 模板（不用企业策略）
├── deploy-gacc.sh            一键部署
├── windows/gacc.ps1          Windows 原生版（逻辑同源，未在 Windows 上实测）
├── docs/                     设计与两轮审计记录
└── profiles/accNN/           账户数据（首次启动自动创建，绝不入库）
```

## 卸载

```bash
for n in 1 2 3 4; do ./bin/gacc $n --stop; done      # 先关掉所有账户
rm -f ~/.local/share/applications/gacc-acc*.desktop   # 开始菜单项
```

Windows 桌面上的 `Firefox 账户 NN.lnk` 直接删。最后删掉整个安装目录即可。
`profiles/` 里是真实登录态，只清某个账户用 `rm -rf profiles/accNN`。

## 安全

- `profiles/` 里是真实登录态。`.gitignore` 已排除 `profiles/`、`runtime/`、`firefox/`、
  `libs/`、`download/`，并显式列出 `cookies.sqlite` / `logins.json` / `key4.db`。
- 提交前自查：`git status --ignored` 不应出现任何 `profiles/` 内容。
- 本工具不联网、不上报、无遥测。Firefox 的遥测与 Mozilla 账号同步由 `user.js` 关闭。
- **刻意不用 `policies.json`**：企业策略会让 Firefox 在搜索 URL 里加 `channel=entpr`，
  等于主动暴露「受管控的浏览器」。关遥测/锁更新全部用普通 prefs 实现。
- `deploy-gacc.sh` 会校验 Mozilla 官方 `SHA256SUMS`；哈希不符直接中止。

## 已验证 / 未验证

**已验证（Linux + WSLg 实测）**：便携 Firefox 启动与渲染、多实例并存、四维人设生效、
字体子集生效、per-profile 代理生效、企业策略装 MAC、会话恢复、沙箱探测与自动降级、
快捷方式生成、`deploy-gacc.sh` 全流程 + SHA256 校验、`windows/gacc.ps1` 语法解析。

**未验证**：`windows/gacc.ps1` 的运行时行为（没有 Windows 环境实测）；
更大字体池下的子集差异幅度。

## FAQ

**启动后页面全白？**
内容沙箱被环境挡住了，见上面「沙箱与那条黄条」。检查 `profiles/accNN/firefox.log`
里有没有 `uid_map: EACCES`。

**提示缺 `libasound.so.2` 之类？**
`sudo apt install libdbus-glib-1-2 libasound2 libstartup-notification0`，
或者交给 `deploy-gacc.sh` 自己补（不需要 root）。

**怎么确认代理真的生效？**
`./bin/gacc N --doctor` 会打印该 profile 的代理并探测连通性；窗口里访问
`https://www.gstatic.com/generate_204` 返回 204 也说明通了。

**`./bin/gacc list` 里看不到刚加的号？**
账户目录在**首次启动**时才创建，先跑一次 `./bin/gacc N`。

**能不能同时开两个同号？**
不行，同一个 profile 只能有一个实例，先 `--stop` 再启动。

**能不能用 `apt` / `snap` 装的 Firefox，而不是随包下载的便携版？**
可以：`GACC_FIREFOX=/snap/bin/firefox ./bin/gacc 1`。
注意 Ubuntu 22.04 的 `firefox` 包是 snap 转接包，snap 会**自动更新**，而每次更新都会改变
UA / TLS / 渲染指纹——这套工具的价值在于指纹长期稳定，所以用 snap 的话请先
`sudo snap refresh --hold firefox`。snap 版要放系统级策略则用 `/etc/firefox/policies/`
（要 root），便携版是直接放在安装目录里。

**实例已经在跑，再让它打开一个链接会怎样？**
Firefox 不会把 URL 交给已运行的实例（实测各种启动方式都不行）。`gacc` 这时不会启动第二个实例
（那只会抢 profile 锁），而是提示你：要么先 `--stop` 再打开，要么装 `xclip` 后从剪贴板粘贴。

**换了字体包之后要做什么？**
重跑 `./bin/gen-fonts.sh N`，子集按新的字体池重建。

## 用途与边界

这是一个**本地浏览器配置工具**，不含任何绕过平台风控、批量注册或自动化登录的功能。
它做的事是「让几个浏览器实例互不共享 cookie、各自有稳定且不同的时区/语言/字体特征」。

- 多账户本身是否被允许，取决于你用的服务条款，请自行判断并遵守；
- 它不隐藏 IP、不伪造硬件，能力边界见上表；
- 作者不对使用方式负责。

## License

[MIT](LICENSE)
