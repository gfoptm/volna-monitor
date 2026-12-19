import CryptoKit
import Foundation

struct SourceQuality: Codable {
  var kbps: Int
  var latencyMs: Int
  var reliability: Double
  var checked: Double
  var blockedUntil: Double

  static func key(_ address: String) -> String {
    Data(SHA256.hash(data: Data(address.utf8))).base64EncodedString()
  }
  static func sample(_ old: Self?, kbps: Int, ms: Int, at now: Double, stall: Bool = false) -> Self
  {
    let fresh = old.flatMap { (0...86400).contains(now - $0.checked) ? $0 : nil }
    let good = kbps > 0
    let weight = fresh == nil ? 1.0 : 0.4
    let rate = Double(fresh?.kbps ?? 0)
    let latency = Double(fresh?.latencyMs ?? 0)
    return Self(
      kbps: good ? Int(rate + weight * (Double(kbps) - rate)) : Int(rate),
      latencyMs: good ? Int(latency + weight * (Double(ms) - latency)) : Int(latency),
      reliability: (fresh?.reliability ?? 0.8) * 0.6 + (good ? 0.4 : 0),
      checked: now, blockedUntil: good ? 0 : now + (stall ? 180 : 60))
  }
  func score(at now: Double) -> Double {
    if !(0...21600).contains(now - checked) { return 0 }
    if blockedUntil > now { return -100 }
    return 6 * reliability + min(4, Double(kbps) / 1000) - min(3, Double(latencyMs) / 1500)
  }
}

// Fetch only playlists and a short prefix of a recent segment. No decoder or audio session.
enum HLSCheck {
  static let session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpMaximumConnectionsPerHost = 2
    config.timeoutIntervalForRequest = 7
    config.timeoutIntervalForResource = 12
    config.urlCache = nil
    config.httpShouldSetCookies = false
    return URLSession(configuration: config)
  }()

  static func read(_ url: URL, segment: Bool) async throws -> (URL, Data) {
    guard url.scheme == "https", url.user == nil else { throw URLError(.badURL) }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
    if segment { request.setValue("bytes=0-65535", forHTTPHeaderField: "Range") }
    let (bytes, response) = try await session.bytes(for: request)
    defer { bytes.task.cancel() }
    guard let http = response as? HTTPURLResponse, [200, 206].contains(http.statusCode),
      let base = response.url, base.scheme == "https"
    else { throw URLError(.badServerResponse) }
    var data = Data()
    for try await byte in bytes {
      data.append(byte)
      if data.count >= (segment ? 65536 : 131072) { break }
    }
    return (base, data)
  }

  static func media(_ data: Data) -> Bool {
    guard data.count >= 188 else { return false }
    let prefix = String(decoding: data.prefix(24), as: UTF8.self).trimmingCharacters(
      in: .whitespacesAndNewlines)
    if prefix.hasPrefix("<") || prefix.hasPrefix("{") || prefix.hasPrefix("#EXTM3U") {
      return false
    }
    return true
  }

  static func measure(_ url: URL, depth: Int = 0) async -> Int? {
    guard depth < 3, !Task.isCancelled, let (base, raw) = try? await read(url, segment: false)
    else { return nil }
    let lines = String(decoding: raw, as: UTF8.self).split(whereSeparator: { $0.isNewline }).map {
      $0.trimmingCharacters(in: .whitespaces)
    }
    guard lines.first == "#EXTM3U", !lines.contains("#EXT-X-ENDLIST") else { return nil }
    var variants = [URL]()
    var segments = [URL]()
    var variant = false
    var segment = false
    for line in lines {
      if line.hasPrefix("#EXT-X-STREAM-INF:") { variant = true }
      if line.hasPrefix("#EXTINF:") { segment = true }
      guard !line.isEmpty, !line.hasPrefix("#"),
        let child = URL(string: line, relativeTo: base)?.absoluteURL, child.scheme == "https"
      else { continue }
      if variant { variants.append(child) }
      if segment { segments.append(child) }
      variant = false
      segment = false
    }
    for child in variants.prefix(2) {
      if let rate = await measure(child, depth: depth + 1) { return rate }
    }
    for child in segments.suffix(2) {
      if Task.isCancelled { return nil }
      let start = ProcessInfo.processInfo.systemUptime
      if let (_, data) = try? await read(child, segment: true), media(data) {
        let seconds = max(0.001, ProcessInfo.processInfo.systemUptime - start)
        return max(1, Int(Double(data.count) * 0.008 / seconds))
      }
    }
    return nil
  }

  struct Probe {
    var best: Int?
    var scores = [String: SourceQuality]()
  }

  static func probe(_ c: Channel, previous: [String: SourceQuality], allowProvider: Bool = true)
    async -> Probe
  {
    var result = Probe()
    var highest = -Double.infinity
    for (index, address) in c.urls.enumerated() {
      guard !Task.isCancelled, let url = URL(string: address) else { continue }
      let start = ProcessInfo.processInfo.systemUptime
      let rate = await measure(url)
      if Task.isCancelled { return Probe() }
      let now = Date().timeIntervalSince1970
      let key = SourceQuality.key(address)
      let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
      let quality = SourceQuality.sample(previous[key], kbps: rate ?? 0, ms: ms, at: now)
      result.scores[key] = quality
      if rate != nil && quality.score(at: now) > highest {
        result.best = index
        highest = quality.score(at: now)
      }
    }
    if allowProvider && result.best == nil && (c.hasProvider || c.isTNT) && !Task.isCancelled {
      let source = c.isTNT ? await Listings.tntSource() : await Listings.providerSource(c.station)
      if let source, let url = URL(string: source), await measure(url) != nil { result.best = -1 }
    }
    return result
  }

  static func working(_ c: Channel) async -> Int? {
    let previous = SourceBook.shared.read(c.urls)
    let result = await probe(c, previous: previous)
    if !Task.isCancelled { SourceBook.shared.save(result.scores) }
    return result.best
  }
}

