import CoreLocation
import Foundation

/// Display-only translations of bundled source copy. Unknown prose stays available
/// under the original-material disclosure; it is never machine-completed into facts.
enum CompanionPlacePresentation {
  static func isChinese(_ text: String) -> Bool {
    text.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) }
  }

  static func summary(_ original: String, chinese: Bool) -> String {
    guard chinese, !isChinese(original) else { return original }
    return summaries[original]
      ?? companionMapText("companion.place.originalAvailable", "这处体验的资料尚未翻译，可展开查看原文与来源。")
  }

  /// Shared judgment about whether now fits the recorded time windows. The
  /// detail sheet and the result rows both read this so they can never
  /// disagree. Uses the destination clock when the city is known, otherwise
  /// the device clock (and says so).
  struct NowJudgment: Equatable {
    enum Kind: Equatable {
      case notApplicableToday
      case inside
      /// A recorded window still opens later today.
      case later(window: String)
      /// The earliest recorded window on a future applicable day (1 = tomorrow).
      case nextApplicable(window: String, dayOffset: Int)
    }

    let clock: String
    let usesDestinationClock: Bool
    let kind: Kind
  }

  /// Destination-anchored calendar for the experience's city (device calendar
  /// when unknown), so day labels and window matching agree.
  static func calendarFor(_ experience: Experience) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    if let zone = placeTimeZone(cityCode: experience.location.cityCode) {
      calendar.timeZone = zone
    }
    return calendar
  }

  /// Legacy seed rows record after-midnight ranges as hours 24–26. Treat them
  /// as the same clock hours so matching works and display never shows 26:00.
  static func normalizedWindow(_ window: TimeWindow) -> TimeWindow {
    guard window.startHour >= 24 || window.endHour >= 24 else { return window }
    let start = window.startHour >= 24 ? window.startHour - 24 : window.startHour
    let end = window.endHour >= 24 ? window.endHour - 24 : window.endHour
    let resolvedEnd = (end == 0 && window.endHour >= 24) ? 24 : end
    return TimeWindow(
      startHour: start, endHour: resolvedEnd, dayOfWeek: window.dayOfWeek, season: window.season,
      note: window.note)
  }

  private static func windowsApplicable(
    _ windows: [TimeWindow], weekday: Int, month: Int
  ) -> [TimeWindow] {
    windows.map(normalizedWindow).filter { window in
      if let days = window.dayOfWeek, !days.isEmpty, !days.contains(weekday) { return false }
      if let seasons = window.season, !seasons.isEmpty, !seasons.contains(month) { return false }
      return true
    }
  }

  static func nowJudgment(for experience: Experience, at now: Date = Date()) -> NowJudgment? {
    guard !experience.bestTimes.isEmpty else { return nil }
    let zone = placeTimeZone(cityCode: experience.location.cityCode)
    let calendar = calendarFor(experience)
    let hour = calendar.component(.hour, from: now)
    let weekday = calendar.component(.weekday, from: now) - 1 // Sun=0
    let month = calendar.component(.month, from: now)
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "HH:mm"
    formatter.timeZone = zone ?? .current
    let clock = formatter.string(from: now)
    let usesDestinationClock = zone != nil
    func judgment(_ kind: NowJudgment.Kind) -> NowJudgment {
      NowJudgment(clock: clock, usesDestinationClock: usesDestinationClock, kind: kind)
    }
    let today = windowsApplicable(experience.bestTimes, weekday: weekday, month: month)
    if today.contains(where: { $0.contains(hour: hour) }) { return judgment(.inside) }
    if let upcoming = today.filter({ $0.startHour > hour }).min(by: { $0.startHour < $1.startHour }) {
      return judgment(.later(window: windowRange(upcoming)))
    }
    // Search forward for the next day whose weekday/season admits a window:
    // today's passed window is not automatically the next applicable slot.
    for offset in 1...370 {
      guard let day = calendar.date(byAdding: .day, value: offset, to: now) else { break }
      let dayWeekday = calendar.component(.weekday, from: day) - 1
      let dayMonth = calendar.component(.month, from: day)
      let windows = windowsApplicable(experience.bestTimes, weekday: dayWeekday, month: dayMonth)
      if let earliest = windows.min(by: { $0.startHour < $1.startHour }) {
        return judgment(.nextApplicable(window: windowRange(earliest), dayOffset: offset))
      }
    }
    return judgment(.notApplicableToday)
  }

  /// Label for a future day offset in the given calendar (今天 / 明天 / weekday /
  /// N 天后) so "next applicable slot" is actionable.
  static func dayLabel(offset: Int, from now: Date = Date(), calendar: Calendar) -> String {
    if offset <= 0 { return companionMapText("companion.day.today", "今天") }
    if offset == 1 { return companionMapText("companion.day.tomorrow", "明天") }
    if offset <= 6, let day = calendar.date(byAdding: .day, value: offset, to: now) {
      let formatter = DateFormatter()
      formatter.calendar = calendar
      formatter.timeZone = calendar.timeZone
      formatter.locale = .autoupdatingCurrent
      formatter.setLocalizedDateFormatFromTemplate("EEE")
      let name = formatter.string(from: day)
      if !name.isEmpty { return name }
    }
    return String(format: companionMapText("companion.day.inDays", "%d 天后"), offset)
  }

  /// One-line timing cue for result rows, built from the same judgment as the
  /// detail sheet. nil when no timing was recorded.
  static func nowHint(for experience: Experience, at now: Date = Date()) -> String? {
    guard let judgment = nowJudgment(for: experience, at: now) else { return nil }
    let suffix =
      judgment.usesDestinationClock ? "" : companionMapText("companion.now.deviceSuffix", "（按设备时间）")
    switch judgment.kind {
    case .notApplicableToday:
      return companionMapText("companion.now.rowOffDay", "今天不在适用日") + suffix
    case .inside:
      return companionMapText("companion.now.rowInside", "此刻在建议时段内") + suffix
    case .later(let window):
      return String(format: companionMapText("companion.now.rowLater", "更适合 %@ 前后"), window) + suffix
    case .nextApplicable(let window, let dayOffset):
      let day = dayLabel(offset: dayOffset, from: now, calendar: calendarFor(experience))
      return String(format: companionMapText("companion.now.rowNextApplicable", "下个适用时段：%@"), "\(day) \(window)")
        + suffix
    }
  }

  static func windowRange(_ window: TimeWindow) -> String {
    let normalized = normalizedWindow(window)
    return String(format: "%02d:00–%02d:00", normalized.startHour, normalized.endHour)
  }

  /// Destination IANA time zone when the city code is a known catalog city.
  /// Returns nil for unknown or custom locations so callers can fall back to
  /// the device clock and say so explicitly.
  static func placeTimeZone(cityCode: String) -> TimeZone? {
    let zones: [String: String] = [
      "cmi": "Asia/Bangkok", "chiang-mai": "Asia/Bangkok",
      "tyo": "Asia/Tokyo", "tokyo": "Asia/Tokyo", "kyoto": "Asia/Tokyo",
      "nyc": "America/New_York", "new-york": "America/New_York",
      "sfo": "America/Los_Angeles", "sf": "America/Los_Angeles", "san-francisco": "America/Los_Angeles",
      "szx": "Asia/Shanghai", "shenzhen": "Asia/Shanghai", "cn-深圳市": "Asia/Shanghai",
      "lis": "Europe/Lisbon", "lisbon": "Europe/Lisbon",
      "vte": "Asia/Vientiane", "vientiane": "Asia/Vientiane",
      "sgn": "Asia/Ho_Chi_Minh", "ho-chi-minh": "Asia/Ho_Chi_Minh",
      "gru": "America/Sao_Paulo",
    ]
    let key = cityCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return zones[key].flatMap(TimeZone.init(identifier:))
  }

  static func cityName(code: String, fallback: String) -> String {
    let normalized = code.lowercased()
    let aliases = [
      "san-francisco": "sf", "sfo": "sf", "cn-深圳市": "szx",
      "chiang-mai": "cmi", "vientiane": "vte", "shenzhen": "szx",
      "new-york": "nyc", "tokyo": "tyo", "ho-chi-minh": "sgn", "lisbon": "lis",
    ]
    let key = "city.\(aliases[normalized] ?? normalized)"
    return NSLocalizedString(key, value: fallback, comment: "Known city name")
  }

  /// Keep link badges and the actual source disclosure in sync.
  static func sourceURL(_ source: InformationSource) -> URL? {
    guard let url = source.url, let scheme = url.scheme?.lowercased(),
          ["http", "https"].contains(scheme), let host = url.host, !host.isEmpty else { return nil }
    return url
  }

  static func matchesCity(query: String, name: String, code: String) -> Bool {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return term.isEmpty || name.localizedStandardContains(term) || code.localizedStandardContains(term)
      || cityName(code: code, fallback: name).localizedStandardContains(term)
  }

  static func sourceName(_ source: InformationSource) -> String {
    if let attribution = source.attribution, attribution.lowercased().contains("fixture") {
      return companionMapText("companion.source.sample", "示例来源（评估样例）")
    }
    if let attribution = source.attribution, !attribution.isEmpty,
      source.type == .user || source.type == .fieldVisit || isChinese(attribution) || attribution.hasPrefix("@")
    {
      return attribution
    }
    if let host = source.url?.host { return host }
    switch source.type {
    case .wikivoyage: return "Wikivoyage"
    case .wikipedia: return "Wikipedia"
    case .reddit: return "Reddit"
    case .youtube: return "YouTube"
    case .blog: return companionMapText("companion.source.blog", "博客资料")
    case .user: return companionMapText("companion.source.user", "用户提供")
    case .fieldVisit: return companionMapText("companion.source.visit", "到访记录")
    case .amap: return companionMapText("companion.source.amap", "高德地图")
    }
  }

  struct Facts {
    let address: String?
    let hours: String?
    let priceLevel: Double?
    let website: URL?

    var isEmpty: Bool { address == nil && hours == nil && priceLevel == nil && website == nil }

    init(address: String?, hours: String?, priceLevel: Double?, website: String?) {
      func nonempty(_ text: String?) -> String? {
        guard let value = text?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
      }
      self.address = nonempty(address)
      self.hours = nonempty(hours)
      self.priceLevel = priceLevel.flatMap { (1...4).contains($0) ? $0 : nil }
      self.website = nonempty(website).flatMap { value in
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased(),
          ["https", "http"].contains(scheme), url.host?.isEmpty == false, url.user == nil, url.password == nil
        else { return nil }
        return url
      }
    }
  }

  static func sourceLabel(for experience: Experience) -> String {
    let level = experience.trustBadgeLevel
    switch level {
    case .verified(let count):
      let format = companionMapText("companion.place.sourceCount", "%d 类来源")
      return String(format: format, count)
    case .appleMaps, .amap, .osm, .foursquare, .userCreated, .sample:
      return level.label
    case .curated:
      guard let source = experience.sources.first else {
        return companionMapText("companion.place.pendingCheck", "待核实")
      }
      // Chat pins retain provider-qualified OSM identities instead of exp_osm_ IDs.
      if source.type == .user, let url = sourceURL(source),
         ["www.openstreetmap.org", "openstreetmap.org"].contains(url.host?.lowercased() ?? ""),
         let coordinate = experience.coordinate {
        let pin = CompanionMapPlace(id: experience.id, name: experience.shortName,
          latitude: coordinate.latitude, longitude: coordinate.longitude, category: nil)
        if let provider = pin.provider, provider.type != "mapkit",
           url.path == "/\(provider.type)/\(provider.number)" { return TrustBadge.Level.osm.label }
      }
      if source.type == .user || source.type == .fieldVisit { return level.label }
      return sourceURL(source)?.host ?? sourceName(source)
    }
  }

  static func beforeFocus(to destination: CLLocationCoordinate2D?, from origin: CLLocationCoordinate2D?) -> String? {
    guard let value = distanceAmount(to: destination, from: origin) else { return nil }
    let prefix = companionMapText("companion.distance.previousCenter", "距选中前的地图中心约")
    return "\(prefix) \(value)"
  }

  static func distance(
    to destination: CLLocationCoordinate2D?, from origin: CLLocationCoordinate2D?, usesGPS: Bool
  ) -> String? {
    guard let value = distanceAmount(to: destination, from: origin) else { return nil }
    let label =
      usesGPS
      ? companionMapText("companion.distance.gps", "距你直线约")
      : companionMapText("companion.distance.center", "距地图中心直线约")
    return "\(label) \(value)"
  }

  /// The measurement alone, for a list row. The panel names the reference
  /// point once for the whole list: repeating it on every row pushed the
  /// place names into three lines.
  static func distanceAmount(
    to destination: CLLocationCoordinate2D?, from origin: CLLocationCoordinate2D?
  ) -> String? {
    guard let destination, let origin, CLLocationCoordinate2DIsValid(destination),
      CLLocationCoordinate2DIsValid(origin)
    else { return nil }
    let meters = CLLocation(latitude: origin.latitude, longitude: origin.longitude)
      .distance(from: CLLocation(latitude: destination.latitude, longitude: destination.longitude))
    let formatter = NumberFormatter()
    formatter.numberStyle = .decimal
    formatter.maximumFractionDigits = meters < 1000 ? 0 : 1
    let amount = meters < 1000 ? (meters / 10).rounded() * 10 : meters / 1000
    let unit =
      meters < 1000
      ? companionMapText("companion.distance.meters", "米")
      : companionMapText("companion.distance.km", "公里")
    return (formatter.string(from: NSNumber(value: amount)) ?? "—") + " " + unit
  }

