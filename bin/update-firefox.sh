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

say()  { printf '\n\033[32m==>\033[0m %s\n' "$*"; }
ok()   { printf '    \033[32m✔\033[0m %s\n' "$*"; }
warn() { printf '    \033[33m!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31m✘ %s\033[0m\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check)   CHECK=1; shift ;;
    --dry-run) DRY=1; shift ;;
    --rollback) ROLLBACK=1; shift ;;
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

# ---------------------------------------------------------------- 回滚
if (( ROLLBACK )); then
  [[ -d "$PREV" ]] || die "没有 $PREV，无版本可回滚"
  running && die "还有浏览器在运行，先全部关掉"
  mv "$DIR" "$DIR.broken.$(date +%s)"
  mv "$PREV" "$DIR"
  ok "已回滚到 $(cur_version "$DIR")"
  exit 0
fi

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

running && die "还有 Firefox 在运行：先全部关掉（./bin/gacc N --stop），否则目录替换会失败"

# ---------------------------------------------------------------- 下载 + 校验
URL="${BASE_URL}/${VERSION}/linux-x86_64/${LANG_}/firefox-${VERSION}.tar.xz"
SUMS="${BASE_URL}/${VERSION}/SHA256SUMS"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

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
WANT="$(awk -v rel="$REL" 'index($0, rel){print $1; exit}' "$TMP/SHA256SUMS")"
[[ -n "$WANT" ]] || die "SHA256SUMS 里找不到 $REL"
GOT="$(sha256sum "$TMP/firefox.tar.xz" | cut -d' ' -f1)"
[[ "$GOT" == "$WANT" ]] || die "SHA256 不匹配！期望 $WANT，实际 $GOT"
ok "匹配（${GOT:0:16}…）"

say "解压并验证版本"
tar xJf "$TMP/firefox.tar.xz" -C "$TMP"
[[ -x "$TMP/firefox/firefox" ]] || die "解压后没有 firefox 可执行文件"
NEWVER="$(cur_version "$TMP/firefox")"
[[ "$NEWVER" == "$VERSION" ]] || die "解压出来的版本是 $NEWVER，与目标 $VERSION 不符"
ok "新目录版本 $NEWVER"

if (( DRY )); then
  say "dry-run 结束（下载/校验/解压都通过，未替换）"
  exit 0
fi

# ---------------------------------------------------------------- 替换
say "替换目录"
[[ -d "$PREV" ]] && rm -rf "$PREV"
mv "$DIR" "$PREV"
if ! mv "$TMP/firefox" "$DIR"; then
  mv "$PREV" "$DIR"
  die "替换失败，已还原"
fi
ok "已升级：$CUR → $(cur_version "$DIR")"
echo "    旧版本保留在 $(basename "$PREV")/，可 --rollback 回滚"
echo "    下一步：./bin/gacc <n> 启动（profile 与登录态不受影响）"
echo "    注意：UA 会变成新的版本号，这是正常用户的行为；不要只升一部分账户"
