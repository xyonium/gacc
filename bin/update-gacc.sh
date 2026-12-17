#!/usr/bin/env bash
# =============================================================================
#  update-gacc.sh —— 一键升级 gacc 管理的三套运行时
#
#  gacc 管着三套各自独立的二进制（都不归 apt/snap 管）：
#    1) Firefox 便携版      $ROOT/firefox/                     （交给 update-firefox.sh）
#    2) Antigravity GUI     ~/opt/antigravity/Antigravity-x64  （Electron）
#    3) agy CLI             ~/.local/bin/agy                   （官方 Antigravity CLI）
#
#  用法：
#    ./bin/update-gacc.sh --check           只看三套组件的当前版本 vs 最新版
#    ./bin/update-gacc.sh --dry-run         下载 + 校验 + 解压 + 验版本，不替换
#    ./bin/update-gacc.sh                   升级三套组件（运行中的程序会阻止替换）
#    ./bin/update-gacc.sh --auto            一键升级：先关闭 Firefox 和 Antigravity 槽位
#    ./bin/update-gacc.sh --only gui,agy    只升级指定组件（ff / gui / agy）
#    ./bin/update-gacc.sh --rollback        回滚到上一版本（有 .prev 的组件）
#    ./bin/update-gacc.sh --make-shortcut   生成桌面「Update gacc」一键升级图标
#    ./bin/update-gacc.sh --proxy socks5h://127.0.0.1:21001    下载走代理
#    ./bin/update-gacc.sh --allow-unverified   GUI 元数据拿不到校验时显式降级（不建议）
#
#  校验方式：
#    · Firefox   Mozilla 官方 SHA256SUMS（由 update-firefox.sh 完成）
#    · agy CLI   官方 manifest 里的 SHA512
#    · GUI       官网页面解析出的 tarball + GCS 元数据的 size / CRC32C
#
#  回滚点：
#    · Firefox   $ROOT/firefox.prev/
#    · GUI       <Antigravity-x64>.prev/
#    · agy CLI   <agy>.prev
# =============================================================================
set -euo pipefail
umask 022

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

CHECK=0
DRY=0
AUTO=0
ROLLBACK=0
MAKE_SHORTCUT=0
ALLOW_UNVERIFIED=0
ONLY="ff,gui,agy"
DL_PROXY="${GACC_DL_PROXY:-}"

GUI_DIR=""
GUI_PREV=""
GUI_TMP=""
GUI_NEW=""
GUI_VER=""
GUI_URL=""
CLI_TMP=""
CLI_TARGET=""
CLI_PREV=""
CLI_NEW=""
CLI_VER=""
CLI_URL=""
CLI_SHA512=""

say()  { printf '\n\033[32m==>\033[0m %s\n' "$*"; }
ok()   { printf '    \033[32m✔\033[0m %s\n' "$*"; }
warn() { printf '    \033[33m!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31m✘ %s\033[0m\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check)   CHECK=1; shift ;;
    --dry-run) DRY=1; shift ;;
    --auto)    AUTO=1; shift ;;
    --rollback) ROLLBACK=1; shift ;;
    --make-shortcut) MAKE_SHORTCUT=1; shift ;;
    --allow-unverified) ALLOW_UNVERIFIED=1; shift ;;
    --only)    ONLY="${2:?--only 后面要跟 ff,gui,agy 的逗号列表}"; shift 2 ;;
    --proxy)   DL_PROXY="${2:?--proxy 后面要跟代理 URL}"; shift 2 ;;
    -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
    *) die "不认识的参数：$1" ;;
  esac
done

IFS=',' read -r -a ONLY_ARR <<< "$ONLY"
for _i in "${!ONLY_ARR[@]}"; do
  _c="${ONLY_ARR[$_i]//[[:space:]]/}"
  case "$_c" in
    ff|firefox) ONLY_ARR[$_i]=ff ;;
    gui|antigravity) ONLY_ARR[$_i]=gui ;;
    agy|cli|agy-cli) ONLY_ARR[$_i]=agy ;;
    *) die "--only 只认 ff,gui,agy（逗号分隔），不认识：$_c" ;;
  esac
done

selected() {  # $1=组件名
  local c
  for c in "${ONLY_ARR[@]}"; do
    [[ "$c" == "$1" ]] && return 0
  done
  return 1
}

curl_get() {
  if [[ -n "$DL_PROXY" ]]; then
    ALL_PROXY="$DL_PROXY" curl "$@"
  else
    curl "$@"
  fi
}

ver_gt() {  # $1 > $2（按 sort -V 比较）
  [[ -n "$1" && -n "$2" ]] || return 1
  [[ "$1" == "$2" ]] && return 1
  [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" == "$1" ]]
}

arch_name() {
  case "$(uname -m)" in
    x86_64|amd64)  echo x64 ;;
    aarch64|arm64) echo arm ;;
    *) return 1 ;;
  esac
}

# ---------------------------------------------------------------- Firefox 委托
ff_cur_version() {
  local f="$ROOT/firefox/application.ini"
  [[ -f "$f" ]] || return 1
  awk -F= '/^Version=/{print $2; exit}' "$f"
}

ff_latest_version() {
  local out
  out="$(curl_get -fsS -m 15 https://product-details.mozilla.org/1.0/firefox_versions.json 2>/dev/null)" || return 1
  printf '%s' "$out" | tr ',' '\n' |
    sed -n 's/.*"LATEST_FIREFOX_VERSION": *"\([^"]*\)".*/\1/p' | head -1
}

stop_all_ff() {
  local prof n
  for prof in "$ROOT"/profiles/acc*; do
    [[ -d "$prof" ]] || continue
    n="$(basename "$prof" | sed 's/^acc0*//')"
    [[ "$n" =~ ^[0-9]+$ ]] || continue
    "$ROOT/bin/gacc" "$n" --stop 9>&- >/dev/null 2>&1 || true
  done
}

