import SwiftUI
import Security

enum ToolError: LocalizedError {
    case owner, invalid, overpass, incomplete, rollback
    var errorDescription: String? {
        switch self {
        case .owner: return t("Start the original server and check its private account.", "请启动原服务器并检查本机私有账号。")
        case .invalid: return t("Check the field names and remove spaces from credentials.", "请检查选项名称并去掉凭据中的空格。")
        case .overpass: return t("Use different HTTPS endpoints without credentials or query strings. Check the primary address and backup coverage.", "请使用不同的 HTTPS 地址，不能含凭据或查询串。请检查主地址和备用服务覆盖范围。")
        case .incomplete: return t("Complete all fields in each enabled service.", "请补齐所选服务的各项配置。")
        case .rollback: return t("Restore failed. Restart from the saved settings.", "恢复失败，请用已保存的配置重新启动。")
        }
    }
}

enum ToolGroup: CaseIterable {
    case nearby, region, backup, web, social, routes, voice, files, push
    var title: String {
        switch self {
        case .nearby: return t("Nearby places · Overpass", "附近地点 · Overpass")
        case .region: return t("Location backup · Overpass", "按坐标备用 · Overpass")
        case .backup: return t("City backup · Overpass","按城市备用 · Overpass")
        case .web: return t("Web, cities and events · Tavily", "网页、城市和活动 · Tavily")
        case .social: return t("Travel posts · TikHub","旅行帖子 · TikHub")
        case .routes: return t("Public routes · Google Routes","公开路线 · Google Routes")
        case .voice: return t("Transcription · Doubao","语音转写 · 豆包")
        case .files: return t("Itinerary files · DeepSeek","行程文件 · DeepSeek")
        case .push: return t("Daily Brief notifications · APNs","晨报推送 · APNs")
        }
    }
    var fields: [String] {
        switch self {
        case .nearby: return ["HARNESS_DAILY_BRIEF_OVERPASS_URL"]
        case .region: return ["HARNESS_COMPANION_OVERPASS_REGION_URL","HARNESS_COMPANION_OVERPASS_BOUNDS"]
        case .backup: return ["HARNESS_DAILY_BRIEF_OVERPASS_FALLBACK_URL","HARNESS_DAILY_BRIEF_OVERPASS_FALLBACK_DESTINATIONS"]
        case .web: return ["TAVILY_API_KEY"]
        case .social: return ["TIKHUB_API_KEY"]
        case .routes: return ["GOOGLE_ROUTES_API_KEY"]
        case .voice: return ["DOUBAO_ASR_APP_ID","DOUBAO_ASR_ACCESS_TOKEN"]
        case .files: return ["DEEPSEEK_API_KEY"]
        case .push: return ["HARNESS_DAILY_BRIEF_APNS_TEAM","HARNESS_DAILY_BRIEF_APNS_KEY_ID","HARNESS_DAILY_BRIEF_APNS_TOPIC","HARNESS_DAILY_BRIEF_APNS_KEY_BASE64"]
        }
    }
    var isPublic: Bool { self == .nearby || self == .backup || self == .region }
    static let allowed = Set(allCases.flatMap(\.fields))
}

struct ToolSettings: Codable {
    private(set) var owner: String?
    private(set) var values: [String:String] = [:]

