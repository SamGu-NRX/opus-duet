import CoreAudio
import DuetCore
import DuetDSP
import Foundation

func option(_ name: String) -> String? {
    let a = Array(CommandLine.arguments)
    guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
    return a[i + 1]
}

func overrides() -> AudioEngine.Overrides {
    AudioEngine.Overrides(outputDeviceUID: option("--device"),
                          tapOnlyPIDs: option("--tap-pids").map { $0.split(separator: ",").compactMap { pid_t($0) } })
}

let args = CommandLine.arguments.dropFirst()
switch args.first {
case "devices":
    Probe.listDevices()
case "procs":
    Probe.listProcesses()
case "tap-test":
    try Probe.tapTest(seconds: Double(option("--seconds") ?? "4") ?? 4,
                      alsoExclude: (option("--exclude-pids") ?? "").split(separator: ",").compactMap { pid_t($0) })
case "loop-test":
    Probe.loopTest(seconds: Double(option("--seconds") ?? "5") ?? 5,
                   delayMs: Double(option("--delay") ?? "40") ?? 40,
                   muffle: Float(option("--muffle") ?? "0") ?? 0,
                   overrides: overrides())
case "play":
    try Probe.play(file: option("--file") ?? "", deviceUID: option("--device") ?? "", seconds: Double(option("--seconds") ?? "10") ?? 10)
case "node":
    runNode()
case "record":
    let pids = (option("--pids") ?? "").split(separator: ",").compactMap { pid_t($0) }
    try Probe.record(pids: pids, seconds: Double(option("--seconds") ?? "5") ?? 5,
                     threshold: Float(option("--threshold") ?? "0.2") ?? 0.2)
default:
    FileHandle.standardError.write("usage: duetctl tap-test|loop-test|record ...\n".data(using: .utf8)!)
    exit(2)
}
