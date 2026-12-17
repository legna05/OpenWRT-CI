#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# honk 的一站式接入脚本。
#
# 依次完成：
#   package  把 honk 源码（honk + luci-app-honk）放进 OpenWrt 的 package/
#   config   把 honk 的选项并进 Config/HONK.txt（Custom Settings 阶段会被 cat 进 .config）
#   files    把 uci-defaults 引导脚本放进 files/
#   kernel   7.4 内核目标配置里显式关掉会被 select 出来、honk 又用不到的 act_*
#            （只改 target/linux，不依赖 .config，任何阶段都能跑）
#   sysconfig  defconfig 之后按选中情况写入 =m / BTF / kprobes 并核对（需要 .config）
#   download 预热 honk / doona 的源码包
# 不带参数时执行：package config files kernel（放在 Diy Step 1 之后）
#
# 环境变量：
#   WRT                  OpenWrt 源码目录（默认 <仓库>/wrt）
#   HONK_REF             honk 源码 tag/分支（默认 v2026.12.04.4）
#   WRT_TARGET           目标名（默认 x86）
#   WRT_PACKAGE          手动追加的配置片段（判断有没有选 honk）
#   HONK_SKIP_FETCH=1    跳过拉取源码（本地调试用）
set -euo pipefail

CLONE_URL="https://github.com/kenzok8/openwrt-honk.git"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HONK_DIR="$REPO_DIR/honk"
WRT="${WRT:-$REPO_DIR/wrt}"
HONK_REF="${HONK_REF:-v2026.12.04.4}"
TARGET="${WRT_TARGET:-x86}"

die() { echo "error: $*" >&2; exit 1; }
has() { grep -qE "$2" "$1"; }

# ---------------------------------------------------------------- package ----
need_pkg() { [ -d "$WRT/package" ] || die "找不到 $WRT/package"; }

fetch_ref() {
	# 浅拉指定 ref 再硬切工作区。honk 的 release tag 是 annotated tag，
	# `git clone --branch <tag>` 会报 "is not a commit" 并进 detached HEAD。
	# 临时目录放在 tmp/ 而不是 package/：package/ 会被 OpenWrt 并行遍历，
	# 上一次失败留下的半截目录还会让 git 自己的清理报 "Directory not empty"。
	local work="$WRT/tmp/.honk-src" trash
	local log="$WRT/tmp/.honk-fetch.log"

	mkdir -p "$WRT/tmp"
	# 先改名再删：避免「删到一半又建」撞上 git 的临时文件
	if [ -e "$work" ]; then
		trash="$work.$$"
		mv "$work" "$trash" 2>/dev/null || trash="$work"
		rm -rf "$trash" 2>/dev/null || true
	fi
	# 旧版本脚本把临时目录建在 package/.honk-src，留着的半截目录会让 package/ 扫描报错
	if [ -e "$WRT/package/.honk-src" ]; then
		trash="$WRT/package/.honk-src.$$"
		mv "$WRT/package/.honk-src" "$trash" 2>/dev/null || trash="$work"
		rm -rf "$trash" 2>/dev/null || true
	fi
	rm -rf "$WRT/package/honk" "$WRT/package/luci-app-honk"

	mkdir -p "$work"
	git -C "$work" init -q || die "git init 失败：$work"
	git -C "$work" remote add origin "$CLONE_URL"

	echo "拉取 honk 源码：$HONK_REF"
	if ! git -C "$work" fetch --depth=1 origin "refs/tags/$HONK_REF:refs/tags/$HONK_REF" >"$log" 2>&1 &&
	   ! git -C "$work" fetch --depth=1 origin "$HONK_REF" >>"$log" 2>&1; then
		cat "$log" >&2
		rm -rf "$work"
		die "拉取 $HONK_REF 失败（见上方 git 输出）"
	fi
	git -C "$work" checkout -q --detach FETCH_HEAD >>"$log" 2>&1 || { cat "$log" >&2; die "checkout 失败"; }

	for p in honk luci-app-honk; do
		[ -d "$work/$p" ] || die "源码里没有 $p"
		mv "$work/$p" "$WRT/package/$p"
	done
	rm -rf "$work" "$log"
	echo "已放入 package/honk 与 package/luci-app-honk（$HONK_REF）"
}

step_package() {
	need_pkg
	[ "${HONK_SKIP_FETCH:-0}" = 1 ] && [ -d "$WRT/package/honk" ] && { echo "已有 package/honk，跳过拉取"; return 0; }
	fetch_ref
}

