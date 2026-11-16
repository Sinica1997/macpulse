# MacPulse — Mac 系统监控

MacPulse 是原生 macOS 菜单栏监控与磁盘空间管理工具。AppKit 界面负责实时监控、历史图表和文件操作；Python 后端按需执行目录扫描、报告生成、AI 分析与维护，完成后退出。

本文是当前版本的统一使用与维护文档。项目保留正式运行、安装和重建所需的源码、资源及第三方许可；临时性能实验、截图工具、测试夹具和历史验收文档不属于运行内容。

## 安装与更新

需要 macOS、系统 Python 3 和包含 `swiftc` 的 Xcode Command Line Tools；不需要安装 Python 第三方包。在项目目录执行：

```bash
# 首次安装：建立固定更新签名，仅需设置一次
/usr/bin/python3 macpulse.py signing setup --trust
/usr/bin/python3 macpulse.py install

# 后续更新：沿用原来的签名身份
/usr/bin/python3 macpulse.py install
/usr/bin/python3 macpulse.py open
```

安装位置为 `~/Applications/MacPulse.app`，应用标识为 `local.macpulse.agent`。安装会构建原生 App、命令行性能工具 `bin/mpmon` 和文件变更回放组件 `bin/mpwatch`，并注册用户任务 `~/Library/LaunchAgents/local.macpulse.plist`。更新前退出正在运行的 MacPulse，并等待扫描或清理结束；仅修改源码不会更新已运行的原生程序。

固定签名使用用户钥匙串中的专用 `MacPulse Local Updates` 证书。首次设置只信任代码签名用途，不增加 HTTPS 信任，也不修改系统权限数据库。签名配置只保存公开证书和指纹，私钥留在钥匙串；请保留原用户钥匙串及 `~/Library/Application Support/MacPulse/signing.json`。检查状态：

```bash
/usr/bin/python3 macpulse.py signing status
```

正常更新使用同一证书和应用标识，并在验证新程序后替换；构建或签名失败会保留原应用。首次从临时签名版切换，或丢失原证书后建立新身份，可能需要重新授予完全磁盘访问权限。

默认不创建系统命令链接。下文统一使用 `python3 macpulse.py`；需要短命令时可显式运行 `python3 macpulse.py install --link-cli`，仅在目录可写时创建 `/usr/local/bin/macpulse`，不要求 sudo。

## 界面与导航

左侧栏按类别分组：概览单独列在最上面；“性能”下是性能监控；“存储分析”下是增长排行和存储感知；“存储清理”下是缓存清理、应用卸载和大文件；设置固定在侧栏底部。当前页面的图标填满本页的颜色、图形变白，其余页面是淡色底的彩色图标。

- **概览**显示容量、可用空间、性能摘要、空间去向、历史趋势和近期增长。空间去向的颜色块悬停显示名称、大小、占比及说明；点击颜色块或图例进入对应的存储感知目录。系统与虚拟内存进入系统目录，汇总项目、未统计和可用空间进入磁盘根目录。
- **性能监控**包含监控、应用、异常事件三个分栏。图表共用时间范围，支持小时、天数与自定义时段，最长不超过性能历史保留时间。
- **增长排行**按增长量或增长率排序，可筛选文件、文件夹，选择显示数量；点击项目进入存储感知。
- **存储感知**采用 Finder 层级与文件行样式。路径栏可逐级返回；面积图按当前大小排列，列表可按大小、增长、修改时间或名称排序。真实目录内容在后台读取和计算，权限不足或统计未完成时明确标识；离开页面暂停现场读取。文件夹直接打开，外部跳转到文件时打开父目录并高亮。
- **存储清理**下设缓存清理、应用卸载、大文件三个独立页面。缓存清理还可切换到“已删除但仍占用”，查看仍被进程持有的已删除文件。
- **设置**集中管理系统行为、扫描、通知、异常规则、清理规则、AI 模型和自身存储。工具栏可立即扫描、刷新数据、打开数据目录及导出报告。