    func changing(_ changes: [String:String], removing groups: Set<ToolGroup>, for id: String) throws -> Self {
        guard let uuid = UUID(uuidString:id), uuid.uuidString.lowercased() == id, owner == nil || owner == id else { throw ToolError.owner }
        var result = self
        for group in groups {
            for field in group.fields { result.values.removeValue(forKey:field) }
        }
        for (key, raw) in changes {
            guard ToolGroup.allowed.contains(key) else { throw ToolError.invalid }
            let value = raw.trimmingCharacters(in:.whitespacesAndNewlines)
            if value.isEmpty { continue }
            guard !value.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains),
                  key.hasSuffix("_DESTINATIONS") || !value.contains(where: \.isWhitespace) else { throw ToolError.invalid }
            if key.hasSuffix("_URL") {
                guard let address = try? Endpoint.validURL(value) else { throw ToolError.overpass }
                result.values[key] = address
            } else {
                result.values[key] = value
            }
        }
        for group in ToolGroup.allCases {
            let count = group.fields.filter { result.values[$0] != nil }.count
            if count != 0 && count != group.fields.count { throw ToolError.incomplete }
        }
        if let region = result.values[ToolGroup.region.fields[0]] {
            let parts = result.values[ToolGroup.region.fields[1],default:""].components(separatedBy:",")
            let box = parts.compactMap(Double.init)
            guard let primary = result.values[ToolGroup.nearby.fields[0]], primary != region,
                  parts.count == 4, box.count == 4, -180 <= box[0], box[0] < box[2], box[2] <= 180,
                  -90 <= box[1], box[1] < box[3], box[3] <= 90 else { throw ToolError.overpass }
        }
        if let backup = result.values[ToolGroup.backup.fields[0]] {
            guard let primary = result.values[ToolGroup.nearby.fields[0]], primary != backup,
                  let cities = result.values[ToolGroup.backup.fields[1]],
                  cities.components(separatedBy:",").allSatisfy({ !$0.trimmingCharacters(in:.whitespaces).isEmpty })
            else { throw ToolError.overpass }
        }
        if let key = result.values["HARNESS_DAILY_BRIEF_APNS_KEY_BASE64"], Data(base64Encoded:key) == nil {
            throw ToolError.invalid
        }
        result.owner = result.values.isEmpty ? nil : id
        return result
    }

    var environment: [String:String] {
        guard let owner else { return [:] }
        var env = Dictionary(uniqueKeysWithValues:values.map { ("RM_TOOL_" + $0.key, $0.value) })
        if values["GOOGLE_ROUTES_API_KEY"] != nil { env["RM_TOOL_HARNESS_GOOGLE_ROUTES_ACCOUNT"] = owner }
        if values["DOUBAO_ASR_ACCESS_TOKEN"] != nil { env["RM_TOOL_HARNESS_DOUBAO_ACCOUNT"] = owner }
        return env
    }

    private static let query: [String:Any] = [
        kSecClass as String:kSecClassGenericPassword, kSecAttrService as String:"com.roamorrow.host",
        kSecAttrAccount as String:"private-tools-v1"
    ]
    static func load() throws -> Self {
        var query = Self.query
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary,&result)
        if status == errSecItemNotFound { return Self() }
        guard status == errSecSuccess, let data = result as? Data,
              let stored = try? JSONDecoder().decode(Self.self,from:data) else { throw DeployError.secrets }
        if stored.values.isEmpty { return Self() }
        guard let owner = stored.owner else { throw ToolError.owner }
        return try Self().changing(stored.values, removing:[], for:owner)
    }

    func save() throws {
        let attr = [kSecValueData as String:try JSONEncoder().encode(self)]
        var rc = SecItemUpdate(Self.query as CFDictionary,attr as CFDictionary)
        if rc == errSecItemNotFound {
            rc = SecItemAdd(Self.query.merging(attr) { _,v in v } as CFDictionary,nil)
        }
        guard rc == errSecSuccess else { throw DeployError.secrets }
    }
}

extension Deployment {
    func privateOwner() throws -> String {
        let sql = "SELECT id FROM harness.accounts WHERE email='owner@private.invalid' AND disabled_at IS NULL"
        let output = try run("docker",["exec","roamorrow-private-db-1","psql","-X","-qAt","-U","roamorrow","-d","roamorrow","-c",sql],.pairing)
        let id = String(decoding:output,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines)
        guard UUID(uuidString:id) != nil else { throw ToolError.owner }
        return id
    }

    func ready() throws -> Bool {
        let data = try run("curl",["-q","--noproxy","*","-fsS","--max-time","5","--retry","5","--retry-delay","1","--retry-connrefused","http://127.0.0.1:4487/readyz"],.launch)
        return (try JSONSerialization.jsonObject(with:data) as? [String:Any])?["status"] as? String == "ready"
    }

