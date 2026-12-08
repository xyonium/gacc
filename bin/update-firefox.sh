#!/usr/bin/env bash
# =============================================================================
#  update-firefox.sh —— 升级便携版 Firefox（不动 profile / 不动系统）
#
#  ./bin/update-firefox.sh --check       只看当前版本 vs 最新版
#  ./bin/update-firefox.sh --dry-run     下载 + 校验 + 解压 + 验版本，但不替换
#  ./bin/update-firefox.sh               真正替换（旧目录留作 firefox.prev 可回滚）
#  ./bin/update-firefox.sh --rollback    回滚到 firefox.prev
#  ./bin/update-firefox.sh --version 161.0 --lang zh-CN
#  ./bin/update-firefox.sh --proxy socks5h://127.0.0.1:21001     # 下载很慢时走代理
#  ./bin/update-firefox.sh --base-url https://你的镜像/mozilla/firefox/releases
#
# 说明：
#  · 这是 Mozilla 官方便携 tarball，不归 apt/snap 管；升级只能整目录替换。
#  · 下载后用 Mozilla 发布的 SHA256SUMS 校验（按相对路径匹配，和 deploy 一致）。
#  · profiles/ 与 runtime/ 完全不受影响；升级只换 firefox/ 目录。
#  · 升级前必须关掉所有正在运行的浏览器实例（同一份二进制被多账户共用）。
# =============================================================================
set -euo pipefail
umask 077

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIR="$ROOT/firefox"
PREV="$ROOT/firefox.prev"
LANG_="${FF_LANG:-zh-CN}"
VERSION=""
DL_PROXY="${GACC_DL_PROXY:-}"
BASE_URL="https://download-installer.cdn.mozilla.net/pub/firefox/releases"
CHECK=0
DRY=0
ROLLBACK=0
AUTO=0
MAKE_SHORTCUT=0

say()  { printf '\n\033[32m==>\033[0m %s\n' "$*"; }
ok()   { printf '    \033[32m✔\033[0m %s\n' "$*"; }
warn() { printf '    \033[33m!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31m✘ %s\033[0m\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check)   CHECK=1; shift ;;
    --dry-run) DRY=1; shift ;;
    --rollback) ROLLBACK=1; shift ;;
    --auto)    AUTO=1; shift ;;
    --make-shortcut) MAKE_SHORTCUT=1; shift ;;
    --version) VERSION="${2:?}"; shift 2 ;;
    --lang)    LANG_="${2:?}"; shift 2 ;;
    --proxy)   DL_PROXY="${2:?}"; shift 2 ;;
    --base-url) BASE_URL="${2:?}"; shift 2 ;;
    -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
    *) die "不认识的参数：$1" ;;
  esac
done

cur_version() {
  local f="$1/application.ini"
  [[ -f "$f" ]] || { printf ''; return; }
  awk -F= '/^Version=/{print $2; exit}' "$f"
}

latest_version() {
  curl -fsS -m 15 https://product-details.mozilla.org/1.0/firefox_versions.json 2>/dev/null |
    tr ',' '\n' | sed -n 's/.*"LATEST_FIREFOX_VERSION": *"\([^"]*\)".*/\1/p' | head -1
}

running() { ps -eo comm= 2>/dev/null | grep -qx 'firefox' || ps -eo comm= 2>/dev/null | grep -qx 'firefox-bin'; }