# ----------------------------------------------------------------- config ----
merge_config() {
	# 把 honk/Config/<名字>.txt 的白名单选项合并到 Config/<名字>.txt，幂等：
	# 目标文件里同名的键（含 =n 的相反值）先删掉，以 honk 的为准，再追加。
	local name="$1" src="$HONK_DIR/Config/$1.txt" dst="$REPO_DIR/Config/$1.txt"
	local line key
	[ -f "$src" ] || return 0
	[ -f "$dst" ] || : > "$dst"
	while IFS= read -r line; do
		case "$line" in ''|'#'*) continue ;; esac
		key="${line%%=*}"
		sed -i "/^${key}=/d" "$dst"
		echo "$line" >> "$dst"
	done < "$src"
	echo "已合并 honk/Config/$name.txt → Config/$name.txt"
}

step_config() {
	# 只加 honk 自己的选项；OpenClash/Nikki/PassWall/mosdns 等保持原配置不动，
	# 插件互斥交给用户在 LuCI 里手动开关。
	merge_config HONK
}

# ------------------------------------------------------------------ files ----
step_files() {
	[ -d "$HONK_DIR/files" ] || return 0
	mkdir -p "$WRT/files"
	cp -a "$HONK_DIR/files/." "$WRT/files/"
	chmod +x "$WRT"/files/etc/uci-defaults/* 2>/dev/null || true
	mkdir -p "$WRT/files/etc"
	echo "$HONK_REF" > "$WRT/files/etc/honk-ci-version"
	echo "已放入 files/（uci-defaults 引导脚本）"
}

# ----------------------------------------------------------------- kernel ----
# 会被 NET_CLS_ACT 自动 select 出来、honk 又用不到的 action；ASK 里的是 honk 需要的。
HONK_ACTIONS_OFF="NET_ACT_POLICE NET_ACT_SAMPLE NET_ACT_NAT NET_ACT_PEDIT NET_ACT_SIMP \
NET_ACT_CSUM NET_ACT_MPLS NET_ACT_VLAN NET_ACT_CONNMARK NET_ACT_CTINFO \
NET_ACT_SKBMOD NET_ACT_TUNNEL_KEY NET_ACT_CT NET_ACT_GATE NET_ACT_IFE"

set_kconfig_line() {
	# set_kconfig_line <文件> <名字> <内容>：已存在就就地替换，否则追加
	local file=$1 name=$2 line=$3
	awk -v name="CONFIG_$name" -v repl="$line" '
		{ l = $0; sub(/^[ \t]+/, "", l) }
		l ~ ("^# " name " is not set$") { print repl; found = 1; next }
		l ~ ("^" name "=") { if (!found) { print repl; found = 1 }; next }
		{ print }
		END { if (!found) print repl }
	' "$file" > "$file.honk" && mv "$file.honk" "$file"
}

step_kernel() {
	local mk="target/linux/$TARGET/Makefile" cfg="target/linux/$TARGET/config-7.4"
	local o
	[ -d "$WRT/target/linux" ] || { echo "跳过 kernel：$WRT 里没有 target/linux"; return 0; }

	# 1. 目标 Makefile：确保 KERNEL_KCONFIG 里带着 CONFIG_MODULES=y（默认值，写出来避免被带偏）
	if has "$mk" '^KERNEL_KCONFIG' && ! has "$mk" 'CONFIG_MODULES='; then
		awk '{ print } /^KERNEL_KCONFIG/ && !done { print "  CONFIG_MODULES=y"; done = 1 }' "$mk" > "$mk.honk" &&
			mv "$mk.honk" "$mk"
	elif ! has "$mk" '^KERNEL_KCONFIG'; then
		printf '\n# honk：显式保留内建模块（kmod 仍是 .ko）\nKERNEL_KCONFIG:=CONFIG_MODULES=y\n' >> "$mk"
	fi
	# 2. 7.4 目标配置：honk 用不到的 act_* 一律显式关闭
	if [ -f "$cfg" ]; then
		for o in $HONK_ACTIONS_OFF; do
			set_kconfig_line "$cfg" "$o" "# CONFIG_$o is not set"
		done
		echo "已更新 $cfg（$(echo $HONK_ACTIONS_OFF | wc -w) 项 act_* 关闭）"
	else
		echo "跳过 kernel：$cfg 还不存在（7.4 补丁未应用）"
	fi
}

# --------------------------------------------------------------- sysconfig ----
KERNEL_FORCED="NET_SCH_INGRESS NET_CLS_BPF NET_ACT_BPF NFT_QUEUE VETH DUMMY \
NET_CLS_U32 NET_CLS_FW NET_CLS_MATCHALL NET_CLS_BASIC NET_CLS_FLOW NET_CLS_ROUTE4 \
NET_SCH_HTB NET_SCH_TBF NET_SCH_HFSC NET_CLS_ACT"

# 写成 名字=值，逐行写进 .config（kernel-defaults.mk 会把 CONFIG_KERNEL_FOO 原样
# 变成内核的 CONFIG_FOO）。其中 KERNEL_DEBUG_INFO_REDUCED=n 是 BTF 的前置条件：
#   KERNEL_DEBUG_INFO_REDUCED 在 x86_64 且 !BUILDBOT 时默认 y，开着它
#   DEBUG_INFO_BTF 的依赖（!DEBUG_INFO_REDUCED）不成立，defconfig 会直接删掉该行。
KERNEL_FEATURES="KERNEL_DEBUG_KERNEL=y
KERNEL_DEBUG_INFO=y
KERNEL_DEBUG_INFO_REDUCED=n
KERNEL_DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT=y
KERNEL_DEBUG_INFO_BTF=y
KERNEL_DEBUG_INFO_BTF_MODULES=y
KERNEL_KALLSYMS=y
KERNEL_KPROBES=y
KERNEL_BPF_EVENTS=y"

HONK_REQUIRED_KOPTS="CONFIG_NET_SCH_INGRESS CONFIG_NET_CLS_BPF CONFIG_NET_ACT_BPF \
CONFIG_NFT_QUEUE CONFIG_VETH CONFIG_KPROBES CONFIG_DEBUG_INFO_BTF"

opt_state() { grep -E "^(CONFIG_$1=|# CONFIG_$1 is not set)" .config | head -n 1; }

honk_selected() {
	printf '%s\n' "${WRT_PACKAGE:-}" | grep -qE 'CONFIG_PACKAGE_(luci-app-)?honk=y' && return 0
	[ -n "$(opt_state PACKAGE_honk)" ] || [ -n "$(opt_state PACKAGE_luci-app-honk)" ]
}

write_kernel_check() {
	# 内核源码就绪后自检：kmod-sched-* 打不出来的问题应在这里暴露，而不是编到一半
	{
		echo '#!/bin/bash'
		echo '# honk 内核选项自检（由 Scripts/honk.sh 生成）'
		echo 'set -u'
		echo 'cd "${WRT:-$PWD}" || exit 0'
		echo "REQUIRED=\"$HONK_REQUIRED_KOPTS\""
		cat <<'EOF'
found=0
for conf in build_dir/target-*/linux-*/linux-*/.config; do
	[ -f "$conf" ] || continue
	found=1
	missing=0
	echo "核对 $conf"
	for opt in $REQUIRED; do
		if grep -qE "^${opt}=[my]$" "$conf"; then
			echo "  ok   $opt=$(sed -n "s/^${opt}=//p" "$conf" | head -n 1)"
		else
			echo "  FAIL $opt 不是 m/y" >&2
			missing=$((missing + 1))
		fi
	done
	[ "$missing" -eq 0 ] || { echo "error: $conf 缺少 $missing 个 honk 需要的内核选项" >&2; exit 1; }
done
if [ "$found" = 1 ]; then echo "honk 内核选项自检通过"; else echo "警告：没找到内核 .config，跳过自检"; fi
exit 0
EOF
	} > "$WRT/.honk-kconfig-check"
	chmod +x "$WRT/.honk-kconfig-check"
}

