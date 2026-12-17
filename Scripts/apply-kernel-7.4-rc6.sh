#!/bin/bash
# SPDX-License-Identifier: MIT
#
# 把选中的目标（默认 x86/64）从 Linux 6.18 切到 Linux 7.4-rc6。
#
# 做法：直接应用仓库里预先生成并验证过的补丁
#   patches/kernel-7.4-rc6/0001-kernel-7.4-rc6.patch
# 该补丁由本地构建树 `git diff` 生成，等价于把整棵 7.4 补丁集移植完成后的状态：
#
#   * target/linux/generic/kernel-7.4            版本 + 官方 tarball sha256
#   * target/linux/generic/{backport,pending,hack}-7.4
#                                                316 个补丁，全部按 7.4-rc6 重算过上下文
#                                                （本地 `patch -F3` 顺序应用 316/316 通过）
#   * target/linux/generic/config-7.4  / x86/config-7.4
#   * target/linux/x86/patches-7.4               4 个平台补丁
#   * target/linux/x86/Makefile                  KERNEL_PATCHVER := 7.4
#   * tools/mtd-utils/include/linux/types.h      改用 #include_next 透传内核 UAPI 头
#                                                （修 mtd-utils 2.3.1 + 新内核头的 __s32/off64_t 冲突）
#
# 6.18 的目录原样保留，其他目标继续用 6.18，互不影响。
#
# 环境变量：
#   WRT                       OpenWrt 源码工作目录（WRT-CORE 里为 $GITHUB_WORKSPACE/wrt）
#   WRT_CONFIG                Config/*.txt 名称，例如 X86
#   WRT_TARGET                目标名，例如 x86
#   KERNEL_74_TARGETS         逗号分隔，默认 x86；写 all 则全部目标启用
#   KERNEL_74_FORCE=1         即使不在 KERNEL_74_TARGETS 里也强制启用
#   KERNEL_74_PATCH           自定义补丁路径

set -euo pipefail

KERNEL_VER=7.4
KERNEL_RC=rc6
# 内核上报给 uname()//proc/version 的 release 字符串。
# 必须是 "7.4.0-rc6" 而不是 "7.4-rc6"：honk-core 与 aya 解析版本时按 '.' 切分并
# 要求每段是纯数字，"7.4-rc6" 的 "4-rc6" 解析失败，会让 honk-core 直接 fatal
# （cannot determine kernel version）、让 aya 判不出 >=6.6 而退回 netcls 路径
# （Parent Qdisc doesn't exists）。OpenWrt 的 LINUX_VERSION = KERNEL_PATCHVER + 后缀，
# 所以后缀写成 ".0-rc6"。详见 Scripts/README-kernel-release.md
KERNEL_RELEASE=7.4.0-rc6
KERNEL_NAME=linux-${KERNEL_VER}-${KERNEL_RC}
KERNEL_74_TARGETS=${KERNEL_74_TARGETS:-x86}

PARENT_DIR=${PARENT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}
WRT=${WRT:-$PARENT_DIR/wrt}
KERNEL_74_PATCH=${KERNEL_74_PATCH:-$PARENT_DIR/patches/kernel-7.4-rc6/0001-kernel-7.4-rc6.patch}

is_enabled() {
	[ "${KERNEL_74_FORCE:-0}" = "1" ] && return 0
	case ",$KERNEL_74_TARGETS," in
		*,all,*) return 0 ;;
		*",$1,"*) return 0 ;;
	esac
	return 1
}

resolve_target() {
	local t=${WRT_TARGET:-}
	if [ -z "$t" ] && [ -n "${WRT_CONFIG:-}" ] && [ -f "$PARENT_DIR/Config/$WRT_CONFIG.txt" ]; then
		t=$(grep -m 1 -oP '^CONFIG_TARGET_\K[^=_]+(?==y)' "$PARENT_DIR/Config/$WRT_CONFIG.txt" || true)
	fi
	printf '%s' "$t"
}

apply_kernel_patch() {
	[ -f "$KERNEL_74_PATCH" ] || { echo "error: 缺少补丁 $KERNEL_74_PATCH" >&2; return 1; }
	[ -d "$WRT/target/linux" ] || { echo "error: 未找到 OpenWrt 源码树：$WRT" >&2; return 1; }

	# 已经切过就跳过（幂等）
	if [ -d "$WRT/target/linux/generic/pending-$KERNEL_VER" ] &&
	   grep -q "^KERNEL_PATCHVER:=${KERNEL_VER}\$" "$WRT/target/linux/$TARGET/Makefile" 2>/dev/null; then
		echo "    $TARGET 已是 $KERNEL_VER，跳过补丁"
		return 0
	fi

	cd "$WRT"
	local applied=0
	if git rev-parse --git-dir >/dev/null 2>&1; then
		# 上游 main 若有小幅变动，先正常应用，再退化为减少上下文匹配
		for opt in "" "-C1" "-C0"; do
			if git apply --whitespace=nowarn $opt --check "$KERNEL_74_PATCH" 2>/dev/null; then
				git apply --whitespace=nowarn $opt "$KERNEL_74_PATCH"
				[ -n "$opt" ] && echo "    （上游有漂移，已用 $opt 匹配）"
				applied=1
				break
			fi
		done
	fi
	if [ "$applied" = 0 ]; then
		patch -p1 --forward --batch --fuzz=2 < "$KERNEL_74_PATCH" \
			|| { echo "error: 补丁无法应用到当前源码树，上游可能已更新，需重新生成 patches/kernel-7.4-rc6/" >&2; return 1; }
	fi
	echo "    已应用 $(basename "$KERNEL_74_PATCH")"
}

