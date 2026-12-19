import Foundation

let groups = [
  "Все", "Избранное", "Недавние", "Россия", "Новости", "Кино", "Спорт", "Детям", "Знания", "Общие",
  "Развлечения", "Религия", "Другие", "На русском", "Кино на русском", "Регионы",
]
private let first = [
  "Russia1.ru|HD", "TNT.ru|Live", "NTV.ru|HD", "Russia24.ru|HD", "Carousel.ru|SD", "RussiaK.ru|HD",
  "Moskva24.ru|SD", "2x2.ru|SD", "TVCentr.ru|SD", "Subbota.ru|SD", "U.ru|SD", "RBKTV.ru|SD",
  "Zvezda.ru|HD", "360.ru|SD", "SanktPeterburg.ru|HD", "France24.fr|English",
]

struct Channel: Codable, Identifiable, Hashable {
  let id, name, country, genre: String
  var urls: [String]
  var station: String { String(id.prefix(while: { $0 != "|" })) }
  var isTNT: Bool { id == "TNT.ru|Live" }
  var hasProvider: Bool { station == "SolovyovLive.ru" || station == "VitalDrive.ru" || id == "ChannelOne.ru|Preview" || id == "OTR.ru|Preview" }
  var regional: Bool { id.contains("|Region-") }
  var russian: Bool { regional || Directory.metadata[station]?.russian?.contains(id) == true }
  var showsFilms: Bool {
    group == 5 || ["STS.ru", "TV3.ru", "Domashniy.ru", "Channel5.ru", "RENTV.ru"].contains(station)
  }
  var guideID: Int? { regional || id.contains("|Plus") ? nil : Directory.metadata[station]?.epg }
  var logo: URL? { Directory.metadata[station]?.logo.flatMap(URL.init(string:)) }
  var region: String {
    Locale(identifier: "ru_RU").localizedString(forRegionCode: country) ?? country
  }
  var rank: Int { first.firstIndex(of: id) ?? (regional ? 50 : country == "RU" ? 30 : 40) }
  var group: Int {
    switch genre {
    case "news", "business", "weather": return 4
    case "movies", "series", "classic", "comedy": return 5
    case "sports", "auto": return 6
    case "kids", "animation", "family": return 7
    case "education", "culture", "documentary", "travel": return 8
    case "general": return 9
    case "entertainment", "lifestyle", "outdoor", "relax", "cooking": return 10
    case "religious": return 11
    default: return 12
    }
  }
}

