// swift-tools-version:6.2
//
// Writes the workload files that `tecolot-throughput` reads: the 12 vtebench
// cases of SwiftTerm, from the VTEBenchWorkloads library in a SwiftTerm
// checkout.
//
//   SWIFTTERM_CHECKOUT=/path/to/SwiftTerm swift run -c release ThroughputWorkloads <output-directory>
//
import PackageDescription

guard let checkout = Context.environment["SWIFTTERM_CHECKOUT"] else {
    fatalError("Set SWIFTTERM_CHECKOUT to a SwiftTerm checkout.")
}

let package = Package(
    name: "ThroughputWorkloads",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(name: "SwiftTermBenchmarks", path: "\(checkout)/Tools/SwiftTermBenchmarks"),
    ],
    targets: [
        .executableTarget(name: "ThroughputWorkloads", dependencies: [
            .product(name: "VTEBenchWorkloads", package: "SwiftTermBenchmarks"),
        ]),
    ]
)
