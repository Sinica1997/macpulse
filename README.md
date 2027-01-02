<div align="center">
  <img src="assets/icon-128.png" width="88" height="88" alt="MacPulse 图标">
  <h1>MacPulse</h1>
  <p><strong>先看清空间为什么增长，再决定清理什么。</strong></p>
  <p>macOS 存储增长监控与清理工具 · 1.0.5 正式版</p>
  <p>
    <a href="https://github.com/Sinica1997/macpulse/stargazers"><img src="https://img.shields.io/github/stars/Sinica1997/macpulse?style=flat-square" alt="GitHub Stars"></a>
    <a href="https://github.com/Sinica1997/macpulse/forks"><img src="https://img.shields.io/github/forks/Sinica1997/macpulse?style=flat-square" alt="GitHub Forks"></a>
    <a href="https://github.com/Sinica1997/macpulse/issues"><img src="https://img.shields.io/github/issues/Sinica1997/macpulse?style=flat-square" alt="GitHub Issues"></a>
    <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue?style=flat-square" alt="MIT License"></a>
    <a href="https://github.com/Sinica1997/macpulse/actions/workflows/ci.yml"><img src="https://github.com/Sinica1997/macpulse/actions/workflows/ci.yml/badge.svg?branch=main&event=push" alt="CI"></a>
  </p>
  <p>
    <img src="https://img.shields.io/badge/macOS-13%2B-111111?style=flat-square&logo=apple" alt="macOS 13+">
    <img src="https://img.shields.io/badge/Swift-AppKit-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift / AppKit">
    <img src="https://img.shields.io/badge/Python-stdlib-3776AB?style=flat-square&logo=python&logoColor=white" alt="Python 标准库">
  </p>
  <p><a href="https://github.com/Sinica1997/macpulse/releases/latest"><strong>下载 MacPulse</strong></a></p>
  <p><strong>简体中文</strong> · <a href="README.en.md">English</a></p>
  <p><a href="#界面预览">界面预览</a> · <a href="#安装与更新">安装</a> · <a href="docs/guide.zh-CN.md">使用指南</a> · <a href="docs/development.md">开发</a> · <a href="https://github.com/Sinica1997/macpulse/issues">反馈</a></p>
</div>

## 核心功能

“磁盘还剩多少”只是起点。MacPulse 记录空间的历史变化，帮助你找到过去一天、一周或一个月里持续增长的目录、文件和应用。性能监控作为辅助功能。

- **存储增长排行**：比较占用、变化量、变化率和趋势，支持按当前时段生成 AI 增长总结。
- **应用增长**：把已有快照归属到应用，查看应用本体、缓存和数据的变化。
- **存储感知**：按目录逐级浏览空间去向，核对当前大小与历史变化。
- **按需清理**：检查缓存、大文件、应用关联文件和开发工具缓存，支持多选和全选，确认所选数量与大小后批量移到废纸篓。
- **AI 工具管理**：分清 ChatGPT / Codex、Claude 等 AI 工具的对话、缓存、更新包与运行组件，给出清理建议。
- **清理历史**：按批查看操作，在废纸篓内容仍存在时放回原位置。
- **Homebrew 管理**：查看和搜索软件包，通过本机 brew 执行安装、更新、卸载及清理预览。
- **扫描历史**：分页查看完整扫描与增量更新的时间、耗时、记录数量和读取受限位置。
- **后台监测**：定时完整扫描与 FSEvents 增量回放，提醒空间不足和异常增长；可设置历史容量上限。
- **辅助性能监控**：菜单栏展示 CPU、内存压力、磁盘读写、网络和整机功耗；CPU、内存、磁盘与温度按数值阈值变色，功耗按 macOS 系统热压力变色，支持整机及热门进程 AI 占用分析。
- **性能小组件**：在 macOS 小组件中添加 MacPulse，小号查看 CPU 与内存压力，中号增加磁盘、网络读写，点击进入性能监控。刷新由系统调度，卡片显示采样时间。
- **应用内更新**：关联 GitHub Releases，有新版时侧栏“设置”下方出现下载图标并弹出系统横幅，确认后自动下载、校验并重启；发布说明支持 Markdown 排版与可点击链接。
- **低资源占用**：系统数据直接读取，只在需要时调用系统工具；低、中、高三档采样频率及自定义间隔。