# ---------------------------------------------------------------- Antigravity GUI
gui_dir() {
  local c
  if [[ -n "${AGSW_BIN:-}" ]]; then
    dirname "$AGSW_BIN"
    return 0
  fi
  for c in \
    "$HOME/opt/antigravity/Antigravity-x64" \
    "$ROOT/../opt/antigravity/Antigravity-x64" \
    "$HOME/cc-499/opt/antigravity/Antigravity-x64" \
    /opt/antigravity/Antigravity-x64 \
    /usr/lib/antigravity ; do
    [[ -x "$c/antigravity" ]] && { printf '%s\n' "$c"; return 0; }
  done
  return 1
}

gui_cur_version() {  # $1=Antigravity-x64 目录
  local asar="$1/resources/app.asar"
  [[ -f "$asar" ]] || return 1
  python3 - "$asar" <<'PY'
import json
import struct
import sys

try:
    with open(sys.argv[1], "rb") as f:
        h = f.read(16)
        if len(h) != 16:
            sys.exit(1)
        header_pickle = struct.unpack_from("<I", h, 4)[0]
        header_len = struct.unpack_from("<I", h, 12)[0]
        hdr = json.loads(f.read(header_len).decode("utf-8", "replace"))
        ent = hdr["files"]["package.json"]
        f.seek(8 + header_pickle + int(ent["offset"]))
        pkg = json.loads(f.read(ent["size"]).decode("utf-8"))
    v = pkg.get("version", "")
    if not isinstance(v, str) or not v:
        sys.exit(1)
    print(v)
except Exception:
    sys.exit(1)
PY
}

gui_resolve() {  # 设置 GUI_VER / GUI_URL
  local arch page out
  arch="$(arch_name)" || return 1
  page="$(mktemp)" || return 1
  if ! curl_get -fsSL --compressed -m 40 https://antigravity.google/download -o "$page" 2>/dev/null; then
    rm -f "$page"
    return 1
  fi
  out="$(python3 - "$arch" "$page" <<'PY'
import re
import sys

arch, path = sys.argv[1], sys.argv[2]
html = open(path, encoding="utf-8", errors="ignore").read()
pat = re.compile(
    r'''https://[^\s"'<>]+/antigravity-hub/([^/\s"'<>]+)/linux-'''
    + re.escape(arch)
    + r'''/Antigravity\.tar\.gz'''
)
m = pat.search(html)
if not m:
    sys.exit(1)
build = m.group(1)
ver = re.sub(r"-[0-9]+$", "", build)
if not re.match(r"^[0-9]+(?:\.[0-9]+)+$", ver):
    sys.exit(1)
print(ver)
print(m.group(0))
PY
)" || { rm -f "$page"; return 1; }
  rm -f "$page"
  GUI_VER="$(printf '%s\n' "$out" | sed -n '1p')"
  GUI_URL="$(printf '%s\n' "$out" | sed -n '2p')"
  [[ -n "$GUI_VER" && -n "$GUI_URL" ]]
}

gui_meta() {  # $1=url；输出两行：size 和 crc32c(base64)
  local url="$1" path bucket object enc meta out head size crc
  case "$url" in
    https://storage.googleapis.com/*) ;;
    *) return 1 ;;
  esac
  path="${url#https://storage.googleapis.com/}"
  bucket="${path%%/*}"
  object="${path#*/}"
  enc="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$object")" || return 1
  if meta="$(curl_get -fsS -m 30 "https://storage.googleapis.com/storage/v1/b/$bucket/o/$enc" 2>/dev/null)"; then
    out="$(printf '%s' "$meta" | python3 -c 'import json,sys
try:
    d = json.load(sys.stdin)
    print(d.get("size", ""))
    print(d.get("crc32c", ""))
except Exception:
    pass' 2>/dev/null)" || out=""
    if [[ -n "$out" ]]; then
      printf '%s\n' "$out"
      return 0
    fi
  fi
  # 元数据端点不可用时退回 HEAD 头
  head="$(curl_get -fsSI -m 30 "$url" 2>/dev/null || true)"
  size="$(printf '%s\n' "$head" | tr -d '\r' |
    awk -F': ' 'tolower($1)=="content-length"{print $2; exit}')"
  crc="$(printf '%s\n' "$head" | tr -d '\r' |
    awk 'tolower($1)=="x-goog-hash:"{print $2}' | tr ',' '\n' |
    sed -n 's/^[[:space:]]*crc32c=//p' | head -1)"
  [[ -n "$size" || -n "$crc" ]] || return 1
  printf '%s\n%s\n' "$size" "$crc"
}

# 计算文件的 GCS CRC32C（base64，大端 4 字节）
crc32c_b64() {
  local f="$1" cbin rc
  if command -v gcloud-crc32c >/dev/null 2>&1; then
    if gcloud-crc32c -e "$f"; then
      return 0
    fi
  fi
  if command -v cc >/dev/null 2>&1; then
    cbin="$(mktemp "${TMPDIR:-/tmp}/crc32c.XXXXXX")" || cbin=""
    if [[ -n "$cbin" ]] && cc -O2 -x c -o "$cbin" - 2>/dev/null <<'C'
#include <stdio.h>
#include <stdint.h>

static uint32_t T[256];

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int k = 0; k < 8; k++)
            c = (c & 1) ? (c >> 1) ^ 0x82F63B78U : (c >> 1);
        T[i] = c;
    }
    FILE *f = fopen(argv[1], "rb");
    if (!f) return 3;
    uint32_t crc = ~0U;
    unsigned char buf[1 << 20];
    size_t n;
    while ((n = fread(buf, 1, sizeof buf, f)) > 0) {
        for (size_t i = 0; i < n; i++)
            crc = T[(crc ^ buf[i]) & 0xFF] ^ (crc >> 8);
    }
    fclose(f);
    crc = ~crc;
    unsigned char out[4] = {
        (unsigned char)((crc >> 24) & 0xFF),
        (unsigned char)((crc >> 16) & 0xFF),
        (unsigned char)((crc >> 8) & 0xFF),
        (unsigned char)(crc & 0xFF),
    };
    fwrite(out, 1, 4, stdout);
    return 0;
}
C
    then
      "$cbin" "$f" | base64 | tr -d '\n'
      rc="${PIPESTATUS[0]}"
      rm -f "$cbin"
      [[ "$rc" -eq 0 ]] && return 0
    else
      [[ -n "$cbin" ]] && rm -f "$cbin"
    fi
  fi
  python3 - "$f" <<'PY'
