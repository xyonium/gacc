#!/usr/bin/env bash
# ==============================================================================
#  deploy-gacc.sh —— 一键部署「一个 Google 账户 = 一个 Firefox profile + 独立代理」
#
#  面向：WSL2 / 容器 / 没有 root 的 Linux 环境（不需要 apt install，不动系统）
#
#  用法：
#     bash deploy-gacc.sh                          # 装到 ./gaccounts，1 个账户 + 快捷方式
#     bash deploy-gacc.sh --dir ~/gacc --accounts 5 --base-port 1081
#     bash deploy-gacc.sh --proxy-mode direct      # 全部直连（没有代理时用这个）
#     bash deploy-gacc.sh --force                  # 重新下载 Firefox
#     bash deploy-gacc.sh --sha256 <64位hex>        # 镜像没有 SHA256SUMS，但你手上有官方哈希
#     bash deploy-gacc.sh --sums-url <官方 SHA256SUMS 地址>   # 镜像没有 sums，用官方的校验它
#     bash deploy-gacc.sh --allow-unverified        # 完全跳过校验（最后手段，不建议）
#
#  做完之后：
#     cd gaccounts && ./bin/gacc 1
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIR="$SCRIPT_DIR/gaccounts"
ACCOUNTS=1
BASE_PORT=1081
PROXY_MODE="auto"          # auto | direct | socks5 | http
LANG_CODE="zh-CN"
FF_URL="${FF_URL:-}"
FORCE=0
ALLOW_UNVERIFIED=0
EXPECT_SHA256=""          # --sha256：直接给可信哈希（不降级）
SUMS_URL=""                # --sums-url：另取一份 SHA256SUMS
SKIP_SMOKE=0
NO_SHORTCUTS=0
ASK_XCLIP=0
SKIP_XCLIP=0

c_ok=$'\033[32m'; c_warn=$'\033[33m'; c_err=$'\033[31m'; c_dim=$'\033[2m'; c_off=$'\033[0m'
step()  { printf '\n%s==>%s %s\n' "$c_ok" "$c_off" "$*"; }
ok()    { printf '    %s✔%s %s\n' "$c_ok" "$c_off" "$*"; }
warn()  { printf '    %s!%s %s\n' "$c_warn" "$c_off" "$*"; }
note()  { printf '    %s%s%s\n' "$c_dim" "$*" "$c_off"; }
die()   { printf '\n%s✘ %s%s\n' "$c_err" "$*" "$c_off" >&2; exit 1; }

usage() { sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dir)          DIR="${2:?--dir 后面要跟路径}"; shift 2 ;;
    --accounts)     ACCOUNTS="${2:?}"; shift 2 ;;
    --base-port)    BASE_PORT="${2:?}"; shift 2 ;;
    --proxy-mode)   PROXY_MODE="${2:?}"; shift 2 ;;
    --lang)         LANG_CODE="${2:?}"; shift 2 ;;
    --ff-url)       FF_URL="${2:?}"; shift 2 ;;
    --no-smoke)     SKIP_SMOKE=1; shift ;;
    --no-shortcuts) NO_SHORTCUTS=1; shift ;;
    --with-xclip)   ASK_XCLIP=1; shift ;;
    --no-xclip)     SKIP_XCLIP=1; shift ;;
    --force)        FORCE=1; shift ;;
    --allow-unverified) ALLOW_UNVERIFIED=1; shift ;;
    --sha256)       EXPECT_SHA256="${2:?--sha256 后面要跟 64 位十六进制}"; shift 2 ;;
    --sums-url)     SUMS_URL="${2:?--sums-url 后面要跟地址}"; shift 2 ;;
    -h|--help)      usage ;;
    *) die "不认识的参数：$1（--help 看用法）" ;;
  esac
done

[[ "$ACCOUNTS" =~ ^[0-9]+$ ]] && (( ACCOUNTS >= 1 )) || die "--accounts 要是正整数"
[[ "$BASE_PORT" =~ ^[0-9]+$ ]] || die "--base-port 要是数字"
case "$PROXY_MODE" in auto|direct|socks5|http) ;; *) die "--proxy-mode 只能是 auto/direct/socks5/http" ;; esac

mkdir -p "$DIR"
DIR="$(cd "$DIR" && pwd)"
printf '%s\n' "部署目标：$DIR"

