import Foundation

@main struct Scan {
  static func main() async throws {
    let file = URL(fileURLWithPath: MonitorSnapshot.filename)
    guard !Directory.allowed.isEmpty else { throw CocoaError(.fileReadUnknown) }
    let previous = MonitorSnapshot.read(file)
    let channels = try await Directory.download()
    guard channels.count >= max(50, (previous?.channels.count ?? 0) / 2) else {
      throw URLError(.cannotParseResponse)
    }
    var masked = channels
    for i in masked.indices {
      masked[i].urls = channels[i].urls.map(MonitorSnapshot.fingerprint)
    }
    var health = previous?.health ?? Availability()
    let event = ProcessInfo.processInfo.environment["GITHUB_EVENT_NAME"]
    health.reconcile(previous?.channels ?? [], masked, force: event == "push" || event == "workflow_dispatch")
    var state = MonitorSnapshot(channels: channels, health: health,
      catalogTime: MonitorSnapshot.now, checks: previous?.checks ?? 0)
    // Bound each run and prioritize previously untested or overdue feeds.
    let start = Date()
    let before = state.checks
    var queue = state.health.batch(state.channels, at: MonitorSnapshot.now, limit: state.channels.count)
    while !queue.isEmpty && Date().timeIntervalSince(start) < 1080 {
      let batch = Array(queue.prefix(16))
      queue.removeFirst(batch.count)
      let results = await HLSCheck.check(batch)
      guard !results.isEmpty else { throw URLError(.notConnectedToInternet) }
      for (id, index) in results {
        state.health.mark(id, working: index == -2 ? nil : index, at: MonitorSnapshot.now)
      }
      state.checks += results.count
      print("Checked \(state.checks-before), remaining \(queue.count)")
      if ProcessInfo.processInfo.environment["VOLNA_SMOKE"] == "1" { break }
    }
    guard state.checks > 0 else { throw URLError(.cannotLoadFromNetwork) }
    state.channels = masked
    try state.store(file)
  }
}
