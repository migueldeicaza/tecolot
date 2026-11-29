//
// tecolot-throughput: measures how fast each pane path takes a fixed amount
// of program output, from the PTY to the state that a view draws.
//
//   swift build -c release
//   .build/release/tecolot-throughput <workload-directory> [repetitions] [case,case...]
//
// The workload directory has `<case>.setup` and `<case>.payload` files and a
// `cases.txt` with one "<case> <budget in MiB> <payload bytes>" line for each
// case. The cases are the vtebench workloads of SwiftTerm (see PERFORMANCE.md
// in SwiftTerm); the budgets are the ones of its PTY benchmark.
//
// Each path runs a shell that `cat`s the payload until the budget is sent,
// then prints a marker. The result is the time from the command to the
// marker: for `local`, the marker was parsed; for the others, the frame
// with the marker reached the client.
//
// Paths:
//   local    LocalProcess (direct delivery, as in a local pane) +
//            Terminal.feed in this process.
//   inproc   RemoteSession -> socketpair -> SessionHost in this process.
//   helper   RemoteSession -> Unix socket -> the tecolot-sessiond process.
//
// The draw is not measured in any path. In the app, a local pane also takes
// the terminal lock to draw, so `local` is the upper limit of a local pane.
//
// CPU is the user and system time of this process, plus the helper process
// for `helper`. The shell and `cat` are not counted.
//

import Foundation
import Synchronization
import SwiftTerm
import TecolotSessionClient
import TecolotSessionDirectory
import TecolotSessionHost
import TecolotTransport
import TecolotWire
#if canImport(Darwin)
    import Darwin
#endif

func uptime() -> UInt64 {
    clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
}

let columns = 80
let rows = 25
let scrollback = 100_000
let environment = ["PATH=/usr/bin:/bin", "TERM=xterm-256color", "LANG=en_US.UTF-8"]
// No echo: the typed command has the text of the marker.
let script = "stty -echo; while IFS= read -r line; do eval \"$line\"; done"

/// Waits for the marker of one run and keeps the time when it came.
final class Waiter: @unchecked Sendable {
    private let state = Mutex<(marker: [UInt8]?, end: UInt64)>((nil, 0))
    private let arrived = DispatchSemaphore(value: 0)

    var marker: [UInt8]? {
        state.withLock {
            $0.marker
        }
    }

    func arm(_ marker: String) {
        state.withLock {
            $0 = (Array(marker.utf8), 0)
        }
    }

    func fire() {
        let now = uptime()
        let first = state.withLock { state -> Bool in
            guard state.marker != nil else {
                return false
            }
            state = (nil, now)
            return true
        }
        if first {
            arrived.signal()
        }
    }

    /// The time of the marker, or nil after `seconds`.
    func wait(seconds: Int) -> UInt64? {
        guard arrived.wait(timeout: .now() + .seconds(seconds)) == .success else {
            state.withLock {
                $0.marker = nil
            }
            return nil
        }
        return state.withLock {
            $0.end
        }
    }
}

func contains(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
    guard haystack.count >= needle.count else {
        return false
    }
    for start in 0 ... haystack.count - needle.count where haystack[start] == needle[0] {
        if haystack[start ..< start + needle.count].elementsEqual(needle) {
            return true
        }
    }
    return false
}

protocol ThroughputPath: AnyObject {
    var name: String { get }
    var waiter: Waiter { get }
    /// The helper process, when the path has one.
    var helperPID: Int32? { get }
    /// State changes that the client reported; 0 for the local path.
    var frames: Int { get }
    func type(_ bytes: [UInt8])
    func stop()
}

final class LocalPath: ThroughputPath, LocalProcessDelegate, TerminalDelegate, @unchecked Sendable {
    let name = "local"
    let waiter = Waiter()
    let helperPID: Int32? = nil
    let frames = 0
    private let queue = DispatchQueue(label: "local.throughput", qos: .userInitiated)
    private var terminal: Terminal!
    private var process: LocalProcess!
    /// The end of the output so far. Used on the parse thread only.
    private var tail: [UInt8] = []

    init() throws {
        var options = TerminalOptions(cols: columns, rows: rows)
        options.scrollback = scrollback
        terminal = Terminal(delegate: self, options: options)
        process = LocalProcess(delegate: self, dispatchQueue: queue, directDelivery: true)
        let result = process.startProcessChecked(
            executable: "/bin/sh",
            args: ["-c", script],
            environment: environment
        )
        if case .failure(let error) = result {
            throw error
        }
    }

    func type(_ bytes: [UInt8]) {
        process.send(data: bytes[...])
    }
    func stop() {
        process.terminate()
    }

    func dataReceived(slice: ArraySlice<UInt8>) {
        terminal.terminalLock.withLock {
            terminal.feed(buffer: slice)
        }
        // The marker is the last output of a run, so it is at the end of a read.
        tail.append(contentsOf: slice.suffix(32))
        if let marker = waiter.marker, contains(tail, marker) {
            waiter.fire()
        }
        if tail.count > 16 {
            tail.removeFirst(tail.count - 16)
        }
    }