/// Audited Chinese renderings of built-in recorded cautions. Unknown prose
  /// stays untranslated (counted, not invented) so the reader knows it is原文.
  static let cautionTranslations: [String: String] = [
    "Music at 68 dB; can read a menu, hard to hear a phone call": "音乐约 68 分贝：看菜单没问题，通电话较难。",
    "Card only, $25 minimum on cards; no cash tips expected": "只收银行卡，刷卡最低消费 25 美元；无需付现金小费。",
    "Weekend 23:00-01:30 loud from bar overflow next door": "周末 23:00–01:30 隔壁酒吧客流溢出，较吵。",
    "Water is self-serve at the front cooler": "饮水在前台冷柜自取。",
    "Closes 19:00 weeknights, 18:00 Sunday": "工作日 19:00 打烊，周日 18:00 打烊。",
    "Saturday afternoons the café floor is a book event; go weekday": "周六下午咖啡区有图书活动；建议工作日去。",
    "No talking during sets — bartender will hush politely": "演出期间请勿交谈，调酒师会礼貌提醒。",
    "Cash tip for band is expected, small bills": "给乐队的小费请用现金零钱。",
    "Cash only, no Suica": "只收现金，不能刷 Suica。",
    "No English menu; photos on the wall are the menu": "没有英文菜单，墙上的照片就是菜单。",
    "20:00-23:00 line 20-40 min; go after 00:30 for zero wait": "20:00–23:00 排队 20–40 分钟；00:30 后去不用等。",
    "Broth first, don't slurp too loud in the booth": "先喝汤；隔间里吸面声别太大。",
    "Café closes 21:30, store closes 22:00": "咖啡区 21:30 关闭，书店 22:00 打烊。",
    "Books from shelves must return before you leave the café": "离开咖啡区前，书架上的书须归还原位。",
    "Opens with sunrise, closes with sunset; exact hours posted at gate": "日出开门、日落关门；准确时间以门口公告为准。",
    "Don't walk down the middle of the gravel path (reserved)": "不要走碎石路中间（保留通道）。",
    "Vesuvio takes cash or card; tip $2/pint": "Vesuvio 收现金或银行卡；每品脱小费 2 美元。",
    "Vesuvio 20:00+ gets loud, do this in daylight": "Vesuvio 20:00 后较吵，建议白天来。",
    "Half dozen $18-24 depending on variety": "半打生蚝 18–24 美元，视品种而定。",
    "Weekend 12:00-14:00 forget the counter, go weekday": "周末 12:00–14:00 吧台基本没位，建议工作日去。",
    "Weekend mornings back table is remote-work packed by 09:30": "周末早上 09:30 前后，后排桌会被远程办公的人占满。",
    "Closes 19:00 weekdays, 18:00 weekend": "工作日 19:00 打烊，周末 18:00 打烊。",
    "No public restrooms on the trail; use the boathouse": "步道上没有公共洗手间，请用船屋的。",
    "Solo after sunset not recommended; boathouse lot poorly lit": "不建议日落后独自前往；船屋停车场灯光昏暗。",
    "Elevator broken often; three flights of stairs": "电梯经常坏，需走三层楼梯。",
    "Sunday sunset the terrace is fully camped": "周日日落时露台会被占满。",
    "Cash or ZaloPay; foreign cards work at counter but slow": "收现金或 ZaloPay；柜台可刷境外卡但较慢。",
    "Return Grab ride from the front door, do not walk to side alleys after 22:00": "回程请在前门叫 Grab，22:00 后不要走进侧巷。",
    "Cash preferred; ZaloPay QR at counter": "优先现金；柜台有 ZaloPay 二维码。",
    "Cash only, small bills; no card": "只收现金零钱，不能刷卡。",
    "Aunt doesn't do small talk; order, pay, eat": "阿姨不闲聊：点单、付钱、吃饭。",
    "Cash only, small euro notes preferred": "只收现金，最好用欧元零钱。",
    "No English menu, no English tourist adaptation": "没有英文菜单，也不为英语游客做调整。",
    "13:30-15:00 tour groups pack the front; back café stays quieter": "13:30–15:00 旅行团挤在前区；后区咖啡座更安静。",
    "Café closes 19:30, store 22:00": "咖啡区 19:30 关闭，书店 22:00 打烊。",
    "Cash or Portuguese card only, no Apple Pay": "只收现金或葡萄牙银行卡，不能用 Apple Pay。",
    "Menu do dia written on a whiteboard in Portuguese only": "每日菜单写在白板上，只有葡萄牙语。",
    "Silence during singing is strict; phone away": "演唱期间须保持安静，请收起手机。",
    "Second set fuller than first; arrive by 19:45 for the 20:00 set": "第二场比第一场更满；想听 20:00 场请 19:45 前到。",
  ]

  /// Audited Chinese renderings of built-in time-window notes. Unknown prose
  /// stays untranslated rather than machine-completed.
  static let timeNoteTranslations: [String: String] = [
    "22:30-01:30 solo counter usually one seat open weeknights": "工作日 22:30–01:30 单人吧台通常还有一个空位",
    "02:00-05:00 near-empty, solo tables all open": "02:00–05:00 几乎没人，单人桌都有空",
    "23:00-01:00 post-theater rush, expect 10-min wait": "23:00–01:00 散场高峰，预计等 10 分钟",
    "Weekday 10:00-16:00 fewest customers, mezzanine solo tables open": "工作日 10:00–16:00 客人最少，夹层单人桌有空",
    "21:00 first set, 22:30 second set, both solo-friendly at counter": "21:00 首场、22:30 第二场，吧台都适合独自前往",
    "05:30 open, window counter empty until 07:00": "05:30 开门，窗边吧台 07:00 前基本空着",
    "00:00-05:00 usually walk-in, no queue": "00:00–05:00 通常直接入座，不用排队",
    "Post-midnight is quieter than 20:00-23:00": "午夜后比 20:00–23:00 更安静",
    "Weekday 10:00-13:00 and 15:00-18:00 near-empty single tables": "工作日 10:00–13:00 与 15:00–18:00 单人桌几乎空着",
    "First 45 min after sunrise = quietest and softest light": "日出后 45 分钟内最安静、光线最柔和",
    "Weekday 11:00-16:00 poetry room usually one bench free": "工作日 11:00–16:00 诗歌阅览室通常空着一个座位",
    "Vesuvio balcony after 15:00": "15:00 后的 Vesuvio 二楼阳台",
    "Weekday 14:00-16:00 counter always has at least 3 stools open": "工作日 14:00–16:00 吧台至少空着 3 个座位",
    "Rainy weekday 13:00-17:00 back communal table has open seats": "雨天平日下午 13:00–17:00 后方长桌有空位",
    "Weekday 08:00-10:00 quietest with soft morning fog": "工作日 08:00–10:00 最安静，晨雾轻柔",
    "17:30 in for 18:14 sunset, terrace warm gold 25 min": "17:30 入场可赶上 18:14 日落，露台暖金色约 25 分钟",
    "19:00-22:00 solo women regulars, well-lit street": "19:00–22:00 常有独自来的熟客，街道照明好",
    "Open 24 hours; 12:00 lunch rush 20-min wait, all other hours walk-in": "24 小时营业；12:00 午餐高峰等约 20 分钟，其余时段直接入座",
    "Open 24h; 02:00-05:00 zero queue": "24 小时营业；02:00–05:00 不用排队",
    "12:30 lunch counter seat still open": "12:30 午餐时段吧台还有空位",
    "19:00 evening before locals arrive": "19:00 当地人还没到，适合先来",
    "Mid-morning weekday quietest; back café empty": "工作日上午中段最安静，后区咖啡座空着",
    "Afternoon after 15:00 tourist lull": "15:00 后下午游客回落",
    "12:00 or 14:45 avoid the 13:00 local rush": "12:00 或 14:45 可避开 13:00 的本地客流",
    "First set 20:00, second set 22:00; arrive 15 min before": "首场 20:00、第二场 22:00；请提前 15 分钟到",
  ]

  static let summaries: [String: String] = [
    "The royal cemetery's white chedis catch fire in the last 30 minutes of daylight.":
      "日落前半小时，王室墓园的白色佛塔染上夕照。",
    "A two-table roastery behind an unmarked wooden door, run by a former Bangkok barista.":
      "没有招牌的木门后，是一位曾在曼谷工作的咖啡师经营的两桌小烘焙店。",
    "A 50-year-old khao soi stall where three generations still hand-fry the noodle nest.":
      "一家经营了五十年的咖喱面摊，三代人仍在手工炸制面巢。",
    "Morning chanting at 06:00, when the mountain temple is silent except for the bells.":
      "资料记载清晨六点有诵经，山寺里只听见钟声。",
    "A 100-year-old wooden shophouse with a quiet upstairs, free wifi, and a bottomless pot of jasmine tea.":
      "百年木屋的安静楼上，资料提到免费无线网络和可续的茉莉花茶。",
    "Plastic chairs, cheap Beerlao, and a river that swallows the sun in 12 minutes.":
      "坐在河边塑料椅上喝一杯老挝啤酒，看太阳落入湄公河。",
    "Laos's oldest surviving temple is also its quietest first thing in the morning.":
      "老挝现存最古老的寺庙，清晨格外安静。",
    "A 'concrete monstrosity' built with U.S. cement meant for an airport — and the best vantage in the capital.":
      "这座纪念建筑使用了原定修建机场的美国水泥，也提供了俯瞰首都的视角。",
    "The national symbol of Laos catches the first light at 6:10am — and the gates open then.":
      "老挝的国家象征在晨光里亮起；资料中的开门时间需在出发前确认。",
    "A two-table roaster off Setthathirath where the barista will let you sit through three brews.":
      "塞塔提拉路旁只有两张桌子的烘焙店，适合慢慢喝几轮咖啡。",
    "Basement sake bar, 10-seat counter, bartender pours and steps back.":
      "地下清酒吧只有十个吧台座位，调酒师倒完酒便退开，留出独处空间。",
    "24-hour Korean ox-bone soup counter, four solo tables, no minimum.":
      "韩式牛骨汤店，资料记载有四张单人桌、无最低消费；全天营业说法需再确认。",
    "Nonprofit used-book café: two solo tables in the back mezzanine, no timer.":
      "公益二手书咖啡馆，后方夹层有两张单人桌，资料未设限时。",
    "Small live-jazz room, tip jar not cover, counter seats face the band.":
      "小型现场爵士空间，吧台面向乐队；资料记载以小费罐代替入场费。",
    "Opens 05:30 daily; window seats face the sakuragaoka slope; no conversation needed.":
      "窗边座位朝向樱丘坡道，适合安静独坐；资料标注清晨五点半开门。",
    "24-hour ticket-machine ramen; every seat is a solo booth with a curtain.":
      "自助售票机点单，座位各有独立隔帘；资料中的全天营业需再确认。",
    "Book-store café at Aoyama HQ: single tables face the design section, no music.":
      "书店里的咖啡区，单人桌面向设计书架，资料记载不播放音乐。",
    "Gravel path, benches every 200m, flat walk, English signage; opens at sunrise; no ticket, no crowds.":
      "平缓碎石路沿途有长椅与英文指示，适合清晨散步；开放安排以现场为准。",
    "Bookstore's poetry room upstairs, then Vesuvio's second-floor solo balcony for a beer.":
      "先去书店楼上的诗歌阅览室，再到 Vesuvio 二楼阳台独坐喝杯啤酒。",
    "Six oysters and a glass of Muscadet at the marble bar counter, bay view.":
      "在大理石吧台前点六只生蚝和一杯密斯卡岱白葡萄酒，看海湾。",
    "Long communal table at the back, outlets every 3 feet, staff never rush you.":
      "后方有一张长共享桌，资料提到插座密集、店员不催客。",
    "Paved loop around Strawberry Hill; benches every 100m; boat rentals at the boathouse.":
      "环绕草莓山的铺装步道，沿途有长椅，船屋提供租船。",
    "Third-floor open terrace faces west, sunset ~18:14, no cover charge, tripod OK.":
      "三楼露台朝西，适合看日落；资料记载无入场费、可用三脚架。",
    "Well-lit café-bar on Vo Van Tan open to 23:00, Grab drops at door, solo women regulars.":
      "武文频路上灯光明亮的咖啡酒吧，资料提到常有独自前来的女性，可叫车到门口。",
    "24-hour pho counter, solo four-tops on the sidewalk, bowl arrives in 3 min.":
      "人行道旁可以独坐吃一碗河粉，资料记载上菜较快、全天营业，出发前需确认。",
    "Corner stall open 24h; ₫40k baguette in 90 seconds; sit on plastic stool or take away.":
      "街角越式法棍摊，可以坐塑料凳或外带；资料中的价格与营业时间需再确认。",
    "Working-class tasca: no reservations for solos, €10 grilled sardines, locals fill the room by 20:00.":
      "街坊常去的小酒馆，一人用餐无需预约；烤沙丁鱼价格及晚间座位需再确认。",
    "World's oldest bookstore (1732) has a small café at the back; two single tables by the poetry shelves.":
      "这家始于 1732 年的老书店后面有小咖啡馆，诗歌书架旁设两张单人桌。",
    "Tiled tasca off Praça do Comércio: pratos do dia €9 including soup, main, drink, coffee.":
      "商业广场附近的瓷砖小餐馆，资料提到包含汤、主菜、饮料和咖啡的每日套餐。",
    "20-seat fado tasca: no cover, no minimum, two sets nightly at 20:00 and 22:00.":
      "只有二十个座位的法朵小酒馆，资料记载无入场费及最低消费；场次需另行确认。",
  ]
}
