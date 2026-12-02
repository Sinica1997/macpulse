# MacPulse

**先看清空间为什么增长，再决定清理什么。**

MacPulse 是一款以**存储增长监控**为核心的 macOS 菜单栏工具：记录磁盘与目录的历史变化，找到持续增长的应用和文件，并在核对后清理。CPU、内存、网络等性能监控作为辅助功能。

[English](README.en.md) · [使用指南](docs/guide.zh-CN.md) · [开发指南](docs/development.md) · [参与贡献](CONTRIBUTING.md)

![macOS 13+](https://img.shields.io/badge/macOS-13%2B-black?logo=apple)
![Swift + Python](https://img.shields.io/badge/Swift%20%2B%20Python-native-orange)
![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)
![CI](https://github.com/Sinica1997/macpulse/actions/workflows/ci.yml/badge.svg)

## 它解决什么问题

“磁盘还剩多少”只是起点。MacPulse 更关注：**过去一天、七天或一个月，哪些目录变大了，哪些应用的数据在持续增长，清理后释放了多少？**

| 能力 | 你能看到或执行的操作 |
|---|---|
| 存储增长排行 | 比较文件与目录的大小变化、变化率和趋势；同时查看增长与减少。 |
| 应用增长 | 将已有存储快照归属到应用，查看应用本体、缓存与数据的变化；不为排行榜逐个递归扫描。 |
| 存储感知 | 按目录逐级浏览占用，在同一处查看当前大小与历史变化。 |
| 按需清理 | 检查缓存、大文件、应用关联文件和开发工具缓存，默认移到废纸篓。 |
| 清理历史 | 查看按批记录的清理结果，并在废纸篓内容仍存在时放回原位置。 |
| 低频后台监测 | 定时完整扫描与 FSEvents 增量回放，发现空间不足或目录异常增长。 |
| 辅助性能监控 | 菜单栏读数、CPU、内存、磁盘 I/O、网络与可用硬件传感器。 |

界面采用原生 AppKit，支持深浅外观。项目借鉴 [Stats](https://github.com/exelban/stats) 的菜单栏工具体验，但以存储变化为产品主线；MacPulse 与 Stats 无隶属关系。

## 从源码安装

目前提供源码安装。需要 **macOS 13+、Python 3 和 Xcode Command Line Tools**，无需 Python 第三方包；Intel 与 Apple silicon 均按本机架构构建，硬件传感器的可用性取决于设备。

```bash
# 没有 Xcode Command Line Tools 时先安装，按系统提示完成
xcode-select --install

git clone https://github.com/Sinica1997/macpulse.git
cd macpulse

# 首次设置固定的本地更新签名，系统可能要求确认钥匙串信任
/usr/bin/python3 macpulse.py signing setup --trust
/usr/bin/python3 macpulse.py install
/usr/bin/python3 macpulse.py open
```

安装会在 `~/Applications/MacPulse.app` 创建应用，并注册用户级后台任务 `~/Library/LaunchAgents/local.macpulse.plist`。应用后端依赖此源码目录，请将仓库放在固定位置并保留；搬家后需重新运行 `install`。固定签名用于正常更新时保持权限身份，不是 Apple 公证或开发者分发签名。

首次使用可在“系统设置 → 隐私与安全性 → 完全磁盘访问权限”中授权 MacPulse，再执行一次扫描。未授权时仍可使用，但部分目录不会计入统计。

更新前退出 MacPulse，并等待扫描或清理结束：

```bash
git pull --ff-only
/usr/bin/python3 macpulse.py install
/usr/bin/python3 macpulse.py open
```

完整的签名、权限、数据迁移与卸载步骤见 [使用与维护指南](docs/guide.zh-CN.md)。

## 建立你的存储基线

1. 打开应用并运行第一次扫描，建立当前占用基线。
2. 保留后台监测。默认每 6 小时完整扫描、每小时增量更新，频率可在设置中调整。
3. 有两次可比记录后，在“增长排行”或“应用增长”选择时段，追踪变化来源。
4. 进入存储感知或清理页核对路径与用途，再选择需要清理的项目。

历史不足、权限或扫描范围变化时，部分增长数据会显示“—”。列表说明会给出实际比较跨度，不会补造首次使用前的历史。修改文件或目录的记录大小门槛后，应先完整扫描建立新基线，再等待下一次可比扫描，避免将统计范围变化误读为增长。APFS 快照、共享块、文件权限与系统元数据可能造成已用空间和目录合计之间的差额；该差额不等于可安全删除的空间。

清理默认进入废纸篓；清空废纸篓、永久删除及 Homebrew 清理无法通过清理历史恢复。应用关联采用保守的本地元数据匹配，无法保证发现所有残留文件。建议先检查候选与关联证据。

## 本地数据与可选 AI

存储扫描、增长分析与性能监控在本机完成，基础功能无需 AI 服务。历史与设置默认保存在 `~/Library/Application Support/MacPulse/`，缓存和日志分别位于 `~/Library/Caches/MacPulse/` 与 `~/Library/Logs/MacPulse/`。

AI 仅在你配置接口并主动请求分析时使用。请求可能包含路径、应用与进程名称、大小、时间、关联证据或所选性能读数；不发送文件正文。API Key 存入 macOS 钥匙串。路径本身也可能包含敏感信息，使用前请核对接口及其数据政策；HTTP 地址使用明文传输。详见 [隐私与安全说明](SECURITY.md)。

## 命令行

```bash
python3 macpulse.py status             # 磁盘和扫描状态
python3 macpulse.py scan               # 请求完整扫描
python3 macpulse.py growth -p 7d       # 最近七天的目录变化
python3 macpulse.py top ~/Library      # 子项大小和变化
python3 macpulse.py storage            # 查看实际数据路径，不创建数据
python3 macpulse.py --help
```

## 开发与贡献

欢迎改进存储增长归因、扫描可靠性、清理保护与使用体验。提交问题前请搜索现有 [Issues](https://github.com/Sinica1997/macpulse/issues)，分享日志时先隐藏个人路径与密钥。

```bash
python3 scripts/check.py
python3 scripts/build_macos.py --output .build/MacPulse.app
```

构建检查与源码结构见 [开发指南](docs/development.md)，提交规范见 [CONTRIBUTING.md](CONTRIBUTING.md)。后续方向见 [路线图](docs/roadmap.md)，版本变化见 [CHANGELOG.md](CHANGELOG.md)。

## 许可证与致谢

MacPulse 采用 [MIT License](LICENSE)。传感器集成包含来自 [pulse-sensors](https://github.com/elpofigisto/pulse-sensors) 和 [Stats](https://github.com/exelban/stats) 的 MIT 组件，完整归属与许可见 [THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt)。