import base64
import sys

poly = 0x82F63B78
T = []
for i in range(256):
    c = i
    for _ in range(8):
        c = (c >> 1) ^ poly if (c & 1) else (c >> 1)
    T.append(c)
T8 = [T]
for _ in range(7):
    prev = T8[-1]
    T8.append([(v >> 8) ^ T[v & 0xFF] for v in prev])

crc = 0xFFFFFFFF
with open(sys.argv[1], "rb") as f:
    while True:
        chunk = f.read(4 * 1024 * 1024)
        if not chunk:
            break
        mv = memoryview(chunk)
        n = len(mv)
        tail = n & 7
        words = mv[: n - tail].cast("I")
        t0, t1, t2, t3, t4, t5, t6, t7 = T8
        i = 0
        m = len(words)
        while i + 2 <= m:
            lo = words[i]
            hi = words[i + 1]
            crc ^= lo
            crc = (
                t7[crc & 0xFF]
                ^ t6[(crc >> 8) & 0xFF]
                ^ t5[(crc >> 16) & 0xFF]
                ^ t4[(crc >> 24) & 0xFF]
                ^ t3[hi & 0xFF]
                ^ t2[(hi >> 8) & 0xFF]
                ^ t1[(hi >> 16) & 0xFF]
                ^ t0[(hi >> 24) & 0xFF]
            )
            i += 2
        for k in range(i * 4, n):
            crc = T[(crc ^ mv[k]) & 0xFF] ^ (crc >> 8)
crc ^= 0xFFFFFFFF
print(base64.b64encode(crc.to_bytes(4, "big")).decode())
PY
}

gui_pids() {  # $1=安装目录；打印 exe 指向该目录下的进程
  local d pid exe p
  d="$(readlink -f "$1" 2>/dev/null || printf '%s' "$1")"
  for p in /proc/[0-9]*; do
    pid="${p#/proc/}"
    exe="$(readlink -f "$p/exe" 2>/dev/null)" || continue
    case "$exe" in
      "$d"/*) printf '%s\n' "$pid" ;;
    esac
  done
}

stop_gui_slots() {
  local agsw="$ROOT/bin/agsw"
  local slots="${AGSW_HOME:-$HOME/.local/share/agsw}/slots"
  local s dir
  if [[ -d "$slots" && -x "$agsw" ]]; then
    for dir in "$slots"/*/; do
      [[ -d "$dir" ]] || continue
      s="$(basename "$dir")"
      AGSW_HOME="${AGSW_HOME:-$HOME/.local/share/agsw}" "$agsw" stop "$s" >/dev/null 2>&1 || true
    done
  fi
  for _ in $(seq 1 30); do
    [[ -z "$(gui_pids "$1")" ]] && return 0
    sleep 0.5
  done
  return 1
}

restore_root_sandbox() {  # $1=旧目录 $2=新目录；保留 root:root 4755 chrome-sandbox
  local old="$1/chrome-sandbox" new="$2/chrome-sandbox"
  [[ -f "$old" && ! -L "$old" ]] || return 0
  local owner mode h_old h_new
  owner="$(stat -c '%u' "$old" 2>/dev/null || echo -1)"
  mode="$(stat -c '%a' "$old" 2>/dev/null || echo 0)"
  [[ "$owner" == "0" && "$mode" == "4755" ]] || return 0
  h_old="$(sha256sum "$old" | cut -d' ' -f1)"
  if [[ -f "$new" && ! -L "$new" ]]; then
    h_new="$(sha256sum "$new" | cut -d' ' -f1)"
    if mv -f "$old" "$new" 2>/dev/null; then
      if [[ "$h_old" != "$h_new" ]]; then
        warn "新版 chrome-sandbox 与旧版不同，已保留旧版 root:root 4755 helper"
        warn "  如需换成新版：sudo chown root:root '$new' && sudo chmod 4755 '$new'"
      fi
    else
      warn "无法把 root setuid chrome-sandbox 移入新目录；若 GUI 启动报沙箱错误，请重跑 install-antigravity.sh 或手动 chown/chmod"
    fi
  else
    mv -f "$old" "$new" 2>/dev/null || true
  fi
  return 0
}

# 自愈：若上次升级在「新目录就位」之后、「把 root sandbox 搬进新目录」之前
# 被打断，新目录里会是 0755 普通文件，而回滚点里还留着 root helper。
# 这时把它搬回当前目录（日常升级成功后不会触发）。
repair_root_sandbox() {  # $1=当前目录 $2=回滚点
  local cur="$1/chrome-sandbox" prev="$2/chrome-sandbox"
  [[ -f "$cur" && ! -L "$cur" ]] || return 0
  [[ -f "$prev" && ! -L "$prev" ]] || return 0
  [[ "$(stat -c '%u' "$prev" 2>/dev/null || echo -1)" == "0" ]] || return 0
  [[ "$(stat -c '%a' "$prev" 2>/dev/null || echo 0)" == "4755" ]] || return 0
  # 当前已是 root setuid 就不动
  [[ "$(stat -c '%u' "$cur" 2>/dev/null || echo -1)" == "0" ]] && return 0
  mv -f "$prev" "$cur" 2>/dev/null || true
  return 0
}

