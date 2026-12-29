#!/usr/bin/env bash
# 下载官方当前版本的 deb，更新 PKGBUILD 与上游版本记录，并做本地构建验证。
# 只修改工作区和可选地在本地创建 commit/tag，不会 push。
set -Eeuo pipefail

endpoint='https://api.nrd.nie.163.com/api/v1/release/dl/8?channel=gwqd'
root=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
pkgbuild="$root/packaging/arch/PKGBUILD"
state_file="$root/packaging/upstream-deb-version"
deb_cache_dir="$root/packaging/arch"

build=1
commit=0
target=''

usage() {
    cat <<'EOF'
用法：./scripts/prepare-release.sh [选项] [上游 deb 版本]

选项：
  --no-build   只更新 PKGBUILD 和状态文件，不执行 makepkg 构建
  --commit     在本地创建 commit 和 tag（不会 push）
  -h, --help   显示帮助

不传版本时使用官方接口当前返回的版本。
EOF
}

die() {
    echo "错误：$*" >&2
    exit 1
}

while (($#)); do
    case "$1" in
        --no-build) build=0 ;;
        --commit) commit=1 ;;
        -h|--help) usage; exit 0 ;;
        --*) echo "未知选项：$1" >&2; usage >&2; exit 2 ;;
        *)
            [ -z "$target" ] || die "只能指定一个上游版本"
            target=$1
            ;;
    esac
    shift
done

for tool in curl bsdtar sha256sum sed awk git makepkg; do
    command -v "$tool" >/dev/null || die "缺少工具：$tool"
done

[ -f "$pkgbuild" ] || die "找不到 $pkgbuild"
[ -f "$state_file" ] || die "找不到 $state_file"

if ! git -C "$root" diff --quiet || ! git -C "$root" diff --cached --quiet; then
    die "当前仓库有未提交改动，请先提交或暂存后再准备发布"
fi

location=$(curl -fsSI --retry 3 --retry-delay 2 --max-time 30 "$endpoint" |
    tr -d '\r' |
    awk 'tolower($1) == "location:" { print $2; exit }')
upstream=$(printf '%s\n' "$location" |
    sed -n 's|.*/nrd-uuyc_\([^/?#]*\)_amd64\.deb.*|\1|p')
[ -n "$upstream" ] || die "无法从 Location 解析上游版本：$location"
[[ "$upstream" =~ ^[0-9][0-9A-Za-z.+~]*(-[0-9]+)?$ ]] ||
    die "上游版本格式异常：$upstream"

if [ -n "$target" ] && [ "$target" != "$upstream" ]; then
    die "官方接口当前版本为 $upstream，不是你指定的 $target"
fi

current_deb_version=$(tr -d '[:space:]' < "$state_file")
if [ "$upstream" = "$current_deb_version" ]; then
    echo "已记录的上游版本 $current_deb_version 与官方一致，无需更新。"
    echo "如果只是想重新构建，可直接运行：cd packaging/arch && makepkg -f"
    exit 0
fi

deb_version=$upstream
if [[ "$deb_version" =~ ^(.+)-([0-9]+)$ ]]; then
    new_pkgver=${BASH_REMATCH[1]}
    deb_revision=${BASH_REMATCH[2]}
else
    new_pkgver=$deb_version
    deb_revision=''
fi
[[ "$new_pkgver" =~ ^[0-9A-Za-z._+]+$ ]] ||
    die "无法把上游版本 $deb_version 用作 Arch pkgver"
[[ -z "$deb_revision" || "$deb_revision" =~ ^[0-9]+$ ]] ||
    die "无法解析上游 Debian revision：$deb_version"

old_pkgver=$(sed -n 's/^pkgver=//p' "$pkgbuild" | head -n 1)
old_pkgrel=$(sed -n 's/^pkgrel=//p' "$pkgbuild" | head -n 1)
[[ "$old_pkgrel" =~ ^[0-9]+$ ]] || die "无法从 PKGBUILD 解析 pkgrel：$old_pkgrel"
if [ "$new_pkgver" != "$old_pkgver" ]; then
    new_pkgrel=1