// Local observations take priority over estimates from another network.
final class SourceBook: @unchecked Sendable {
  static let shared = SourceBook()
  private let lock = NSLock()
  private var entries = [String: SourceQuality]()
  private var cloud = [String: SourceQuality]()
  private let file = Directory.cache.deletingLastPathComponent().appendingPathComponent(
    "source-speed.json")
  private let writer = DispatchQueue(label: "tv.volna.quality")
  private var scheduled = false
  init() {
    if let data = try? Data(contentsOf: file),
      let saved = try? JSONDecoder().decode([String: SourceQuality].self, from: data)
    {
      entries = saved
    }
  }
  func importCloud(_ scores: [String: SourceQuality]) {
    lock.lock()
    defer { lock.unlock() }
    cloud = scores
  }
  func read(_ urls: [String]) -> [String: SourceQuality] {
    lock.lock()
    defer { lock.unlock() }
    var values = [String: SourceQuality]()
    for address in urls {
      let key = SourceQuality.key(address)
      values[key] = entries[key]
    }
    return values
  }
  func save(_ scores: [String: SourceQuality]) {
    lock.lock()
    defer { lock.unlock() }
    for (key, value) in scores {
      if let prior = entries[key],
        prior.checked > value.checked || prior.blockedUntil > value.checked
      {
        continue
      }
      entries[key] = value
    }
    schedule()
  }
  private func schedule() {
    if scheduled { return }
    scheduled = true
    writer.asyncAfter(deadline: .now() + 2) {
      self.lock.lock()
      let cutoff = Date().timeIntervalSince1970 - 86400
      self.entries = self.entries.filter { $0.value.checked >= cutoff }
      let snapshot = self.entries
      self.scheduled = false
      self.lock.unlock()
      try? JSONEncoder().encode(snapshot).write(to: self.file, options: .atomic)
    }
  }
  func observe(_ address: String, rate: Int, ms: Int) {
    lock.lock()
    defer { lock.unlock() }
    let key = SourceQuality.key(address)
    entries[key] = .sample(
      entries[key], kbps: rate, ms: ms, at: Date().timeIntervalSince1970, stall: rate == 0)
    schedule()
  }
  func ranked(_ urls: [String]) -> [String] {
    lock.lock()
    defer { lock.unlock() }
    let now = Date().timeIntervalSince1970
    func score(_ address: String) -> Double {
      let key = SourceQuality.key(address)
      if let local = entries[key], (0...21600).contains(now - local.checked) {
        return local.score(at: now)
      }
      return (cloud[key]?.score(at: now) ?? 0) * 0.6
    }
    return urls.sorted { score($0) > score($1) }
  }
}