# 旧目录若留着 root setuid chrome-sandbox，而新目录里那份已被搬走（上一轮
# 升级把 root helper 从 prev 搬进新目录），回滚前先把它搬回 prev，
# 否则换回旧版本后 chrome-sandbox 会缺失（root helper 无法重新生成）。
relocate_sandbox_to_prev() {  # $1=当前目录 $2=回滚点
  local cur="$1/chrome-sandbox" prev="$2/chrome-sandbox"
  [[ -f "$prev" || -L "$prev" ]] && return 0
  [[ -f "$cur" && ! -L "$cur" ]] || return 0
  [[ "$(stat -c '%u' "$cur" 2>/dev/null || echo -1)" == "0" ]] || return 0
  [[ "$(stat -c '%a' "$cur" 2>/dev/null || echo 0)" == "4755" ]] || return 0
  mv -f "$cur" "$prev" 2>/dev/null && return 0
  return 0
}

gui_cleanup() {
  local rc=$?
  trap '' EXIT INT TERM
  set +e
  if [[ -n "$GUI_DIR" && -n "$GUI_PREV" && ! -e "$GUI_DIR" && -f "$GUI_PREV/resources/app.asar" ]]; then
    mv -T "$GUI_PREV" "$GUI_DIR" || warn "还原失败：$GUI_PREV 仍在，请手工 mv -T 回去"
  fi
  [[ -n "$GUI_TMP" && -d "$GUI_TMP" ]] && rm -rf "$GUI_TMP"
  exit "$rc"
}

gui_prepare() {  # 下载、校验、解压到 GUI_TMP；设置 GUI_NEW
  local dl meta size crc got_size got_crc got_sha bad members new
  GUI_TMP="$(mktemp -d "$(dirname "$GUI_DIR")/.ag-update.XXXXXX")" || die "建 GUI 暂存目录失败（$(dirname "$GUI_DIR") 可写？）"
  dl="$GUI_TMP/Antigravity.tar.gz"
  say "下载 Antigravity GUI $GUI_VER"
  ok "$GUI_URL"
  if [[ -n "$DL_PROXY" ]]; then ok "经代理下载：$DL_PROXY"; fi
  curl_get -fL --retry 3 --retry-delay 2 -o "$dl" "$GUI_URL" || die "下载失败"
  printf '    已下载 %s\n' "$(du -h "$dl" | cut -f1)"

  meta="$(gui_meta "$GUI_URL" || true)"
  size="$(printf '%s\n' "$meta" | sed -n '1p')"
  crc="$(printf '%s\n' "$meta" | sed -n '2p')"
  got_size="$(stat -c '%s' "$dl" 2>/dev/null || echo '')"
  if [[ -n "$size" ]]; then
    [[ "$got_size" == "$size" ]] || die "文件大小不符：期望 $size，实际 $got_size"
    ok "大小匹配（$size 字节）"
  fi
  if [[ -n "$crc" ]]; then
    got_crc="$(crc32c_b64 "$dl" 2>/dev/null || true)"
    if [[ -z "$got_crc" ]]; then
      if (( ALLOW_UNVERIFIED )); then
        warn "没有可用的 CRC32C 工具，已按 --allow-unverified 跳过校验"
      else
        die "没有 gcloud-crc32c / cc / python3 可算 CRC32C，无法校验；加 --allow-unverified 可显式跳过"
      fi
    else
      [[ "$got_crc" == "$crc" ]] || die "CRC32C 不匹配！期望 $crc，实际 $got_crc"
      ok "CRC32C 匹配（$got_crc）"
    fi
  elif (( ALLOW_UNVERIFIED )); then
    warn "GCS 没有给出 CRC32C，已按 --allow-unverified 跳过校验"
  else
    die "取不到 GCS 元数据（size/CRC32C），拒绝安装；--allow-unverified 可显式放行"
  fi
  got_sha="$(sha256sum "$dl" | cut -d' ' -f1)"
  echo "    记录 SHA256：$got_sha"

  bad="$(tar -tvzf "$dl" 2>/dev/null | awk '{t=substr($0,1,1); if (t!="d" && t!="-") { print "不允许的成员类型：" t " " $0; exit }}')" \
    || die "读取压缩包目录失败（文件损坏？）"
  [[ -z "$bad" ]] || die "压缩包安全预检失败：$bad"
  bad="$(tar -tzf "$dl" 2>/dev/null | awk '{p=$0; sub(/^\.\//,"",p); if (p ~ /^\// || p ~ /(^|\/)\.\.($|\/)/) { print "危险路径：" p; exit }}')" \
    || die "读取压缩包成员失败"
  [[ -z "$bad" ]] || die "压缩包安全预检失败：$bad"
  mkdir -p "$GUI_TMP/x"
  tar --no-same-owner --no-same-permissions -xzf "$dl" -C "$GUI_TMP/x" || die "解压失败"
  # 下载阶段 chmod 可能被程序改坏；保证主程序与 chrome-sandbox 至少可执行
  chmod 755 "$GUI_TMP/x/Antigravity-x64/antigravity" "$GUI_TMP/x/Antigravity-x64/chrome-sandbox" 2>/dev/null || true
  new="$GUI_TMP/x/Antigravity-x64"
  [[ -f "$new/antigravity" && ! -L "$new/antigravity" && -x "$new/antigravity" ]] \
    || die "解压后 antigravity 缺失、不可执行或是符号链接"
  [[ -f "$new/resources/app.asar" ]] || die "解压后缺少 resources/app.asar"
  members="$(find "$new" -type l 2>/dev/null | head -1)"
  [[ -z "$members" ]] || die "解压结果含有符号链接（$members），拒绝替换"
  local newver
  newver="$(gui_cur_version "$new" || true)"
  [[ "$newver" == "$GUI_VER" ]] || die "解压出来的 GUI 版本是 '$newver'，与目标 $GUI_VER 不符"
  ok "解压版本核对通过：$newver"
  GUI_NEW="$new"
}