文件与文件夹使用统一图标、名称和路径样式。列表的 Finder、复制路径及删除入口按场景提供；系统目录、个人基础目录、应用内部文件、Homebrew 管理的文件和 MacPulse 自身文件受本地保护。

## 菜单栏与实时监控

菜单栏项目间距采用紧凑布局。性能监控页可把指标放入“显示区”“轮播区”“不显示区”；勾选控制是否采集，所在区域控制如何展示。动态展示按整组轮换，默认每 5 秒一次，可调整为 1–120 秒；没有可显示项目时保留一个脉搏图标。

点击菜单栏打开原生面板。模块默认收起，展开后展示趋势和详情；CPU、内存、磁盘、网络可查看前列进程，结束进程前需要确认并重新校验身份。磁盘程序列表展开时，同排其他卡片保持各自的自然高度。

“设置 → 系统设置”可调整菜单栏总开关、登录启动与轻量模式。“采样与扫描”统一设置菜单栏、实时页面、后台指标、进程和传感器的采样间隔，并可一键恢复推荐频率。菜单栏默认 2 秒（1–60 秒），其他频率分别在调整窗口中标注推荐值。隐藏一个指标或整个菜单栏不会自动关闭已开启的监控。

主窗口和面板按需创建，关闭后释放界面和已载入的报告。轻量模式关闭主窗口后隐藏程序坞图标，并在合适时机由新进程接手菜单栏和后台采样，以释放系统界面缓存与内存碎片；历史先落盘，扫描、清理或面板使用期间会等待。选择“退出 MacPulse”才完全退出。

扫描报告的并发读取会合并，解析后只保留界面所需的模型。概览隐藏时延后重建，性能页屏幕外的图表跳过周期更新。扫描任务按完成顺序合并结果，并限制在途任务数量；目录索引压缩和存储感知的递归遍历及时释放临时对象，降低大目录下的内存峰值。

“设置 → 通知”的“异常通知类型”按 CPU、温度、内存、存储空间和应用异常显示简短入口，可直接开关每类通知，点击设置后在独立窗口调整触发阈值；异常记录和再次提醒间隔也在此设置。关闭某类通知只停止提醒，异常仍按规则记录。

### 指标口径

| 指标 | 统计内容与限制 |
|---|---|
| CPU | 整机总占用、用户／系统占用、核心、负载及进程排行。MacPulse 按整机全部核心归一化，100% 代表全部核心占满；活动监视器的进程 CPU 以单核 100% 计，两者需按核心数换算。 |
| 内存 | 已用、总量、App 内存、联动内存、压缩、缓存、压力和交换空间；进程内存尽量与活动监视器的实际占用口径一致。 |
| 磁盘 | 启动数据卷的容量与可用空间，以及所在物理设备的读写速率。外接磁盘单独显示；同一物理设备上的多个卷可能共享读写计数，不应相加。新设备、缺失计数或两次样本不足时显示“—”。 |
| 网络 | 当前接口、IP、下载／上传速率和累计量。进程流量按需通过系统 `nettop` 读取，缺失读数不当成零。 |
| GPU | 系统提供的利用率、渲染器、拼贴器、显存及应用 GPU 时间；并行 GPU 时间不能直接视为整个设备的利用率。 |
| 温度与风扇 | CPU、GPU、SSD、电池温度及风扇转速；硬件读数约每 5 秒更新。默认显示 CPU 曲线，点击其他设备卡片叠加曲线，再次点击已选卡片可隐藏它，至少保留一条，并记住选择。只读，不控制风扇。缺失或采集中断的曲线留空。 |
| 电池健康 | 电量、电源、循环、温度及容量健康。优先读取系统暴露的最大容量百分比；缺失时以原始满充容量／设计容量估算，可能与系统设置中平滑后的健康百分比不同。 |