## 界面预览

以下为实际原生界面，使用虚构的示例数据与示例 AI 结果。完整说明见[使用指南](docs/guide.zh-CN.md)。

### 存储概览

![存储概览：可用空间、可清理项目、增长与空间去向](assets/screenshots/overview.png)

### 增长排行与 AI 增长总结

![增长排行与 AI 增长总结：按时段解释增长来源](assets/screenshots/growth.png)

### 应用增长

![应用增长：按应用汇总占用、变化量与增长率](assets/screenshots/app-growth.png)

### 缓存清理

![缓存清理：按应用和分类核对可清理项目](assets/screenshots/cleanup.png)

### 大文件与批量清理

![大文件多选：所选数量、合计大小与批量移到废纸篓](assets/screenshots/large-files.png)

勾选项目或使用“选择全部”，核对列表底部的数量和大小，再点击“移到废纸篓…”。悬停在被截断的名称或数值上可查看完整文字。

### 性能监控与 AI 资源分析

![性能监控：AI 资源分析、CPU 与内存的实时读数和曲线](assets/screenshots/performance.png)

菜单栏可独立排序、隐藏或轮播各项指标。功耗显示整机实测瓦数，颜色跟随系统热压力。变色规则与操作步骤见[使用指南](docs/guide.zh-CN.md#菜单栏与面板)。

### 软件更新

![软件更新设置与侧栏“设置”下方的下载入口](assets/screenshots/update.png)

## 安装与更新

当前版本为 **1.0.5 正式版**。菜单栏的指标标题与读数现在居中对齐，左右留白更少。CPU 从 99% 升到 100% 时，百分号会保留，旁边的指标也保持原位。

应用支持 **macOS 13 或更高版本**。从 [Release 页面](https://github.com/Sinica1997/macpulse/releases/latest) 下载与你的 Mac 芯片匹配的安装包：

| Mac 类型 | DMG 安装包 | ZIP 压缩包 |
|---|---|---|
| Apple silicon（M1 / M2 / M3 / M4 等） | [下载 arm64.dmg](https://github.com/Sinica1997/macpulse/releases/download/v1.0.5/MacPulse-1.0.5-arm64.dmg) | [下载 arm64.zip](https://github.com/Sinica1997/macpulse/releases/download/v1.0.5/MacPulse-1.0.5-arm64.zip) |
| Intel | [下载 x86_64.dmg](https://github.com/Sinica1997/macpulse/releases/download/v1.0.5/MacPulse-1.0.5-x86_64.dmg) | [下载 x86_64.zip](https://github.com/Sinica1997/macpulse/releases/download/v1.0.5/MacPulse-1.0.5-x86_64.zip) |

1. 打开 DMG，把 `MacPulse.app` 拖入“应用程序”；也可解压 ZIP 后移动应用。
2. 从“应用程序”打开 MacPulse。安装包已包含 Python 运行时与后端，**无需安装 Python、Xcode 或保留源码目录**。
3. 首次运行时按引导授予完全磁盘访问权限，再扫描建立存储基线。放入 `/Applications` 或 `~/Applications` 后，首次启动会注册用户级定时扫描任务。

当前安装包使用临时签名，尚未经过 Apple 公证。如果 macOS 阻止打开，请核对下载来源后，在“系统设置 → 隐私与安全性”中选择“仍要打开”。Release 提供 [SHA-256 校验文件](https://github.com/Sinica1997/macpulse/releases/download/v1.0.5/SHA256SUMS.txt)。

在“设置 → 软件更新”中检查 GitHub Releases，可配置自动检查、自动下载并安装、更新提示。默认每 6 小时检查并提示，自动安装需手动开启。发现新版后，侧栏“设置”下方会出现下载图标，点击确认即可下载并重启更新，确认后会打开更新页显示下载进度；同时弹出系统横幅，横幅上可直接选择“立即更新”，启动时仍未更新会再次提醒（每天至多一次）。应用安装在可写的 `/Applications` 或 `~/Applications` 时支持应用内更新，校验安装包后等待任务结束并重启。已安装 1.0.0 及以后版本的用户可直接使用应用内更新升级到 1.0.5。更早的版本需从 Release 手动下载最新正式版替换一次。macOS 可能要求重新授予完全磁盘访问权限。

<details>
<summary>开发者：从源码安装</summary>

需要 Python 3，以及 Xcode 26 或更高版本，或含 macOS 26 SDK 的 Command Line Tools。

```bash
git clone https://github.com/Sinica1997/macpulse.git
cd macpulse
/usr/bin/python3 macpulse.py signing setup --trust
/usr/bin/python3 macpulse.py install
/usr/bin/python3 macpulse.py open
```

源码安装到 `~/Applications/MacPulse.app`，并注册用户级定时扫描任务。请保留源码目录。后续更新前退出应用，等待扫描或清理完成，再执行 `git pull --ff-only` 和 `/usr/bin/python3 macpulse.py install`。构建沿用首次设置的本地签名。

</details>

签名、权限、命令行与源码安装细节见 [使用指南](docs/guide.zh-CN.md)。

## 开始追踪空间变化

1. 运行第一次扫描，建立占用基线。
2. 保留后台监测，默认每 6 小时完整扫描、每小时增量更新。
3. 有两次可比记录后，在增长排行或应用增长中选择时段。
4. 核对路径、用途和关联证据，再选择清理项目。

<details>
<summary>统计与清理说明</summary>

- 历史不足、权限或扫描范围变化时，部分增长值显示“—”；不会补造首次使用前的历史。
- 修改文件或目录的记录大小门槛后，先完整扫描建立新基线，再等待下一次可比扫描。
- APFS 快照、共享块、权限和系统元数据会影响统计差额，差额不等于可清理空间。
- 清空废纸篓、永久删除和 Homebrew 清理无法通过清理历史恢复。
- 应用关联采用保守的本地元数据匹配，可能遗漏特殊残留。

</details>

## 本地数据与可选 AI

扫描、增长分析与性能监控在本机完成。AI 需自行配置接口并主动调用；可解释增长来源、评估清理候选或分析整机与单个应用的资源占用。请求可能包含路径、应用或进程名称、大小和所选指标，不发送文件正文。API Key 保存在 macOS 钥匙串。

历史与设置默认位于 `~/Library/Application Support/MacPulse/`。缓存与日志使用对应的 `Library/Caches/`、`Library/Logs/` 目录。详见 [隐私与安全说明](.github/SECURITY.md)。

## 开发与贡献

```bash
python3 scripts/check.py
python3 scripts/build_macos.py --output .build/MacPulse.app
```

欢迎参与存储归因、扫描可靠性和清理体验的改进：[开发指南](docs/development.md) · [贡献说明](.github/CONTRIBUTING.md) · [提交问题](https://github.com/Sinica1997/macpulse/issues)。

## Star History

如果 MacPulse 对你有帮助，欢迎点亮 Star。

[![Star History Chart](https://api.star-history.com/svg?repos=Sinica1997/macpulse&type=Date)](https://www.star-history.com/#Sinica1997/macpulse&Date)

## 许可证

MacPulse 原创代码采用 [MIT License](LICENSE)。第三方材料、派生部分及历史分发适用各自许可，完整来源和条款见 [THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt)。Pearcleaner 的许可包含 Commons Clause，相关受保护材料和派生部分不由本项目的 MIT 许可重新授权。