step_sysconfig() {
	[ -d "$WRT/target/linux" ] || { echo "跳过 sysconfig：没有 target/linux"; return 0; }
	[ -f .config ] || die "没有 .config，sysconfig 必须在 make defconfig 之后跑"
	honk_selected || { echo "跳过 sysconfig：本次编译没有选 honk"; return 0; }

	local patchver kmeta o
	patchver=$(sed -n 's/^KERNEL_PATCHVER:=//p' "target/linux/$TARGET/Makefile")
	[ -n "$patchver" ] || die "读不到 target/linux/$TARGET/Makefile 的 KERNEL_PATCHVER"
	echo "honk 内核选项：target=$TARGET patchver=$patchver"

	# 1. 本次 .config 下所有 kmod 声明的内核选项（选中=m）
	./scripts/package-metadata.pl kconfig ./tmp/.packageinfo ./.config "$patchver" > .honk-kdesc
	grep -q '^CONFIG_NET_CLS_BPF=m$' .honk-kdesc ||
		die "kconfig 输出里没有 CONFIG_NET_CLS_BPF=m（kmod-sched-bpf 没被选中？）"

	# 2. 叠加 honk 自己的清单。kconfig.pl 的 'm+' 只接受两个操作数且不认行尾注释，
	#    kmod-meta-config 里因此每条都写成独立的 =n/=y。
	./scripts/kconfig.pl 'm+' .honk-kdesc "$HONK_DIR/kmod-meta-config" > .honk-kmeta

	# 3. .kconfig-<target> 里已是 n 的选项不会被 kmod 提升，这里显式写 =m
	{
		echo ""
		echo "# CA-begin honk: honk 需要的内核模块/调试选项（Scripts/honk.sh）"
		grep -E '^CONFIG_[A-Z0-9_]+=(m|y)$' .honk-kmeta
		echo "# CA-end honk"
		for o in $KERNEL_FEATURES; do
			case "$o" in *=*) echo "CONFIG_$o" ;; *) echo "CONFIG_$o=y" ;; esac
		done
	} >> .config

	# 4. 目标配置里 honk 需要的项（7.4 补丁此时已应用，直接写进 config-<ver>，
	#    不依赖 CONFIG_TARGET_KERNEL_CONFIG，也不必重跑 defconfig）
	step_kernel

	make -s defconfig

	# 5. CONFIG_TARGET_KERNEL_CONFIG 默认是空串（不额外追加文件），只有显式设置时才写
	kmeta=$(sed -n 's/^CONFIG_TARGET_KERNEL_CONFIG="\(.*\)"$/\1/p' .config | head -n 1)
	if [ -n "$kmeta" ]; then
		{
			echo "# honk: 由 Scripts/honk.sh 生成"
			for o in $KERNEL_FORCED; do echo "CONFIG_$o=y"; done
			for o in $HONK_ACTIONS_OFF; do echo "# CONFIG_$o is not set"; done
		} > "$kmeta"
		echo "内核追加文件：$kmeta"
	else
		echo "CONFIG_TARGET_KERNEL_CONFIG 未设置（默认不追加），honk 选项已写入 .config 与 target/linux/$TARGET/config-7.4"
	fi

	local fixed=0
	for o in PACKAGE_kmod-sched-core PACKAGE_kmod-sched-bpf PACKAGE_kmod-nft-queue PACKAGE_kmod-veth; do
		has .config "^CONFIG_$o=y" && continue
		echo "  $o 未被选中，自动补上"
		echo "CONFIG_$o=y" >> .config
		fixed=1
	done
	[ "$fixed" = 0 ] || make -s defconfig

	echo "---- 核对 ----"
	for o in PACKAGE_luci-app-honk PACKAGE_honk KERNEL_DEBUG_INFO_BTF KERNEL_KPROBES KERNEL_KALLSYMS; do
		printf '  %-28s %s\n' "$o" "$(opt_state "$o")"
	done
	for o in PACKAGE_kmod-sched-core PACKAGE_kmod-sched-bpf PACKAGE_kmod-nft-queue; do
		has .config "^CONFIG_$o=y" || die ".config 里没有 CONFIG_$o=y"
	done
	for o in KERNEL_DEBUG_INFO_BTF KERNEL_KPROBES; do
		has .config "^CONFIG_$o=y" || die ".config 里没有 CONFIG_$o=y"
	done

	write_kernel_check
	echo "honk 内核选项已写入（自检脚本：$WRT/.honk-kconfig-check）"
}

# --------------------------------------------------------------- download ----
step_download() {
	local p ok=0
	mkdir -p dl
	for p in honk luci-app-honk; do
		[ -d "package/$p" ] || continue
		echo "预下载 $p"
		if make -s "package/$p/download" V=s; then
			echo "  ok: $p"
		else
			echo "  WARN: $p 预下载失败，交给 make download 兜底" >&2
		fi
		ok=1
	done
	[ "$ok" = 1 ] || echo "跳过 download：没有 honk 包"
	ls -1 dl 2>/dev/null | grep -E '^(honk-core-|doona-)' | sed 's/^/  dl\//' || true
}

# ------------------------------------------------------------------- main ----
cd "$WRT"

if [ $# -eq 0 ]; then
	need_pkg
	step_package
	step_config
	step_files
	step_kernel
	exit 0
fi

for step in "$@"; do
	case "$step" in
		package|config|files|kernel|sysconfig|download) "step_$step" ;;
		*) die "未知步骤：$step（可用：package config files kernel sysconfig download）" ;;
	esac
done