enum Directory {
  struct Metadata: Decodable {
    let epg: Int?
    let logo: String?
    let dark: Bool?
    let russian: [String]?
  }
  static func resource<T: Decodable>(_ file: String) -> [String: T] {
    guard
      let path = Bundle.main.url(forResource: file, withExtension: "json", subdirectory: "Guide"),
      let data = try? Data(contentsOf: path)
    else { return [:] }
    return (try? JSONDecoder().decode([String: T].self, from: data)) ?? [:]
  }
  static let metadata: [String: Metadata] = resource("metadata")
  static let allowed: [String: [String]] = resource("hosts")
  static let tnt = Channel(
    id: "TNT.ru|Live", name: "ТНТ", country: "RU", genre: "entertainment", urls: [])
  struct Station: Decodable {
    let id, name, country: String
    let website, closed: String?
    let is_nsfw: Bool
    let categories, alt_names: [String]
  }
  struct Stream: Decodable {
    let channel, feed, title, user_agent, referrer: String?
    let url: String
    let labels: [String]
  }
  static var cache: URL {
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(
      "catalog-v8.json")
  }
  static func sorted(_ data: [Channel]) -> [Channel] {
    data.sorted { ($0.rank, $0.name.lowercased()) < ($1.rank, $1.name.lowercased()) }
  }
  static func local() -> [Channel] { attached(baseCatalog(), learned) }
  static func includingExtras(_ channels: [Channel]) -> [Channel] {
    let extras: [String: Channel] = resource("extra")
    let present = Set(channels.map(\.id))
    return sorted(channels + extras.values.filter { !present.contains($0.id) })
  }
  static func baseCatalog() -> [Channel] {
    for file in [cache, Bundle.main.url(forResource: "catalog", withExtension: "json")].compactMap({
      $0
    }) {
      if let data = try? Data(contentsOf: file),
        let list = try? JSONDecoder().decode([Channel].self, from: data), list.count >= 50
      {
        return includingExtras(list)
      }
    }
    return []
  }
  static func fetch<T: Decodable>(_ name: String) async throws -> [T] {
    let url = URL(string: "https://iptv-org.github.io/api/\(name).json")!
    let (data, response) = try await URLSession.shared.data(
      for: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30))
    guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 25_000_000 else {
      throw URLError(.badServerResponse)
    }
    return try JSONDecoder().decode([T].self, from: data)
  }
  static func collect(_ stations: [Station], _ streams: [Stream]) -> [Channel] {
    var index = [String: Station]()
    for a in stations
    where !a.is_nsfw && a.closed == nil
      && Set(a.categories).isDisjoint(with: ["music", "shop"])
    { index[a.id] = a }
    var result = [String: Channel]()
    for s in streams {
      guard let key = s.channel, let a = index[key], s.user_agent == nil, s.referrer == nil,
        !s.labels.contains("Geo-blocked"),

        let u = URL(string: s.url), u.scheme == "https", u.user == nil,
        u.path.lowercased().hasSuffix(".m3u8"), let host = u.host?.lowercased()
      else { continue }
      let site = URL(string: a.website ?? "")?.host?.lowercased() ?? ""
      let domain = site.hasPrefix("www.") ? String(site.dropFirst(4)) : site

      var id = key + "|" + (s.feed ?? "")
      if ["Russia1.ru", "Russia24.ru"].contains(key), host == "live-gtrk.smotrim.ru",
        s.feed == "SD" || s.feed == "HD"
      {
        let parts = u.pathComponents
        guard parts.count >= 4, parts[1] == "vgtrk" else { continue }
        id = key + "|" + (parts[2] == "0" ? "HD" : "Region-" + parts[2])
      }
      guard
        (domain.contains(".") && (host == domain || host.hasSuffix("." + domain)))
          || allowed[id]?.contains(host) == true
      else { continue }
      if result[id] == nil {
        var title = s.title ?? a.name
        if a.country == "RU", let local = a.alt_names.first, title.hasPrefix(a.name) {
          title = local + title.dropFirst(a.name.count)
        }
        let movie = a.categories.first { ["movies", "series", "classic", "comedy"].contains($0) }
        let genre =
          key == "Smotrim100Serial.ru" ? "series" : (movie ?? a.categories.first ?? "other")
        result[id] = Channel(
          id: id, name: title, country: a.country, genre: genre, urls: [])
      }
      if result[id]?.urls.contains(s.url) == false { result[id]?.urls.append(s.url) }
    }
    if var channel = result["SolovyovLive.ru|SD"] {
      let backup = "https://stream.smotrim.ru/hls2/solovievlive/playlist_3.m3u8"
      channel.urls =
        [backup]
        + channel.urls.filter { $0 != backup && !$0.hasSuffix("/solovievlive/playlist_6.m3u8") }
      result[channel.id] = channel
    }
    var live = tnt
    if let feed = result.removeValue(forKey: "TNT.ru|SD") {
      let preferred = allowed["TNT.ru|SD"]?.first
      live.urls = feed.urls.sorted {
        URL(string: $0)?.host == preferred && URL(string: $1)?.host != preferred
      }
    }
    result[live.id] = live
    return sorted(Array(result.values))
  }
  static func additionalSources() async -> String {
    let url = URL(string: "https://raw.githubusercontent.com/Free-TV/IPTV/master/playlist.m3u8")!
    do {
      let (raw, response) = try await URLSession.shared.data(
        for: URLRequest(url: url, timeoutInterval: 12))
      guard (response as? HTTPURLResponse)?.statusCode == 200, raw.count < 4_000_000 else {
        return ""
      }
      return String(decoding: raw, as: UTF8.self)
    } catch { return "" }
  }

  // A station without a feed hint can only match one existing version.
  static func enrich(_ channels: [Channel], from playlist: String, stations: [Station] = [])
    -> [Channel]
  {
    guard playlist.hasPrefix("#EXTM3U") else { return channels }
    let byStation = Dictionary(grouping: channels.indices, by: { channels[$0].station })
    var domains = [String: String]()
    for station in stations {
      if let host = URL(string: station.website ?? "")?.host?.lowercased() {
        domains[station.id] = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
      }
    }
    var output = channels
    var pending: Int?
    for row in playlist.split(whereSeparator: { $0.isNewline }) {
      let line = row.trimmingCharacters(in: .whitespaces)
      if line.hasPrefix("#EXTINF:") {
        pending = nil
        if let attribute = line.range(of: "tvg-id=\""),
          let end = line[attribute.upperBound...].firstIndex(of: "\""),
          let matches = byStation[String(line[attribute.upperBound..<end])], matches.count == 1
        {
          pending = matches[0]
        }
      } else if let i = pending {
        pending = nil
        let channel = channels[i]
        let domain = domains[channel.station] ?? ""
        guard let url = URL(string: line), url.scheme == "https",
          url.user == nil,
          url.path.lowercased().hasSuffix(".m3u8"), let host = url.host?.lowercased(),
          (domain.contains(".") && (domain == host || host.hasSuffix("." + domain)))
            || allowed[channel.id]?.contains(host) == true
            || channel.urls.contains(where: { URL(string: $0)?.host?.lowercased() == host }),
          !output[i].urls.contains(line), output[i].urls.count < channel.urls.count + 3
        else { continue }
        output[i].urls.append(line)
      }
    }
    return output
  }

  static let providers: [String] = {
    let rules: [String: [String]] = resource("discovery")
    return rules["providers"] ?? []
  }()
  static func approved(_ raw: String, for c: Channel) -> Bool {
    guard raw.utf8.count <= 512, !raw.contains(".."), !raw.contains("/manifest/"),
      raw.range(
        of: #"^https://[a-z0-9.-]+/[a-zA-Z0-9._~+/:@-]+\.m3u8$"#, options: .regularExpression)
        != nil,
      let url = URL(string: raw), let host = url.host, url.user == nil, url.port == nil,
      providers.contains(where: { host == $0 || host.hasSuffix("." + $0) })
        || c.urls.contains(where: { URL(string: $0)?.host == host })
    else { return false }
    if c.station == "Russia1.ru" || c.station == "Russia24.ru" {
      let region = c.regional ? String(c.id.split(separator: "|").last!.dropFirst(7)) : "0"
      return url.path.hasPrefix(
        "/vgtrk/" + region + "/" + (c.station == "Russia1.ru" ? "russia1-" : "russia24-"))
    }
    return true
  }
  static func attached(_ base: [Channel], _ extra: [String: [String]]) -> [Channel] {
    guard !extra.isEmpty else { return base }
    var safe = [String: [String]]()
    let known = Set(base.flatMap(\.urls))
    for c in base {
      guard let urls = extra[c.id], urls.count <= 3 else { continue }
      safe[c.id] = urls.filter { !known.contains($0) && approved($0, for: c) }
    }
    return addReserves(base, from: safe)
  }
  static var learned: [String: [String]] {
    #if os(tvOS)
      return UserDefaults.standard.dictionary(forKey: "discovered-v1") as? [String: [String]] ?? [:]
    #else
      return [:]
    #endif
  }

  static func addReserves(_ channels: [Channel], from sources: [String: [String]]) -> [Channel] {
    channels.map { channel in
      var copy = channel
      for raw in sources[channel.id] ?? [] {
        guard !copy.urls.contains(raw), let url = URL(string: raw),
          url.scheme == "https", url.host != nil, url.user == nil, url.password == nil,
          url.port == nil, url.query == nil, url.fragment == nil,
          url.path.lowercased().hasSuffix(".m3u8")
        else { continue }
        copy.urls.append(raw)
      }
      return copy
    }
  }
  static func download() async throws -> [Channel] {
    async let stations: [Station] = fetch("channels")
    async let streams: [Stream] = fetch("streams")
    async let extras = additionalSources()
    let directory = try await stations
    let data = try await enrich(collect(directory, streams), from: extras, stations: directory)
    guard data.count >= 50 else { throw URLError(.cannotParseResponse) }
    return addReserves(includingExtras(data), from: resource("reserves"))
  }

  static func update() async throws -> [Channel] {
    let data = try await download()
    try Task.checkCancellation()
    try JSONEncoder().encode(data).write(to: cache, options: .atomic)
    return attached(data, learned)
  }
}