# 生成「一键升级」入口：Linux .desktop + Windows 桌面 .lnk
make_shortcut() {
  local d="$HOME/.local/share/applications"
  mkdir -p "$d" 2>/dev/null || true
  if cat > "$d/update-firefox.desktop" <<DESK 2>/dev/null
[Desktop Entry]
Type=Application
Name=升级 Firefox
Comment=下载并校验最新便携版 Firefox（会先关闭所有账户）
Exec=$ROOT/bin/update-firefox.sh --auto
Icon=firefox
Terminal=true
Categories=System;
DESK
  then
    ok "Linux 入口：$d/update-firefox.desktop（跑起来会开终端窗口）"
  else
    warn "写不进 $d（权限？），跳过 Linux 入口"
  fi
  if command -v powershell.exe >/dev/null 2>&1; then
    local ps; ps="$(mktemp --suffix=.ps1)"
    printf '\xef\xbb\xbf' > "$ps"
    cat >> "$ps" <<'PSEOF'
$desktop = [Environment]::GetFolderPath('Desktop')
$wsl = Join-Path $env:SystemRoot 'System32\wsl.exe'
$sh = New-Object -ComObject WScript.Shell
$lnk = Join-Path $desktop 'Update Firefox.lnk'
$s = $sh.CreateShortcut($lnk)
$s.TargetPath = $wsl
$s.Arguments = '-d Ubuntu -e __FF_UPDATE__ --auto'
$s.WorkingDirectory = $env:USERPROFILE
$s.IconLocation = "$env:SystemRoot\System32\shell32.dll,238"
$s.Description = 'Download and verify the latest portable Firefox'
$s.Save()
Write-Output ('created: ' + $lnk)
PSEOF
    sed -i "s|__FF_UPDATE__|$ROOT/bin/update-firefox.sh|" "$ps"
    GACC_FORCE_LNK=0 powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(wslpath -w "$ps")" 2>&1 | tr -d '\r' | sed 's/^/    /'
    rm -f "$ps"
  else
    warn "没有 powershell.exe，跳过 Windows 桌面图标"
  fi
}

# 所有写模式（含回滚）先拿同一把锁：原来回滚在锁外，能和升级并发
command -v flock >/dev/null 2>&1 || die "需要 flock（util-linux）"
LOCK="$ROOT/.ff-update.lock"
exec 9>"$LOCK"
flock -n 9 || die "另一个升级/回滚进程正在跑（锁：$LOCK）"

# 上次升级若被 SIGKILL 卡在两次 mv 之间，这里自愈：DIR 缺失/不完整但 PREV 是好的
RECOVERED=0
if [[ ! -f "$DIR/application.ini" && -f "$PREV/application.ini" ]]; then
  if mv -T "$PREV" "$DIR"; then
    RECOVERED=1
    warn "检测到上次升级中断，已从 firefox.prev 恢复"
  else
    warn "DIR 不完整，且从 firefox.prev 恢复失败（$PREV 仍在）"
  fi
fi

# ---------------------------------------------------------------- 回滚
if (( ROLLBACK )); then
  if (( RECOVERED )); then
    ok "已回滚到 $(cur_version "$DIR")"
    exit 0
  fi
  [[ -d "$PREV" ]] || die "没有 $PREV，无版本可回滚"
  running && die "还有浏览器在运行，先全部关掉"
  # $DIR 可能被上次中断的升级留成「不存在」或「只解压了一半」，两种情况都要能回滚
  if [[ -e "$DIR" || -L "$DIR" ]]; then
    mv -T "$DIR" "$DIR.broken.$(date +%s).$$" || die "无法移走当前 $DIR"
  fi
  mv -T "$PREV" "$DIR" || die "回滚失败：$PREV 还在，可手工 mv 回去"
  ok "已回滚到 $(cur_version "$DIR")"
  exit 0
fi

if (( MAKE_SHORTCUT )); then make_shortcut; exit 0; fi

CUR="$(cur_version "$DIR")"
[[ -n "$CUR" ]] || die "$DIR 看起来不是便携版 Firefox 目录（找不到 application.ini）"

if [[ -z "$VERSION" ]]; then
  VERSION="$(latest_version)"
  [[ -n "$VERSION" ]] || die "取不到 Mozilla 最新版本号（网络？），可用 --version 指定"
fi

say "版本"
printf '    当前 : %s\n    目标 : %s\n' "$CUR" "$VERSION"
if [[ "$CUR" == "$VERSION" ]]; then ok "已经是最新，无需升级"; exit 0; fi
(( CHECK )) && { echo; echo "（--check 只看版本，不做任何改动）"; exit 0; }

