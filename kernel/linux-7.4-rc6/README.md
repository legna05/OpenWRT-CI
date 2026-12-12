# Linux 7.4-rc6 for x86/64

## 机制

不再使用上游的 `CONFIG_TESTING_KERNEL` 试探机制，而是**直接把目标的
`KERNEL_PATCHVER` 切到 7.4**，并把整套 7.4 补丁集随仓库分发。

`Scripts/apply-kernel-7.4-rc6.sh` 在 `Diy Step 2`（feeds update 之后）执行：

1. `git apply` 仓库内的 `patches/kernel-7.4-rc6/0001-kernel-7.4-rc6.patch`
   —— 该补丁由本地构建树 `git diff` 生成，**只含内核相关改动**（322 个文件）：
   `feeds.conf.default`、`scripts/projectsmirrors.json`、`package/*` 等由
   `Scripts/diy_p*.sh` 自行处理的文件不在其中，避免重复冲突。内容为：
   - `target/linux/generic/kernel-7.4`（版本 + sha256）
   - `target/linux/generic/{backport,pending,hack}-7.4`（**316 个补丁**）
   - `target/linux/generic/config-7.4`、`target/linux/x86/config-7.4`
   - `target/linux/x86/patches-7.4`（4 个平台补丁）
   - `target/linux/x86/Makefile`：`KERNEL_PATCHVER := 7.4`
   - `tools/mtd-utils/include/linux/types.h`：改 `#include_next` 透传
2. 按 `dl/` 里实际下载到的源码包回填 sha256（脚本幂等，下载完成后会再跑一次）。

应用时依次尝试 `git apply` → `-C1` → `-C0` → `patch --fuzz=2`，
上游 `main` 小幅变动时会自动降级匹配；完全打不上会报错并提示重新生成补丁。

`-6.18` 目录原样保留，其他目标继续用 6.18，互不影响。

## 补丁集是怎么来的

上游 6.18 的 `backport/pending/hack-6.18` 里有大量 `v6.19`～`v7.4` 的 backport。
升到 7.4-rc6 后：

- **57 个**：上游 7.4-rc6 已自带等价实现 → 删除
- **7 个**：v7.2/v7.3 的 realtek DSA / mtk PPE 改动已被上游吸收 → 删除
- **13 个**：`760-04..16` + `795-08`（MxL862xx 8021q tag 链）依赖 MT7988 外挂交换芯片，
  x86/64 用不到 → 移到 `deferred-patches/`，需要时再移植
- 其余补丁逐个按 7.4-rc6 的实际上下文重算 hunk（等价 `quilt refresh`）

最终在纯净 `linux-7.4-rc6` 上顺序应用 **316/316 全部通过**（`patch -F3 -f -p1`）。

## 已知限制

- 7.4-rc6 没有官方 kernel.org tarball（`v7.x/testing/` 返回 404），
  因此 CI 从 `codeload.github.com` 的 tag 归档获取，顶层目录同样是 `linux-7.4-rc6/`。
- 因为来源不同打包结果可能不同，sha256 由 CI 实测后回填，不依赖仓库里记录的固定值。
