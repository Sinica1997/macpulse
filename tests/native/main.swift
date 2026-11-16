// 原生代码的测试入口：与应用的全部源码（除 App/main.swift）编译成一个命令行程序，逐项运行并报告结果。
// 由 tests/test_native_core.py 调用；也可以手动运行：<binary> [只运行名称里包含这个字符串的用例]
// 以 `--window-release` 运行时不跑用例，改做窗口释放检查（见 WindowReleaseCheck.swift）。

import Foundation

var failures: [String] = []
var currentTest = ""
var testCount = 0
let windowReleaseMode = CommandLine.arguments.contains("--window-release")
let testFilter = windowReleaseMode ? nil : CommandLine.arguments.dropFirst().first

struct TestFailure: Error, CustomStringConvertible { let description: String }

func test(_ name: String, _ body: () throws -> Void) {
    if let filter = testFilter, !name.contains(filter) { return }
    currentTest = name
    testCount += 1
    let before = failures.count
    do { try autoreleasepool { try body() } } catch { failures.append("\(name): 抛出 \(error)") }
    print((failures.count == before ? "ok   " : "FAIL ") + name)
}

func expect(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String = "条件不成立",
            file: StaticString = #file, line: UInt = #line) {
    if !condition() { failures.append("\(currentTest): \(message()) (\((String(describing: file) as NSString).lastPathComponent):\(line))") }
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: @autoclosure () -> String = "",
                               file: StaticString = #file, line: UInt = #line) {
    if actual != expected {
        let note = message()
        failures.append("\(currentTest): \(note.isEmpty ? "" : note + "：")得到 \(actual)，应为 \(expected) (\((String(describing: file) as NSString).lastPathComponent):\(line))")
    }
}

func expectClose(_ actual: Double?, _ expected: Double, tolerance: Double = 1e-3, _ message: @autoclosure () -> String = "",
                 file: StaticString = #file, line: UInt = #line) {
    guard let actual = actual, abs(actual - expected) <= tolerance * max(1, abs(expected)) else {
        let note = message()
        failures.append("\(currentTest): \(note.isEmpty ? "" : note + "：")得到 \(actual.map { String($0) } ?? "nil")，应约为 \(expected) (\((String(describing: file) as NSString).lastPathComponent):\(line))")
        return
    }
}

func require<T>(_ value: T?, _ message: String = "缺少必需的值") throws -> T {
    guard let value = value else { throw TestFailure(description: message) }
    return value
}

/// 需要 UserDefaults 的用例共用的偏好域：每次取用时先清空。
/// 不用随机名字——系统清空偏好域后仍会留下一个空的偏好文件，随机名字会让 ~/Library/Preferences 里每跑一次多几个文件。
/// 跑完之后由 tests/test_native_core.py 连文件一起删掉。
let testDefaultsSuite = "local.macpulse.native-tests"

func testDefaults() throws -> UserDefaults {
    let defaults = try require(UserDefaults(suiteName: testDefaultsSuite), "无法打开测试用的偏好域")
    defaults.removePersistentDomain(forName: testDefaultsSuite)
    return defaults
}

func clearTestDefaults() { UserDefaults(suiteName: testDefaultsSuite)?.removePersistentDomain(forName: testDefaultsSuite) }

/// 每个用例独立的临时目录；用例结束后由调用方删除。
func withTemporaryDirectory(_ body: (URL) throws -> Void) rethrows {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("macpulse-native-test-" + UUID().uuidString, isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: url) }
    try body(url)
}

// 应用的数据、缓存、日志目录在首次使用时从环境变量读取：测试一律指向临时目录，绝不触碰正式数据。
let isolatedStorage = FileManager.default.temporaryDirectory.appendingPathComponent("macpulse-native-test-storage-" + UUID().uuidString, isDirectory: true)
try? FileManager.default.createDirectory(at: isolatedStorage, withIntermediateDirectories: true)
setenv("MACPULSE_DIR", isolatedStorage.appendingPathComponent("data").path, 1)
setenv("MACPULSE_CACHE_DIR", isolatedStorage.appendingPathComponent("cache").path, 1)
setenv("MACPULSE_LOG_DIR", isolatedStorage.appendingPathComponent("logs").path, 1)

if windowReleaseMode {
    atexit { try? FileManager.default.removeItem(at: isolatedStorage) }
    runWindowReleaseCheck()
}
runAllNativeTests()
try? FileManager.default.removeItem(at: isolatedStorage)

if failures.isEmpty {
    print("全部通过：\(testCount) 项")
    exit(0)
}
print("\n\(failures.count) 处失败：")
for failure in failures { print("  " + failure) }
exit(1)