# 两个部署同时跑会互相搬走 firefox/、覆盖 .part 和 SHA256SUMS
command -v flock >/dev/null 2>&1 || die "需要 flock（util-linux）"
# 和 update-firefox.sh 用同一把锁：两者都会替换 firefox/，不能只互斥同类进程
exec 8>"$DIR/.ff-update.lock"
flock -n 8 || die "另一个部署或升级进程正在操作 $DIR（锁：$DIR/.ff-update.lock）"

# ---------------------------------------------------------------- 1. 预检
step "环境预检"

for t in curl tar xz awk sed find dpkg grep mktemp sha256sum realpath; do
  command -v "$t" >/dev/null 2>&1 || die "缺少命令 $t"
done
ok "基础命令齐全"

if [[ -n "${DISPLAY:-}" ]]; then
  ok "DISPLAY=$DISPLAY（WSLg / X11 可用）"
else
  warn "没有 DISPLAY，浏览器窗口起不来（只装配置？给 --no-smoke 可跳过自检）"
fi

if command -v apt-get >/dev/null 2>&1; then
  HAVE_APT=1; ok "apt-get 可用（用来补 .so，不需要 root）"
else
  HAVE_APT=0; warn "没有 apt-get：缺库时需要你手动装（见下文提示）"
fi

# 有没有 user namespace —— 决定 Firefox 自带沙箱能不能开
USERNS=1
if ! unshare --user --map-root-user true >/dev/null 2>&1; then USERNS=0; fi
if [[ -r /proc/sys/kernel/unprivileged_userns_clone ]] &&
   [[ "$(cat /proc/sys/kernel/unprivileged_userns_clone)" == "0" ]]; then USERNS=0; fi
if (( USERNS )); then
  ok "unprivileged user namespace 可用 → Firefox 沙箱保持开启"
else
  warn "user namespace 被禁（容器/沙箱环境常见）→ 启动时会自动关闭 Firefox 内容沙箱"
  note "代价：网页内容失去进程级隔离，且地址栏下会出现黄条。你自己的终端里通常不会走到这一步。"
fi

free_kb=$(df -Pk "$DIR" | awk 'NR==2{print $4}')
(( free_kb > 1200000 )) || warn "剩余空间 $((free_kb/1024))MB，建议留 1.5GB 以上"

# ---------------------------------------------------------------- 2. Firefox
step "准备便携版 Firefox"
FFBIN="$DIR/firefox/firefox"

resolve_url() {
  local u="${FF_URL}"
  if [[ -z "$u" ]]; then
    u="https://download.mozilla.org/?product=firefox-latest-ssl&os=linux64&lang=${LANG_CODE}"
  fi
  curl -fsSIL -m 40 -o /dev/null -w '%{url_effective}' "$u" 2>/dev/null || true
}