    func processTerminated(_ source: LocalProcess, exitCode: Int32?) {}
    func getWindowSize() -> winsize {
        winsize(ws_row: UInt16(rows), ws_col: UInt16(columns), ws_xpixel: 0, ws_ypixel: 0)
    }
    func send(source: Terminal, data: ArraySlice<UInt8>) {
        // Terminal reports go to the program, as in a pane.
        process.send(data: data)
    }
}

final class RemotePath: ThroughputPath, @unchecked Sendable {
    let name: String
    let waiter = Waiter()
    let helperPID: Int32?
    let session: RemoteSession
    private let frameCount = Atomic<Int>(0)
    private let cleanup: () -> Void

    var frames: Int {
        frameCount.load(ordering: .relaxed)
    }

    init(name: String, socket: Int32, helperPID: Int32?, cleanup: @escaping () -> Void) throws {
        self.name = name
        self.helperPID = helperPID
        self.cleanup = cleanup
        session = RemoteSession(socket: socket, clientName: "throughput", build: "throughput")
        session.onChange = { [weak self] _ in
            guard let self else {
                return
            }
            frameCount.add(1, ordering: .relaxed)
            guard let marker = waiter.marker else {
                return
            }
            let text = session.withState { state, cache in
                (0 ..< Int64(state.rows)).compactMap { offset -> String? in
                    let line = state.displayTop + offset
                    guard let row = cache[line], !row.cells.isEmpty else {
                        return nil
                    }
                    return cache.text(from: (line, 0), to: (line, row.cells.count - 1))
                }.joined(separator: "\n")
            }
            if contains(Array(text.utf8), marker) {
                waiter.fire()
            }
        }
        session.start(size: WireGridSize(columns: columns, rows: rows), focused: true)
        let deadline = Date().addingTimeInterval(5)
        while !session.state.connected || session.state.cursor == nil {
            guard Date() < deadline else {
                throw TransportError("\(name): no first frame")
            }
            usleep(1000)
        }
    }

    func type(_ bytes: [UInt8]) {
        session.send(bytes: bytes)
    }
    func stop() {
        session.close()
        cleanup()
    }
}

func launch() -> SessionLaunch {
    SessionLaunch(
        executable: "/bin/sh",
        arguments: ["-c", script],
        environment: environment,
        columns: columns,
        rows: rows,
        scrollback: scrollback
    )
}

func inProcessPath() throws -> RemotePath {
    let host = SessionHost(id: "throughput", launch: launch(), build: "throughput")
    try host.start()
    var fds: [Int32] = [0, 0]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
        throw TransportError("socketpair")
    }
    host.accept(socket: fds[1])
    return try RemotePath(name: "inproc", socket: fds[0], helperPID: nil) {
        host.terminate(signal: SIGKILL)
    }
}

func helperPath() throws -> RemotePath {
    let tool = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let helper = tool.deletingLastPathComponent().appendingPathComponent("tecolot-sessiond").path
    let url = URL(fileURLWithPath: "/tmp/tthroughput-\(getpid())", isDirectory: true)
    try RuntimeDirectory.prepare(url)
    let directory = SessionDirectory(url: url)
    let record = try directory.create(launch(), helperPath: helper)
    let socket = try directory.connect(record.id)
    return try RemotePath(name: "helper", socket: socket, helperPID: record.pid) {
        try? directory.terminate(record.id, signal: SIGKILL)
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: CPU time

func ownCPU() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    func seconds(_ time: timeval) -> Double {
        Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000
    }
    return seconds(usage.ru_utime) + seconds(usage.ru_stime)
}

let timebase: mach_timebase_info_data_t = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return info
}()

func processCPU(_ pid: Int32) -> Double {
    var info = rusage_info_v2()
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
        }
    }
    guard result == 0 else {
        return 0
    }
    let ticks = Double(info.ri_user_time + info.ri_system_time)
    return ticks * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
}

func cpu(of path: ThroughputPath) -> Double {
    ownCPU() + (path.helperPID.map(processCPU) ?? 0)
}

// MARK: Cases

struct Case {
    var name: String
    var setup: String
    var payload: String
    var repeats: Int
    var bytes: Int
}

