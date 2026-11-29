//
// Writes `<case>.setup`, `<case>.payload` (about 32 MiB) and `cases.txt`
// for each default vtebench case. A line of `cases.txt` is
// "<case> <budget in MiB> <payload bytes>"; the budgets are the ones of
// SwiftTerm's PTY benchmark (about three seconds for each case).
//

import Foundation
import VTEBenchWorkloads

guard CommandLine.arguments.count == 2 else {
    print("usage: ThroughputWorkloads <output-directory>")
    exit(2)
}
let out = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let budgets: [String: Int] = [
    "light_cells": 800, "scrolling_fullscreen": 800, "cursor_motion": 300, "dense_cells": 200,
    "medium_cells": 175, "unicode": 175, "sync_medium_cells": 130,
]
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
var list = ""
for workload in try VTEBenchWorkloads.makeDefault() {
    try Data(workload.setup).write(to: out.appendingPathComponent("\(workload.name).setup"))
    let chunk = workload.sample(minimumByteCount: 32 * 1_048_576)
    try Data(chunk).write(to: out.appendingPathComponent("\(workload.name).payload"))
    list += "\(workload.name) \(budgets[workload.name] ?? 100) \(chunk.count)\n"
}
try list.write(to: out.appendingPathComponent("cases.txt"), atomically: true, encoding: .utf8)
print(list, terminator: "")
