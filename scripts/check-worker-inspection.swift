import Foundation

@main
struct CheckWorkerInspection {
  static func main() throws {
    let args = CommandLine.arguments
    if args.count == 2 {
      guard let pin = WorkerInspection.bundledPin(),
            let pid = WorkerInspection.parsePID(args[1]) else { exit(2) }
      let file = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/orange-worker")
      let report = WorkerInspection.inspect(file, pin: pin, pid: pid)
      FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: report))
      return
    }
    guard args.count == 4 else { exit(2) }
    let data = try Data(contentsOf: URL(fileURLWithPath: args[1]))
    let pin = try JSONDecoder().decode(WorkerInspection.Pin.self, from: data)
    if args[3] == "--archive" {
      let url = URL(fileURLWithPath: args[2])
      let report = WorkerInspection.inspectArchive(url, pin: pin)
      FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: report))
      return
    }
    let pid = WorkerInspection.parsePID(args[3])
    if !args[3].isEmpty && pid == nil { exit(3) }
    let url = URL(fileURLWithPath: args[2])
    let report = WorkerInspection.inspect(url, pin: pin, pid: pid)
    let result = try JSONSerialization.data(withJSONObject: report)
    FileHandle.standardOutput.write(result)
  }
}
