"""Verify GPU deltas and process identity using production Swift helpers."""
import pathlib
import shutil
import subprocess
import tempfile
import unittest


class ProcessMonitorTests(unittest.TestCase):
    @unittest.skipUnless(shutil.which('swiftc'), 'requires macOS Swift')
    def test_gpu_delta_resets_and_process_identity(self):
        source = (pathlib.Path(__file__).resolve().parents[1] / 'app/mpmon.swift').read_text()
        helpers = source.split('// MARK: - 主循环')[0]
        fixture = r'''
let previous: [UInt64: GPUClientCounter] = [1: .init(pid: 100, time: 1e9), 2: .init(pid: 100, time: 2e9),
    3: .init(pid: 200, time: 4e9), 4: .init(pid: 300, time: 1e9)]
let current: [UInt64: GPUClientCounter] = [1: .init(pid: 100, time: 1.2e9), 2: .init(pid: 100, time: 2.3e9),
    3: .init(pid: 200, time: 1e9), 4: .init(pid: 301, time: 2e9), 5: .init(pid: 400, time: 8e9)]
let rates = gpuRates(current: current, previous: previous, seconds: 2)
assert(rates[100] == 250) // two queues, nanoseconds -> ms/s
assert(rates[200] == nil && rates[301] == nil && rates[400] == nil) // reset, reused client, new client
assert(gpuRates(current: previous, previous: previous, seconds: 2)[100] == 0)
assert(gpuRates(current: current, previous: [:], seconds: 2).isEmpty)
assert(applicationPath("/Applications/Example.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper") == "/Applications/Example.app")
assert(applicationPath("/usr/bin/python3") == nil)
// A helper's own App takes precedence over an unrelated App that launched it.
assert(processApplicationPath("/Applications/Codex.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper",
    responsibleExecutable: "/Applications/ChatGPT.app/Contents/MacOS/ChatGPT") == "/Applications/Codex.app")
assert(processApplicationPath("/System/Library/Frameworks/WebKit.framework/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent",
    responsibleExecutable: "/Applications/Example.app/Contents/MacOS/Example") == "/Applications/Example.app")
assert(processApplicationPath("/usr/bin/python3", responsibleExecutable: "/bin/zsh") == nil)
// nettop columns are named rather than positional; quoted names and 64-bit counters must survive parsing.
let csv = ",bytes_out,bytes_in,\n\"Example, Helper.42\",200,5000000000,\ncom.example.Tool.43,10,20,\nmalformed,1,2,\nTool.44,-1,3,\n"
let network = parseProcessNetworkCSV(csv)!
assert(network.count == 2 && network[42]?.incoming == 5_000_000_000 && network[42]?.outgoing == 200)
assert(network[43]?.incoming == 20 && network[43]?.outgoing == 10)
assert(parseProcessNetworkCSV(",bytes_in,bytes_out,\n")!.isEmpty)
assert(parseProcessNetworkCSV("nettop: unavailable") == nil)
let bytes = ProcessByteCounters(incoming: 500, outgoing: 900)
let byteRates = processByteRates(bytes, previous: .init(incoming: 100, outgoing: 300), seconds: 2)
assert(byteRates.0 == 200 && byteRates.1 == 300)
let firstRates = processByteRates(bytes, previous: nil, seconds: 2)
assert(firstRates.0 == nil && firstRates.1 == nil)
let missingRates = processByteRates(nil, previous: bytes, seconds: 2)
assert(missingRates.0 == nil && missingRates.1 == nil)
let resetRates = processByteRates(.init(incoming: 1, outgoing: 900), previous: bytes, seconds: 2)
assert(resetRates.0 == nil && resetRates.1 == 0)
withApps = true
let first = topProcesses(disk: true)
let rows = first["processes"] as! [[String: Any]]
let me = rows.first { $0["pid"] as? Int == Int(getpid()) }!
assert(!(me["start"] as! String).isEmpty && me["cpu"] is NSNull)
assert((me["app_path"] as? String)?.hasSuffix("/Example.app") == true)
assert(me["disk_read"] is NSNull && me["disk_write"] is NSNull)
assert(me["net_in"] is NSNull && me["net_out"] is NSNull)
Thread.sleep(forTimeInterval: 0.02)
let secondSample = topProcesses(disk: true)
let second = secondSample["processes"] as! [[String: Any]]
let same = second.first { $0["pid"] as? Int == Int(getpid()) }!
assert(same["start"] as! String == me["start"] as! String && same["cpu"] is Double)
assert(same["disk_read"] is Double && same["disk_write"] is Double)
let diskRanking = secondSample["disk"] as! [[String: Any]]
assert(diskRanking.count == min(6, second.filter { $0["disk_read"] is Double && $0["disk_write"] is Double }.count))
let totals = diskRanking.map { ($0["disk_read"] as! Double) + ($0["disk_write"] as! Double) }
assert(totals == totals.sorted(by: >))
// A recycled PID cannot inherit its previous CPU baseline or metadata.
prevProcCPU[getpid()] = ProcessBaseline(start: "old-process", cpu: 0)
prevProcIO[getpid()] = ProcessIOBaseline(start: "old-process", disk: .init(incoming: 0, outgoing: 0), network: nil)
processMetadata[getpid()] = ("old-process", ["name": "stale"])
let reset = topProcesses(disk: true)["processes"] as! [[String: Any]]
let fresh = reset.first { $0["pid"] as? Int == Int(getpid()) }!
assert(fresh["cpu"] is NSNull && fresh["name"] as? String != "stale")
assert(fresh["disk_read"] is NSNull && fresh["disk_write"] is NSNull)
print("process fixtures passed")
'''
        with tempfile.TemporaryDirectory(prefix='macpulse-process-test-') as directory:
            folder = pathlib.Path(directory)
            swift = folder / 'main.swift'
            binary = folder / 'Example.app' / 'Contents' / 'MacOS' / 'process-test'
            binary.parent.mkdir(parents=True)
            swift.write_text(helpers + fixture)
            build = subprocess.run(['swiftc', '-swift-version', '5', '-module-cache-path', str(folder / 'cache'),
                                    '-o', str(binary), str(swift)], capture_output=True, text=True, timeout=120)
            self.assertEqual(build.returncode, 0, build.stderr)
            result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=20)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn('process fixtures passed', result.stdout)
