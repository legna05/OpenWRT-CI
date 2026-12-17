#!/bin/bash
# SPDX-License-Identifier: MIT
#
# 在 CI 内实测下载到的 7.4-rc6 源码包 sha256，回填到
# kernel/linux-7.4-rc6/kernel-7.4 后再次触发同一工作流。
#
# 输入环境变量：WRT（源码树）、GITHUB_WORKSPACE（仓库根目录）。
# 由 WRT-CORE 在 "Check Kernel Tarball Hash (7.4-rc6)" 步骤调用。

set -euo pipefail

KERNEL_VER=7.4
KERNEL_RC=rc6
# 仓库里存放记录的目录名保持不变
KERNEL_NAME=linux-${KERNEL_VER}-${KERNEL_RC}
# 内核实际上报的 release / 源码包名：7.4.0-rc6（不是 7.4-rc6，见 apply 脚本注释）
VERSION=7.4.0-${KERNEL_RC}

PARENT_DIR=${GITHUB_WORKSPACE:-$(cd "$(dirname "$0")/.." && pwd)}
FILE=$PARENT_DIR/kernel/$KERNEL_NAME/kernel-$KERNEL_VER

# 与 WRT-CORE / init 中的判定保持一致：只对本分支启用的目标生效
TARGET=${WRT_TARGET:-}
case "$TARGET" in
	ipq53xx|ipq60xx|x86) ;;
	*) echo "TARGET=$TARGET 不使用 7.4-rc6，跳过"; exit 0 ;;
esac

# 源码包：先找 CI 预下载的 dl/，再找 mk 下载好的 dl/，最后用本机缓存
sha=
for f in "$GITHUB_WORKSPACE/dl/linux-$VERSION.tar.gz" \
	"$WRT/dl/linux-$VERSION.tar.gz"; do
	[ -s "$f" ] || continue
	sha=$(sha256sum "$f" | cut -d' ' -f1)
	break
done
if [ -z "$sha" ]; then
	echo "error: 找不到 linux-$VERSION.tar.gz，无法计算 sha256" >&2
	echo "       git.kernel.org 的 t/ 快照 URL 在部分网络下会返回空包，检查：$GITHUB_WORKSPACE/dl/" >&2
	exit 1
fi

recorded=$(grep -oP "^LINUX_KERNEL_HASH-$VERSION = \K\S*" "$FILE" || true)
if [ "$recorded" = "$sha" ]; then
	echo "7.4-rc6 sha256 已是最新：$sha"
	exit 0
fi

sed -i "/^LINUX_KERNEL_HASH-$VERSION =/d" "$FILE"
printf 'LINUX_KERNEL_HASH-%s = %s\n' "$VERSION" "$sha" >> "$FILE"
echo "7.4-rc6 sha256 已回填：$sha"
