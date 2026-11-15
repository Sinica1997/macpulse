"""Compile the production Swift helpers and exercise disk attribution without disk I/O."""
import pathlib
import shutil
import subprocess
import tempfile
import unittest


class DiskScopeTests(unittest.TestCase):
    @unittest.skipUnless(shutil.which("swiftc"), "requires the macOS Swift compiler")
    def test_physical_disk_scope_and_missing_samples(self):
        root = pathlib.Path(__file__).resolve().parents[1]
        source = (root / "app" / "mpmon.swift").read_text()
        helpers = source.split("// MARK: - 主循环", 1)[0]
        fixture = r'''
func number(_ object: [String: Any], _ key: String) -> Double? { object[key] as? Double }
let apfs: [String: Any] = ["FilesystemType": "apfs", "APFSPhysicalStores": [
    ["APFSPhysicalStore": "disk0s2"], ["APFSPhysicalStore": "disk2s2"], ["APFSPhysicalStore": "disk0s2"]]]
assert(physicalStores(apfs) == ["disk0s2", "disk2s2"])
assert(physicalStores(["FilesystemType": "apfs", "DeviceIdentifier": "disk3s1"]) == nil)
assert(physicalStores(["APFSPhysicalStores": [["WrongKey": "disk0s2"]]]) == nil)
assert(physicalStores(["FilesystemType": "hfs", "DeviceIdentifier": "disk4s1"]) == ["disk4s1"])
let previous: [UInt64: (UInt64, UInt64)] = [10: (100, 200), 20: (1000, 2000), 30: (5000, 6000)]
let current: [UInt64: (UInt64, UInt64)] = [10: (120, 240), 20: (1100, 2200), 30: (9000, 12000)]
let main = DiskBacking(stores: ["disk0s2"], drivers: [10])
let single = diskIO(main, current: current, previous: previous, dt: 2)
assert(number(single, "read") == 10 && number(single, "write") == 20) // unrelated devices excluded
assert(number(single, "read_total") == 120 && number(single, "write_total") == 240)
let fusion = DiskBacking(stores: ["disk0s2", "disk2s2"], drivers: [10, 20, 10])
let combined = diskIO(fusion, current: current, previous: previous, dt: 2)
assert(number(combined, "read") == 60 && number(combined, "write") == 120) // each driver once
let disappeared = diskIO(fusion, current: [10: (120, 240)], previous: previous, dt: 2)
assert(disappeared["io_available"] as? Bool == false && disappeared["read"] == nil)
let newDevice = diskIO(main, current: current, previous: [:], dt: 2)
assert(newDevice["read"] == nil && number(newDevice, "read_total") == 120)
let reset = diskIO(main, current: [10: (1, 1)], previous: previous, dt: 2)
assert(reset["read"] == nil && reset["io_available"] as? Bool == false)
let unknown = diskIO(nil, current: current, previous: previous, dt: 2)
assert(unknown["read"] == nil && unknown["read_total"] == nil)
let idle = diskIO(main, current: previous, previous: previous, dt: 2)
assert(number(idle, "read") == 0 && idle["io_available"] as? Bool == true) // idle differs from unknown
print("disk scope fixtures passed")
'''
        with tempfile.TemporaryDirectory(prefix="macpulse-disk-test-") as directory:
            folder = pathlib.Path(directory)
            swift = folder / "main.swift"
            binary = folder / "disk-scope"
            swift.write_text(helpers + fixture)
            build = subprocess.run(
                ["swiftc", "-O", "-swift-version", "5", "-module-cache-path", str(folder / "cache"),
                 "-o", str(binary), str(swift)], capture_output=True, text=True, timeout=120)
            self.assertEqual(build.returncode, 0, build.stderr)
            result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("disk scope fixtures passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
