import Foundation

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
    if segment { request.setValue("bytes=0-2047", forHTTPHeaderField: "Range") }
    let (bytes, response) = try await session.bytes(for: request)
    defer { bytes.task.cancel() }
    guard let http = response as? HTTPURLResponse, [200, 206].contains(http.statusCode),
      let base = response.url, base.scheme == "https"
    else { throw URLError(.badServerResponse) }
    var data = Data()
    for try await byte in bytes {
      data.append(byte)
      if data.count >= (segment ? 2048 : 131072) { break }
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

  static func playlist(_ url: URL, depth: Int = 0) async -> Bool {
    guard depth < 3, !Task.isCancelled, let (base, raw) = try? await read(url, segment: false)
    else { return false }
    let lines = String(decoding: raw, as: UTF8.self).split(whereSeparator: { $0.isNewline }).map {
      $0.trimmingCharacters(in: .whitespaces)
    }
    guard lines.first == "#EXTM3U" else { return false }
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
      if await playlist(child, depth: depth + 1) { return true }
    }
    for child in segments.suffix(2) {
      if Task.isCancelled { return false }
      if let (_, data) = try? await read(child, segment: true), media(data) { return true }
    }
    return false
  }

  static func working(_ c: Channel) async -> Int? {
    for (index, raw) in c.urls.enumerated() {
      if Task.isCancelled { return nil }
      if let url = URL(string: raw), await playlist(url) { return index }
    }
    if c.hasProvider || c.isTNT {
      let source = c.isTNT ? await Listings.tntSource() : await Listings.providerSource(c.station)
      if let source, let url = URL(string: source), await playlist(url) { return -1 }
    }
    return nil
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
    if let data = try? Data(contentsOf: file),
      let state = try? JSONDecoder().decode(Availability.self, from: data)
    {
      return state
    }
    let seed: [String: Int] = Directory.resource("availability")
    var state = Availability()
    for (id, index) in seed {
      state.records[id] = Record(failures: index == -2 ? 2 : 0, index: index, due: 0)
    }
    return state
  }
  func save() { try? JSONEncoder().encode(self).write(to: Self.file, options: .atomic) }
  func active(_ id: String) -> Bool { (records[id]?.failures ?? 2) < 2 }
  func ordered(_ c: Channel) -> Channel {
    guard let preferred = records[c.id]?.index, preferred > 0, c.urls.indices.contains(preferred)
    else { return c }
    var copy = c
    copy.urls.swapAt(preferred, 0)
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