监控页只更新屏幕内的卡片与图表，进程列表滚出屏幕后恢复后台采样需求，告警继续按后台规则采集。应用分栏用环形窗口保留最近十分钟内存样本，小榜单与增长排行使用稳定的 Top K。推荐频率为实时指标 1 秒、可见进程列表 3 秒，后台其他指标与进程 10 秒、应用网络 30 秒；均可在“采样与扫描”中自定义。应用网络采集按进程周期向上对齐，实时网络最短 3 秒。各项采样独立调度，较长的间隔会延迟异常发现，也可能遗漏短时变化。设置页按相同监控项的推荐频率估算相对采集压力，并展示最近一次扫描的类型、耗时与快照记录数量。采样器在进程内运行，不依赖常驻监控子进程；CLI `perf` 才临时启动 `bin/mpmon`。

### 历史、异常与自身占用

性能历史保存均值和峰值，图中的虚线为峰值。精细记录按 10 秒汇总，较老数据按分钟合并；睡眠、退出或采集中断留空。记录按“设置 → 存储与缓存 → 性能日志”的天数与容量上限清理，最多保留 7 天。异常事件按规则、持续时间和去重间隔记录，可关联当时的应用或进程；内存增长只是当前会话的比较信号，不等于泄漏判定。

窗口右上角“当前程序占用”显示 MacPulse 主程序及其后端、扫描等子进程的 CPU 和内存，点击进入底部“MacPulse 程序占用”曲线。该历史跟随性能页统一时间范围，关闭窗口后仍按后台采样节奏记录。

“MacPulse 日志与缓存写入”卡片与“设置 → 存储与缓存”共用同一份统计快照，统一为“缓存与日志、历史与设置、应用文件”三个分类。文件占用按磁盘分配空间统计，合计对硬链接去重；展开后复用存储感知的文件列表，点击文件夹进入对应路径，点击文件在父目录中高亮。卡片可见时每分钟统计文件占用，主程序写入计数随实时样本更新；设置页保留原有刷新方式。两处读取共用缓存并合并并发请求，清理后重新统计，也可手动立即刷新。

卡片突出显示文件占用总量；操作、更新时间与实际对比跨度收在 ⓘ 中。“本次运行累计写入”旁的 ⓘ 显示主程序进程的启动时间。文件变化支持与增长排行相同的预设时段和自定义天数，选择独立保存；页面读取的存储快照按分钟保存在性能数据库，沿用性能历史的保留天数、容量上限和清理操作。首次使用前的变化无法补算，历史不足时使用最早可比记录，并在 ⓘ 中注明实际跨度。

菜单栏面板的趋势图与读数使用固定列宽。性能监控中的 GPU“全部程序”列表默认收起，展开后采集并显示应用的 GPU 时间。

卡片中的主程序写入速率与本次运行累计写入来自 macOS 进程计数，不包含独立扫描进程；覆盖写入、WAL、checkpoint 等都会产生写入。它与文件净变化、数据库大小或 SSD NAND 写入不是同一指标，不能相加或互相代替。

性能比较应使用同一正式构建、相同页面和操作。开发构建、短时界面布局峰值、历史平均值和菜单栏后台基线不能直接比较；直接打开性能监控、设置或应用卸载页时按需加载扫描报告；概览的最大目录不触发全树子项索引。性能页隐藏 30 秒后释放分栏视图和历史曲线，存储感知隐藏 30 秒后取消现场读取并释放目录数据，返回时重新读取；短时间切换保留现场。系统缓存也可能在视图释放后继续留在进程中。

## 扫描与空间统计

安装的 launchd 用户任务每小时启动一次，记录可用空间，并按配置决定是否扫描，完成后退出；没有常驻的文件监听进程。

