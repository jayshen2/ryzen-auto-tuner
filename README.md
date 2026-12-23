# Ryzen Auto Tuner

面向 **AMD Ryzen（Zen 3 / Zen 4 / Zen 5 桌面与笔记本处理器）** 的 **Ryzen SDT（SMUDebugTool / ZenStates-Core）自动后台降压限频调优与开机/唤醒持久化工具**。

无需手动反复切屏改参数——开着游戏或负载在后台自动分阶段测试 **FMAX 频率上限 + 保守分核 Curve Optimizer（CO）负压**，实时检测 `WHEA` 硬件错误并自动熔断回滚，最终锁定综合最优参数写入 CPU 并保存至 `co_profile.txt`；同时彻底修复 `SMUDebugTool --applyprofile` 开机漏应用 `FMax` 与睡眠/现代待机唤醒后参数重置的问题。

---

## ✨ 核心功能

1. **全自动两阶段后台调优（`src/AutoTune.ps1`）**
   - **自动探测硬件**：自动识别当前 CPU 型号、物理核心数与单/双 CCD 拓扑，自动读取当前生效的 `FMax` 与每核 CO 作为原始基线并备份至 `backups/co_profile.original.txt`。
   - **阶段 1（甜点频率上限阶梯）**：按 `config.json` 中的 `fmaxCandidates` 依次测试，每次写入后自动 `GetFMax()` 回读确认实际生效值。
   - **阶段 2（保守 CO 深化 + WHEA 熔断）**：在阶段 1 胜出的最佳 FMax 下，按温和步进（默认 `-2` / `-4`，硬封顶 `-26`）试探压榨同温墙下的更高有效频率；**一旦 Windows 事件日志出现任意 1 条 `WHEA-Logger` 硬件错误，立即熔断并回退**。
   - **自动评分与锁定**：结合 AMD SMU 真实核心温度/频率/电压、可选 NVIDIA GPU 与 `PresentMon` 帧率/1% Low 综合评分，自动应用最优参数、保存至 `co_profile.txt` 并输出前后对比表与 `auto_tune_report.json`。
   - **内置一键还原**：支持 `src\AutoTune.ps1 -RestoreOriginal` 随时恢复首次备份的原始参数。

2. **开机 + 睡眠/待机唤醒持久化（`src/ApplyProfile.ps1` + `src/InstallAutoApplyTask.ps1`）**
   - 修复 `SMUDebugTool.exe --applyprofile` 只应用 CO 而忽略 `fmax=`、且睡眠唤醒后失效的问题。
   - 一键注册静默无黑框系统任务 `RyzenAutoTuner_Persist`，自动覆盖：
     - **开机登录（延迟 10 秒）**
     - **睡眠 / 休眠唤醒（`Power-Troubleshooter` Event ID `1`）**
     - **现代待机合盖唤醒（`Kernel-Power` Event ID `507`）**
   - 每次写入后自动回读校验并记录到 `apply_log.txt`。

---

## 📦 前置依赖（请从官方仓库下载）

本仓库仅包含开源 PowerShell 脚本，**不打包分发第三方内核驱动或二进制文件**。使用前请下载安装以下官方软件：

