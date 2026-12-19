import Foundation

@main struct Scan {
  static func main() async throws {
    let file = URL(fileURLWithPath: MonitorSnapshot.filename)
    guard !Directory.allowed.isEmpty else { throw CocoaError(.fileReadUnknown) }
    let previous = MonitorSnapshot.read(file)
    let base = try await Directory.download()
    try JSONEncoder().encode(base).write(to: URL(fileURLWithPath: "base.json"), options: .atomic)
    let previousReserves = previous?.discovered ?? [:]
    let channels = Directory.attached(base, previousReserves)
    guard channels.count >= max(50, (previous?.channels.count ?? 0) / 2) else {
      throw URLError(.cannotParseResponse)
    }
    var masked = channels
    for i in masked.indices {
      masked[i].urls = channels[i].urls.map(MonitorSnapshot.fingerprint)
    }
    var health = previous?.health ?? Availability()
    let event = ProcessInfo.processInfo.environment["GITHUB_EVENT_NAME"]
    health.reconcile(
      previous?.channels ?? [], masked, force: event == "push" || event == "workflow_dispatch")
    var state = MonitorSnapshot(
      channels: channels, health: health,
      catalogTime: MonitorSnapshot.now, checks: previous?.checks ?? 0)
    // Bound each run and prioritize previously untested or overdue feeds.
    let known = Set(masked.flatMap { $0.urls })
    let previousScores = (previous?.speeds ?? [:]).filter { known.contains($0.key) }
    var scores = previousScores
    let start = Date()
    let before = state.checks
    let smoke = ProcessInfo.processInfo.environment["VOLNA_SMOKE"] == "1"
    let due = health.batch(channels, at: MonitorSnapshot.now, limit: channels.count)
    // Keep a bounded number of probes in flight instead of waiting for the slowest
    // member of each batch. Preserve overdue priority on scheduled runs.
    var pending = (event == "push" || event == "workflow_dispatch" ? due.shuffled() : due)
      .prefix(smoke ? 16 : due.count).makeIterator()
    try await withThrowingTaskGroup(of: (String, HLSCheck.Probe).self) { group in
      func submit(_ channel: Channel) {
        group.addTask { (channel.id, await HLSCheck.probe(channel, previous: previousScores)) }
      }
      var failures = 0
      for _ in 0..<12 { if let channel = pending.next() { submit(channel) } }
      while let (id, probe) = try await group.next() {
        let index = probe.best
        scores.merge(probe.scores) { _, new in new }
        failures = index == nil ? failures + 1 : 0
        if failures >= 12 {
          // A transient outage of the reference endpoint must not abort a whole scan.
          if !(await HLSCheck.online()) {
            try await Task.sleep(nanoseconds: 3_000_000_000)
            guard await HLSCheck.online() else { throw URLError(.notConnectedToInternet) }
          }
          failures = 0
        }
        state.health.mark(id, working: index, at: MonitorSnapshot.now)
        state.checks += 1
        if (state.checks - before) % 100 == 0 { print("Checked \(state.checks-before)") }
        if Date().timeIntervalSince(start) < 1080, let channel = pending.next() {
          submit(channel)
        }
      }
    }
    print("Checked \(state.checks-before) of \(due.count) due")
    guard state.checks > 0 else { throw URLError(.cannotLoadFromNetwork) }
    var discovered = [String: [String]]()
    var failures = [String: Int]()
    for i in channels.indices {
      let primaryCount = base[i].urls.count
      for index in channels[i].urls.indices.reversed() where index >= primaryCount {
        let url = channels[i].urls[index]
        let key = MonitorSnapshot.fingerprint(url)
        let score = scores[key]
        var count = previous?.reserveFailures?[key] ?? 0
        if let score, score.checked > (previousScores[key]?.checked ?? 0) {
          count = score.blockedUntil > 0 ? count + 1 : 0
        }
        if count >= 3 {
          masked[i].urls.remove(at: index)
          scores.removeValue(forKey: key)
          let id = channels[i].id
          if let best = state.health.records[id]?.index, best > index {
            state.health.records[id]?.index = best - 1
          }
        } else {
          discovered[channels[i].id, default: []].insert(url, at: 0)
          failures[key] = count
        }
      }
    }
    state.discovered = discovered
    state.reserveFailures = failures
    state.speeds = scores
    state.channels = masked
    try state.store(file)
  }
}