- 默认每 6 小时完整扫描，使用较低 CPU 和 I/O 优先级；并发数默认 3，可设为 1–4。
- 默认每小时增量更新。`bin/mpwatch` 回放 macOS 已记录的 FSEvents，汇总内容变化目录后立即退出；忽略纯属性变化和 MacPulse 自身数据、缓存、日志产生的事件。
- 扫描规划流式读取目录，小文件仅累计大小；扫描输出逐行分类，目录索引边消费边合并，减少中间副本。增量快照先核对最终变更，再原地合并，未变化时不新增快照。
- 增量更新重新枚举变化目录，利用已有子目录索引向上更新差值；新目录才需要额外统计。移动同时更新两端，失败时保留事件位置；日志失效、卷或配置变化等情况下重新完整扫描。
- 有扫描更新时重新分析空间变化；可用空间不足或单目录增长异常时按通知与去重设置提醒。后台任务不定时生成网页报告，报告仅在打开过期界面或主动导出时生成。

时间比较读取已有历史，不因切换筛选而扫描。新增目录、授权前后覆盖范围变化不会直接当作增长；列表会显示实际对比跨度，历史不足时不保证刚好相隔所选时长。完整扫描近 3 天保留全部，增量记录逐步按小时合并；3–90 天按天保留，更早按周保留。

“未统计”是磁盘已用空间与已统计目录之间的估算差额，可能包含权限限制、文件系统元数据、快照、共享块和已删除但仍被占用的文件。完全磁盘访问权限也不能保证读取所有系统目录。APFS 共享空间、硬链接口径和采样时间差都可能造成差额，不代表磁盘损坏。

### 完全磁盘访问权限

App 未获授权时会显示引导，也可通过“文件 → 授予完全磁盘访问权限…”或 `python3 macpulse.py permission` 打开。进入“系统设置 → 隐私与安全性 → 完全磁盘访问权限”，加入 `~/Applications/MacPulse.app` 并打开开关，再扫描。

后台通过正式 App 启动，以保持一致的权限身份。手动 `scan` 默认交给后台任务；`scan --here` 在当前终端执行，权限可能不同。扫描只读取目录与文件元数据，不读取文档内容，也不会自动删除文件。

## 清理与应用卸载

缓存规则可在“设置 → 清理规则”维护，覆盖系统与个人、应用、开发工具、包管理器、Xcode、容器等类别。缓存清理和大文件默认仅展示不小于 100 MB 的项目，阈值可修改；汇总时嵌套路径不重复计入。大文件可按名称、类型或大小排序，不要求已有增长历史。

文件删除默认移到废纸篓，可恢复；永久删除需要再次确认。“已删除但仍占用”使用系统 `lsof` 查看当前账户仍持有文件的进程，通常需退出并重开对应程序才能释放，系统组件可能需要重启。

应用卸载页先选择应用，再扫描关联的缓存、偏好、日志、Application Support、容器和启动项。支持文件搜索、分类、关联证据、AI 建议及底部选择汇总。关联范围由固定版本的原版 Pearcleaner 扫描器决定；MacPulse 附加大小、元数据与本地保护，不凭 AI 增删候选或解除保护。

系统应用、运行中的应用或辅助进程、共享资源、其他独立应用和无法完整复核的项目受到保护。移到废纸篓前，原生确认框列出路径，并重新校验文件身份、共享关系和运行状态。统计或校验受数量与时间预算限制，未完成时显示“至少”或具体限制；关联快照限量保存在 `app-cleaner/`，24 小时后失效。

MacPulse 没有会员、订阅、试用、激活或付费解锁；AI 接口是否收费由用户配置的第三方服务商决定。

## AI 分析与隐私

增长排行、存储感知、缓存清理、大文件提供 AI 分析。单项按钮分析当前项目；列表级按钮把全部待分析项目合并为一次请求，完成后统一返回用途、删除影响与清理建议，分析期间显示“统一分析中”，不展示 `0/13` 一类逐项进度。存储感知会一起分析当前目录和子项目；批量请求复用扫描大小，不逐个重新运行目录大小计算。

结果缓存后不重复请求，可主动重新分析。停止时保留之前已有的建议，不显示本次停止请求的新结果。AI 建议不会自动执行删除或改变本地保护。应用卸载中的关联建议仍以本地发现与校验结果为边界。