swap_gui() {  # $1=当前目录 $2=新目录 $3=回滚点
  local dir="$1" new="$2" prev="$3"
  if [[ ! -e "$dir" && ! -L "$dir" && -f "$prev/resources/app.asar" ]]; then
    warn "检测到上次 GUI 升级中断，已从 $(basename "$prev") 恢复"
    mv -T "$prev" "$dir" || return 1
  fi
  [[ -d "$dir" ]] || return 1
  [[ -d "$prev" ]] && rm -rf "$prev"
  mv -T "$dir" "$prev" || return 1
  if ! mv -T "$new" "$dir"; then
    warn "替换新目录失败，正在还原旧目录"
    mv -T "$prev" "$dir" 2>/dev/null || warn "还原失败：$prev 仍在，请手工 mv 回去"
    return 1
  fi
  restore_root_sandbox "$prev" "$dir"
  return 0
}

upgrade_gui() {
  local dir cur latest left
  dir="$(gui_dir || true)"
  if [[ -z "$dir" ]]; then
    warn "未找到 Antigravity GUI 安装目录，跳过"
    return 0
  fi
  GUI_DIR="$dir"
  GUI_PREV="${dir}.prev"
  # 上次升级若卡在「旧目录已移走、新目录还没就位」，先自愈
  if [[ ! -e "$dir" && ! -L "$dir" && -d "$GUI_PREV" && -f "$GUI_PREV/resources/app.asar" ]]; then
    warn "检测到上次 GUI 升级中断，已从 $(basename "$GUI_PREV") 恢复"
    mv -T "$GUI_PREV" "$dir" || die "恢复 $GUI_PREV 失败"
  fi
  if [[ -d "$GUI_PREV" ]]; then
    repair_root_sandbox "$dir" "$GUI_PREV"
  fi
  cur="$(gui_cur_version "$dir" || true)"
  [[ -n "$cur" ]] || die "读不到当前 GUI 版本（resources/app.asar 异常？拒绝覆盖）"
  gui_resolve || die "取不到 Antigravity GUI 最新版本 / 下载地址（网络？）"
  latest="$GUI_VER"
  say "Antigravity GUI"
  printf '    当前 : %s\n    目标 : %s\n' "${cur:-未知}" "$latest"
  if [[ -n "$cur" && "$cur" == "$latest" ]]; then ok "已经是最新，无需升级"; return 0; fi
  if [[ -n "$cur" ]] && ver_gt "$cur" "$latest"; then warn "当前 $cur 比官方 $latest 新，跳过"; return 0; fi

  if (( ! DRY )); then
    if [[ -n "$(gui_pids "$GUI_DIR")" ]]; then
      if (( AUTO )); then
        say "关闭正在运行的 Antigravity 槽位"
        stop_gui_slots "$GUI_DIR" || true
      fi
      left="$(gui_pids "$GUI_DIR" | tr '\n' ' ')"
      [[ -z "${left// }" ]] || die "Antigravity GUI 还在运行（pid $left）：先 ./bin/agsw stop <槽位>"
      ok "Antigravity 已全部关闭"
    fi
  fi

  trap gui_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  gui_prepare

  if (( DRY )); then
    say "dry-run 结束（GUI 下载/校验/解压/版本核对通过，未替换）"
    rm -rf "$GUI_TMP"; GUI_TMP=""
    trap - EXIT INT TERM
    return 0
  fi

  if [[ -n "$(gui_pids "$GUI_DIR")" ]]; then
    if (( AUTO )); then stop_gui_slots "$GUI_DIR" || true; fi
    [[ -z "$(gui_pids "$GUI_DIR")" ]] || die "下载期间又有 Antigravity 启动了，先关闭再重试（旧目录未改动）"
  fi

  say "替换目录"
  swap_gui "$GUI_DIR" "$GUI_NEW" "$GUI_PREV" || die "GUI 目录替换失败（旧目录已尽量还原）"
  trap - EXIT INT TERM
  rm -rf "$GUI_TMP"; GUI_TMP=""
  ok "已升级 GUI：${cur:-未知} → $(gui_cur_version "$GUI_DIR" || echo '?')"
  echo "    旧版本保留在 $GUI_PREV（回滚：./bin/update-gacc.sh --rollback --only gui）"
}

rollback_gui() {
  local dir cur broken
  dir="$(gui_dir || true)"
  if [[ -z "$dir" ]]; then
    warn "未找到 Antigravity GUI 安装目录，跳过"
    return 0
  fi
  GUI_DIR="$dir"
  GUI_PREV="${dir}.prev"
  if [[ ! -d "$GUI_PREV" || ! -f "$GUI_PREV/resources/app.asar" ]]; then
    warn "没有 GUI 回滚点（$GUI_PREV 不存在），跳过"
    return 0
  fi
  if [[ -n "$(gui_pids "$dir")" ]]; then
    if (( AUTO )); then
      say "关闭正在运行的 Antigravity 槽位"
      stop_gui_slots "$dir" || true
    fi
    [[ -z "$(gui_pids "$dir")" ]] || die "Antigravity GUI 还在运行，先关闭：./bin/agsw stop <槽位>"
  fi
  cur="$(gui_cur_version "$dir" || echo '?')"
  broken="${dir}.broken.$(date +%s).$$"
  say "回滚 Antigravity GUI"
  printf '    当前 : %s\n    回滚到 : %s\n' "$cur" "$(gui_cur_version "$GUI_PREV" || echo '?')"
  relocate_sandbox_to_prev "$dir" "$GUI_PREV"
  mv -T "$dir" "$broken" || die "无法移走当前目录（回滚点未动）"
  if ! mv -T "$GUI_PREV" "$dir"; then
    mv -T "$broken" "$dir" 2>/dev/null || warn "还原失败：$broken 仍在，请手工 mv -T 回去"
    die "GUI 回滚失败"
  fi
  restore_root_sandbox "$broken" "$dir" >/dev/null 2>&1 || true
  ok "已回滚 GUI 到 $(gui_cur_version "$dir" || echo '?')"
  echo "    被替换的目录保留在 $broken（确认无误后可删除）"
}

