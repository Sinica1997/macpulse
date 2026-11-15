// 通用格式化：字节数、速率、百分比、时间跨度与路径的显示形式。
// 这些字符串直接出现在菜单栏、面板和各页面上；位数与单位的切换点是界面对齐的依据。

import Foundation

func runEnvironmentTests() {
    test("Environment：formatBytes 按十进制单位换算，数值越大保留的小数越少") {
        expectEqual(formatBytes(0), "0 B")
        expectEqual(formatBytes(0.4), "0 B")
        expectEqual(formatBytes(512), "512 B")
        expectEqual(formatBytes(999), "999 B")
        // 与“访达”一致：1 KB = 1000 字节
        expectEqual(formatBytes(1000), "1.00 KB")
        expectEqual(formatBytes(1536), "1.54 KB")
        expectEqual(formatBytes(12_345), "12.3 KB")
        expectEqual(formatBytes(123_456), "123 KB")
        expectEqual(formatBytes(1_000_000), "1.00 MB")
        expectEqual(formatBytes(52_400_000), "52.4 MB")
        expectEqual(formatBytes(1.5e9), "1.50 GB")
        expectEqual(formatBytes(256e9), "256 GB")
        expectEqual(formatBytes(2e12), "2.00 TB")
        expectEqual(formatBytes(1.5e15), "1500 TB", "没有比 TB 更大的单位")
        // 只显示大小；增减的方向由 formatBytesSigned 负责
        expectEqual(formatBytes(-1536), "1.54 KB")
    }

    test("Environment：formatBytesSigned 用加号和减号标出增减，0 不带符号") {
        expectEqual(formatBytesSigned(1536), "+1.54 KB")
        expectEqual(formatBytesSigned(-2.5e9), "\u{2212}2.50 GB")
        expectEqual(formatBytesSigned(0), "0 B")
        // 用的是与加号等宽的减号（U+2212），不是连字符
        expect(!formatBytesSigned(-1).contains("-"))
    }

    test("Environment：formatRate 在没有读数时显示破折号") {
        expectEqual(formatRate(nil), "—")
        expectEqual(formatRate(.nan), "—")
        expectEqual(formatRate(.infinity), "—")
        expectEqual(formatRate(0), "0 B/s")
        expectEqual(formatRate(2_500_000), "2.50 MB/s")
        expectEqual(formatRate(98_700), "98.7 KB/s")
    }

    test("Environment：formatPercent 按指定的小数位显示，没有读数时显示破折号") {
        expectEqual(formatPercent(nil), "—")
        expectEqual(formatPercent(.nan), "—")
        expectEqual(formatPercent(0), "0%")
        expectEqual(formatPercent(12.34), "12%")
        expectEqual(formatPercent(12.34, digits: 1), "12.3%")
        expectEqual(formatPercent(99.96, digits: 1), "100.0%")
        expectEqual(formatPercent(7.126, digits: 2), "7.13%")
        // 不截断到 100：多核进程的占用可以超过 100%
        expectEqual(formatPercent(250), "250%")
    }

    test("Environment：barRate 用固定的位数显示菜单栏里的网速") {
        expectEqual(barRate(0), "0 KB/s")
        expectEqual(barRate(1400), "1 KB/s")
        expectEqual(barRate(512_000), "512 KB/s")
        // 1–10 MB/s 保留一位小数，再往上只显示整数，宽度不随数值跳动
        expectEqual(barRate(1_000_000), "1.0 MB/s")
        expectEqual(barRate(2_340_000), "2.3 MB/s")
        expectEqual(barRate(9_940_000), "9.9 MB/s")
        expectEqual(barRate(10_000_000), "10 MB/s")
        expectEqual(barRate(123_400_000), "123 MB/s")
        expectEqual(barRate(1e9), "1.0 GB/s")
        expectEqual(barRate(2.56e9), "2.6 GB/s")
    }

    test("Environment：formatSpan 依次用分钟、小时、天表示时间跨度") {
        expectEqual(formatSpan(10), "1 分钟", "不足一分钟也显示 1 分钟")
        expectEqual(formatSpan(60), "1 分钟")
        expectEqual(formatSpan(600), "10 分钟")
        expectEqual(formatSpan(3600), "60 分钟")
        expectEqual(formatSpan(5399), "90 分钟")
        // 一个半小时起改用小时
        expectEqual(formatSpan(5400), "2 小时")
        expectEqual(formatSpan(3 * 3600), "3 小时")
        expectEqual(formatSpan(86_400), "24 小时")
        expectEqual(formatSpan(129_599), "36 小时")
        // 一天半起改用天
        expectEqual(formatSpan(129_600), "2 天")
        expectEqual(formatSpan(7 * 86_400), "7 天")
    }

    test("Environment：displayPath 把个人目录缩写成 ~，并去掉数据卷的前缀") {
        let home = NSHomeDirectory()
        expectEqual(displayPath(home), "~")
        expectEqual(displayPath(home + "/Documents/报告.pdf"), "~/Documents/报告.pdf")
        // /System/Volumes/Data 与 / 是同一个位置（firmlink），扫描结果里两种写法都会出现
        expectEqual(displayPath("/System/Volumes/Data" + home + "/Library/Caches"), "~/Library/Caches")
        expectEqual(displayPath("/System/Volumes/Data/Applications/Example.app"), "/Applications/Example.app")
        expectEqual(displayPath("/System/Volumes/Data"), "/System/Volumes/Data", "卷本身不改写")
        // 只是名字以个人目录开头的另一个目录，不能缩写
        expectEqual(displayPath(home + "-backup/file"), home + "-backup/file")
        expectEqual(displayPath("/usr/local/bin"), "/usr/local/bin")
        expectEqual(displayPath(""), "")
    }

    test("Environment：storageURL 展开 ~ 并规范化路径") {
        // 数据目录可以由环境变量或安装时的设置指定，写法不一定规范
        expectEqual(storageURL("~/Library/Application Support/Example").path, NSHomeDirectory() + "/Library/Application Support/Example")
        expectEqual(storageURL("/Users/Shared/a/../b/./c").path, "/Users/Shared/b/c")
        expect(storageURL("/Users/Shared/data").isFileURL)
    }
}