“设置 → AI 模型”支持多个 API、轮询或顺序故障切换、连接测试、模型列表、HTTP 代理，以及 Responses、Chat Completions 两种协议。提示词可预览、修改、恢复默认；“缓存清理 → AI 生成规则”结合最近一次扫描的真实目录、占用和近 7 天增长生成个人规则，也会检查内置规则覆盖的目录内部以细分应用缓存。仅向已配置的 AI 接口发送目录元数据与已有规则，不读取文件内容；规则只能引用真实扫描候选，先预览匹配位置、占用、依据和清理方式，默认不勾选，选择保留后才应用。保存后供后续扫描在本地匹配，不会自动删除文件。

只发送分析所需的路径、名称、大小、修改时间、目录概览与本地关联证据，不发送文件内容。请求设置 `store: false`，服务方的实际保留政策由其决定；HTTP 地址使用明文传输。API Key 保存在 macOS 钥匙串服务 `MacPulse AI`，不写入 `ai.json`。

API 使用记录保存调用时间、接口、模型、结果、耗时及服务返回的 Token 用量，不保存提示词、路径或响应正文。最多保留 90 天和 10,000 次调用，界面显示最近 200 条；命中分析缓存不产生新调用记录，未返回 Token 时显示“—”。

## 存储位置与维护

| 内容 | 位置 | 清理影响 |
|---|---|---|
| 扫描数据库、性能与异常历史、设置、规则、AI 配置与记录、启动路径配置 | `~/Library/Application Support/MacPulse/` | 持久数据，删除会丢失历史或设置。 |
| 界面数据与导出报告 | `~/Library/Caches/MacPulse/report-data.json`、`report.html` | 可清理，打开界面或导出时重建。 |
| 应用卸载扫描程序 | `~/Library/Caches/MacPulse/pearcleaner-engine/` | 可清理，下次扫描在本机重新编译。编译临时模块缓存结束后删除。 |
| 后台日志 | `~/Library/Logs/MacPulse/macpulse.log` | 可清理；按既有策略裁剪，后台写入可继续。 |
| 界面偏好 | UserDefaults 域 `local.macpulse.agent` | 由 macOS 管理，重置后恢复界面布局。 |
| API Key 与更新签名私钥 | 用户钥匙串 | 不属于普通文件缓存；保留签名身份才能延续正常更新授权。 |
| 后台任务 | `~/Library/LaunchAgents/local.macpulse.plist` | 由安装和卸载命令管理。 |
| 运行临时文件 | 系统临时目录的 `MacPulse/` | 正常结束清理，维护页可清理超过 24 小时的残留。 |
| 构建缓存与 Python 字节码 | 项目 `.build/`、`__pycache__/` | 按需再生成，不是用户历史。 |

“设置 → 存储与缓存”与性能页使用相同分类、路径和大小口径。分类、条目与路径按需展开，点击文件夹或文件行进入存储感知。支持分类清理、“清空所有缓存”和“清除所有历史数据”，后者可保留最近 1–365 天。设置与 API Key 保留；清理历史可能不可撤销，原生窗口会说明影响并确认。

扫描期间拒绝冲突维护，AI 请求进行中不能清除分析记录。数据库通过事务清理和压缩，不直接移除正在使用的 SQLite/WAL/SHM 文件；日志原地清空。符号链接目录、硬链接日志和无法确认归属的文件不直接清除，仍被使用的临时文件保留。文件净减少、统计占用和即时可释放空间可能不同。

旧 WebKit 缓存可以在维护页清理；当前原生界面不使用 WebKit。系统统一日志、权限记录、共享缓存和外部浏览器的报告副本由相应系统或应用管理。`report_template.html` 仍用于导出浏览器报告，属于运行资源。

查看实际存储路径，不创建目录或数据库：

```bash
python3 macpulse.py storage
```

可通过 `MACPULSE_DIR` 指定持久目录；缓存和日志默认使用其 `Caches/`、`Logs/`，也可分别指定 `MACPULSE_CACHE_DIR`、`MACPULSE_LOG_DIR`。安装 App 和后台任务使用相同配置，不要同时以不同存储配置运行多份正式实例。