else
    new_pkgrel=$((old_pkgrel + 1))
fi

tag="v${new_pkgver}-${new_pkgrel}"
if [ "$commit" -eq 1 ] && git -C "$root" rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
    die "tag $tag 已存在，无法创建"
fi

workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT
deb_file="$workdir/uuyc-bin-${new_pkgver}.deb"

echo "下载上游 deb：$deb_version"
curl -fsSL --retry 3 --retry-delay 2 --max-time 300 "$endpoint" -o "$deb_file"

control_member=$(bsdtar -tf "$deb_file" |
    sed -n '/^control\.tar\./ { p; q; }')
[ -n "$control_member" ] || die "在 deb 中找不到 control.tar.*"
actual_deb_version=$(bsdtar -xf "$deb_file" -O "$control_member" |
    bsdtar -xOf - ./control |
    awk '/^Version:/ { sub(/^Version:[[:space:]]*/, ""); print; exit }')
[ "$actual_deb_version" = "$deb_version" ] ||
    die "deb control Version ($actual_deb_version) 与文件名版本 ($deb_version) 不一致"

deb_sha=$(sha256sum "$deb_file" | awk '{print $1}')

new_pkgbuild="$workdir/PKGBUILD"
sed -E \
    -e "s|^pkgver=.*|pkgver=${new_pkgver}|" \
    -e "s|^pkgrel=.*|pkgrel=${new_pkgrel}|" \
    -e "0,/^[[:space:]]+'[0-9a-fA-F]+'/{s|^([[:space:]]+)'[0-9a-fA-F]+'|\1'${deb_sha}'|}" \
    "$pkgbuild" > "$new_pkgbuild"

grep -qx "pkgver=${new_pkgver}" "$new_pkgbuild" || die "更新 pkgver 失败"
grep -qx "pkgrel=${new_pkgrel}" "$new_pkgbuild" || die "更新 pkgrel 失败"
if ! grep -q "'${deb_sha}'" "$new_pkgbuild"; then
    die "更新 deb sha256sums 失败"
fi

bash -n "$new_pkgbuild"
install -m644 "$deb_file" "$deb_cache_dir/uuyc-bin-${new_pkgver}.deb"
install -m644 "$new_pkgbuild" "$pkgbuild"
printf '%s\n' "$deb_version" > "$state_file"

(
    cd "$root/packaging/arch"
    makepkg --printsrcinfo >/dev/null
)

if [ "$build" -eq 1 ]; then
    echo "执行本地构建..."
    (
        cd "$root/packaging/arch"
        makepkg -f --noconfirm
    )
fi

echo
echo "已更新："
echo "  packaging/arch/PKGBUILD -> ${new_pkgver}-${new_pkgrel}"
echo "  packaging/upstream-deb-version -> ${deb_version}"
echo
git -C "$root" --no-pager diff -- packaging/arch/PKGBUILD packaging/upstream-deb-version

if [ "$commit" -eq 1 ]; then
    git -C "$root" add packaging/arch/PKGBUILD packaging/upstream-deb-version
    git -C "$root" commit -m "chore: 更新打包版本到 ${new_pkgver}-${new_pkgrel}"
    git -C "$root" tag -a "$tag" -m "uuyc-kde ${new_pkgver}-${new_pkgrel}"
    echo
    echo "已在本地创建 commit 和 tag ${tag}，尚未 push。"
fi

branch=$(git -C "$root" branch --show-current)
[ -n "$branch" ] || branch='main'
echo
echo "下一步（由你本地执行）："
if [ "$commit" -eq 0 ]; then
    echo "  git add packaging/arch/PKGBUILD packaging/upstream-deb-version"
    echo "  git commit -m 'chore: 更新打包版本到 ${new_pkgver}-${new_pkgrel}'"
    echo "  git tag -a ${tag} -m 'uuyc-kde ${new_pkgver}-${new_pkgrel}'"
fi
echo "  git push origin ${branch}"
echo "  git push origin ${tag}"
