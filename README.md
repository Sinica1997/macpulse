<div align="center">
  <img src="assets/icon-128.png" width="88" height="88" alt="MacPulse 图标">
  <h1>MacPulse</h1>
  <p><strong>先看清空间为什么增长，再决定清理什么。</strong></p>
  <p>macOS 存储增长监控与清理工具</p>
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
  <p><a href="#安装与更新"><strong>安装 MacPulse</strong></a></p>
  <p><strong>简体中文</strong> · <a href="README.en.md">English</a></p>
  <p><a href="#界面预览">界面预览</a> · <a href="#安装与更新">安装</a> · <a href="docs/guide.zh-CN.md">使用指南</a> · <a href="docs/development.md">开发</a> · <a href="https://github.com/Sinica1997/macpulse/issues">反馈</a></p>
</div>

## 核心功能

“磁盘还剩多少”只是起点。MacPulse 记录空间的历史变化，帮助你找到过去一天、一周或一个月里持续增长的目录、文件和应用。性能监控作为辅助功能。

- **存储增长排行**：比较占用、变化量、变化率和趋势，支持按当前时段生成 AI 增长总结。
- **应用增长**：把已有快照归属到应用，查看应用本体、缓存和数据的变化。
- **存储感知**：按目录逐级浏览空间去向，核对当前大小与历史变化。
- **按需清理**：检查缓存、大文件、应用关联文件和开发工具缓存，默认移到废纸篓。
- **清理历史**：按批查看操作，在废纸篓内容仍存在时放回原位置。
- **Homebrew 管理**：查看和搜索软件包，通过本机 brew 执行安装、更新、卸载及清理预览。
- **扫描历史**：分页查看完整扫描与增量更新的时间、耗时、记录数量和读取受限位置。
- **后台监测**：定时完整扫描与 FSEvents 增量回放，提醒空间不足和异常增长；可设置历史容量上限。
- **辅助性能监控**：菜单栏展示 CPU、内存压力、磁盘读写、网络和整机功耗；CPU 与磁盘按负载阈值变色，温度与功耗按 macOS 系统热压力变色，支持整机及单应用 AI 占用分析。
- **可调采集与面板**：低、中、高三档采样频率及自定义间隔，菜单栏面板透明度可调。

## 界面预览

以下为实际原生界面，使用示例数据与示例 AI 结果。

### 存储概览

![存储概览：容量、空间分布与历史趋势](assets/screenshots/overview.png)

### 增长排行与 AI 增长总结

![增长排行与 AI 增长总结：按时段解释增长来源](assets/screenshots/growth.png)

### 缓存清理

![缓存清理：按分类核对候选项目](assets/screenshots/cleanup.png)

### 可选的 AI 应用占用分析

![单应用 AI 分析：应用与辅助进程占用、观察结论和处理建议](assets/screenshots/application-ai.png)

### 性能监控与菜单栏设置

![性能实时读数、整机功耗与菜单栏显示和轮播设置](assets/screenshots/performance.png)

菜单栏可独立排序、隐藏或轮播各项指标。功耗显示整机实测瓦数，颜色跟随系统热压力。变色规则与操作步骤见[使用指南](docs/guide.zh-CN.md#菜单栏与实时监控)。

## 安装与更新

应用支持 **macOS 13 或更高版本**。当前使用源码安装，需要 Python 3 和 Xcode 26 或更高版本，或含 macOS 26 SDK 的 Command Line Tools。

```bash
git clone https://github.com/Sinica1997/macpulse.git
cd macpulse
/usr/bin/python3 macpulse.py signing setup --trust
/usr/bin/python3 macpulse.py install
/usr/bin/python3 macpulse.py open
```

应用安装到 `~/Applications/MacPulse.app`，安装命令同时注册用户级定时扫描任务。首次运行时按引导授予完全磁盘访问权限，再扫描建立存储基线。

更新时先退出 MacPulse，等待扫描或清理完成，再执行 `git pull` 和 `/usr/bin/python3 macpulse.py install`，然后重新打开应用。首次设置的本地更新签名会供后续构建沿用。

仓库已提供独立安装包的构建与发布流程。安装包发布后，可从 [Releases](https://github.com/Sinica1997/macpulse/releases) 下载匹配芯片的 DMG 或 ZIP。该构建包含 Python 与后端，使用临时签名，尚未经过 Apple 公证。构建方法见开发指南。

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

[![Star History：按实际日期记录的 Star 数量](assets/star-history.svg)](https://github.com/Sinica1997/macpulse/stargazers)

Star 数量以 GitHub 实际记录为准，横轴使用 UTC 日期，随版本发布更新。

## 许可证

[MIT License](LICENSE)。第三方组件归属和完整许可保留在 [THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt)。