    func applyTools(_ changes:[String:String], removing groups:Set<ToolGroup>) throws {
        let host = try checkHost()
        guard try route(host) else { throw DeployError.network }
        let old = try ToolSettings.load()
        let updated = try old.changing(changes,removing:groups,for:privateOwner())
        let base = try credentials("")
        if !imagesInstalled() {
            try run("docker",["load","--input","server.tar.gz"],.image)
            guard imagesInstalled() else { throw DeployError.image }
        }
        func launch(_ settings:ToolSettings) throws {
            let env = base.merging(settings.environment) { _, new in new }
            try run("docker",compose+["up","-d","--pull","never","--no-deps","--wait","--wait-timeout","120","agent-worker","api"],.launch,env:env)
            guard try ready() else { throw DeployError.launch }
        }
        do {
            try launch(updated)
            try updated.save()
        } catch {
            do { try launch(old) } catch { throw ToolError.rollback }
            throw error
        }
    }
}

struct ToolSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var stored: Set<ToolGroup> = []
    @State private var changes: [String:String] = [:]
    @State private var removing: Set<ToolGroup> = []
    @State private var busy = true
    @State private var loaded = false
    @State private var message = ""
    private let deployment = Deployment(resources:Bundle.main.resourceURL!)

    private func binding(_ key:String) -> Binding<String> {
        Binding(get: { changes[key] ?? "" }, set: { changes[key] = $0 })
    }

    private func label(_ key:String) -> String {
        switch key {
        case "HARNESS_COMPANION_OVERPASS_BOUNDS": return t("West,south,east,north","西,南,东,北")
        case "HARNESS_COMPANION_OVERPASS_REGION_URL","HARNESS_DAILY_BRIEF_OVERPASS_URL","HARNESS_DAILY_BRIEF_OVERPASS_FALLBACK_URL": return "HTTPS URL"
        case "HARNESS_DAILY_BRIEF_OVERPASS_FALLBACK_DESTINATIONS": return t("Cities (comma separated)","覆盖城市（逗号分隔）")
        case "DOUBAO_ASR_APP_ID": return "App ID"
        case "DOUBAO_ASR_ACCESS_TOKEN": return "Access Token"
        case "HARNESS_DAILY_BRIEF_APNS_TEAM": return "Team ID"
        case "HARNESS_DAILY_BRIEF_APNS_KEY_ID": return "Key ID"
        case "HARNESS_DAILY_BRIEF_APNS_TOPIC": return "Bundle ID"
        case "HARNESS_DAILY_BRIEF_APNS_KEY_BASE64": return ".p8 (Base64)"
        default: return "API Key"
        }
    }

    var body: some View {
        VStack(spacing:0) {
            VStack(alignment:.leading,spacing:6) {
                Text(t("Agent tools and services","Agent 工具与服务")).font(.title2.bold())
                Text(t("Saved keys stay in Keychain. Leave secret fields blank to keep them. Local Docker admins can read them. Requests may incur charges.","密钥存入钥匙串，凭据留空会保留原值。本机 Docker 管理员可读取密钥。调用可能产生费用。"))
                    .foregroundStyle(.secondary)
            }.frame(maxWidth:.infinity,alignment:.leading).padding(20)
            Divider()
            Form {
                ForEach(ToolGroup.allCases,id:\.self) { group in
                    Section {
                        if !removing.contains(group) {
                            ForEach(group.fields,id:\.self) { key in
                                if group.isPublic {
                                    TextField(label(key),text:binding(key))
                                } else {
                                    SecureField(label(key),text:binding(key),
                                        prompt:Text(stored.contains(group) ? t("Saved","已保存") : t("Optional","选填")))
                                }
                            }
                            if group == .nearby {
                                Button(t("Use overpass.private.coffee","使用 overpass.private.coffee")) {
                                    changes[group.fields[0]] = "https://overpass.private.coffee/api/interpreter"
                                }
                                Text(t("Nearby searches share the search center with the chosen service. The backup may also receive your location if the primary fails.","查询中心会发给所选服务。主服务失败时，备用服务也可能收到位置。")).font(.callout).foregroundStyle(.secondary)
                            }
                            if group == .region {
                                Button(t("Use Dresel · Asia (67°–146° E, 0°–49° N)","使用 Dresel 亚洲站（东经 67°–146°，北纬 0°–49°）")) {
                                    changes[group.fields[0]] = "https://ovp.dresel.systems/api-as/interpreter"
                                    changes[group.fields[1]] = "67,0,146,49"
                                }
                                Text(t("Only after a failed nearby search with a center inside these bounds.","仅在主服务出错且查询中心位于范围内时转发。")).font(.callout).foregroundStyle(.secondary)
                            }
                            if group.isPublic {
                                Button(t("Test endpoint without location","测试连接（不发送位置）")) { checkEndpoint(group) }
                                    .disabled(changes[group.fields[0],default:""].isEmpty)
                            }
                            if group == .voice || group == .routes {
                                Text(t("Only your private account on this Mac.","仅本机私有账号可用。")).font(.callout).foregroundStyle(.secondary)
                            }
                        } else { Text(t("Removed when applied","应用后移除")).foregroundStyle(.secondary) }
                    } header: {
                        HStack {
                            Text(group.title)
                            Spacer()
                            if stored.contains(group) {
                                Button(removing.contains(group) ? t("Undo","撤销") : t("Remove","移除")) {
                                    if !removing.insert(group).inserted { removing.remove(group) }
                                }.buttonStyle(.link)
                            }
                        }
                    }
                }
            }.formStyle(.grouped).disabled(busy || !loaded)
            Divider()
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Text(message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                Spacer()
                Button(t("Close","关闭")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Button(t("Apply","应用")) { apply() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(busy || !loaded)
            }.padding(18)
        }.frame(width:470,height:585).controlSize(.regular)
            .interactiveDismissDisabled(busy)
            .task { await refresh() }
    }

    private func checkEndpoint(_ group: ToolGroup) {
        guard let address = changes[group.fields[0]], let base = try? Endpoint.validURL(address),
              let url = URL(string:base) else { message = ToolError.overpass.localizedDescription; return }
        busy = true
        message = t("Checking Overpass…","正在测试地点源…")
        Task { @MainActor in
            defer { busy = false }
            let session = URLSession(configuration:.ephemeral,delegate:ModelCatalog(),delegateQueue:nil)
            defer { session.invalidateAndCancel() }
            var request = URLRequest(url:url,timeoutInterval:15)
            request.httpMethod = "POST"
            request.setValue("Roamorrow-Host/1.2 (https://roamorrow.com)",forHTTPHeaderField:"User-Agent")
            request.setValue("application/x-www-form-urlencoded",forHTTPHeaderField:"Content-Type")
            request.httpBody = Data("data=%5Bout%3Ajson%5D%5Btimeout%3A5%5D%3Bnode%281%29%3Bout%20ids%3B".utf8)
            do {
                let (bytes,response) = try await session.bytes(for:request)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ToolError.overpass }
                var data = Data()
                for try await byte in bytes {
                    if data.count >= 65536 { throw ToolError.overpass }
                    data.append(byte)
                }
                guard let json = try JSONSerialization.jsonObject(with:data) as? [String:Any],
                      json["elements"] is [Any], json["remark"] == nil else { throw ToolError.overpass }
                message = group.title + t(" · Test query succeeded"," · 测试查询成功")
            } catch {
                message = group.title + t(" · No valid data returned"," · 未返回有效数据")
            }
        }
    }

    private func refresh() async {
        loaded = false
        defer { busy = false }
        do {
            let saved = try await Task.detached { try ToolSettings.load() }.value
            stored = Set(ToolGroup.allCases.filter { saved.values[$0.fields[0]] != nil })
            changes = saved.values.filter { $0.key.contains("_OVERPASS_") }
            removing = []
            loaded = true
            message = t("Applying restarts changed services. Test providers in chat.","应用会重启有变动的服务。请在旅伴中实测。")
        } catch { message = DeployError.secrets.localizedDescription }
    }

    private func apply() {
        busy = true
        message = t("Applying settings…","正在应用配置…")
        var edits = changes
        for group in removing { for field in group.fields { edits.removeValue(forKey:field) } }
        Task { @MainActor in
            defer { busy = false }
            do {
                try await Task.detached { [deployment, edits, removing] in
                    try deployment.applyTools(edits, removing:removing)
                }.value
                await refresh()
                if loaded { message = t("API ready. Provider calls have not been tested.","API 已就绪。尚未验证外部服务调用。") }
            } catch { message = (error as? LocalizedError)?.errorDescription ?? DeployError.launch.localizedDescription }
        }
    }
}
