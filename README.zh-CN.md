<img src="assets/icon.png" width="170" height="170" alt="FineTune Dual Engine 应用图标" align="left"/>

<h3>FineTune Dual Engine</h3>

macOS 菜单栏应用级独立音量控制、最高 4 倍音量放大、多声卡独立/同步路由、10 段均衡器（EQ）、AutoEQ 耳机频响曲线校正与 ISO 226 等响度补偿工具——采用**双引擎 CoreAudio 音频架构**（**Zero-Dot 零隐私圆点 HAL 驱动** + **Process Tap 无驱动热切换**），内置 **GitHub Releases 一键 OTA 在线检测与自动更新**。基于 GPL-3.0 协议完全免费开源。

<br clear="all"/>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-GPLv3-3a3a3c?style=for-the-badge&labelColor=1c1c1e" alt="许可证：GPL v3"></a>
  <a href="https://www.apple.com/macos/"><img src="https://img.shields.io/badge/macOS-15.4%2B-3a3a3c?style=for-the-badge&labelColor=1c1c1e&logo=apple&logoColor=white" alt="macOS 15.4+"></a>
  <img src="https://img.shields.io/badge/隐私状态圆点-零触发_(HAL_模式)-30D158?style=for-the-badge&labelColor=1c1c1e" alt="零隐私圆点">
</p>

<p align="center">
  <a href="README.md">English</a> · <strong>简体中文</strong>
</p>

<p align="center">
  <img src="assets/screenshot-main.png" alt="FineTune Dual Engine 主界面" width="700">
</p>
<p align="center">
  <img src="assets/screenshot-eq.png" alt="FineTune Dual Engine 10 段均衡器面板" width="700">
</p>

## 双引擎架构对比（Zero-Dot HAL 驱动 + Process Tap 热切换）

**FineTune Dual Engine** 基于 [Ronit Singh 的 FineTune](https://github.com/ronitsingh10/FineTune)（GPL-3.0）深度重构了底层音频拦截管线，将 macOS 右上角菜单栏的紫色圆点（录屏/系统录音）与橙色圆点（麦克风）严格留给真正高风险的录制场景，日常听歌、看视频时状态栏干净无干扰：

| 特性对比 | 引擎一：Zero-Dot HAL 驱动模式（默认） | 引擎二：Process Tap 无驱动模式（可选） |
| :--- | :--- | :--- |
| **底层拦截机制** | 纯输出 `AudioServerPlugIn`（`FineTuneHAL.driver`，零输入流）+ Seatbelt 兼容无锁 SPMC 共享内存 + 纯输出 `AUHAL` | `AudioHardwareCreateProcessTap` + 私有聚合设备 |
| **录屏与系统录音 TCC 权限** | **零权限（冷启动零弹窗）** | 需授权（`屏幕与系统音频录制`） |
| **菜单栏紫色隐私圆点** | **永不触发** | 只要有应用发声即常亮 |
| **菜单栏橙色麦克风圆点** | **永不触发**（驱动与宿主均严格零输入流） | 不触发 |
| **`F10–F12` 原生媒体音量键** | 原生支持（通过虚拟声卡音量属性转发至硬件/DDC/软件层，无需辅助功能权限） | 需授予辅助功能（Accessibility）权限 |
| **会议 / AirPods 硬件直通** | 菜单栏顶部一键切换 **Direct Hardware Passthrough**（闪电图标） | 卸载单应用音频 Tap |
| **DSP 与多设备路由** | 100% 共享（4 倍增益、10 段 EQ、AutoEQ、ISO 226 等响度补偿、多设备同步输出） | 100% 共享 |

## 本地编译与一键部署（无需安装完整 Xcode.app）

支持在完整 `Xcode.app` 或仅安装 **macOS Command Line Tools**（`xcode-select --install`，兼容 macOS 15.4 / 26 / 27）环境下直接原生编译：

```bash
# 1. 运行 C11 无锁共享内存环形队列与 +150 ppm 晶振时钟漂移自适应重采样测试
make test

# 2. 一键编译并安装 HAL 驱动、看门狗与 /Applications/FineTune Dual Engine.app（自动迁移旧版 FineTune.app）
make install
```

随时卸载 HAL 驱动并立即恢复物理扬声器原生输出：

```bash
make uninstall-driver
```

## 应用内检测更新与一键 OTA 在线升级

**FineTune Dual Engine** 内置基于 GitHub Releases API 的原生 OTA 更新器（**Settings → Updates**）：
- **免付费证书开箱即用**：后台每 12 小时自动检测最新 Release（也可在 **Settings → Updates** 或 **About** 页手动点击 **Check Now / Check for Updates…**），无需每年 $99 的 Apple Developer ID 或配置复杂的签名密钥。
- **菜单栏更新提示**：检测到新版本时，菜单栏弹窗右上角会出现高亮下载图标（`arrow.down.circle.fill`），点击直达更新卡片并展示 Release Notes。
- **一键下载、自动升级驱动并重启**：点击 **Update & Relaunch** 后，应用在后台流式下载最新 `.zip` / `.dmg`、校验签名与可执行文件、自动清除 Gatekeeper 隔离属性（`xattr -cr`）、按需升级 `FineTuneHAL.driver`，原子替换 `/Applications/FineTune Dual Engine.app` 并自动重启。
- **GitHub Actions 全自动发版**：仓库内置 `.github/workflows/release.yml`，每次向 GitHub 推送 `v*` 标签（如 `git tag v1.9.9 && git push origin v1.9.9`），云端会自动编译 Universal 通用包并发布 `FineTune-Dual-Engine-v<VER>-macOS.zip`、`.dmg` 与 `SHA256SUMS.txt`。

## 致谢与开源协议

- **上游项目**：基于 **Ronit Singh** 开发的 [FineTune](https://github.com/ronitsingh10/FineTune)（`© 2026 Ronit Singh`）构建。
- **开源许可**：遵循 [GNU General Public License v3.0 (GPL-3.0)](LICENSE) 协议开源。
