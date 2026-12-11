#!/bin/bash
# SPDX-License-Identifier: MIT
#
# 方案一：通过上游的 KERNEL_TESTING_PATCHVER / CONFIG_TESTING_KERNEL 机制，
# 把本分支选中的 ARM64 目标切到 Linux 7.4-rc6 测试内核，其余目标维持 6.18。
#
# WRT-CORE 中位于 "Diy Step 2"（feeds update 之后、"Custom Settings" 之前），
# 因此可以直接修改 $WRT/wrt 里的目标 Makefile；$GENERIC.txt 由函数
# 7.4_append_testing_config 在 Custom Settings 阶段调用。
#
# 环境变量（由 WRT-CORE 导出，本脚本也支持单独运行）：
#   WRT_CONFIG   Config/*.txt 名称，例如 IPQ53XX / IPQ60XX-WIFI-YES / X86
#   WRT_TARGET   由 WRT-CORE 从 Config 中解析出的 TARGET 名，例如 ipq53xx
#   WRT          wrt 源码工作目录（WRT-CORE 里为 $GITHUB_WORKSPACE/wrt）
#
# 可调参数：
#   KERNEL_74_TARGETS  逗号分隔的 TARGET 列表，默认 x86。
#                      上游 VIKINGYFY/immortalwrt 的 main 分支没有 ipq53xx/ipq60xx
#                      目标目录（只有 owrt 分支有），所以 main 基线下默认只启用 x86。
#                      若把 BRANCH 换回 owrt，可设为 ipq53xx,ipq60xx,x86；写 all 则全部启用。
#   KERNEL_74_FORCE=1  即使 TARGET 不在 KERNEL_74_TARGETS 里也强制启用。

set -euo pipefail

KERNEL_VER=7.4
KERNEL_RC=rc6
KERNEL_NAME=linux-${KERNEL_VER}-${KERNEL_RC}
KERNEL_74_TARGETS=${KERNEL_74_TARGETS:-x86}

PARENT_DIR=${PARENT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}
WRT=${WRT:-$PARENT_DIR/wrt}
[ -d "$WRT/target/linux" ] || { echo "error: 未找到 OpenWrt 源码树：$WRT" >&2; exit 1; }

TARGET=${WRT_TARGET:-}
if [ -z "$TARGET" ] && [ -n "${WRT_CONFIG:-}" ]; then
	TARGET=$(grep -m 1 -oP '^CONFIG_TARGET_\K[^=_]+(?==y)' "$PARENT_DIR/Config/$WRT_CONFIG.txt" || true)
fi
[ -n "$TARGET" ] || { echo "error: 无法确定 WRT_TARGET" >&2; exit 1; }

is_enabled() {
	[ "${KERNEL_74_FORCE:-0}" = "1" ] && return 0
	case ",$KERNEL_74_TARGETS," in
		*,all,*) return 0 ;;
		*",$1,"*) return 0 ;;
	esac
	return 1
}

# 目标 Makefile 缺少 KERNEL_TESTING_PATCHVER 时补上，重复执行不会累加。
patch_testing_patchver() {
	local target=$1 mk="$WRT/target/linux/$1/Makefile"
	grep -q '^KERNEL_TESTING_PATCHVER[[:space:]]*:=\?[[:space:]]*' "$mk" || {
		sed -i "/^KERNEL_PATCHVER[[:space:]]*:=/a KERNEL_TESTING_PATCHVER := $KERNEL_VER" "$mk"
		echo "    $target: 已写入 KERNEL_TESTING_PATCHVER := $KERNEL_VER"
	}
}

# 1) 测试内核要能被解析：target/linux/generic/kernel-7.4
#    kernel-version.mk 会对 KERNEL_TESTING_PATCHVER 做同样的存在性检查。
install_generic_kernel_details() {
	mkdir -p "$WRT/target/linux/generic"
	cp -f "$PARENT_DIR/kernel/$KERNEL_NAME/kernel-7.4" \
		"$WRT/target/linux/generic/kernel-$KERNEL_VER"
	echo "    generic/kernel-$KERNEL_VER 已就位"
}

# 2) 测试内核的补丁/配置目录。
#    include/target.mk 优先取 *-$(KERNEL_PATCHVER) 目录，缺失时回退到
#    backport/pending/hack 或 config-default；VM 里没有源仓库时，仅当目标
#    能够干净回退才允许继续（CI 里会用 Scripts/sync-kernel-74-tree.sh 预先生成）。
materialize_74_tree() {
	local target=$1
	local gt="$WRT/target/linux/generic" tt="$WRT/target/linux/$target"
	for kind in backport pending hack; do
		if [ -d "$gt/$kind-$KERNEL_VER" ]; then
			echo "    generic/$kind-$KERNEL_VER 已存在，跳过"
		elif [ -d "$gt/$kind" ]; then
			cp -a "$gt/$kind" "$gt/$kind-$KERNEL_VER"
			echo "    generic/$kind empty -> 用 $kind/ 生成 $kind-$KERNEL_VER"
		elif [ -d "$gt/$kind-6.18" ]; then
			cp -a "$gt/$kind-6.18" "$gt/$kind-$KERNEL_VER"
			echo "    generic/$kind-6.18 -> $kind-$KERNEL_VER"
		else
			echo "warning: generic 缺少 $kind-6.18，7.4 将没有该组补丁" >&2
		fi
	done
	if [ -d "$tt/patches-$KERNEL_VER" ]; then
		echo "    $target/patches-$KERNEL_VER 已存在，跳过"
	elif [ -d "$tt/patches-6.18" ]; then
		cp -a "$tt/patches-6.18" "$tt/patches-$KERNEL_VER"
		echo "    $target/patches-6.18 -> patches-$KERNEL_VER"
	else
		echo "warning: $target 缺少 patches-6.18，7.4 将没有平台补丁" >&2
	fi
	if [ ! -f "$tt/config-$KERNEL_VER" ] && [ -f "$tt/config-6.18" ]; then
		cp -f "$tt/config-6.18" "$tt/config-$KERNEL_VER"
		echo "    $target/config-6.18 -> config-$KERNEL_VER"
	fi
}

# 3) Custom Settings 阶段（cat Config/GENERAL.txt >> .config 之前）追加一行，
#    用来打开 CONFIG_TESTING_KERNEL。
7.4_append_testing_config() {
	is_enabled "${WRT_TARGET:-}" || return 0
	grep -q '^CONFIG_TESTING_KERNEL=y$' "$WRT/.config" 2>/dev/null ||
		cat "$PARENT_DIR/kernel/$KERNEL_NAME/CONFIG.TESTING" >> "$WRT/.config"
}

if is_enabled "$TARGET"; then
	echo "启用测试内核 $KERNEL_VER-$KERNEL_RC（TARGET=$TARGET, CONFIG=${WRT_CONFIG:-?}）"
	install_generic_kernel_details
	materialize_74_tree "$TARGET"
	patch_testing_patchver "$TARGET"
	7.4_append_testing_config
	echo "完成：$WRT_CONFIG 将使用 Linux $KERNEL_VER-$KERNEL_RC"
else
	echo "跳过测试内核：TARGET=$TARGET 不在 KERNEL_74_TARGETS=$KERNEL_74_TARGETS，继续使用默认内核"
fi