struct Availability: Codable {
  struct Record: Codable, Equatable {
    var failures: Int
    var index: Int
    var due: TimeInterval
    var checked: TimeInterval?
  }
  var records = [String: Record]()
  static var file: URL {
    Directory.cache.deletingLastPathComponent().appendingPathComponent("availability-v1.json")
  }
  static func load() -> Availability {
    var state = Availability()
    if let data = try? Data(contentsOf: file),
      let cached = try? JSONDecoder().decode(Availability.self, from: data)
    {
      state = cached
    }
    let seed: [String: Int] = Directory.resource("availability")
    for (id, index) in seed where state.records[id] == nil {
      state.records[id] = Record(failures: index == -2 ? 2 : 0, index: index, due: 0)
    }
    return state
  }
  func save() { try? JSONEncoder().encode(self).write(to: Self.file, options: .atomic) }
  func active(_ id: String) -> Bool { (records[id]?.failures ?? 2) < 2 }
  func ordered(_ c: Channel) -> Channel {
    var copy = c
    if let preferred = records[c.id]?.index, preferred > 0, c.urls.indices.contains(preferred) {
      copy.urls.swapAt(preferred, 0)
    }
    copy.urls = SourceBook.shared.ranked(copy.urls)
    return copy
  }
  mutating func mark(_ id: String, working: Int?, at time: TimeInterval, fromPlayer: Bool = false) {
    if let index = working {
      records[id] = Record(failures: 0, index: index, due: time + 3600, checked: time)
    } else {
      let failures = fromPlayer ? 2 : min(2, (records[id]?.failures ?? 2) + 1)
      records[id] = Record(
        failures: failures, index: -2, due: time + (failures == 1 ? 120 : 900), checked: time)
    }
  }
  mutating func reconcile(_ old: [Channel], _ new: [Channel], force: Bool) {
    let previous = Dictionary(old.map { ($0.id, $0.urls) }, uniquingKeysWith: { a, _ in a })
    let ids = Set(new.map(\.id))
    records = records.filter { ids.contains($0.key) }
    for c in new {
      if previous[c.id] != c.urls {
        if var state = records[c.id], let oldURLs = previous[c.id],
          oldURLs.indices.contains(state.index),
          let retained = c.urls.firstIndex(of: oldURLs[state.index])
        {
          state.index = retained
          state.due = 0
          records[c.id] = state
        } else {
          records[c.id] = Record(failures: 2, index: -2, due: 0)
        }
      } else if force {
        records[c.id]?.due = 0
      }
    }
  }
  func batch(_ list: [Channel], at time: TimeInterval, limit: Int = 4) -> [Channel] {
    var queue = [Channel]()
    for c in list {
      let due = records[c.id]?.due ?? 0
      if due <= time || due > time + 3600 { queue.append(c) }
    }
    // New, untested feeds are never published until they have passed a probe.
    return Array(
      queue.sorted { (records[$0.id]?.due ?? -1) < (records[$1.id]?.due ?? -1) }.prefix(limit))
  }
}

extension HLSCheck {
  static func online() async -> Bool {
    let url = URL(string: "https://iptv-org.github.io/api/countries.json")!
    guard let (data, response) = try? await session.data(from: url) else { return false }
    return (response as? HTTPURLResponse)?.statusCode == 200 && data.first == 91
  }
  static func check(_ batch: [Channel]) async -> [String: Int] {
    await withTaskGroup(of: (String, Int).self) { group in
      var results = [String: Int]()
      for c in batch { group.addTask { (c.id, await working(c) ?? -2) } }
      for await (id, index) in group { results[id] = index }
      if results.values.allSatisfy({ $0 == -2 }) {
        guard !Task.isCancelled, await online() else { return [:] }
      }
      return results
    }
  }
}
