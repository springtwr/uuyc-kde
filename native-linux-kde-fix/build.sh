#!/bin/sh
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
[ "$(uname -s)" = Linux ] || { printf '%s\n' '需要 Linux。' >&2; exit 1; }
for tool in cc pkg-config wayland-scanner bash; do
    command -v "$tool" >/dev/null || { printf '缺少构建工具：%s\n' "$tool" >&2; exit 1; }
done
pkg-config --exists dbus-1 wayland-client x11 xfixes
mkdir -p "$root/build/helpers"
# makepkg 会通过 CFLAGS/LDFLAGS 注入 hardening 参数；单独运行 build.sh 时使用默认值。
cflags=${CFLAGS:--O2}
ldflags=${LDFLAGS:--Wl,-z,relro,-z,now}
# shellcheck disable=SC2086,SC2046
cc -shared -fPIC $cflags -Wall -Wextra -Werror \
    $(pkg-config --cflags dbus-1) "$root/src/uuyc_kde_bus.c" \
    -o "$root/build/helpers/bus.so" \
    $ldflags -Wl,--no-as-needed $(pkg-config --libs dbus-1) -Wl,--as-needed -ldl -pthread
bash "$root/scripts/build-clipboard-bridge.sh" "$root/build/helpers"
printf '%s\n' '已生成 build/helpers/bus.so 与 build/helpers/uu-clipboard-bridge。'
