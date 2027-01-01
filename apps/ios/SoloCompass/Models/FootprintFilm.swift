import Foundation

/// Public facts only. Geometry and source identifiers never enter a stage plan.
enum FootprintFilmMode: String, Codable, Sendable {
    case stage, route
}

enum FootprintFilmAction: String, Codable, CaseIterable, Sendable {
    case walk, run, stroll, hike, cycle, transit, boat, flight, trace
    case sip, cafePause, pause, still

    var isMove: Bool {
        switch self {
        case .walk, .run, .stroll, .hike, .cycle, .transit, .boat, .flight, .trace: true
        default: false
        }
    }

    var isVisit: Bool { self == .sip || self == .cafePause || self == .pause }

    /// Movement shown with a neutral moving marker rather than a gait.
    var isNeutralTravel: Bool {
        switch self {
        case .transit, .boat, .flight, .trace: true
        default: false
        }
    }

    static var editOptionsForMove: [FootprintFilmAction] {
        [.walk, .run, .stroll, .hike, .cycle, .trace]
    }

    var captionKey: String {
        switch self {
        case .walk: "action.walk"
        case .run: "action.run"
        case .stroll: "action.stroll"
        case .hike: "action.hike"
        case .cycle: "action.cycle"
        case .transit: "action.transit"
        case .boat: "action.boat"
        case .flight: "action.flight"
        case .trace: "action.trace"
        case .sip: "action.sip"
        case .cafePause: "action.cafePause"
        case .pause: "action.pause"
        case .still: "action.still"
        }
    }
}

enum FootprintFilmEvidence: String, Codable, Sendable {
    case observed, confirmed, unknown
}

struct FootprintFilmCoordinate: Equatable, Sendable {
    let latitude: Double
    let longitude: Double

    var isValid: Bool {
        latitude.isFinite && longitude.isFinite && abs(latitude) <= 90 && abs(longitude) <= 180
    }
}

struct FootprintFilmRawEvent: Equatable, Sendable {
    let token: String
    let action: FootprintFilmAction
    let canConfirmSip: Bool
    let evidence: FootprintFilmEvidence
    let knownDuration: TimeInterval?
    let interval: DateInterval?
    let coordinate: FootprintFilmCoordinate?
    let isVisit: Bool
    let isCafeVisit: Bool
    let precededByGap: Bool

    init(token: String, action: FootprintFilmAction, canConfirmSip: Bool = false,
         evidence: FootprintFilmEvidence = .unknown, knownDuration: TimeInterval? = nil,
         interval: DateInterval? = nil, coordinate: FootprintFilmCoordinate? = nil,
         isVisit: Bool = false, isCafeVisit: Bool = false, precededByGap: Bool = false) {
        self.token = token
        self.action = action
        self.canConfirmSip = canConfirmSip
        self.evidence = evidence
        self.knownDuration = knownDuration
        self.interval = interval
        self.coordinate = coordinate
        self.isVisit = isVisit
        self.isCafeVisit = isCafeVisit
        self.precededByGap = precededByGap
    }
}

struct FootprintFilmEdit: Equatable, Sendable {
    var action: FootprintFilmAction?
    var hidden = false
}

struct FootprintFilmDraftState: Equatable, Sendable {
    var includesRoute = false
    var edits: [String: FootprintFilmEdit] = [:]
    var focusToken: String?
}

// MARK: - Copy and formatting

enum FootprintFilmLanguage: String, Sendable {
    case zhHans = "zh-Hans"
    case en
}

struct FootprintFilmCopy: Sendable, Equatable {
    let language: FootprintFilmLanguage
    let strings: [String: String]

    func text(_ key: String) -> String {
        strings[key] ?? Self.fallback[language]?[key] ?? Self.fallback[.en]?[key] ?? key
    }

    func format(_ key: String, _ arguments: [String]) -> String {
        var value = text(key)
        for (index, argument) in arguments.enumerated() {
            value = value.replacingOccurrences(of: "%\(index + 1)$@", with: argument)
            value = value.replacingOccurrences(of: "%\(index + 1)$ld", with: argument)
            value = value.replacingOccurrences(of: "%\(index + 1)$d", with: argument)
        }
        if arguments.count == 1 {
            value = value.replacingOccurrences(of: "%@", with: arguments[0])
            value = value.replacingOccurrences(of: "%ld", with: arguments[0])
            value = value.replacingOccurrences(of: "%d", with: arguments[0])
        }
        return value.replacingOccurrences(of: "%%", with: "%")
    }