# 用 Mozilla 官方的 SHA256SUMS 校验下载物。
# 默认「校验不了就不装」；--sha256 直接给可信哈希（不降级）；--allow-unverified 才是降级；
# 哈希不匹配永远失败（--allow-unverified 也不会放行）。
VERIFIED=0
verify_tarball() {  # $1=url $2=file；成功 0，失败 1（原因已打印）
  local url="$1" file="$2" clean base sums_src sums rel want got cand bn reason
  bn="$(basename "$file")"; bn="${bn%.part}"
  VERIFIED=0
  [[ -f "$file" ]] || { warn "待校验的文件不存在：$file"; return 1; }
  reason=""

  if [[ -n "$EXPECT_SHA256" ]]; then
    want="$EXPECT_SHA256"
  else
    if ! command -v sha256sum >/dev/null 2>&1; then
      reason="系统没有 sha256sum"
    else
      clean="${url%%[?#]*}"
      if [[ -n "$SUMS_URL" ]]; then
        sums_src="$SUMS_URL"
      elif [[ "$clean" == *"/linux-x86_64/"* ]]; then
        base="${clean%/linux-x86_64/*}"
        sums_src="$base/SHA256SUMS"
      else
        base="${clean%/*}"
        sums_src="$base/SHA256SUMS"
      fi
      sums="$(mktemp "$DIR/download/.SHA256SUMS.XXXXXX" 2>/dev/null)" || sums=""
      if [[ -z "$sums" ]]; then
        reason="建临时文件失败（$DIR/download 可写？）"
      elif ! curl -fsSL -m 60 -o "$sums" "$sums_src" 2>/dev/null; then
        reason="拿不到 $sums_src"
        rm -f "$sums"
      else
        # 必须先按「相对路径」精确匹配：同一版本上百个语言包文件名相同、hash 不同
        rel=""
        if [[ "$clean" =~ /releases/[^/]+/(.+)$ ]]; then
          rel="${BASH_REMATCH[1]}"
        elif [[ "$clean" =~ /(linux-x86_64/.+)$ ]]; then
          rel="${BASH_REMATCH[1]}"
        fi
        want=""
        if [[ -n "$rel" ]]; then
          want="$(awk -v r="$rel" '{ sub(/\r$/,""); if ($1 !~ /^[0-9a-fA-F]{64}$/) next; q=$0; sub(/^[0-9a-fA-F]{64}[ \t]+\*?/,"",q); if (q==r) { print $1; exit } }' "$sums")"
        fi
        if [[ -z "$want" ]]; then
          # 镜像布局不同：退回 basename，但必须唯一（不能靠 sort -u 掩盖多语言冲突）
          cand="$(awk -v b="$bn" '{ sub(/\r$/,""); if ($1 !~ /^[0-9a-fA-F]{64}$/) next; q=$0; sub(/^[0-9a-fA-F]{64}[ \t]+\*?/,"",q); sub(/^\.\//,"",q); if (q==b || (length(q)>length(b) && substr(q,length(q)-length(b)) == "/" b)) print $1 }' "$sums" | sort -u)"
          if [[ -n "$cand" && "$(printf '%s\n' "$cand" | wc -l)" -eq 1 ]]; then
            want="$cand"
          fi
        fi
        rm -f "$sums"
        [[ -n "$want" ]] || reason="SHA256SUMS 里无法唯一确定 $bn"
      fi
    fi

    # 拿不到校验信息时才允许降级；只要拿到了，就一定比
    if [[ -z "${want:-}" ]]; then
      if (( ALLOW_UNVERIFIED )); then
        warn "【安全警告】$reason —— 按 --allow-unverified 跳过 SHA256 校验，将安装未校验的浏览器"
        return 0
      fi
      warn "$reason。可用 --sha256 <64位hex> 指定官方哈希，或确认来源可信后加 --allow-unverified"
      return 1
    fi
  fi

  [[ "$want" =~ ^[0-9a-fA-F]{64}$ ]] || { warn "哈希格式异常：$want"; return 1; }
  got="$(sha256sum "$file" | awk '{print tolower($1)}')"
  want="${want,,}"
  if [[ "$got" == "$want" ]]; then
    ok "SHA256 校验通过（${got:0:16}…）"
    VERIFIED=1
    return 0
  fi
  warn "SHA256 不匹配！期望 ${want:0:16}…，实际 ${got:0:16}…（--allow-unverified 也不会放行）"
  return 1
}