| 组件 | 作用 | 官方链接 |
| :--- | :--- | :--- |
| **SMUDebugTool (Ryzen SDT)** | 提供核心通信库 `ZenStates-Core.dll`（本工具自动读取并兼容其 `profiles\co_profile.txt`） | [https://github.com/irusanov/SMUDebugTool](https://github.com/irusanov/SMUDebugTool) |
| **ZenStates-Core** | 底层 AMD SMU 读写托管库（已内置于 SMUDebugTool 发行包中） | [https://github.com/irusanov/zenstates-core](https://github.com/irusanov/zenstates-core) |
| **PawnIO 驱动** | 现代签名内核驱动，供 `ZenStates-Core` 安全读写 SMU（必需） | [https://github.com/namazso/PawnIO](https://github.com/namazso/PawnIO) |
| **Intel PresentMon** *(可选)* | 自动采集游戏 Avg FPS / 1% Low（装有 NVIDIA FrameViewSDK 时会自动探测） | [https://github.com/GameTechDev/PresentMon](https://github.com/GameTechDev/PresentMon) |

---

## 🚀 使用步骤

### 1. 安装前置软件并下载本项目
1. 安装官方 **[PawnIO](https://github.com/namazso/PawnIO)** 驱动。
2. 下载解压 **[SMUDebugTool](https://github.com/irusanov/SMUDebugTool)** 到本地任意文件夹（如 `C:\Tools\SMUDebugTool`）。
3. 克隆或下载本仓库：
   ```bash
   git clone https://github.com/jayshen2/ryzen-auto-tuner.git
   cd ryzen-auto-tuner
   ```

### 2. 配置参数（可选）
首次运行会自动从 `config.example.json` 复制生成 `config.json` 并提示输入你的 `SMUDebugTool` 文件夹路径，也可手动编辑：

```json
{
  "smuDebugToolDir": "C:\\Tools\\SMUDebugTool",
  "profilePath": "",
  "presentMonPath": "",
  "gameProcess": "bfv.exe",
  "roundSeconds": 45,
  "settleSeconds": 4,
  "waitForStartSignal": false,
  "fmaxCandidates": [4850, 4650, 4450],
  "enableCoDeepening": true,
  "coStepOffsets": [-2, -4],
  "coMaxNegative": -26,
  "coMaxNegativeForDeepCore": -26
}
```
> 提示：如果只想零黑屏风险纯测试频率上限，将 `"enableCoDeepening"` 改为 `false` 即可。

### 3. 启动全自动后台调优
1. 右键 **`Start_AutoTune_RunAsAdmin.bat`** → **以管理员身份运行**。
2. 切进游戏或压力测试场景，回到终端按回车，3 秒后切回游戏正常游玩（全程约 4~5 分钟，无需干预）。
3. 全部跑完会响 **3 声提示音**，终端自动打印 **原参数 vs 最优参数前后对比表**，并将最优参数直接锁定写入 CPU 与 `co_profile.txt`。

### 4. 安装开机 + 睡眠唤醒持久化任务
右键 **`Install_WakeTask_RunAsAdmin.bat`** → **以管理员身份运行**，即可让新参数在每次开机、睡眠唤醒和合盖待机后自动静默重锁（卸载执行 `.\src\InstallAutoApplyTask.ps1 -Uninstall`）。

### 5. 一键恢复原始参数
以管理员 PowerShell 运行：
```powershell
.\src\AutoTune.ps1 -RestoreOriginal
```

---

## ⚠️ 风险与注意事项

- **硅片体质差异**：降压接近核心极限时可能出现瞬间黑屏/重启，重启后主板会自动恢复默认安全状态，不会损坏硬件；日常轻载/切桌面如遇偶发不稳定，请将 CO 往回调 1~2 档。
- **反作弊兼容性**：尽管脚本全程只初始化一次 `ZenStates-Core` 实例（避免反复装卸驱动），部分内核级反作弊（ACE、EA Anticheat、Vanguard 等）仍可能在游戏运行中对 `PawnIO` 或 ETW 采集弹出提示。建议优先在单人游戏、训练场或拷机负载下完成调优。
- **部分移动端芯片 FMAX 下限**：例如 Ryzen 9 7940HX 通过 SMU 最多从 5250 MHz 下调至 4250 MHz，脚本会自动通过 `GetFMax()` 回读真实生效值并如实展示在报告中。

---

## 📁 目录结构

```text
ryzen-auto-tuner/
├── src/
│   ├── AutoTune.ps1              # 全自动两阶段后台调优、WHEA 熔断与一键还原
│   ├── ApplyProfile.ps1          # 静默同时应用 CO + FMax 并回读日志校验
│   └── InstallAutoApplyTask.ps1  # 开机登录 + 睡眠/待机唤醒持久化计划任务安装/卸载
├── Start_AutoTune_RunAsAdmin.bat
├── Install_WakeTask_RunAsAdmin.bat
├── config.example.json
├── LICENSE
└── README.md
```

---

## 📄 开源协议

本项目基于 [MIT License](./LICENSE) 开源。