    func duration(_ seconds: TimeInterval) -> String? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
        let totalMinutes = Int((seconds / 60).rounded())
        if totalMinutes < 1 { return text("duration.underMinute") }
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 && minutes > 0 {
            return format("duration.hoursMinutes", [String(hours), String(minutes)])
        }
        if hours > 0 {
            return format("duration.hours", [String(hours)])
        }
        return format("duration.minutes", [String(minutes)])
    }

    static let keys: [String] = [
        "entry", "entryDetail", "title", "close", "adjust", "previewA11y",
        "play", "pause", "replay", "scrub", "scrubValue", "currentClip",
        "mode.stage", "mode.route", "range.stage", "range.route", "routeToggle",
        "routeUnavailable", "routeOverview", "share", "savePhotos", "saveFiles",
        "preparing", "exporting", "cancel", "undo", "done", "savedPhotos",
        "photosDenied", "exportFailed", "privacyUnavailable", "retry", "empty",
        "emptyBack", "changed", "reload", "adjust.title", "adjust.hidden",
        "adjust.action", "adjust.hide", "adjust.show", "adjust.focus",
        "adjust.unfocus", "adjust.hiddenNote", "adjust.clips", "adjust.hiddenSection",
        "gesture.raiseCup", "gesture.catchBreath", "gesture.lookBack",
        "gesture.handsOnHips", "gesture.restOnStraps",
        "action.walk", "action.run", "action.stroll", "action.hike", "action.cycle",
        "action.transit", "action.boat", "action.flight", "action.trace",
        "action.sip", "action.cafePause", "action.pause", "action.still",
        "duration.underMinute", "duration.minutes", "duration.hours", "duration.hoursMinutes",
        "detail.stayed", "finale.title", "summary.clips", "summary.withDuration",
        "sharePanelThumbnail"
    ]

    static func localized(bundle: Bundle = .main, language: FootprintFilmLanguage) -> FootprintFilmCopy {
        let path = bundle.path(forResource: language == .zhHans ? "zh-Hans" : "en", ofType: "lproj")
        let localizedBundle = path.flatMap(Bundle.init(path:)) ?? bundle
        var table: [String: String] = [:]
        for key in keys {
            let fullKey = "footprints.film." + key
            let value = localizedBundle.localizedString(forKey: fullKey, value: nil, table: nil)
            if value != fullKey { table[key] = value }
        }
        return FootprintFilmCopy(language: language, strings: table)
    }

    static func loading(language: FootprintFilmLanguage, stringsFile: URL) -> FootprintFilmCopy {
        let raw = (try? String(contentsOf: stringsFile, encoding: .utf8)) ?? ""
        var all: [String: String] = [:]
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("\"footprints.film."),
                  let equals = trimmed.firstIndex(of: "=") else { continue }
            let afterPrefix = trimmed[trimmed.index(trimmed.startIndex, offsetBy: 17)..<equals]
                .trimmingCharacters(in: .whitespaces)
            let keyPart = afterPrefix.hasSuffix("\"") ? String(afterPrefix.dropLast()) : afterPrefix
            let valuePart = trimmed[trimmed.index(after: equals)...]
                .trimmingCharacters(in: .whitespaces)
            guard valuePart.hasPrefix("\"") else { continue }
            var value = valuePart.dropFirst()
            if let end = value.lastIndex(of: "\"") { value = value[..<end] }
            let decoded = String(value)
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\n", with: "\n")
            all[keyPart] = decoded
        }
        return FootprintFilmCopy(language: language, strings: all)
    }

    static let fallback: [FootprintFilmLanguage: [String: String]] = [
        .zhHans: [
            "entry": "分享短片", "entryDetail": "把这一天剪成一部小短片",
            "title": "足迹短片", "close": "关闭", "adjust": "调整",
            "previewA11y": "短片预览，轻点播放或暂停", "play": "播放", "pause": "暂停",
            "replay": "重播", "scrub": "播放进度", "scrubValue": "第 %1$ld 秒，共 %2$ld 秒",
            "currentClip": "当前片段：%@",
            "mode.stage": "只看活动", "mode.route": "活动和路线",
            "range.stage": "只显示活动和时长", "range.route": "已裁去首尾和私密路段。路线仍可能被认出。",
            "routeToggle": "带上路线", "routeUnavailable": "这一天没有可展示的路线",
            "routeOverview": "路线全景", "share": "分享视频", "savePhotos": "存到相册",
            "saveFiles": "存储到文件", "preparing": "正在准备视频…",
            "exporting": "正在生成视频 · %1$ld%%", "cancel": "取消", "undo": "撤销",
            "done": "完成", "savedPhotos": "已存入相册",
            "photosDenied": "无法添加到相册。你仍可分享视频或存储到文件。",
            "exportFailed": "生成视频失败，请重试。",
            "privacyUnavailable": "暂时无法检查隐私设置。请重试。",
            "retry": "重试", "empty": "这一天没有可分享的片段", "emptyBack": "返回选日期",
            "changed": "足迹已更新，请重新预览", "reload": "重新预览",
            "adjust.title": "调整短片", "adjust.hidden": "隐藏该片段", "adjust.action": "动作",
            "adjust.hide": "隐藏", "adjust.show": "显示", "adjust.focus": "设为重点",
            "adjust.unfocus": "取消重点", "adjust.clips": "片段",
            "adjust.hiddenNote": "隐藏地点会同时删掉靠近它的路线，并重算片长与镜头。",
            "adjust.hiddenSection": "已隐藏",
            "gesture.raiseCup": "举杯致意", "gesture.catchBreath": "喘口气再出发",
            "gesture.lookBack": "回头看看走过的路", "gesture.handsOnHips": "心满意足",
            "gesture.restOnStraps": "背着包点点头",
            "action.walk": "步行", "action.run": "跑步", "action.stroll": "散步",
            "action.hike": "徒步", "action.cycle": "骑行", "action.transit": "乘车",
            "action.boat": "乘船", "action.flight": "飞行", "action.trace": "在路上",
            "action.sip": "喝杯咖啡", "action.cafePause": "咖啡馆", "action.pause": "停了一会儿",
            "action.still": "一个足迹点",
            "duration.underMinute": "不到 1 分钟", "duration.minutes": "%1$@ 分钟",
            "duration.hours": "%1$@ 小时", "duration.hoursMinutes": "%1$@ 小时 %2$@ 分钟",
            "detail.stayed": "停留 %1$@", "finale.title": "这一天",
            "summary.clips": "%1$@ 个片段", "summary.withDuration": "%1$@ 个片段 · %2$@",
            "sharePanelThumbnail": "短片预览图"
        ],
        .en: [
            "entry": "Share a film", "entryDetail": "Turn this day into a short film",
            "title": "Day film", "close": "Close", "adjust": "Adjust",
            "previewA11y": "Film preview. Tap to play or pause.", "play": "Play", "pause": "Pause",
            "replay": "Replay", "scrub": "Playback position",
            "scrubValue": "Second %1$ld of %2$ld", "currentClip": "Current clip: %@",
            "mode.stage": "Activities only", "mode.route": "Activities and route",
            "range.stage": "Activities and durations only",
            "range.route": "Ends and private sections are hidden. The route may still be recognizable.",
            "routeToggle": "Include route", "routeUnavailable": "No route to show from this day",
            "routeOverview": "Route overview", "share": "Share video", "savePhotos": "Save to Photos",
            "saveFiles": "Save to Files", "preparing": "Preparing video…",
            "exporting": "Creating video · %1$ld%%", "cancel": "Cancel", "undo": "Undo",
            "done": "Done", "savedPhotos": "Saved to Photos",
            "photosDenied": "Couldn’t add to Photos. You can still share the video or save it to Files.",
            "exportFailed": "Couldn’t create the video. Try again.",
            "privacyUnavailable": "Couldn’t check privacy settings. Try again.",
            "retry": "Try again", "empty": "Nothing to share from this day",
            "emptyBack": "Back to days", "changed": "Your day changed. Review the new preview.",
            "reload": "Review again", "adjust.title": "Adjust film",
            "adjust.hidden": "Hide this clip", "adjust.action": "Action",
            "adjust.hide": "Hide", "adjust.show": "Show", "adjust.focus": "Feature",
            "adjust.unfocus": "Remove feature", "adjust.clips": "Clips",
            "adjust.hiddenNote": "Hiding a place also removes the route near it and recalculates the film.",
            "adjust.hiddenSection": "Hidden",
            "gesture.raiseCup": "Raising the cup", "gesture.catchBreath": "Catching a breath",
            "gesture.lookBack": "Looking back at the path", "gesture.handsOnHips": "Content",
            "gesture.restOnStraps": "A nod over the backpack",
            "action.walk": "Walking", "action.run": "Running", "action.stroll": "Strolling",
            "action.hike": "Hiking", "action.cycle": "Cycling", "action.transit": "Vehicle travel",
            "action.boat": "On a boat", "action.flight": "In flight", "action.trace": "On the move",
            "action.sip": "Coffee break", "action.cafePause": "Café stop", "action.pause": "A pause",
            "action.still": "A single footprint",
            "duration.underMinute": "Under a minute", "duration.minutes": "%1$@ min",
            "duration.hours": "%1$@ hr", "duration.hoursMinutes": "%1$@ hr %2$@ min",
            "detail.stayed": "Stayed %1$@", "finale.title": "This day",
            "summary.clips": "%1$@ clips", "summary.withDuration": "%1$@ clips · %2$@",
            "sharePanelThumbnail": "Film preview"
        ]
    ]
}
