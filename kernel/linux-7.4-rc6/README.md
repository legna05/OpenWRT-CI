# Linux 7.4-rc6 测试分支说明（kernel/7.4-rc6）

本分支把 OpenWRT-CI 从 **main** 基线切出，并以 **方案一**（上游 `KERNEL_TESTING_PATCHVER` /
`CONFIG_TESTING_KERNEL` 机制）为部分目标启用 Linux **7.4-rc6** 测试内核。
非目标平台（mediatek、qualcommax、rockchip、airoha……）继续使用 immortalwrt 的默认内核 6.18。

## 改了什么

| 文件 | 作用 |
|---|---|
| `kernel/linux-7.4-rc6/kernel-7.4` | 内核版本定义：`LINUX_VERSION-7.4 = -rc6`，以及 sha256 占位 |
| `kernel/linux-7.4-rc6/CONFIG.TESTING` | 追加到 `.config` 的 `CONFIG_TESTING_KERNEL=y` |
| `Scripts/apply-kernel-7.4-rc6.sh` | 落 `generic/kernel-7.4`、生成 `*-7.4` 补丁/配置目录、给目标 Makefile 写 `KERNEL_TESTING_PATCHVER` |
| `Scripts/set-kernel-sha256.sh` | 从下载到的源码包实测 sha256 并回填 `kernel-7.4` |
| `.github/workflows/WRT-CORE.yml` | 新增 3 个步骤：准备测试内核 / 预下载 rc 源码包 / 校验并回填 sha256 |
| `QCA-ZN-M2.yml`、`OWRT-ALL.yml`、`X86.yml`、`WRT-TEST.yml` | 源码分支 `owrt` → **`main`**（WRT-TEST 的默认值也改为 `main`） |

WRT-CORE 里的执行顺序：

```
Diy Step 2 → Prepare Kernel 7.4-rc6 → install Feeds → Diy Step 3/4
  → Custom Settings（先 source 脚本，再 7.4_append_testing_config 追加 CONFIG_TESTING_KERNEL=y）
  → make defconfig → Fetch Kernel 7.4-rc6 Tarball → Check Kernel Tarball Hash → Download Packages → Compile
```

`include/kernel-version.mk` 在 `CONFIG_TESTING_KERNEL=y` 时把 `KERNEL_PATCHVER` 换成
`KERNEL_TESTING_PATCHVER`（7.4），于是：

- `target/linux/generic/kernel-7.4` 被读取：`LINUX_VERSION = 7.4-rc6`
- 含 `-rc` → 自动改用 `linux-7.4-rc6.tar.gz` 与 `https://git.kernel.org/torvalds/t/` 源（`include/kernel.mk`）
- `LINUX_UNAME_VERSION = 7.4-rc6`，构建目录 `build_dir/linux-<board>_<subtarget>/linux-7.4-rc6`
- 补丁目录自动选用 `backport-7.4`、`pending-7.4`、`hack-7.4`、`<target>/patches-7.4`

## 哪些构建会使用 7.4-rc6

默认 `KERNEL_74_TARGETS=x86`（原因见下方第 4 条）。对应关系：

| Workflow | CONFIG | TARGET | 7.4-rc6 |
|---|---|---|---|
| QCA-ZN-M2.yml | IPQ60XX-WIFI-YES | ipq60xx | ❌（上游 main 无此目标，需 BRANCH=owrt） |
| QCA-ALL.yml | IPQ53XX / IPQ60XX-* | ipq53xx / ipq60xx | ❌（同上） |
| X86.yml | X86 | x86 | ✅ |
| OWRT-ALL.yml | X86 / AIROHA / ROCKCHIP | x86 / airoha / rockchip | ✅ x86；❌ airoha、rockchip |

想全部目标都上 7.4（不推荐，见下文）：在 `WRT-CORE.yml` 的 `env:` 里加 `KERNEL_74_TARGETS: all`。
判定依据是 WRT-CORE 从 `Config/*.txt` 解析出的 `WRT_TARGET`（不是 CONFIG 名称），所以
`X86.txt`、`TEST.txt` 只要目标解析为 x86 就会启用。

## 第一次运行：sha256 引导

`kernel-7.4` 里的 `LINUX_KERNEL_HASH-7.4-rc6` 故意留空：