## 常用命令与配置

| 命令 | 用途 |
|---|---|
| `python3 macpulse.py open` | 打开正式 App。 |
| `python3 macpulse.py status` | 查看磁盘与最近扫描状态。 |
| `python3 macpulse.py perf` | 读取一次实时性能指标。 |
| `python3 macpulse.py scan` | 请求完整扫描；`--here` 使用当前终端执行。 |
| `python3 macpulse.py growth -p 7d` | 查看 7 天增长排行，CLI 也支持 `-p all`。 |
| `python3 macpulse.py top ~/Library` | 查看目录下子项的大小与变化。 |
| `python3 macpulse.py report` | 生成并打开浏览器报告，`--no-open` 只生成。 |
| `python3 macpulse.py config` | 查看设置，追加 `键=值` 可修改。 |
| `python3 macpulse.py signing status` | 检查固定更新签名。 |
| `python3 macpulse.py storage` | 显示存储目录。 |

例如关闭自动扫描，仅保留手动触发；每小时可用空间记录仍保留：

```bash
python3 macpulse.py config scan_interval_hours=0 incremental_scan=off
```

恢复每 6 小时完整扫描和每小时增量更新：

```bash
python3 macpulse.py config scan_interval_hours=6 incremental_scan=on incremental_interval_seconds=3600
```

常用设置还包括 `scan_workers`（1–4）、`min_dir_mb`、`min_file_mb`、`min_growth_mb`、`alert_free_gb`、`alert_growth_gb` 和 `notify`。优先使用设置界面或配置命令校验输入；手动编辑 `config.json` 时须使用合法 JSON。

## 运行源码与第三方组件

| 位置 | 职责 |
|---|---|
| `app/native/` | AppKit 界面、菜单栏、采样、历史、告警及文件交互。 |
| `app/HardwareSensors.swift` | 只读硬件温度、风扇与电池接口。 |
| `app/mpmon.swift`、`app/mpwatch.swift` | CLI 性能读取与 FSEvents 回放。 |
| `macpulse.py` 与同目录功能模块 | 扫描、报告、AI、存储维护、安装签名和应用关联桥接。 |
| `app/pearcleaner/`、`third_party/pearcleaner/` | 原版应用关联扫描器、必要适配和来源许可。 |
| `assets/`、`report_template.html` | 正式应用图标与导出报告资源。 |
| `THIRD_PARTY_NOTICES.txt` | 随安装应用保留的完整第三方许可。 |