# ---------------------------------------------------------------- agy CLI
cli_target_path() {
  if [[ -n "${AGY_BIN:-}" ]]; then
    printf '%s\n' "$AGY_BIN"
    return 0
  fi
  local c
  c="$(command -v agy 2>/dev/null || true)"
  if [[ -n "$c" && -x "$c" ]]; then
    printf '%s\n' "$c"
    return 0
  fi
  for c in "$HOME/.local/bin/agy" /usr/local/bin/agy /usr/bin/agy; do
    if [[ -x "$c" ]]; then
      printf '%s\n' "$c"
      return 0
    fi
  done
  printf '%s\n' "$HOME/.local/bin/agy"
}

cli_cur_version() {  # $1=agy 二进制路径
  local bin="$1" th out
  [[ -x "$bin" && -f "$bin" ]] || return 1
  th="$(mktemp -d)" || return 1
  out="$(HOME="$th" XDG_CONFIG_HOME="$th/.config" XDG_CACHE_HOME="$th/.cache" \
    AGY_CLI_DISABLE_AUTO_UPDATE=true timeout 20 "$bin" --version 2>/dev/null |
    head -1 | tr -d '\r\n')" || { rm -rf "$th"; return 1; }
  rm -rf "$th"
  [[ -n "$out" ]] || return 1
  printf '%s\n' "$out"
}

cli_resolve() {  # 设置 CLI_VER / CLI_URL / CLI_SHA512
  local arch manifest parsed
  case "$(uname -m)" in
    x86_64|amd64)  arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) return 1 ;;
  esac
  manifest="$(curl_get -fsS -m 30 \
    "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/linux_${arch}.json" \
    2>/dev/null)" || return 1
  parsed="$(printf '%s' "$manifest" | python3 -c '
import json
import re
import sys

try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
v = d.get("version")
u = d.get("url")
s = d.get("sha512")
if not (isinstance(v, str) and re.match(r"^[0-9]+(?:\.[0-9]+)+$", v)):
    sys.exit(1)
if not (isinstance(u, str) and u.startswith("https://")):
    sys.exit(1)
if not (isinstance(s, str) and re.match(r"^[0-9a-fA-F]{128}$", s)):
    sys.exit(1)
print(v)
print(u)
print(s)
' 2>/dev/null)" || return 1
  CLI_VER="$(printf '%s\n' "$parsed" | sed -n '1p')"
  CLI_URL="$(printf '%s\n' "$parsed" | sed -n '2p')"
  CLI_SHA512="$(printf '%s\n' "$parsed" | sed -n '3p')"
  [[ -n "$CLI_VER" && -n "$CLI_URL" && -n "$CLI_SHA512" ]]
}

cli_cleanup() {
  local rc=$?
  trap '' EXIT INT TERM
  set +e
  [[ -n "$CLI_TMP" && -d "$CLI_TMP" ]] && rm -rf "$CLI_TMP"
  exit "$rc"
}

resolve_target_real() {  # $1=路径；符号链接解析成真实文件
  local p="$1" real
  if [[ -L "$p" ]]; then
    real="$(readlink -f "$p" 2>/dev/null || true)"
    [[ -n "$real" ]] && { printf '%s\n' "$real"; return 0; }
  fi
  printf '%s\n' "$p"
}

cli_prepare() {  # 下载、校验、解压并验版本；设置 CLI_NEW
  local dir tarball got_sha bad members newbin newver
  CLI_TARGET="$(resolve_target_real "$(cli_target_path)")"
  CLI_PREV="${CLI_TARGET}.prev"
  dir="$(dirname "$CLI_TARGET")"
  [[ -d "$dir" && -w "$dir" ]] || die "目录不可写：$dir（agy 可能在系统目录，请用有权限的方式更新）"
  CLI_TMP="$(mktemp -d "$dir/.agy-update.XXXXXX")" || die "建 agy 暂存目录失败"
  tarball="$CLI_TMP/agy.tar.gz"
  say "下载 agy CLI $CLI_VER"
  ok "$CLI_URL"
  if [[ -n "$DL_PROXY" ]]; then ok "经代理下载：$DL_PROXY"; fi
  curl_get -fL --retry 3 --retry-delay 2 -o "$tarball" "$CLI_URL" || die "下载失败"
  printf '    已下载 %s\n' "$(du -h "$tarball" | cut -f1)"
  got_sha="$(sha512sum "$tarball" | cut -d' ' -f1)"
  [[ "$got_sha" == "$CLI_SHA512" ]] || die "SHA512 不匹配！期望 $CLI_SHA512，实际 $got_sha"
  ok "SHA512 匹配（${got_sha:0:16}…）"

  bad="$(tar -tvzf "$tarball" 2>/dev/null | awk '{t=substr($0,1,1); if (t!="-") { print "不允许的成员类型：" t " " $0; exit }}')" \
    || die "读取压缩包目录失败（文件损坏？）"
  [[ -z "$bad" ]] || die "压缩包安全预检失败：$bad"
  members="$(tar -tzf "$tarball" 2>/dev/null)" || die "读取压缩包成员失败"
  [[ "$members" == "antigravity" ]] || die "压缩包内容异常（预期只有 antigravity）：$members"
  mkdir -p "$CLI_TMP/x"
  tar --no-same-owner --no-same-permissions -xzf "$tarball" -C "$CLI_TMP/x" antigravity || die "解压失败"
  newbin="$CLI_TMP/x/antigravity"
  [[ -f "$newbin" && ! -L "$newbin" ]] || die "解压后 antigravity 缺失或不是普通文件"
  chmod 755 "$newbin"
  newver="$(cli_cur_version "$newbin" || true)"
  [[ "$newver" == "$CLI_VER" ]] || die "解压出来的 agy 版本是 '$newver'，与目标 $CLI_VER 不符"
  ok "新二进制版本核对通过：$newver"
  CLI_NEW="$newbin"
}