# 压缩包成员预检：拒绝设备/FIFO、绝对路径、.. 与 firefox/ 之外的顶层
check_tarball_members() {  # $1=tarball
  local bad
  bad="$(tar -tvf "$1" 2>/dev/null | awk '
    { t = substr($0,1,1)
      if (t != "d" && t != "-" && t != "l") { print "不允许的成员类型：" t " " $0; exit }
    }')" || die "读取压缩包目录失败（文件损坏？）"
  [[ -z "$bad" ]] || die "压缩包安全预检失败：$bad"

  bad="$(tar -tf "$1" 2>/dev/null | awk '
    { p=$0; sub(/^\.\//,"",p)
      if (p ~ /^\// || p ~ /(^|\/)\.\.($|\/)/) { print "危险路径：" p; exit }
      if (p !~ /^firefox(\/|$)/) { print "非法顶层成员：" p; exit }
    }')" || die "读取压缩包成员失败"
  [[ -z "$bad" ]] || die "压缩包安全预检失败：$bad"
}

if [[ -x "$FFBIN" && $FORCE -eq 0 ]]; then
  ok "已有 $FFBIN，跳过下载（--force 可重装）"
else
  URL="$(resolve_url)"
  [[ -n "$URL" ]] || die "解析 Firefox 下载地址失败（网络？可加 --ff-url <直链>）"
  clean_url="${URL%%[?#]*}"
  VERSION="$(basename "$clean_url")"; VERSION="${VERSION#firefox-}"; VERSION="${VERSION%.tar.xz}"
  note "版本 $VERSION"
  note "地址 $URL"

  mkdir -p "$DIR/download"
  TARBALL="$DIR/download/firefox-${VERSION}-${LANG_CODE}.tar.xz"
  PART=""; STAGE=""; OLD=""; olds=()

  # 上次被 SIGKILL 可能留下 .firefox.old.*：$DIR/firefox 不在就放回去再继续
  if [[ ! -e "$DIR/firefox" && ! -L "$DIR/firefox" ]]; then
    olds=("$DIR"/.firefox.old.*)
    if [[ -e "${olds[0]}" ]]; then
      if (( ${#olds[@]} == 1 )); then
        warn "发现上次中断留下的备份，恢复：${olds[0]}"
        mv -T "${olds[0]}" "$DIR/firefox" || die "恢复旧目录失败：${olds[0]}"
      else
        die "发现多个中断备份（${olds[*]}），请手工确认后用 mv -T 恢复其中一个"
      fi
    fi
  fi

  # 单出口清理：信号只负责退出，还原/清理由 EXIT 统一做一次（避免 trap 重入）。
  # 判据是实际目录状态，不用标志位：第一次 mv 之后、置标志之前收到信号也能还原。
  cleanup_install() {
    local rc=$?
    trap '' EXIT INT TERM
    set +e
    if [[ ! -e "$DIR/firefox" && ! -L "$DIR/firefox" ]] \
       && [[ -n "$OLD" && ( -e "$OLD" || -L "$OLD" ) ]]; then
      mv -T "$OLD" "$DIR/firefox" || warn "还原旧目录失败，手工恢复：mv -T '$OLD' '$DIR/firefox'"
    fi
    [[ -n "$PART" ]] && rm -f "$PART"
    [[ -n "$STAGE" && -d "$STAGE" ]] && rm -rf "$STAGE"
    exit "$rc"
  }
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap cleanup_install EXIT

  # 缓存的包先校验；只有哈希不匹配才删（拿不到 sums/没网时不该把好包删掉）
  if [[ -s "$TARBALL" ]]; then
    if verify_tarball "$URL" "$TARBALL"; then
      ok "压缩包已存在且校验通过，跳过下载"
    else
      warn "缓存的压缩包校验不通过，删除后重新下载"
      rm -f "$TARBALL"
    fi
  fi

  if [[ ! -s "$TARBALL" ]]; then
    PART="$(mktemp "$DIR/download/.firefox-${VERSION}.part.XXXXXX")" || die "建下载临时文件失败（$DIR/download 可写？）"
    note "下载中（约 90MB）…"
    curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 -o "$PART" "$URL" ||
      die "下载失败，可用 --ff-url 指定镜像直链"
    verify_tarball "$URL" "$PART" || die "下载物校验失败（哈希错误不会被 --allow-unverified 放行）"
    mv -f "$PART" "$TARBALL"; PART=""
    if (( VERIFIED )); then
      ok "下载完成并校验通过（$(du -h "$TARBALL" | cut -f1)）"
    else
      warn "下载完成（未校验，$(du -h "$TARBALL" | cut -f1)）"
    fi
  fi

  check_tarball_members "$TARBALL"

  # 暂存目录放在 $DIR 里：和 $DIR/firefox 同一文件系统，mv 才是 rename 而不是跨盘复制
  STAGE="$(mktemp -d "$DIR/.firefox.stage.XXXXXX")" || die "建暂存目录失败（$DIR 可写？）"
  tar --no-same-owner --no-same-permissions -xf "$TARBALL" -C "$STAGE" || die "解压失败（tar 支持 xz 吗？）"

  extra="$(find "$STAGE" -mindepth 1 -maxdepth 1 ! -name firefox -print -quit)"
  [[ -z "$extra" ]] || die "压缩包里有意外顶层内容：$extra"
  [[ -d "$STAGE/firefox" && ! -L "$STAGE/firefox" ]] || die "压缩包里没有 firefox/ 目录"
  local_file=""
  for local_file in firefox firefox-bin application.ini; do
    [[ -f "$STAGE/firefox/$local_file" && ! -L "$STAGE/firefox/$local_file" ]] \
      || die "firefox/$local_file 缺失或不是普通文件"
  done
  # 符号链接不能指向安装目录之外（解压后复查一次）
  st_real="$(cd "$STAGE/firefox" && pwd -P)"
  while IFS= read -r -d '' lnk; do
    ltgt="$(realpath -m "$lnk" 2>/dev/null || true)"
    [[ -n "$ltgt" && ( "$ltgt" == "$st_real" || "$ltgt" == "$st_real/"* ) ]] \
      || die "符号链接逃逸出安装目录：$lnk -> ${ltgt:-?}"
  done < <(find "$STAGE/firefox" -type l -print0)

  chmod +x "$STAGE/firefox/firefox" "$STAGE/firefox/firefox-bin" 2>/dev/null || true
  [[ -x "$STAGE/firefox/firefox" ]] || die "firefox 不可执行（文件系统禁用了执行权限？）"
  NEWVER="$(sed -n 's/^Version=//p' "$STAGE/firefox/application.ini" 2>/dev/null | head -1)"
  [[ "$NEWVER" == "$VERSION" ]] || die "解压出来的版本是 ${NEWVER:-未知}，与目标 $VERSION 不符"

  # 企业策略文件在暂存目录里就删掉，替换后不会再被动过
  mkdir -p "$STAGE/firefox/distribution"
  rm -f "$STAGE/firefox/distribution/policies.json"

  if [[ -e "$DIR/firefox" || -L "$DIR/firefox" ]]; then
    OLD="$DIR/.firefox.old.$$"
    [[ ! -e "$OLD" && ! -L "$OLD" ]] || die "备份路径已存在：$OLD（上次残留？先手工确认再删）"
    mv -T "$DIR/firefox" "$OLD" || die "移走旧目录失败（$DIR/firefox 还在，未替换）"
  fi
  mv -T "$STAGE/firefox" "$DIR/firefox" || die "替换失败（退出时会把旧目录移回）"
  trap - EXIT INT TERM
  [[ -n "$OLD" ]] && rm -rf "$OLD"
  rm -rf "$STAGE"; STAGE=""
  ok "解压到 $DIR/firefox（$VERSION）"
fi

# ---------------------------------------------------------------- 3. 补 .so
step "检查运行时依赖"

libdirs() { find "$DIR/libs" -name '*.so*' -printf '%h\n' 2>/dev/null | sort -u | paste -sd: - || true; }
missing_so() {
  local lp; lp="$(libdirs)"
  # 只查 firefox-bin：它带 RPATH=$ORIGIN，能正确解析自带的 libmoz*/NSS。
  # 直接 ldd libxul.so 会把这些自带库全报成 missing（假阳性）。
  LD_LIBRARY_PATH="${lp}${lp:+:}${LD_LIBRARY_PATH:-}" ldd "$DIR/firefox/firefox-bin" 2>/dev/null |
    awk '/not found/{print $1}' | sort -u
}

# soname → Debian/Ubuntu 包名（只列 Firefox 常见的，缺什么补什么）
declare -A PKG=(
  [libdbus-glib-1.so.2]=libdbus-glib-1-2  [libasound.so.2]=libasound2
  [libstartup-notification-1.so.0]=libstartup-notification0
  [libgtk-3.so.0]=libgtk-3-0              [libXcomposite.so.1]=libxcomposite1
  [libXdamage.so.1]=libxdamage1           [libXrandr.so.2]=libxrandr2
  [libgbm.so.1]=libgbm1                   [libxkbcommon.so.0]=libxkbcommon0
  [libatk-1.0.so.0]=libatk1.0-0           [libatk-bridge-2.0.so.0]=libatk-bridge2.0-0
  [libcups.so.2]=libcups2                 [libpango-1.0.so.0]=libpango-1.0-0
  [libdrm.so.2]=libdrm2                   [libXt.so.6]=libxt6
  [libdbus-1.so.3]=libdbus-1-3            [libxcb.so.1]=libxcb1
  [libX11-xcb.so.1]=libx11-xcb1           [libnss3.so]=libnss3
  [libnspr4.so]=libnspr4                  [libpulse.so.0]=libpulse0
  [libwayland-client.so.0]=libwayland-client0
)

mapfile -t MISSING < <(missing_so)
if (( ${#MISSING[@]} == 0 )); then
  ok "依赖齐全"
else
  note "缺 ${#MISSING[@]} 个：${MISSING[*]}"
  (( HAVE_APT )) || die "没有 apt-get，装不了。请手动安装提供这些 .so 的包后重跑"
  mkdir -p "$DIR/libs/debs" "$DIR/libs/root"
  for so in "${MISSING[@]}"; do
    pkg="${PKG[$so]:-}"
    if [[ -z "$pkg" ]]; then
      warn "$so 没有预置包名映射，跳过（可用 apt-file search $so 查）"
      continue
    fi
    if ( cd "$DIR/libs/debs" && apt-get download "$pkg" >/dev/null 2>&1 ); then
      for d in "$DIR/libs/debs/${pkg}"_*.deb; do
        [[ -f "$d" ]] && dpkg -x "$d" "$DIR/libs/root"
      done
      ok "补上 $so ← $pkg"
    else
      warn "下载 $pkg 失败（apt 索引？）"
    fi
  done
  mapfile -t STILL < <(missing_so)
  if (( ${#STILL[@]} )); then
    warn "仍缺：${STILL[*]}"
    note "把对应的包装好（或解包到 $DIR/libs/root 下）后重跑本脚本"
  else
    ok "依赖已补齐（放在 $DIR/libs，不污染系统）"
  fi
fi

"$FFBIN" --version 2>/dev/null | tail -1 || warn "firefox --version 跑不通，后面自检会说明原因"

# ---------------------------------------------------------------- 4. 配置
step "写入配置"

mkdir -p "$DIR/etc" "$DIR/bin" "$DIR/profiles"

# 4.1 profile 硬化模板（沙箱开关按本机情况决定）
TMPL="$DIR/etc/user.js.tmpl"
cat > "$TMPL" <<'TMPL_EOF'
// ============================================================
// gacc profile 硬化模板 —— 由 bin/gacc 每次启动时渲染成 user.js
// 改这里，不要改 profiles/*/user.js（会被覆盖）
// 占位符：@PROXY@ @PERSONA@ @SANDBOX@ 由 gacc 生成
// ============================================================

// ---------- 代理（每个 profile 独立，Firefox 原生支持） ----------
@PROXY@

// ---------- 指纹人设（每账户不同，见 gacc <n> --fp） ----------
@PERSONA@

// ---------- 沙箱（仅在环境不支持时才会写入） ----------
@SANDBOX@

// ---------- WebRTC / DNS 泄漏防护 ----------
user_pref("media.peerconnection.ice.proxy_only", true);
user_pref("media.peerconnection.enabled", false);        // 要用 Google Meet 就改 true
user_pref("media.peerconnection.ice.default_address_only", true);
user_pref("network.dns.disablePrefetch", true);
user_pref("network.prefetch-next", false);
user_pref("network.predictor.enabled", false);
user_pref("network.http.speculative-parallel-limit", 0);
user_pref("network.captive-portal-service.enabled", false);
user_pref("network.connectivity-service.enabled", false);
user_pref("browser.search.suggest.enabled", false);

// ---------- 关掉 Firefox 自己的遥测 / 实验 / 账号同步 ----------
user_pref("toolkit.telemetry.enabled", false);
user_pref("toolkit.telemetry.unified", false);
user_pref("toolkit.telemetry.archive.enabled", false);
user_pref("toolkit.telemetry.server", "data:,");
user_pref("datareporting.healthreport.uploadEnabled", false);
user_pref("datareporting.policy.dataSubmissionEnabled", false);
user_pref("app.shield.optoutstudies.enabled", false);
user_pref("app.normandy.enabled", false);
user_pref("browser.ping-centre.telemetry", false);
user_pref("browser.discovery.enabled", false);
user_pref("browser.newtabpage.activity-stream.feeds.telemetry", false);
user_pref("browser.newtabpage.activity-stream.telemetry", false);
user_pref("identity.fxaccounts.enabled", false);              // 无 Mozilla 账号 / 云同步
user_pref("extensions.pocket.enabled", false);
user_pref("browser.messaging-system.whatsNewPanel.enabled", false);

// ---------- 启动行为：恢复上次会话，每个账户的标签页自动回来 ----------
user_pref("browser.startup.page", 3);
user_pref("browser.sessionstore.resume_from_crash", true);
user_pref("browser.shell.checkDefaultBrowser", false);
user_pref("browser.aboutConfig.showWarning", false);
user_pref("browser.startup.homepage_override.mstone", "ignore");
TMPL_EOF
ok "etc/user.js.tmpl"

# 4.2 企业策略：强装 Multi-Account Containers + 关遥测
# 故意不生成 policies.json：企业策略会让 Firefox 在搜索 URL 里带 channel=entpr，
# 等于向对方宣告"这是个受管控的浏览器"。关遥测 / 锁更新全部用 user.js 实现。
mkdir -p "$DIR/firefox/distribution"
rm -f "$DIR/firefox/distribution/policies.json"
ok "不使用企业策略（避免 channel=entpr 标记）"

# 4.3 启动器：直接装仓库里的 bin/gacc。
# 这里以前内嵌了一份 541 行的副本，后来中继（认证 SOCKS5）、--windows/--raise/--restart、
# mask_spec 全加到真身里，副本却没同步 —— 干净机器部署出来的是个没有中继的旧版，
# 配 socks5://user:pass@host 会被当成主机名，根本连不上。
if [[ "$SCRIPT_DIR/bin/gacc" -ef "$DIR/bin/gacc" ]]; then
  chmod +x "$DIR/bin/gacc"
  ok "bin/gacc（就地部署，未复制）"
else
  cp "$SCRIPT_DIR/bin/gacc" "$DIR/bin/gacc"
  chmod +x "$DIR/bin/gacc"
  ok "bin/gacc"
fi

# 其余脚本也要一起装过去，否则 --fonts / 快捷方式 / Antigravity 槽位都用不了
for f in gen-fonts.sh install-shortcuts.sh agsw install-antigravity.sh agy-acc \
         assign-proxies.sh socks-relay.py update-firefox.sh; do
  if [[ -f "$SCRIPT_DIR/bin/$f" ]]; then
    cp "$SCRIPT_DIR/bin/$f" "$DIR/bin/$f"
    chmod +x "$DIR/bin/$f"
    ok "bin/$f"
  fi
done

# agy 的 MCP 样例：agy-acc mcp init 从这里复制，缺了就只能手工造模板
for f in agy-mcp.example.json agy-mcp.env.example; do
  if [[ -f "$SCRIPT_DIR/etc/$f" ]]; then
    cp "$SCRIPT_DIR/etc/$f" "$DIR/etc/$f"
    ok "etc/$f"
  fi
done

# ---------------------------------------------------------------- 5. 账户
step "创建 $ACCOUNTS 个账户"

port_open() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

declare -a ASSIGNED=()
for i in $(seq 1 "$ACCOUNTS"); do
  pdir="$DIR/profiles/$(printf 'acc%02d' "$i")"
  mkdir -p "$pdir"
  port=$(( BASE_PORT + i - 1 ))
  case "$PROXY_MODE" in
    direct) spec="direct" ;;
    socks5) spec="socks5://127.0.0.1:$port" ;;
    http)   spec="http://127.0.0.1:$port" ;;
    auto)
      if port_open "$port"; then spec="socks5://127.0.0.1:$port"
      else spec="direct"; fi
      ;;
  esac
  # 已有配置就沿用：重跑部署不该把用户后设的认证代理冲成 direct
  if [[ -f "$pdir/proxy.conf" ]]; then
    spec="$(cat "$pdir/proxy.conf")"
    ASSIGNED+=("$(printf 'acc%02d' "$i")  $spec  （沿用已有）")
    printf '    %s  →  %s  （沿用已有，不覆盖）\n' "$(printf 'acc%02d' "$i")" "$spec"
  else
    printf '%s\n' "$spec" > "$pdir/proxy.conf"
    ASSIGNED+=("$(printf 'acc%02d' "$i")  $spec")
    printf '    %s  →  %s\n' "$(printf 'acc%02d' "$i")" "$spec"
  fi
done

if [[ "$PROXY_MODE" == "auto" ]]; then
  note "auto 模式：端口上有服务就绑 socks5，没有就先直连（能用最重要）"
  note "等你的代理起来了，逐条改：./bin/gacc 1 --proxy socks5://127.0.0.1:1081"
fi

# ---------------------------------------------------------------- 6. 自检
if (( ! SKIP_SMOKE )) && [[ -n "${DISPLAY:-}" ]]; then
  step "渲染自检"
  SMOKE="$DIR/.smoke"; rm -rf "$SMOKE"; mkdir -p "$SMOKE" \
    "$DIR/runtime/home" "$DIR/runtime/cache" "$DIR/runtime/data" "$DIR/runtime/config"
  # 注意两点：Firefox 不会自己创建 --profile 目录；$HOME 不可写时会误报 "Could not find profile folder"
  if HOME="$DIR/runtime/home" XDG_CACHE_HOME="$DIR/runtime/cache" \
       XDG_DATA_HOME="$DIR/runtime/data" XDG_CONFIG_HOME="$DIR/runtime/config" \
       GSETTINGS_BACKEND=memory MOZ_DISABLE_CONTENT_SANDBOX=1 \
       timeout 90 "$FFBIN" --headless --profile "$SMOKE" --no-remote --window-size=800,600 \
       --screenshot "$SMOKE.png" https://example.com >"$SMOKE.log" 2>&1 &&
     [[ -s "$SMOKE.png" ]]; then
    ok "能渲染网页（截图 $(du -h "$SMOKE.png" | cut -f1)）"
  else
    warn "渲染自检没通过，最后几行日志："
    grep -viE 'dconf-CRITICAL|org.a11y' "$SMOKE.log" 2>/dev/null | tail -8 | sed 's/^/      /'
    warn "不影响脚本继续；先试试 ./bin/gacc 1，打不开就把上面日志发我"
  fi
  rm -rf "$SMOKE" "$SMOKE.png" "$SMOKE.log"
fi

# ---------------------------------------------------------------- 7. 收尾
cat > "$DIR/QUICKSTART.md" <<'Q'
# 怎么用

```bash
cd "$(dirname "$0")"      # 本文件所在目录
./bin/gacc 1              # 启动账户 1
./bin/gacc 2 --proxy socks5://127.0.0.1:1082   # 换个代理
./bin/gacc 1 --doctor     # 体检
./bin/gacc list           # 看所有账户
./bin/gacc 1 --stop       # 关掉
```

- 一个账户 = 一个 profile = 独立 cookie/存储/缓存/代理，物理隔离在 `profiles/accNN/`。
- 加账户：`./bin/gacc 7 --proxy socks5://127.0.0.1:1087`，自动建。
- 通用配置（WebRTC、遥测、DNS）改 `etc/user.js.tmpl`，下次启动生效。
  要开 Google Meet：把 `media.peerconnection.enabled` 改成 `true`。
- Multi-Account Containers 会从 AMO 自动装上，预置了 G1–G4 四个容器身份；
  它适合「一个窗口多账户」，但**共用当前 profile 的代理**。
- 数据全在本地，无云同步。备份：关掉浏览器后 `tar czf backup.tgz profiles/`。

## WSL2 特有的坑（脚本已处理）

1. WSL2 禁用 user namespace → Firefox 内容沙箱会崩。模板里已写死关掉。
   **代价：网页失去进程沙箱**；在原生桌面上一键部署会自动保持沙箱开启。
2. `$HOME` 不可写 → Firefox 静默卡死。已把 HOME/XDG 重定向到 `runtime/`。
3. `nohup &` 起的 GUI 会被回收 → 已用 `setsid --fork` 脱离。
4. **WSL 的 127.0.0.1 不是 Windows 的 127.0.0.1**（NAT）。Windows 上的代理要用
   网关 IP（`ip route | awk '/default/{print $3}'`），或在 `.wslconfig` 里开
   `networkingMode=mirrored`。
Q
sed -i "s|\$(dirname \"\$0\")|$DIR|" "$DIR/QUICKSTART.md"

printf '\n%s部署完成%s\n' "$c_ok" "$c_off"
printf '  目录   %s\n' "$DIR"
printf '  账户   %s\n' "$(printf 'acc%02d ' $(seq 1 "$ACCOUNTS"))"
if command -v xclip >/dev/null 2>&1; then
  printf '  剪贴板  xclip 已装（实例已在跑时，链接会自动进剪贴板）\n'
elif (( SKIP_XCLIP )); then
  printf '  剪贴板  未装 xclip（--no-xclip，跳过）\n'
else
  want=0
  if (( ASK_XCLIP )); then
    want=1
  elif [[ -t 0 && -t 1 ]] && command -v apt-get >/dev/null 2>&1; then
    printf '\n  xclip 没装。装上之后，账户已在运行时，登录/验证链接会自动进剪贴板。\n'
    read -r -p "  现在装吗？（会在这步提示输入 sudo 密码）[y/N] " ans || ans=""
    [[ "${ans:-}" == [yY] ]] && want=1
  fi
  if (( want )); then
    printf '  正在安装 xclip…\n'
    if command -v sudo >/dev/null 2>&1; then
      sudo apt-get install -y xclip && printf '  剪贴板  ✔ xclip 已装\n' \
        || printf '  剪贴板  ! 安装失败，稍后可手动：sudo apt install xclip\n'
    else
      apt-get install -y xclip && printf '  剪贴板  ✔ xclip 已装\n' \
        || printf '  剪贴板  ! 安装失败，稍后可手动：apt install xclip\n'
    fi
  else
    printf '  剪贴板  未装 xclip（可选）：sudo apt install xclip\n'
  fi
fi
printf '  沙箱   %s\n' "$( ((USERNS)) && echo '本机可开 → 启动时保持开启' || echo '本机不可用 → 启动时自动关闭（会有黄条）' )"
if (( ! NO_SHORTCUTS )) && [[ -n "${DISPLAY:-}" ]]; then
  step "生成桌面 / 开始菜单入口"
  if "$DIR/bin/install-shortcuts.sh" --accounts "$ACCOUNTS" 2>&1 | sed 's/^/    /'; then
    :
  else
    warn "快捷方式没生成成功，稍后手动跑：$DIR/bin/install-shortcuts.sh --accounts \"$ACCOUNTS\""
  fi
fi

printf '\n  下一步：\n'
printf '    cd %s\n    ./bin/gacc 1\n\n' "$DIR"