应用卸载直接编译 [Pearcleaner](https://github.com/alienator88/Pearcleaner) 上游修订 `7724df7111bff82ae243301cf701992ef05ecf19` 的 `AppPathsFetch.swift`、`Locations.swift`、`Conditions.swift`，由 `AppPathFinder.findPathsCLI()` 执行原版匹配、目录遍历、严格／增强／深度规则、强制包含／排除、容器、Spotlight 和去重。Python 不再复写匹配规则，也不在构建失败时回退另一套发现实现。

原作者为 Alin Lupascu（`alienator88`），保留的原版文件包含其原始作者与创建信息。固定版本的来源：

| 本地内容 | 上游来源 |
|---|---|
| `third_party/pearcleaner/AppPathsFetch.swift` | [Pearcleaner/Logic/AppPathsFetch.swift](https://github.com/alienator88/Pearcleaner/blob/7724df7111bff82ae243301cf701992ef05ecf19/Pearcleaner/Logic/AppPathsFetch.swift) |
| `third_party/pearcleaner/Locations.swift` | [Pearcleaner/Logic/Locations.swift](https://github.com/alienator88/Pearcleaner/blob/7724df7111bff82ae243301cf701992ef05ecf19/Pearcleaner/Logic/Locations.swift) |
| `third_party/pearcleaner/Conditions.swift` | [Pearcleaner/Logic/Conditions.swift](https://github.com/alienator88/Pearcleaner/blob/7724df7111bff82ae243301cf701992ef05ecf19/Pearcleaner/Logic/Conditions.swift) |
| `app/pearcleaner/UpstreamMetadata.swift` | 同版 [AppInfoFetch.swift](https://github.com/alienator88/Pearcleaner/blob/7724df7111bff82ae243301cf701992ef05ecf19/Pearcleaner/Logic/AppInfoFetch.swift) 中的应用元数据、wrapped 应用、Steam、Web App、entitlements、二进制名称和 Team ID 函数。 |
| `app/pearcleaner/UpstreamHelpers.swift` | 同版 [Logic.swift](https://github.com/alienator88/Pearcleaner/blob/7724df7111bff82ae243301cf701992ef05ecf19/Pearcleaner/Logic/Logic.swift) 的 Darwin 缓存／临时目录和 Application Support 列举，以及 [Utilities.swift](https://github.com/alienator88/Pearcleaner/blob/7724df7111bff82ae243301cf701992ef05ecf19/Pearcleaner/Logic/Utilities.swift) 的本地化名称和 `pearFormat`。 |
| `capitalizingFirstLetter()` 辅助函数 | [AlinFoundation/Utilities.swift](https://github.com/alienator88/AlinFoundation/blob/f61241c2ea1856ef41cbfc965afe9d756121456f/Sources/AlinFoundation/Utilities.swift)，修订 `f61241c2ea1856ef41cbfc965afe9d756121456f`，作者 Alin Lupascu。 |

MacPulse 的适配由 `macpulse_pearcleaner.py`、`Adapter.swift` 及上述摘录文件组成：构建时去掉不可用的 `AlinFoundation` 导入，提供 CLI 所需的原版依赖函数和运行目录接口；为原代码未执行的界面引用提供最小兼容类型，省略不参与匹配的图标、更新器和 Homebrew 展示信息。扫描仍使用完整的原版应用搜索范围及 Spotlight 逻辑，没有复制上游整个应用或删除界面。

`macpulse_apps.py` 接收原版候选集合，保留 `engine_paths` 并增加大小、归属证据、元数据快照和选择保护。消失或无法读取的候选保留为不可选项目；共享、系统服务、运行中应用和受保护路径仍受本地规则约束。保护影响能否选择和执行，不改变上游发现的路径集合；AI 同样不改变发现、选择或删除权限。

Pearcleaner 采用 **Apache 2.0 + Commons Clause**，对向第三方收费提供价值主要来自该软件功能的产品或服务有限制，不能视为无限制商用许可。硬件接口与 AlinFoundation 辅助函数的相应 MIT 许可，以及 Pearcleaner 完整许可，保存在 `THIRD_PARTY_NOTICES.txt`、`third_party/pearcleaner/LICENSE.md` 及 `third_party/pearcleaner/dependencies/AlinFoundation/LICENSE` 中。分发时须保留完整许可、作者归属及上述修改说明。

## 搬家、旧版迁移与卸载

移动或重命名项目后，在新位置运行 `python3 macpulse.py install`，更新 `app.json` 与后台启动路径。正式应用依赖项目中的后端和资源，不要安装后直接移走或删除源码目录；路径改变不需要更换签名身份。

从旧 MacPulse 标准目录之前的版本升级时，安装会尝试迁移 `~/.macpulse/`；从 DiskWatch 升级时迁移 `~/.diskwatch/`、旧任务和 AI 钥匙串条目，保留历史与设置。新旧数据同时存在时停止并提示，不覆盖其中一份；不同应用身份可能需要重新授权完全磁盘访问。

完整卸载前先退出 App，再执行：

```bash
python3 macpulse.py uninstall
```

卸载命令注销后台任务并移除属于本项目的命令链接，默认保留历史。确认不再需要后，可在 Finder 删除 MacPulse 的数据、缓存、日志目录及 `~/Applications/MacPulse.app`；UserDefaults 可用 `defaults delete local.macpulse.agent` 重置，API Key 可在“钥匙串访问”中移除。更新签名私钥是否删除应与今后是否继续更新一起决定。