upgrade_agy() {
  local target cur cnt
  target="$(resolve_target_real "$(cli_target_path)")"
  if [[ ! -x "$target" ]]; then
    warn "未安装 agy CLI（$target 不存在），跳过；安装：curl -fsSL https://antigravity.google/cli/install.sh | bash"
    return 0
  fi
  cur="$(cli_cur_version "$target" || true)"
  cli_resolve || die "取不到 agy 最新版本（官方 manifest 不可达或格式异常？）"
  say "agy CLI"
  printf '    当前 : %s\n    目标 : %s\n' "${cur:-未安装}" "$CLI_VER"
  if [[ -n "$cur" && "$cur" == "$CLI_VER" ]]; then ok "已经是最新，无需升级"; return 0; fi
  if [[ -n "$cur" ]] && ver_gt "$cur" "$CLI_VER"; then warn "当前 $cur 比官方 $CLI_VER 新，跳过"; return 0; fi

  trap cli_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  cli_prepare

  if (( DRY )); then
    say "dry-run 结束（agy 下载/校验/解压/版本核对通过，未替换）"
    rm -rf "$CLI_TMP"; CLI_TMP=""
    trap - EXIT INT TERM
    return 0
  fi

  say "替换 agy 二进制"
  if [[ -e "$CLI_TARGET" ]]; then
    rm -f "$CLI_PREV" 2>/dev/null || true
    if ! ln "$CLI_TARGET" "$CLI_PREV" 2>/dev/null; then
      cp -a "$CLI_TARGET" "$CLI_PREV" || die "备份旧 agy 失败（目标未被改动）"
    fi
  fi
  mv -f "$CLI_NEW" "$CLI_TARGET" || die "替换 agy 失败（旧版本仍可用）"
  trap - EXIT INT TERM
  rm -rf "$CLI_TMP"; CLI_TMP=""
  ok "已升级 agy：${cur:-未安装} → $(cli_cur_version "$CLI_TARGET" || echo '?')"
  echo "    旧版本保留在 $CLI_PREV（回滚：./bin/update-gacc.sh --rollback --only agy）"
  cnt="$(ps -eo comm= 2>/dev/null | awk '$1=="agy"{n++} END{print n+0}')"
  if (( cnt > 0 )); then
    warn "检测到 $cnt 个 agy 进程在运行：它们继续用旧二进制，新启动的才用新版本"
  fi
}

rollback_agy() {
  local target cur
  target="$(resolve_target_real "$(cli_target_path)")"
  CLI_TARGET="$target"
  CLI_PREV="${target}.prev"
  if [[ ! -f "$CLI_PREV" || -L "$CLI_PREV" ]]; then
    warn "没有 agy 回滚点（$CLI_PREV 不存在），跳过"
    return 0
  fi
  cur="$(cli_cur_version "$CLI_TARGET" || echo '?')"
  say "回滚 agy CLI"
  printf '    当前 : %s\n    回滚到 : %s\n' "$cur" "$(cli_cur_version "$CLI_PREV" || echo '?')"
  mv -f "$CLI_PREV" "$CLI_TARGET" || die "agy 回滚失败"
  ok "已回滚 agy 到 $(cli_cur_version "$CLI_TARGET" || echo '?')"
}

# ---------------------------------------------------------------- 检查 / 入口
upgrade_ff() {
  if [[ ! -f "$ROOT/firefox/application.ini" ]]; then
    warn "未找到便携版 Firefox（$ROOT/firefox/application.ini），跳过"
    return 0
  fi
  local -a args=()
  (( AUTO )) && args+=(--auto)
  (( DRY )) && args+=(--dry-run)
  [[ -n "$DL_PROXY" ]] && args+=(--proxy "$DL_PROXY")
  "$ROOT/bin/update-firefox.sh" ${args[@]+"${args[@]}"}
}

rollback_ff() {
  if [[ ! -f "$ROOT/firefox/application.ini" && ! -d "$ROOT/firefox.prev" ]]; then
    warn "没有便携版 Firefox 可回滚，跳过"
    return 0
  fi
  if (( AUTO )); then
    stop_all_ff
    sleep 1
  fi
  "$ROOT/bin/update-firefox.sh" --rollback
}

check_row() {
  printf '%-18s %-14s %-14s %s\n' "$1" "$2" "$3" "$4"
}

do_check() {
  local rc=0
  local cur latest
  printf '\n%-18s %-14s %-14s %s\n' "组件" "当前" "最新" "状态"
  if selected ff; then
    cur="$(ff_cur_version || true)"
    latest="$(ff_latest_version || true)"
    if [[ -z "$cur" ]]; then
      check_row "Firefox" "—" "${latest:-—}" "未安装"
    elif [[ -z "$latest" ]]; then
      check_row "Firefox" "$cur" "—" "查询失败"
      rc=1
    elif [[ "$cur" == "$latest" ]]; then
      check_row "Firefox" "$cur" "$latest" "已是最新"
    elif ver_gt "$cur" "$latest"; then
      check_row "Firefox" "$cur" "$latest" "本地较新"
    else
      check_row "Firefox" "$cur" "$latest" "可升级"
    fi
  fi
  if selected gui; then
    local gdir gcur glatest
    gdir="$(gui_dir || true)"
    if [[ -z "$gdir" ]]; then
      check_row "Antigravity GUI" "—" "—" "未安装"
    else
      gcur="$(gui_cur_version "$gdir" || true)"
      if gui_resolve; then glatest="$GUI_VER"; else glatest=""; fi
      if [[ -z "$gcur" ]]; then
        check_row "Antigravity GUI" "—" "${glatest:-—}" "版本读取失败"
        rc=1
      elif [[ -z "$glatest" ]]; then
        check_row "Antigravity GUI" "$gcur" "—" "查询失败"
        rc=1
      elif [[ "$gcur" == "$glatest" ]]; then
        check_row "Antigravity GUI" "$gcur" "$glatest" "已是最新"
      elif ver_gt "$gcur" "$glatest"; then
        check_row "Antigravity GUI" "$gcur" "$glatest" "本地较新"
      else
        check_row "Antigravity GUI" "$gcur" "$glatest" "可升级"
      fi
    fi
  fi
  if selected agy; then
    local target acur alatest
    target="$(cli_target_path)"
    if [[ ! -x "$target" ]]; then
      check_row "agy CLI" "—" "—" "未安装"
    else
      acur="$(cli_cur_version "$target" || true)"
      if cli_resolve; then alatest="$CLI_VER"; else alatest=""; fi
      if [[ -z "$acur" ]]; then
        check_row "agy CLI" "—" "${alatest:-—}" "版本读取失败"
        rc=1
      elif [[ -z "$alatest" ]]; then
        check_row "agy CLI" "$acur" "—" "查询失败"
        rc=1
      elif [[ "$acur" == "$alatest" ]]; then
        check_row "agy CLI" "$acur" "$alatest" "已是最新"
      elif ver_gt "$acur" "$alatest"; then
        check_row "agy CLI" "$acur" "$alatest" "本地较新"
      else
        check_row "agy CLI" "$acur" "$alatest" "可升级"
      fi
    fi
  fi
  echo
  echo "升级全部：./bin/update-gacc.sh --auto      只升部分：./bin/update-gacc.sh --only gui,agy"
  echo "（--check 只看版本，不做任何改动）"
  return "$rc"
}

