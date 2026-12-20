# IdleGuard

原生 Swift 编写的 macOS 状态栏空闲守护工具：待机状态 **0% CPU**，一键（或锁屏/无操作自动）进入空闲模式后，基于内核 `libproc` 采样精准识别后台偷跑高耗能进程，并执行智能强杀或安全冻结（`SIGSTOP`），退出空闲模式自动恢复被冻结进程。

## 核心亮点

- **待机 0% CPU · 零子进程开销**：未开启空闲模式时彻底关闭采样定时器；守护期间直接调用 Darwin 内核 `proc_listallpids`、`proc_pidinfo` 与 `proc_pid_rusage (v4)`，不拉起任何 `ps`/`top` 子进程。
- **六维多场景异常检测（Rules A–F）**：
  - **Rule A · 持续高 CPU**：单进程连续超标（默认 `>50%` 持续 `15 秒`）快速处置。
  - **Rule B1/B2 · 抗间歇脉冲 & 60s 长窗均载**：识别“烧 1 秒歇 1 秒”躲避连续检测的间歇偷跑（30s 滑窗非连续命中 ≥3 次），以及单次未破阈值但 60s 平均负载 `≥25%` 的慢火发烫进程。
  - **Rule C · 高频唤醒 / 上下文切换风暴**：捕获 `>15k/s` 上下文切换且伴随 CPU 占用的电池杀手。
  - **Rule D · 应用组聚合高载**：汇总同一 `.app` 下多个 Helper/Renderer 子进程 CPU（合计 `>60%`），优先精准处置最重的子进程而非直接误杀主窗口。
  - **Rule E · 空闲内存泄漏暴涨**：60s 内物理内存（`ri_phys_footprint`）暴涨 `≥512 MB` 且总占用 `≥1.5 GB`。
  - **Rule F · 异常磁盘 I/O 风暴**：持续 30s 读写 `>30 MB/s`（内置豁免 `rsync` / `git` / `brew` / `backupd` / `tmutil` 等正常传输与备份工具）。
- **四种处置模式**：
  - **智能强杀（默认 `smart_kill`）**：先发 `SIGTERM` 优雅退出，1.5s 未退出补发 `SIGKILL`；若同一程序在 90s 内被父进程/`launchd` 秒拉起，自动升级为 **`SIGSTOP` 冻结**，彻底杜绝反复重启发热死循环。
  - **直接强杀（`force_kill`）**：立即 `kill -9`。
  - **安全冻结（`freeze_only`）**：仅暂停调度（CPU 立即归零），退出空闲模式或点击菜单即可 `SIGCONT` 一键恢复。
  - **仅告警（`alert_only`）**：演练观察模式，仅发送系统通知并记录日志。
- **可选自动触发**：支持在**锁屏/息屏**或**无键鼠操作 3/5/10/15 分钟**后自动进入空闲模式，并在解锁或动鼠标时自动退出并恢复全部冻结进程。
- **内核级安全边界**：严格限制仅操作当前登录用户（`uid`）名下进程，永不触碰 `PID ≤ 1`、自身及祖先进程链；内置 macOS 桌面核心进程与输入法白名单，支持菜单一键加白名单与编辑 `~/Library/Application Support/IdleGuard/config.json`。
- **命令行联动**：附带 `idle-guard [on|off|toggle]` 脚本，通过 `DistributedNotificationCenter` 与状态栏应用联动，方便接入快捷指令、Raycast 或脚本自动化。

## 系统要求

- macOS 13.0（Ventura）及以上
- Apple Silicon（M 系列）与 Intel Mac（Universal 2 通用二进制）

## 下载与安装

前往 [Releases](https://github.com/zbytju/IdleGuard/releases) 下载 `IdleGuard-v2.0.0-macOS-universal.dmg`（或 `.zip`）：

1. 打开 `.dmg`，将 `IdleGuard.app` 拖入 `Applications`（应用程序）目录（可选将 `idle-guard` 脚本复制到 `/usr/local/bin/`）。
2. 由于个人开源项目未购买 Apple Developer ID 公证，首次打开如遇提示，请在终端执行一次清除隔离属性后打开：

```bash
xattr -cr /Applications/IdleGuard.app
open /Applications/IdleGuard.app
```

## 从源码编译、自测与打包

```bash
chmod +x build.sh

# 编译 Universal 2 通用版并运行内置 4 场景真实进程自测
./build.sh --test

# 编译并安装到 /Applications 且启动
./build.sh --install --launch

# 打包发布用 DMG + ZIP + SHA256SUMS.txt（输出到 dist/）
./build.sh --package
```

内置 `--self-test` 会拉起真实隔离测试子进程，依次验证：
1. 间歇脉冲躲避连续检测 → Rule B1 精准捕获并冻结至 0% CPU；
2. 低占空比慢烧（每次均低于单 tick 阈值）→ Rule B2 60s 滚动均载捕获并强杀；
3. 同可执行文件短时间复活 → 智能强杀自动升级为 `SIGSTOP` 冻结；
4. `proc_pid_rusage (v4)` + `proc_taskinfo` 真实物理内存与上下文切换遥测准确性。

## 配置文件与日志

- 配置文件：`~/Library/Application Support/IdleGuard/config.json`
- 运行日志：`~/Library/Application Support/IdleGuard/idle-guard.log`

## License

[MIT License](LICENSE) © 2026 Young