struct Broadcast: Identifiable {
  let start, end: Date
  let title: String
  var id: Date { start }
  var time: String {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm"
    return formatter.string(from: start)
  }
  func progress(_ now: Date) -> Double {
    min(1, max(0, now.timeIntervalSince(start) / end.timeIntervalSince(start)))
  }
}

enum Listings {
  struct Response: Decodable {
    struct Entry: Decodable { let start_date, title: String }
    let epg_list: [Entry]
  }
  static func decode(_ data: Data) throws -> [Broadcast] {
    let parser = ISO8601DateFormatter()
    let entries = try JSONDecoder().decode(Response.self, from: data).epg_list.compactMap {
      entry -> (Date, String)? in
      guard let date = parser.date(from: entry.start_date) else { return nil }
      return (date, entry.title.components(separatedBy: " ┊").first ?? entry.title)
    }.sorted { $0.0 < $1.0 }
    return zip(entries, entries.dropFirst()).compactMap { a, b in
      guard b.0 > a.0 && b.0.timeIntervalSince(a.0) < 43200 else { return nil }
      return Broadcast(start: a.0, end: b.0, title: a.1)
    }
  }
  static func load(_ id: Int) async -> [Broadcast] {
    let file = Directory.cache.deletingLastPathComponent().appendingPathComponent(
      "guide-\(id).json")
    let saved = (try? decode(Data(contentsOf: file))) ?? []
    let modified =
      (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
      ?? .distantPast
    if Date().timeIntervalSince(modified) < 10800 && saved.last?.end ?? .distantPast > Date() {
      return saved
    }
    do {
      let url = URL(string: "https://epg.pw/api/epg.json?channel_id=\(id)")!
      let (data, _) = try await URLSession.shared.data(
        for: URLRequest(url: url, timeoutInterval: 12))
      let shows = try decode(data)
      if shows.last?.end ?? .distantPast > Date() {
        try? data.write(to: file, options: .atomic)
        return shows
      }
    } catch {}
    return saved
  }
  // Ask the broadcaster for the current manifest. Never persist session URLs.
  // Resolve temporary playback URLs on this device only, immediately before playing.
  static let liveIDs = [
    "ChannelOne.ru": "c58f502c7bb34a8fcdd976b221fca292",
    "OTR.ru": "faa934385b83f9e8a92f5484defae5fa",
  ]
  static func liveHLS(_ data: Data, id: String) -> String? {
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      json["detail"] == nil || json["detail"] is NSNull,
      (json["acl_access"] as? [String:Any])?["allowed"] as? Bool == true,
      json["has_video"] as? Bool == true,
      let streams = json["live_streams"] as? [String:Any],
      let hls = streams["hls"] as? [[String:Any]] else { return nil }
    for stream in hls {
      guard stream["is_audio"] as? Bool == true, stream["is_video"] as? Bool == true,
        let raw = stream["url"] as? String, let u = URL(string: raw),
        u.scheme == "https", u.host == "bl.rutube.ru", u.user == nil, u.password == nil,
        u.port == nil, u.fragment == nil, u.path == "/livestream/\(id)/index.m3u8"
      else { continue }
      return raw
    }
    return nil
  }
  static func providerSource(_ station: String) async -> String? {
    if let id = liveIDs[station] {
      do {
        let endpoint = URL(string: "https://rutube.ru/api/play/options/\(id)/?format=json")!
        let (raw, response) = try await HLSCheck.session.data(for: URLRequest(
          url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return liveHLS(raw, id: id)
      } catch { return nil }
    }
    let smotrim = station == "SolovyovLive.ru"
    guard smotrim || station == "VitalDrive.ru" else { return nil }
    let endpoint =
      smotrim
      ? "https://player-api.smotrim.ru/api/v1/channel/292"
      : "https://api.catcast.tv/api/channels/37909/getcurrentprogram"
    do {
      let (raw, response) = try await URLSession.shared.data(
        for: URLRequest(
          url: URL(string: endpoint)!, cachePolicy: .reloadIgnoringLocalCacheData,
          timeoutInterval: 6))
      guard (response as? HTTPURLResponse)?.statusCode == 200,
        let root = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
        let data = root["data"] as? [String: Any]
      else { return nil }
      let source: String?
      if smotrim {
        guard root["status"] as? String == "OK", data["id"] as? Int == 292,
          data["isEnabledToEmbed"] as? Bool == true,
          (root["auth"] as? [String: Any])?["code"] as? Int == 0
        else { return nil }
        source = (data["streams"] as? [String: String])?["m3u8"]
      } else {
        guard root["status"] as? Int == 1, data["is_online"] as? Bool == true else { return nil }
        source = data["full_url"] as? String
      }
      guard let source, let u = URL(string: source), u.scheme == "https", u.user == nil,
        u.path.hasSuffix(".m3u8"),
        u.host == (smotrim ? "stream.smotrim.ru" : "tv.a21network.ru")
      else { return nil }
      return source
    } catch { return nil }
  }
  static func tntSource() async -> String? {
    let url = URL(
      string: "https://rutube.ru/api/play/options/546602986e6a424d74d594876ddb3f04/?format=json")!
    do {
      let (data, response) = try await URLSession.shared.data(
        for: URLRequest(url: url, timeoutInterval: 10))
      guard (response as? HTTPURLResponse)?.statusCode == 200,
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
        json["detail"] == nil, let options = json["video_balancer"] as? [String: Any],
        let source = options["m3u8"] as? String, source.hasPrefix("https://")
      else { return nil }
      return source
    } catch { return nil }
  }
}