make_shortcut() {
  local d="$HOME/.local/share/applications" rc=0
  local exec_line="$ROOT/bin/update-gacc.sh --auto"
  if [[ "$ROOT" == *" "* ]]; then
    exec_line="\"$ROOT/bin/update-gacc.sh\" --auto"
  fi
  if mkdir -p "$d" 2>/dev/null && cat > "$d/update-gacc.desktop" <<DESK 2>/dev/null
[Desktop Entry]
Type=Application
Version=1.0
Name=升级 gacc（Firefox + Antigravity）
Comment=一键升级便携版 Firefox、Antigravity GUI 与 agy CLI（会先关闭运行中的程序）
Exec=$exec_line
Icon=system-software-update
Terminal=true
Categories=System;
DESK
  then
    ok "Linux 入口：$d/update-gacc.desktop（运行时会开终端窗口）"
    if [[ -e "$d/update-firefox.desktop" ]]; then
      rm -f "$d/update-firefox.desktop" 2>/dev/null \
        && ok "已移除旧的 update-firefox.desktop（统一入口替代）" \
        || warn "旧入口 $d/update-firefox.desktop 删不掉，请手动删除以免重名"
    fi
  else
    warn "写不进 $d（权限？），跳过 Linux 入口"
    rc=1
  fi
  if command -v powershell.exe >/dev/null 2>&1; then
    local ps distro ps_path ps_distro
    distro="${WSL_DISTRO_NAME:-Ubuntu}"
    ps_path="$ROOT/bin/update-gacc.sh"
    ps_path="${ps_path//\'/\'\'}"
    ps_distro="${distro//\'/\'\'}"
    ps="$(mktemp --suffix=.ps1)" || { warn "mktemp 失败，跳过 Windows 桌面图标"; return 1; }
    printf '\xef\xbb\xbf' > "$ps"
    cat >> "$ps" <<PSEOF
\$ErrorActionPreference = 'Stop'
\$desktop = [Environment]::GetFolderPath('Desktop')
\$wsl = Join-Path \$env:SystemRoot 'System32\wsl.exe'
\$sh = New-Object -ComObject WScript.Shell
\$lnk = Join-Path \$desktop 'Update gacc.lnk'
\$s = \$sh.CreateShortcut(\$lnk)
\$s.TargetPath = \$wsl
\$s.Arguments = '-d ' + '$ps_distro' + ' -e "' + '$ps_path' + '" --auto'
\$s.WorkingDirectory = \$env:USERPROFILE
\$s.IconLocation = "\$env:SystemRoot\System32\shell32.dll,238"
\$s.Description = 'Upgrade portable Firefox, Antigravity GUI and agy CLI'
\$s.Save()
Write-Output ('created: ' + \$lnk)
\$old = Join-Path \$desktop 'Update Firefox.lnk'
if (Test-Path \$old) { Remove-Item \$old -Force; Write-Output ('removed: ' + \$old) }
PSEOF
    if ! powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(wslpath -w "$ps")" 2>&1 | tr -d '\r' | sed 's/^/    /'; then
      warn "创建 Windows 桌面快捷方式失败"
      rc=1
    fi
    rm -f "$ps"
  else
    warn "没有 powershell.exe，跳过 Windows 桌面图标"
  fi
  return "$rc"
}

if (( CHECK )); then
  do_check
  exit $?
fi
if (( MAKE_SHORTCUT )); then
  make_shortcut
  exit $?
fi

if (( ROLLBACK || ! DRY )); then
  command -v flock >/dev/null 2>&1 || die "需要 flock（util-linux）"
  command -v python3 >/dev/null 2>&1 || die "需要 python3（解析 GUI app.asar 与官方 manifest）"
  LOCK="$ROOT/.gacc-update.lock"
  exec 9>"$LOCK"
  flock -n 9 || die "另一个 update-gacc 正在跑（锁：$LOCK）"
fi

RC=0
if (( ROLLBACK )); then
  if selected ff;  then ( rollback_ff )  || RC=1; fi
  if selected gui; then ( rollback_gui ) || RC=1; fi
  if selected agy; then ( rollback_agy ) || RC=1; fi
else
  if selected ff;  then ( upgrade_ff )  || RC=1; fi
  if selected gui; then ( upgrade_gui ) || RC=1; fi
  if selected agy; then ( upgrade_agy ) || RC=1; fi
fi

if (( RC == 0 )); then
  printf '\n\033[32m✔ 完成\033[0m\n'
else
  printf '\n\033[31m✘ 部分组件失败，见上方输出\033[0m\n' >&2
fi
exit "$RC"