func quote(_ path: String) -> String {
    "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

guard CommandLine.arguments.count >= 2 else {
    print("usage: tecolot-throughput <workload-directory> [repetitions] [case,case...]")
    exit(2)
}
let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let repetitions = CommandLine.arguments.dropFirst(2).first.flatMap(Int.init) ?? 3
let filter = CommandLine.arguments.dropFirst(3).first.map {
    Set($0.split(separator: ",").map(String.init))
}
let mebibyte = 1_048_576
var cases: [Case] = []
let list = (try? String(contentsOf: directory.appendingPathComponent("cases.txt"), encoding: .utf8)) ?? ""
for line in list.split(separator: "\n") {
    let fields = line.split(separator: " ")
    guard fields.count == 3, let budget = Int(fields[1]), let chunk = Int(fields[2]), chunk > 0 else {
        continue
    }
    let name = String(fields[0])
    if let filter, !filter.contains(name) {
        continue
    }
    let setup = directory.appendingPathComponent("\(name).setup").path
    let setupBytes = ((try? FileManager.default.attributesOfItem(atPath: setup))?[.size] as? Int) ?? 0
    let repeats = max(1, (budget * mebibyte + chunk - 1) / chunk)
    cases.append(Case(
        name: name, setup: setup, payload: directory.appendingPathComponent("\(name).payload").path,
        repeats: repeats, bytes: setupBytes + repeats * chunk
    ))
}
guard !cases.isEmpty else {
    print("no cases in \(directory.path)")
    exit(2)
}

var paths: [ThroughputPath] = []
do {
    paths.append(try LocalPath())
    paths.append(try inProcessPath())
    paths.append(try helperPath())
} catch {
    print("setup failed: \(error)")
    exit(1)
}
usleep(500_000)

struct Sample {
    var seconds: Double
    var cpu: Double
    var frames: Int
}

let serialCounter = Atomic<Int>(0)
/// Runs `repeats` payloads through `path`; nil after a timeout.
func run(_ item: Case, repeats: Int, on path: ThroughputPath) -> Sample? {
    let serial = serialCounter.add(1, ordering: .relaxed).newValue
    // The quotes keep the marker out of the command text; RIS puts it on an empty screen.
    // Ctrl-U first: it removes the terminal reports that the last workload
    // put on the shell's input line.
    let command = "\u{15}cat \(quote(item.setup)); i=0; while [ $i -lt \(repeats) ]; do cat \(quote(item.payload)); "
        + "i=$((i+1)); done; printf '\\033cDO''NE-\(serial).\\n'\n"
    precondition(command.utf8.count < 1000, "the command is longer than a terminal input line")
    path.waiter.arm("DONE-\(serial).")
    let cpuBefore = cpu(of: path)
    let framesBefore = path.frames
    let start = uptime()
    path.type(Array(command.utf8))
    guard let end = path.waiter.wait(seconds: 60) else {
        return nil
    }
    let sample = Sample(
        seconds: Double(end - start) / 1_000_000_000,
        cpu: cpu(of: path) - cpuBefore,
        frames: path.frames - framesBefore
    )
    usleep(200_000)
    return sample
}

print("Fixed work per case, \(columns)x\(rows), scrollback \(scrollback), \(repetitions) repetitions. Every repetition is listed.")
print("case                           path    rep    MiB  seconds    MiB/s  cpu-s  client-updates")
var results: [String: [String: [Sample]]] = [:]
for item in cases {
    for path in paths {
        _ = run(item, repeats: 1, on: path)  // warm-up, not reported
    }
    for repetition in 1 ... repetitions {
        // Rotate the order, so that no path always runs first.
        let order = (0 ..< paths.count).map {
            paths[($0 + repetition - 1) % paths.count]
        }
        for path in order {
            let label = item.name.padding(toLength: 30, withPad: " ", startingAt: 0)
            let name = path.name.padding(toLength: 7, withPad: " ", startingAt: 0)
            let size = Double(item.bytes) / Double(mebibyte)
            guard let sample = run(item, repeats: item.repeats, on: path) else {
                print("\(label) \(name) \(repetition)  timeout")
                continue
            }
            results[item.name, default: [:]][path.name, default: []].append(sample)
            print(String(
                format: "%@ %@ %3d %6.0f %8.3f %8.1f %6.2f %7d",
                label, name, repetition, size, sample.seconds, size / sample.seconds, sample.cpu, sample.frames
            ))
            fflush(stdout)
        }
    }
}
for path in paths {
    path.stop()
}

func median(_ values: [Double]) -> Double? {
    let sorted = values.sorted()
    return sorted.isEmpty ? nil : sorted[sorted.count / 2]
}

print("")
print("Median seconds, and the ratio to local (time, CPU).")
print("case                             local   inproc   helper   inproc/local  helper/local   cpu inproc/local  cpu helper/local")
for item in cases {
    let byPath = results[item.name] ?? [:]
    func time(_ name: String) -> Double? {
        median((byPath[name] ?? []).map(\.seconds))
    }
    func work(_ name: String) -> Double? {
        median((byPath[name] ?? []).map(\.cpu))
    }
    func text(_ value: Double?, _ format: String) -> String {
        value.map {
            String(format: format, $0)
        } ?? "-"
    }
    func ratio(_ value: Double?, _ base: Double?) -> Double? {
        guard let value, let base, base > 0 else {
            return nil
        }
        return value / base
    }
    print([
        item.name.padding(toLength: 30, withPad: " ", startingAt: 0),
        text(time("local"), "%7.3f"), text(time("inproc"), "%8.3f"), text(time("helper"), "%8.3f"),
        text(ratio(time("inproc"), time("local")), "%13.2fx"), text(ratio(time("helper"), time("local")), "%12.2fx"),
        text(ratio(work("inproc"), work("local")), "%17.2fx"), text(ratio(work("helper"), work("local")), "%16.2fx"),
    ].joined(separator: " "))
}
