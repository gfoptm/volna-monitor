import CryptoKit
import Foundation

/// One atomic snapshot per machine. No history, favorites or video data.
struct MonitorSnapshot: Codable {
  var channels: [Channel]
  var health: Availability
  var catalogTime: TimeInterval
  var saved: TimeInterval = 0
  var checks: Int = 0
  var speeds: [String: SourceQuality]?
  var discovered: [String: [String]]?
  var reserveFailures: [String: Int]?
  var search: [String: Int]?

  static var now: TimeInterval { Date().timeIntervalSince1970 }
  static let filename = "monitor-v1.json"

  static func read(_ file: URL) -> Self? {
    guard let data = try? Data(contentsOf: file),
      let snapshot = try? JSONDecoder().decode(Self.self, from: data),
      snapshot.channels.count >= 50, snapshot.saved <= now + 60
    else { return nil }
    return snapshot
  }

  mutating func store(_ file: URL) throws {
    saved = Self.now
    try JSONEncoder().encode(self).write(to: file, options: .atomic)
  }

  // Both the app and worker can learn that a feed is down. Keep the most recent observation.
  func apply(to list: inout [Channel], state: inout Availability, updated: inout TimeInterval) {
    if catalogTime > updated {
      state.reconcile(list, channels, force: false)
      list = channels
      updated = catalogTime
    }
    let byID = Dictionary(
      channels.map { ($0.id, $0.urls) }, uniquingKeysWith: { first, _ in first })
    for channel in list where byID[channel.id] == channel.urls {
      let id = channel.id
      guard let remote = health.records[id], let checked = remote.checked,
        checked > (state.records[id]?.checked ?? 0)
      else { continue }
      state.records[id] = remote
    }
  }

  mutating func discover() async throws {
    let fresh = try await Directory.download()
    try Task.checkCancellation()
    guard fresh.count >= max(50, channels.count / 2) else { throw URLError(.cannotParseResponse) }
    health.reconcile(channels, fresh, force: false)
    channels = fresh
    catalogTime = Self.now
  }

  mutating func scan(limit: Int = 4) async throws -> Int {
    let batch = health.batch(channels, at: Self.now, limit: limit)
    if batch.isEmpty { return 0 }
    let results = await HLSCheck.check(batch)
    try Task.checkCancellation()
    guard !results.isEmpty else { throw URLError(.notConnectedToInternet) }
    for (id, index) in results {
      health.mark(id, working: index == -2 ? nil : index, at: Self.now)
    }
    checks += results.count
    return results.count
  }
}