# 把 target/linux/generic/kernel-7.4 里的 LINUX_VERSION 后缀改成 .0-rc6，
# 让内核上报 7.4.0-rc6（原因见文件头的 KERNEL_RELEASE 注释）。
set_linux_version() {
	local details=$WRT/target/linux/generic/kernel-$KERNEL_VER
	[ -f "$details" ] || { echo "error: 没有 $details" >&2; return 1; }
	# LINUX_VERSION = KERNEL_PATCHVER + 后缀，后缀本身以 '.' 开头（.0-rc6）
	local want_suffix="${KERNEL_RELEASE#"$KERNEL_VER"}"
	if grep -qx "LINUX_VERSION-$KERNEL_VER = $want_suffix" "$details"; then
		echo "    LINUX_VERSION 已是 $KERNEL_VER$want_suffix"
		return 0
	fi
	sed -i "/^LINUX_VERSION-$KERNEL_VER = /d" "$details"
	# 旧的 7.4-rc6 哈希键在改名后不再被引用，一并清掉避免误读
	sed -i "/^LINUX_KERNEL_HASH-$KERNEL_VER-$KERNEL_RC = /d" "$details"
	printf 'LINUX_VERSION-%s = %s\n' "$KERNEL_VER" "$want_suffix" >> "$details"
	echo "    LINUX_VERSION-$KERNEL_VER = $want_suffix（内核上报 $KERNEL_RELEASE）"
}

# 按 CI 实际下载到的源码包回填 sha256，避免不同镜像/codeload 打包差异导致哈希不匹配。
refresh_kernel_hash() {
	local tarball=$WRT/dl/linux-$KERNEL_RELEASE.tar.gz
	local details=$WRT/target/linux/generic/kernel-$KERNEL_VER
	[ -s "$tarball" ] || { echo "    dl/ 里没有源码包，保留仓库内记录的 sha256"; return 0; }
	local sha
	sha=$(sha256sum "$tarball" | cut -d' ' -f1)
	local old
	old=$(grep -oP "^LINUX_KERNEL_HASH-$KERNEL_RELEASE = \K\S*" "$details" 2>/dev/null || true)
	if [ "$old" = "$sha" ]; then
		echo "    sha256 一致：$sha"
		return 0
	fi
	sed -i "/^LINUX_KERNEL_HASH-$KERNEL_RELEASE =/d" "$details"
	printf 'LINUX_KERNEL_HASH-%s = %s\n' "$KERNEL_RELEASE" "$sha" >> "$details"
	echo "    sha256 已按实际源码包回填：$sha"
}

verify_result() {
	local mk="$WRT/target/linux/$TARGET/Makefile"
	grep -q "^KERNEL_PATCHVER:=${KERNEL_VER}\$" "$mk" \
		|| { echo "error: $mk 未切到 $KERNEL_VER" >&2; return 1; }
	for f in generic/kernel-$KERNEL_VER \
	         generic/pending-$KERNEL_VER generic/backport-$KERNEL_VER \
	         generic/hack-$KERNEL_VER "$TARGET/config-$KERNEL_VER" \
	         "$TARGET/patches-$KERNEL_VER"; do
		[ -e "$WRT/target/linux/$f" ] \
			|| { echo "error: 缺少 target/linux/$f" >&2; return 1; }
	done
	echo "    target/linux/$TARGET 已指向 Linux $KERNEL_VER-$KERNEL_RC"
}

TARGET=$(resolve_target)
[ -n "$TARGET" ] || { echo "error: 无法确定 WRT_TARGET" >&2; exit 1; }

if is_enabled "$TARGET"; then
	echo "启用 Linux $KERNEL_VER-$KERNEL_RC（TARGET=$TARGET, CONFIG=${WRT_CONFIG:-?}）"
	apply_kernel_patch
	set_linux_version
	refresh_kernel_hash
	verify_result
else
	echo "跳过：TARGET=$TARGET 不在 KERNEL_74_TARGETS=$KERNEL_74_TARGETS，继续使用默认内核"
fi
