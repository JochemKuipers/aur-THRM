#!/usr/bin/env bash
# Rebuild PKGBUILD/.SRCINFO from upstream PKGBUILD + the portable release.
set -euo pipefail

cd "$(dirname "$0")"

UPSTREAM_REPO="${UPSTREAM_REPO:-TIANLI0/THRM}"
api="${GITHUB_API_URL:-https://api.github.com}/repos/${UPSTREAM_REPO}/releases/latest"

curl_auth=()
if [[ -n "${GITHUB_TOKEN:-}" ]]; then
  curl_auth=(-H "Authorization: Bearer ${GITHUB_TOKEN}" -H "X-GitHub-Api-Version: 2022-11-28")
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

http_code=$(curl -sS "${curl_auth[@]}" -o "$tmp/latest.json" -w "%{http_code}" "$api" || true)
case "$http_code" in
  200) ;;
  404)
    echo "upstream ${UPSTREAM_REPO} has no latest release (HTTP 404); leaving package unchanged" >&2
    exit 0
    ;;
  *)
    echo "failed to resolve latest release for ${UPSTREAM_REPO}: HTTP ${http_code:-curl-error}" >&2
    [[ -s "$tmp/latest.json" ]] && cat "$tmp/latest.json" >&2
    exit 1
    ;;
esac

tag=$(jq -r '.tag_name // empty' "$tmp/latest.json")
[[ -n "$tag" && "$tag" != null ]] || { echo "failed to resolve latest tag" >&2; exit 1; }
ver="${tag#v}"
ver="${ver#V}"

echo "syncing $ver from upstream PKGBUILD"

curl -fsSL "https://raw.githubusercontent.com/${UPSTREAM_REPO}/v${ver}/PKGBUILD" -o "$tmp/up.PKGBUILD"
curl -fsSL "https://github.com/${UPSTREAM_REPO}/releases/download/v${ver}/THRM-linux-amd64-portable.tar.gz" -o "$tmp/portable.tar.gz"
curl -fsSL "https://raw.githubusercontent.com/${UPSTREAM_REPO}/v${ver}/packaging/linux/thrm.desktop" -o "$tmp/thrm.desktop"
curl -fsSL "https://raw.githubusercontent.com/${UPSTREAM_REPO}/v${ver}/LICENSE" -o "$tmp/LICENSE"

tar_sum=$(sha256sum "$tmp/portable.tar.gz" | awk '{print $1}')
desk_sum=$(sha256sum "$tmp/thrm.desktop" | awk '{print $1}')
lic_sum=$(sha256sum "$tmp/LICENSE" | awk '{print $1}')

python3 - "$tmp/up.PKGBUILD" "$ver" "$tar_sum" "$desk_sum" "$lic_sum" "$UPSTREAM_REPO" <<'PY'
import re, sys
from pathlib import Path

up, ver, tar_sum, desk_sum, lic_sum, upstream = sys.argv[1:7]
text = Path(up).read_text()

text = re.sub(
    r"^# Maintainer:.*",
    "# Maintainer: Jochem Kuipers <jochem@kuipers.cc>\n# Upstream: TIANLI0 <wutianli@tianli0.top>",
    text,
    count=1,
    flags=re.M,
)
text = re.sub(
    r"(?:^# 版本.*\n(?:^# .*\n)*)?^pkgver=.*\n(?:: \"\$\{pkgver:=0\.0\.0\}\"\n)?",
    f"pkgver={ver}\n",
    text,
    count=1,
    flags=re.M,
)
text = re.sub(
    r"(?:^# This PKGBUILD.*\n(?:^# .*\n)*)?^source=\([^)]*\)\nsha256sums=\([^)]*\)\n",
    f"""source=(
  "THRM-linux-amd64-portable-${{pkgver}}.tar.gz::https://github.com/{upstream}/releases/download/v${{pkgver}}/THRM-linux-amd64-portable.tar.gz"
  "thrm.desktop::https://raw.githubusercontent.com/{upstream}/v${{pkgver}}/packaging/linux/thrm.desktop"
  "LICENSE::https://raw.githubusercontent.com/{upstream}/v${{pkgver}}/LICENSE"
)
sha256sums=(
  '{tar_sum}'
  '{desk_sum}'
  '{lic_sum}'
)

prepare() {{
  mv "$srcdir/THRM-linux-amd64/thrm" "$srcdir/thrm"
  mv "$srcdir/THRM-linux-amd64/thrm-core" "$srcdir/thrm-core"
  mv "$srcdir/THRM-linux-amd64/99-flydigi-fan.rules" "$srcdir/99-flydigi-fan.rules"
  mv "$srcdir/THRM-linux-amd64/appicon.png" "$srcdir/thrm.png"
}}

""",
    text,
    count=1,
    flags=re.M,
)

text = re.sub(
    r'^([ \t]*install -Dm755 "\$\{srcdir\}/)thrm-rapl-helper(" "\$\{pkgdir\}/usr/bin/thrm-rapl-helper")',
    r"\1THRM-linux-amd64/thrm-rapl-helper\2",
    text,
    count=1,
    flags=re.M,
)

current = Path("PKGBUILD")
if current.exists():
    old_text = current.read_text()
    old_ver = re.search(r"^pkgver=(.+)$", old_text, re.M)
    old_rel = re.search(r"^pkgrel=(\d+)$", old_text, re.M)
    new_rel = re.search(r"^pkgrel=(\d+)$", text, re.M)
    if old_ver and old_ver.group(1) == ver and old_rel and new_rel:
        if int(old_rel.group(1)) > int(new_rel.group(1)):
            text = re.sub(
                r"^pkgrel=\d+$",
                f"pkgrel={old_rel.group(1)}",
                text,
                count=1,
                flags=re.M,
            )

Path("PKGBUILD").write_text(text)
PY

printsrcinfo() {
  if command -v makepkg >/dev/null 2>&1; then
    if [[ "$(id -u)" == 0 ]]; then
      local d
      d=$(mktemp -d)
      cp PKGBUILD "$d/"
      id srcinfo >/dev/null 2>&1 || useradd -M -N -s /bin/bash srcinfo
      chown srcinfo "$d" "$d/PKGBUILD"
      (cd "$d" && su srcinfo -c 'makepkg --printsrcinfo')
    else
      makepkg --printsrcinfo
    fi
  elif command -v docker >/dev/null 2>&1; then
    docker run --rm -v "$PWD/PKGBUILD":/pkg/PKGBUILD:ro -w /pkg archlinux:base-devel \
      bash -c 'useradd -M -N -s /bin/bash srcinfo && install -d -o srcinfo /tmp/p && cp /pkg/PKGBUILD /tmp/p && cd /tmp/p && su srcinfo -c "makepkg --printsrcinfo"'
  else
    echo "need makepkg or docker to generate .SRCINFO" >&2
    exit 1
  fi
}

printsrcinfo > .SRCINFO.tmp
mv .SRCINFO.tmp .SRCINFO
echo "updated to $ver"