#if os(tvOS)
  import BackgroundTasks
  import UIKit

  extension MonitorSnapshot {
    static var localFile: URL {
      Directory.cache.deletingLastPathComponent().appendingPathComponent(filename)
    }

    // The simulator and macOS worker share the current login's home. No listening socket.
    static var hostFile: URL? {
      #if targetEnvironment(simulator)
        let env = ProcessInfo.processInfo.environment
        let components = NSHomeDirectory().components(
          separatedBy: "/Library/Developer/CoreSimulator/Devices/")
        if let home = env["SIMULATOR_HOST_HOME"] ?? (components.count == 2 ? components.first : nil)
        {
          return URL(fileURLWithPath: home).appendingPathComponent(
            "Library/Application Support/tv.volna.monitor"
          ).appendingPathComponent(filename)
        }
      #endif
      return nil
    }

    static func host() -> Self? {
      guard let file = hostFile, let data = read(file), now - data.saved < 180 else { return nil }
      return data
    }

    static func runBackground() async throws {
      if host() != nil { return }
      var state = Self(
        channels: Directory.local(), health: Availability.load(),
        catalogTime: UserDefaults.standard.double(forKey: "updated"))
      if let old = read(localFile) {
        var list = state.channels
        var health = state.health
        var time = state.catalogTime
        old.apply(to: &list, state: &health, updated: &time)
        state = Self(channels: list, health: health, catalogTime: time, checks: old.checks)
      }
      if now - state.catalogTime >= 3600 || state.catalogTime > now {
        do {
          try await state.discover()
          Entry(name: "В фоне", value: state.channels.count).save()
        } catch {
          try Task.checkCancellation()
          Entry(name: "В фоне", value: -1).save()
        }
      }
      try Task.checkCancellation()
      try state.store(localFile)
      while !Task.isCancelled {
        guard try await state.scan() > 0 else { return }
        try state.store(localFile)
      }
      try Task.checkCancellation()
    }
  }

  final class BackgroundDelegate: NSObject, UIApplicationDelegate {
    static let identifier = "tv.volna.live.catalog"
    private var work: Task<Void, Never>?
    func application(
      _ application: UIApplication,
      didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
      BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.identifier, using: .main) {
        [weak self] task in
        guard let self else {
          task.setTaskCompleted(success: false)
          return
        }
        self.schedule()
        let operation = Task {
          do {
            try await MonitorSnapshot.runBackground()
            task.setTaskCompleted(success: true)
          } catch { task.setTaskCompleted(success: false) }
        }
        self.work = operation
        task.expirationHandler = { operation.cancel() }
      }
      return true
    }
    func schedule() {
      let request = BGProcessingTaskRequest(identifier: Self.identifier)
      request.requiresNetworkConnectivity = true
      request.earliestBeginDate = Date(timeIntervalSinceNow: 900)
      do { try BGTaskScheduler.shared.submit(request) } catch {
        NSLog("Volna background scheduling: %@", error.localizedDescription)
      }
    }
    func resume() {
      work?.cancel()
      work = nil
    }
  }
#endif

extension MonitorSnapshot {
  static func fingerprint(_ url: String) -> String {
    Data(SHA256.hash(data: Data(url.utf8))).base64EncodedString()
  }

  static func cloud() async -> Self? {
    let settings: [String: String] = Directory.resource("cloud")
    guard let repo = settings["repo"],
      let url = URL(string: "https://raw.githubusercontent.com/\(repo)/results/monitor-v1.json"),
      let (data, response) = try? await HLSCheck.session.data(from: url),
      (response as? HTTPURLResponse)?.statusCode == 200, data.count < 4_000_000,
      let report = try? JSONDecoder().decode(Self.self, from: data),
      report.channels.count >= 50, report.checks > 0,
      (-60...7200).contains(now - report.saved)
    else { return nil }
    return report
  }

  func acceptedReserves(_ base: [Channel]) -> [String: [String]]? {
    guard let discovered else { return nil }
    let identities = Dictionary(channels.map { ($0.id, $0.urls) }, uniquingKeysWith: { a, _ in a })
    var accepted = [String: [String]]()
    for c in Directory.attached(base, discovered) {
      guard let urls = discovered[c.id], let hashes = identities[c.id],
        c.urls.map(Self.fingerprint) == hashes
      else { continue }
      let valid = urls.filter { c.urls.contains($0) && speeds?[Self.fingerprint($0)] != nil }
      if !valid.isEmpty { accepted[c.id] = valid }
    }
    return accepted
  }

  func mergeCloud(_ list: [Channel], into state: inout Availability, at time: TimeInterval) {
    if let speeds { SourceBook.shared.importCloud(speeds) }
    let urls = Dictionary(channels.map { ($0.id, $0.urls) }, uniquingKeysWith: { a, _ in a })
    for c in list where urls[c.id] == c.urls.map(Self.fingerprint) {
      guard let r = health.records[c.id], let checked = r.checked,
        (0...5400).contains(time - checked), checked > (state.records[c.id]?.checked ?? 0)
      else { continue }
      if r.failures == 0
        && (c.urls.indices.contains(r.index) || (r.index == -1 && (c.hasProvider || c.isTNT)))
      {
        state.mark(c.id, working: r.index, at: checked)
      } else if r.failures >= 2 {
        // Geographic restrictions differ. Let the device decide whether to hide this channel.
        state.records[c.id]?.due = 0
      }
    }
  }
}