if running; then
  if (( AUTO )); then
    say "关闭正在运行的浏览器"
    for prof in "$ROOT"/profiles/acc*; do
      [[ -d "$prof" ]] || continue
      n="$(basename "$prof" | sed 's/^acc0*//')"
      "$ROOT/bin/gacc" "$n" --stop 9>&- >/dev/null 2>&1 || true
    done
    sleep 2
    running && die "还有 Firefox 没关掉，请手动关闭后重试"
    ok "已全部关闭（重新打开后会自动恢复标签页）"
  else
    die "还有 Firefox 在运行：先全部关掉（./bin/gacc N --stop），否则目录替换会失败"
  fi
fi

# --auto：挑一个账户把中继拉起来当下载代理（国内直连 Mozilla 常常很慢）。
# 注意不能只扫现有的 relay.port：上面的 --stop 会连同中继一起清理，扫到的都是死端口，
# 结果是「明明有代理却只能直连下载」。
if (( AUTO )) && [[ -z "$DL_PROXY" ]]; then
  for prof in "$ROOT"/profiles/acc*; do
    [[ -f "$prof/proxy.conf" ]] || continue
    spec="$(cat "$prof/proxy.conf" 2>/dev/null || true)"
    [[ "$spec" == *@* ]] || continue          # 只有带凭据的才需要我们起中继
    n="$(basename "$prof" | sed 's/^acc0*//')"
    # 9>&- 必须加：--relay 会用 setsid 拉起常驻中继，它会继承 fd 9 把
    # .ff-update.lock 永久占住，之后 --check/--rollback/部署全部被拒
    "$ROOT/bin/gacc" "$n" --relay 9>&- >/dev/null 2>&1 || continue
    p="$(cat "$ROOT/runtime/acc$(printf '%02d' "$n")/relay.port" 2>/dev/null || true)"
    [[ -n "$p" ]] || continue
    if (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null; then
      exec 3<&- 2>/dev/null || true
      DL_PROXY="socks5h://127.0.0.1:$p"
      ok "下载走本地中继：$DL_PROXY（acc$n）"
      break
    fi
  done
fi

# ---------------------------------------------------------------- 下载 + 校验
URL="${BASE_URL}/${VERSION}/linux-x86_64/${LANG_}/firefox-${VERSION}.tar.xz"
SUMS="${BASE_URL}/${VERSION}/SHA256SUMS"

# 暂存目录必须和 $DIR 同一文件系统，否则 mv 是「复制 + 删除」，中断就半截
TMP="$(mktemp -d "$ROOT/.ff-update.XXXXXX")" || die "建暂存目录失败（$ROOT 可写？）"

# 替换期间被打断就还原。判据用「实际目录状态」而不是标志位：
# 若在第一次 mv 之后、置标志之前收到信号，标志位会漏掉恢复窗口。
restore_ff() {
  local rc=$?
  trap '' EXIT INT TERM
  set +e
  if [[ ! -e "$DIR" && ! -L "$DIR" && -d "$PREV" ]]; then
    mv -T "$PREV" "$DIR" || warn "还原失败：$PREV 仍在，请手工 mv -T '$PREV' '$DIR'"
  fi
  [[ -n "${TMP:-}" && -d "$TMP" ]] && rm -rf "$TMP"
  exit "$rc"
}
trap 'exit 130' INT
trap 'exit 143' TERM
trap restore_ff EXIT

say "下载"
ok "$URL"
[[ -n "$DL_PROXY" ]] && ok "经代理下载：$DL_PROXY"
if [[ -n "$DL_PROXY" ]]; then
  ALL_PROXY="$DL_PROXY" curl -fsSL --retry 3 --retry-delay 2 -o "$TMP/firefox.tar.xz" "$URL" || die "下载失败"
else
  curl -fsSL --retry 3 --retry-delay 2 -o "$TMP/firefox.tar.xz" "$URL" || die "下载失败"
fi
printf '    已下载 %s\n' "$(du -h "$TMP/firefox.tar.xz" | cut -f1)"

say "校验 SHA256"
if [[ -n "$DL_PROXY" ]]; then
  ALL_PROXY="$DL_PROXY" curl -fsS -m 30 -o "$TMP/SHA256SUMS" "$SUMS" || die "取不到 SHA256SUMS"
else
  curl -fsS -m 30 -o "$TMP/SHA256SUMS" "$SUMS" || die "取不到 SHA256SUMS"
fi
REL="linux-x86_64/${LANG_}/firefox-${VERSION}.tar.xz"
# 精确匹配第二列（子串匹配会被别的条目/同前缀文件命中）
WANT="$(awk -v rel="$REL" '$2 == rel {print $1; exit}' "$TMP/SHA256SUMS")"
[[ -n "$WANT" ]] || die "SHA256SUMS 里找不到 $REL"
[[ "$WANT" =~ ^[0-9a-fA-F]{64}$ ]] || die "SHA256SUMS 里的哈希格式异常：$WANT"
GOT="$(sha256sum "$TMP/firefox.tar.xz" | cut -d' ' -f1)"
[[ "$GOT" == "$WANT" ]] || die "SHA256 不匹配！期望 $WANT，实际 $GOT"
ok "匹配（${GOT:0:16}…）"

say "解压并验证版本"
bad="$(tar -tvf "$TMP/firefox.tar.xz" 2>/dev/null | awk '{t=substr($0,1,1); if (t!="d" && t!="-" && t!="l") { print "不允许的成员类型：" t " " $0; exit }}')" \
  || die "读取压缩包目录失败（文件损坏？）"
[[ -z "$bad" ]] || die "压缩包安全预检失败：$bad"
bad="$(tar -tf "$TMP/firefox.tar.xz" 2>/dev/null | awk '{p=$0; sub(/^\.\//,"",p); if (p ~ /^\// || p ~ /(^|\/)\.\.($|\/)/) { print "危险路径：" p; exit }}')" \
  || die "读取压缩包成员失败"
[[ -z "$bad" ]] || die "压缩包安全预检失败：$bad"

mkdir -p "$TMP/x"
tar --no-same-owner --no-same-permissions -xf "$TMP/firefox.tar.xz" -C "$TMP/x"
[[ -f "$TMP/x/firefox/firefox" && ! -L "$TMP/x/firefox/firefox" ]] \
  || die "解压后 firefox 缺失或不是普通文件"
[[ -x "$TMP/x/firefox/firefox" ]] || die "解压后 firefox 不可执行"
NEWVER="$(cur_version "$TMP/x/firefox")"
[[ "$NEWVER" == "$VERSION" ]] || die "解压出来的版本是 $NEWVER，与目标 $VERSION 不符"
ok "新目录版本 $NEWVER"

if (( DRY )); then
  say "dry-run 结束（下载/校验/解压都通过，未替换）"
  exit 0
fi

# ---------------------------------------------------------------- 替换
say "替换目录"
# 下载/解压这段时间里可能有人刚开浏览器：替换前再查一次，旧目录绝不动
if running; then
  die "下载期间又有浏览器启动了，先全部关掉再重试（旧目录未改动）"
fi
[[ -d "$PREV" ]] && rm -rf "$PREV"
mv -T "$DIR" "$PREV" || die "移走旧目录失败（旧目录还在，未替换）"
mv -T "$TMP/x/firefox" "$DIR" || die "替换失败（退出时会把旧目录移回）"
trap - EXIT INT TERM
rm -rf "$TMP"; TMP=""
ok "已升级：$CUR → $(cur_version "$DIR")"
echo "    旧版本保留在 $(basename "$PREV")/，可 --rollback 回滚"
echo "    下一步：./bin/gacc <n> 启动（profile 与登录态不受影响）"
echo "    注意：UA 会变成新的版本号，这是正常用户的行为；不要只升一部分账户"