- 空 hash → `Download` 跳过校验（OpenWrt 的 `LINUX_KERNEL_HASH?=x` 语义），构建仍能继续
- `Check Kernel Tarball Hash` 步骤会算出真实 sha256，**如果和 `kernel-7.4` 里记录的不一致，就把文件改掉**，
  然后该工作流会因为这一步 `git diff` 有变化而失败——这是预期的：**Review → Commit → 再跑一次**即可。
  之后每次构建都会走严格校验，能及时发现上游快照包被替换。

另外 `git.kernel.org` 的 `t/` 快照地址在部分网络下会返回空包（本机实测 `curl` 拿到 0 字节），
所以 CI 用 `curl -fL` 显式下载，并依次尝试三个地址：
`git.kernel.org/.../snapshot/` → `github.com/torvalds/linux` tag 包 → `mirrors.edge.kernel.org`。
**其中 GitHub tag 包的解压目录名是 `linux-7.4-rc6/`，与 OpenWrt 预期的 `linux-7.4-rc6` 一致；
但 tarball 前缀不同，如果快照地址失败而 GitHub 包被采用，`tar` 解压会在 prepare 阶段报错，此时请手动把
`https://git.kernel.org/torvalds/t/linux-7.4-rc6.tar.gz` 下载后放到仓库的 `dl/` 并 commit（或改用其他镜像）。**

## 已知限制 / 待办

1. **补丁适配未完成**。首次运行大概率在 `prepare` 阶段挂掉：`backport-7.4`/`pending-7.4`/`hack-7.4`
   目前是 6.18 补丁的拷贝（243 + 322 + 92 个），7.4 中不少补丁已变成“反向补丁”或 hunk 偏移。
   定位方式：CI 失败时看 `build-reports/serial.tsv` 和 `V=s` 日志里 `Patch failed` 的补丁名，
   本地用 `make target/linux/{prepare,compile} V=s QUILT=1` + `quilt push -f` / `quilt refresh` 逐个修。
2. **config 差异**。`generic/config-6.18`、`x86/config-6.18` 等是 6.18 的 config；7.4 增减了符号，
   `make defconfig` 后需要 `make kernel_menuconfig` 补 `CONFIG_KERNEL_*` 新符号，否则可能缺驱动或模块签名失败。
3. **构建时长**。7.4 没进缓存（cache key 含 `WRT_HASH`，与 6.18 不共享），首次全量构建约 3–5 小时，
   需要关注 runner 的 6 小时上限；建议先只开一个矩阵项（如 `IPQ60XX-WIFI-YES`）验证。
4. **“main 分支”的含义**：CI 仓库的 main 是 `b7981e9`；上游 `VIKINGYFY/immortalwrt` 的 **main** 分支
   停在 6.18.55（2026-10），活跃的 `owrt` 是 6.18.60（2026-12）。本分支按指示选了上游 **main**，
   如果上游 main 缺你设备/驱动，把三个 workflow 的 `BRANCH` 改回 `owrt` 即可，脚本逻辑完全不变。
   注意 **上游 main 里没有 `ipq53xx`/`ipq60xx` 目标目录**，所以 main 基线下默认只启用 x86；
   要编 IPQ 设备请把 `BRANCH` 改回 `owrt`，再把 `KERNEL_74_TARGETS` 设为 `x86,ipq53xx,ipq60xx`。
5. **仓库 Actions 被禁用**：`legna05/OpenWRT-CI` 是 fork，2026-12-11 之后 Actions 已无法被 API 触发
   （返回 `422 Actions has been disabled for this repository.`），`Auto-Clean`、`Cache-Clean` 也显示
   `disabled_fork`。需在 GitHub 网页上执行一次 **Enable Actions**（Repository → Actions 标签页），
   或到 <https://github.com/legna05/OpenWRT-CI/actions/enable> 激活。

## 快速验证

```bash
# 本地模拟一次（在分支根目录）
export WRT=$PWD/wrt
WRT_TARGET=ipq60xx WRT_CONFIG=IPQ60XX-WIFI-YES ./Scripts/apply-kernel-7.4-rc6.sh
grep -n KERNEL target/linux/ipq60xx/Makefile     # 应看到 KERNEL_TESTING_PATCHVER := 7.4
cat target/linux/generic/kernel-7.4               # 应看到 LINUX_VERSION-7.4 = -rc6
```

在 GitHub 上：Actions → 选 **QCA-ZN-M2** → Run workflow（分支选 `kernel/7.4-rc6`），
先勾 `TEST` 只输出配置，确认 `.config` 里出现 `CONFIG_TESTING_KERNEL=y` 后再正式编译。
