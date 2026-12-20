import SwiftUI
import Security
import CryptoKit
import CoreImage.CIFilterBuiltins

func t(_ en: String, _ zh: String) -> String {
    Locale.preferredLanguages.first?.hasPrefix("zh") == true ? zh : en
}

enum DeployError: Error, LocalizedError {
    case docker, network, occupied, secrets, launch, password, pairing, image, endpoint, key
    var errorDescription: String? {
        switch self {
        case .docker: return t("Start a local Docker engine with Compose and try again.", "请先启动本机 Docker 和 Compose。")
        case .network: return t("Connect Tailscale and enable HTTPS for your tailnet.", "请连接 Tailscale 并为私有网络启用 HTTPS。")
        case .occupied: return t("Port 19487 has another route. Nothing was replaced.", "19487 端口已有其他服务，未覆盖。")
        case .secrets: return t("Unlock the login keychain and try again.", "请解锁登录钥匙串后重试。")
        case .launch: return t("Check Docker, disk space and port 4487. Retry to resume.", "请检查 Docker、磁盘空间和 4487 端口，重试可继续。")
        case .password: return t("Use at least 6 characters, up to 72 bytes. Digits are fine.", "至少 6 位，可用纯数字，最长 72 字节。")
        case .endpoint: return t("Enter a model ID and an HTTPS base URL without /chat/completions or query parameters.", "请填写模型 ID 和 HTTPS 基础地址，不含 /chat/completions 或查询参数。")
        case .key: return t("Enter an API key for this address. A saved key cannot be sent to another endpoint.", "请填写此地址的 API Key。更换地址后需重新输入密钥。")
        case .pairing: return t("Check the original server password and try again.", "请检查原服务器密码后重试。")
        case .image: return t("Reinstall the complete Roamorrow Host package.", "请重新安装完整的 Roamorrow Host。")
        }
    }
}

enum Provider: String, CaseIterable {
    case openAI = "OpenAI", deepSeek = "DeepSeek", router = "OpenRouter", custom = "Custom"
    var label: String { self == .custom ? t("Other · OpenAI compatible","其他 · OpenAI 兼容") : rawValue }
    var defaults: (String,String) {
        switch self {
        case .openAI: return ("https://api.openai.com/v1","")
        case .deepSeek: return ("https://api.deepseek.com/v1","")
        case .router: return ("https://openrouter.ai/api/v1","")
        case .custom: return ("","")
        }
    }
}

struct Endpoint {
    let url: String
    let name: String
    init(_ base: String, _ model: String) throws {
        url = try Self.validURL(base)
        let id = model.trimmingCharacters(in:.whitespacesAndNewlines)
        guard Self.validModel(id) else { throw DeployError.endpoint }
        name = id
    }
    static func validModel(_ id:String) -> Bool {
        id.range(of:#"^[A-Za-z0-9][A-Za-z0-9_./:@+-]{0,199}$"#,options:.regularExpression) != nil
    }
    static func validURL(_ base:String) throws -> String {
        var value = base.trimmingCharacters(in:.whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        guard let parts = URLComponents(string:value), parts.scheme == "https",
              let host = parts.host, !host.isEmpty, parts.url != nil, (1...65535).contains(parts.port ?? 443),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              !value.contains("\\"), !value.contains(where: { $0.isWhitespace }),
              !value.lowercased().hasSuffix("/chat/completions"), !value.lowercased().hasSuffix("/responses")
        else { throw DeployError.endpoint }
        return value
    }
}

struct Deployment {
    let resources: URL
    private let proxy = "http://127.0.0.1:4487"
    private let port = "19487"
    let compose = ["compose","-p","roamorrow-private","-f","compose.yaml"]

    // Only trusted executable locations and fixed arguments. No shell interpolation.
    @discardableResult
    func run(_ command: String, _ args: [String], _ error: DeployError, env: [String:String] = [:],
             input: Data? = nil) throws -> Data {
        let paths = ["/usr/local/bin", "/opt/homebrew/bin", "/Applications/Docker.app/Contents/Resources/bin",
                     "/Applications/Tailscale.app/Contents/MacOS"]
        let names = command == "curl" ? ["/usr/bin/curl"] : paths.map { $0 + "/" + command } + (command == "tailscale" ? ["/Applications/Tailscale.app/Contents/MacOS/Tailscale"] : [])
        guard let path = names.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { throw error }
        let p = Process(), out = Pipe(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.currentDirectoryURL = resources
        p.environment = ["HOME": NSHomeDirectory(), "PATH": paths.joined(separator: ":") + ":/usr/bin:/bin"].merging(env) { _,v in v }
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = pipe
        try p.run()
        if let input { try pipe.fileHandleForWriting.write(contentsOf: input) }
        try pipe.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw error }
        return data
    }

    func fresh() -> String {
        Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
    }

    func credentials(_ model: String, endpoint: Endpoint? = nil, rotate: Bool = false) throws -> [String:String] {
        let q: [String:Any] = [kSecClass as String:kSecClassGenericPassword,
                                kSecAttrAccount as String:"private-v1",kSecAttrService as String:"com.roamorrow.host"]
        var read = q
        read[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(read as CFDictionary,&result)
        var values: [String:String]
        if status == errSecItemNotFound {
            // Never invent new encryption keys for an existing volume.
            let volumes = try run("docker",["volume","ls","--format","{{.Name}}"],.docker)
            guard !String(decoding:volumes,as:UTF8.self).split(separator:"\n").contains("roamorrow-private_data") else { throw DeployError.secrets }
            values = ["RM_DATABASE":UUID().uuidString+UUID().uuidString,"RM_TOKEN":fresh(),"RM_SYNC":fresh(),"RM_PEER":fresh()]
        } else {
            guard status == errSecSuccess, let data = result as? Data,
                  let stored = try? JSONDecoder().decode([String:String].self,from:data) else { throw DeployError.secrets }
            values = stored
        }
        if let endpoint {
            if model.isEmpty && values["RM_MODEL_URL"] != endpoint.url { throw DeployError.key }
            if !model.isEmpty && model.contains(where: { $0.isWhitespace }) { throw DeployError.key }
            if rotate || status == errSecItemNotFound {
                if !model.isEmpty { values["RM_MODEL_KEY"] = model }
                values["RM_MODEL_URL"] = endpoint.url
                values["RM_MODEL_NAME"] = endpoint.name
            }
        }
        guard let key = values["RM_MODEL_KEY"], !key.isEmpty,
              !key.contains(where: { $0.isWhitespace }) else { throw DeployError.key }
        guard status != errSecSuccess || rotate else { return values }
        let attr = [kSecValueData as String:try JSONEncoder().encode(values)]
        let rc = status == errSecSuccess ? SecItemUpdate(q as CFDictionary,attr as CFDictionary)
            : SecItemAdd(q.merging(attr) { _,v in v } as CFDictionary,nil)
        guard rc == errSecSuccess else { throw DeployError.secrets }
        return values
    }

    func route(_ host: String) throws -> Bool {
        let status = try run("tailscale",["serve","status","--json"],.network)
        let json = try JSONSerialization.jsonObject(with:status) as? [String:Any] ?? [:]
        let name = host + ":" + port
        let tcp = json["TCP"] as? [String:Any]
        let web = json["Web"] as? [String:[String:Any]]
        let publicRoutes = json["AllowFunnel"] as? [String:Bool]
        guard publicRoutes?[name] != true else { throw DeployError.occupied }
        guard let handlers = web?[name]?["Handlers"] as? [String:[String:Any]] else {
            if tcp?[port] != nil { throw DeployError.occupied }
            return false
        }
        guard handlers.count == 1, handlers["/"]?["Proxy"] as? String == proxy else { throw DeployError.occupied }
        return true
    }

    func checkHost() throws -> String {
        let context = try run("docker",["context","inspect","--format","{{.Endpoints.docker.Host}}"],.docker)
        guard String(decoding:context,as:UTF8.self).hasPrefix("unix://") else { throw DeployError.docker }
        try run("docker",["info","--format","{{.ServerVersion}}"],.docker)
        let state = try run("tailscale",["status","--json"],.network)
        guard let json = try JSONSerialization.jsonObject(with:state) as? [String:Any],
              json["BackendState"] as? String == "Running",
              let name = (json["Self"] as? [String:Any])?["DNSName"] as? String, name.hasSuffix(".ts.net.") else { throw DeployError.network }
        let host = String(name.dropLast())
        return host
    }

    func stop() throws {
        let host = try checkHost()
        LocalBridge.shared.stop()
        if try route(host) {
            try run("tailscale", ["serve","--https="+port,"off"], .network)
        }
        let data = try run("docker", ["ps","--filter","label=com.docker.compose.project=roamorrow-private","-q"], .docker)
        let ids = String(decoding:data,as:UTF8.self).split(separator:"\n").map(String.init)
        if !ids.isEmpty { try run("docker", ["stop"] + ids, .docker) }
    }

    func invite(host: String) async throws -> (String,String) {
        // Only the local Docker administrator can invoke this. The network
        // service has no HTTP route for creating invitations.
        let token = fresh().replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"")
        let digest = SHA256.hash(data:Data(token.utf8)).map { String(format:"%02x",$0) }.joined()
        let sql = """
        INSERT INTO harness.private_invitations(account_id,digest,expires_at)
        SELECT id,decode('\(digest)','hex'),now()+interval '5 minutes' FROM harness.accounts
        WHERE email='owner@private.invalid' AND disabled_at IS NULL
        ON CONFLICT(account_id) DO UPDATE SET digest=EXCLUDED.digest,expires_at=EXCLUDED.expires_at RETURNING 1;
        """
        let result = try run("docker",["exec","-i","roamorrow-private-db-1","psql","-X","-qAt","-v","ON_ERROR_STOP=1","-U","roamorrow","-d","roamorrow"],.pairing,input:Data(sql.utf8))
        guard String(decoding:result,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines) == "1" else { throw DeployError.pairing }
        return await invitation(host:host,token:token)
    }

    func invitation(host:String,token:String) async -> (String,String) {
        let address = host + ":" + port
        let lan = await LocalBridge.shared.start(host:host)
        return (address,"roamorrow://pair#"+address+"|"+token+(lan.map{"|"+$0} ?? ""))
    }

    func imagesInstalled() -> Bool {
        guard let expected = try? String(contentsOf:resources.appendingPathComponent("images.txt"),encoding:.utf8),
              let data = try? run("docker",["image","inspect","--format","{{.Id}}","roamorrow-unified-api:2135","roamorrow-unified-worker:2135","roamorrow-unified-postgres:2121"],.image)
        else { return false }
        return String(decoding:data,as:UTF8.self) == expected && expected.split(separator:"\n").count == 3
    }

    func start(password: String, model: String, baseURL: String, modelName: String, progress: @Sendable (String) -> Void) async throws -> (String,String) {
        guard password.trimmingCharacters(in:.whitespacesAndNewlines).unicodeScalars.count >= 6, password.utf8.count <= 72 else { throw DeployError.password }
        let endpoint = try Endpoint(baseURL,modelName)
        let host = try checkHost()
        let exists = try route(host)
        let savedTools = try ToolSettings.load()
        let base = try credentials(model,endpoint:endpoint)
        if !imagesInstalled() {
            progress(t("Importing the bundled server into Docker…","正在将离线服务包导入 Docker…"))
            try run("docker",["load","--input","server.tar.gz"],.image)
        }
        try Task.checkCancellation()
        progress(t("Starting your database and Agent…","正在启动数据库和 Agent…"))
        let up = compose+["up","-d","--pull","never","--wait","--wait-timeout","120"]
        if let owner = savedTools.owner {
            // Do not hand a restored or replacement database another account's grants.
            try run("docker",up+["db"],.launch,env:base)
            guard try privateOwner() == owner else { throw ToolError.owner }
        }
        let env = base.merging(savedTools.environment) { _, new in new }
        try run("docker",up,.launch,env:env)
        try Task.checkCancellation()
        progress(t("Checking private HTTPS…","正在验证私有 HTTPS…"))
        if !exists {
            try run("tailscale",["serve","--bg","--https="+port,proxy],.network)
        }
        guard try route(host) else { throw DeployError.network }
        let address = host + ":" + port
        let session = URLSession(configuration:.ephemeral)
        defer { session.invalidateAndCancel() }
        var ready = false
        for _ in 0..<20 {
            try Task.checkCancellation()
            let url = URL(string:"https://" + address + "/auth/v1/settings")!
            if let (d,r) = try? await session.data(for: URLRequest(url:url,timeoutInterval:5)),
               r.url == url, (r as? HTTPURLResponse)?.statusCode == 200,
               let settings = try? JSONSerialization.jsonObject(with:d) as? [String:Any],
               settings["private_server"] as? Bool == true, settings["protocol"] as? Int == 1,
               settings["account_provider"] as? String == "roamorrow" {
                ready = true; break
            }
            try await Task.sleep(for:.seconds(1))
        }
        guard ready else { throw DeployError.network }
        let token = fresh().replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"")
        let body = try JSONEncoder().encode(["password":password,"ticket":token])
        try run("docker",compose+["exec","-T","api","/app/api-server","private-pair"],.pairing,env:env,input:body)
        if (!model.isEmpty && model != env["RM_MODEL_KEY"]) || endpoint.url != env["RM_MODEL_URL"] || endpoint.name != env["RM_MODEL_NAME"] {
            let rotated = try credentials(model,endpoint:endpoint,rotate:true)
            try run("docker",compose+["up","-d","--pull","never","--no-deps","--wait","--wait-timeout","90","agent-worker"],.launch,env:rotated)
        }
        return await invitation(host:host,token:token)
    }
}

@main
enum HostEntry {
    static func main() {
        if CommandLine.arguments.dropFirst().elementsEqual(["--apply-tools"]) {
            do {
                let changes = try JSONDecoder().decode([String:String].self, from:FileHandle.standardInput.readDataToEndOfFile())
                try Deployment(resources:Bundle.main.resourceURL!).applyTools(changes, removing:[])
                print("Applied tools to the local private server.")
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? "Invalid tool settings."
                FileHandle.standardError.write(Data((message + "\n").utf8))
                exit(1)
            }
            return
        }
        RoamorrowHost.main()
    }
}

struct RoamorrowHost: App {
    var body: some Scene {
        Window("Roamorrow Host",id:"host") {
            HostView().onOpenURL { _ in NSApp.activate(ignoringOtherApps:true) }
        }.windowResizability(.contentSize).windowStyle(.hiddenTitleBar)
    }
}

struct HostView: View {
    @State private var password = ""
    @State private var apiKey = ""
    @AppStorage("host.provider") private var provider = Provider.openAI
    @State private var modelName = Provider.openAI.defaults.1
    @State private var baseURL = Provider.openAI.defaults.0
    @State private var busy = false
    @State private var status = ""
    @State private var result: (String,String)?
    @State private var expiry = Date()
    @State private var running = false
    @State private var showTools = false
    @State private var activeHost: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let accent = Color(red:0.1,green:0.5,blue:0.42)

    var body: some View {
        VStack(alignment:.leading, spacing:14) {
            HStack(spacing:10) {
                Image(systemName:"macbook.and.iphone").font(.title2)
                Text("ROAMORROW HOST").font(.caption.weight(.bold)).tracking(1.6)
                Spacer()
                if running {
                    Button { showTools = true } label: {
                        Label(t("Tools","工具"),systemImage:"wrench.and.screwdriver")
                    }.controlSize(.regular).disabled(busy)
                    if result == nil {
                        Button { quickPair() } label: { Label(t("Show QR code","显示配对码"),systemImage:"qrcode") }
                            .buttonStyle(.borderedProminent).controlSize(.regular).disabled(busy)
                    } else { Label(t("Running","运行中"),systemImage:"circle.fill").font(.caption.weight(.medium)) }
                }
            }.foregroundStyle(accent)
            Text(result == nil ? t("Your Mac, your server","把 Mac 变成私人服务器") : t("Pair your iPhone","配对你的 iPhone"))
                .font(.system(size:30,weight:.medium,design:.serif))
            if let (address,code) = result {
                Text(address).textSelection(.enabled).font(.body.monospaced())
                let qr = makeCode(code)
                TimelineView(.periodic(from:.now,by:1)) { context in
                    let left = Int(expiry.timeIntervalSince(context.date))
                    if left > 0, let qr {
                        Image(nsImage:qr).interpolation(.none).resizable().frame(width:210,height:210)
                            .padding(20).background(.white,in:.rect(cornerRadius:16)).frame(maxWidth:.infinity)
                        Text(t("One use · expires in ","仅限一次 · 剩余 ") + String(format:"%d:%02d",left/60,left%60))
                    } else { Text(t("Code expired","配对码已失效")) }
                }
                Text(code.split(separator:"|").count == 3
                    ? t("Scan on the same Wi-Fi. Keep Host open. For manual setup use Tailscale.","同一 Wi-Fi 下扫码，保持 Host 开启。手动连接需使用 Tailscale。")
                    : t("Join the same Tailscale network before scanning.","请先加入同一 Tailscale 私网再扫码。"))
                HStack {
                    Button(t("New QR code","重新生成配对码")) { quickPair() }.disabled(busy)
                    Button(t("Server settings","服务器设置")) { result = nil }
                }
                if !status.isEmpty { Text(status).font(.callout) }
            } else {
                Text(t("Start Docker and Tailscale. After setup, open Tools to enable nearby search, routes and voice.","在 Mac 打开 Docker 和 Tailscale。首次启动后，在「工具」中开启附近搜索、路线和语音。"))
                HStack {
                    Link("Docker",destination:URL(string:"https://docs.docker.com/desktop/setup/install/mac-install/")!)
                    Link("Tailscale",destination:URL(string:"https://tailscale.com/download/mac")!)
                }
                VStack(spacing:0) {
                    HStack(spacing:12) {
                        Image(systemName:"lock").frame(width:20).foregroundStyle(accent)
                        SecureField(t("Server password · 6+ digits or characters","服务器密码 · 6 位起，可用纯数字"),text:$password)
                    }.padding(14)
                }.textFieldStyle(.plain).disabled(busy)
                    .background(.background.opacity(0.74),in:.rect(cornerRadius:16))
                    .overlay { RoundedRectangle(cornerRadius:16).strokeBorder(.primary.opacity(0.14)) }
                HStack {
                    Text(t("AI model","AI 模型")).font(.headline)
                    Spacer()
                    Picker(t("Provider","服务商"),selection:$provider) {
                        ForEach(Provider.allCases,id:\.self) { p in Text(p.label).tag(p) }
                    }.labelsHidden().fixedSize().controlSize(.regular).disabled(busy)
                        .onChange(of:provider) { _,p in
                            apiKey = ""
                            (baseURL,modelName) = p.defaults
                        }
                }
                VStack(spacing:0) {
                    HStack {
                        Text("Base URL").foregroundStyle(.secondary).frame(width:72,alignment:.leading)
                        TextField("https://…/v1",text:$baseURL).onChange(of:baseURL) { apiKey = "" }
                    }.padding(12)
                    Divider().padding(.leading,12)
                    HStack {
                        Text("API Key").foregroundStyle(.secondary).frame(width:72,alignment:.leading)
                        Image(systemName:"key").frame(width:20).foregroundStyle(accent)
                        SecureField(t("Required for a new address","首次配置或更换地址时必填"),text:$apiKey)
                    }.padding(12)
                    Divider().padding(.leading,12)
                    ModelPicker(base:$baseURL,apiKey:$apiKey,selected:$modelName)
                }.textFieldStyle(.plain).disabled(busy)
                    .background(.background.opacity(0.74),in:.rect(cornerRadius:16))
                    .overlay { RoundedRectangle(cornerRadius:16).strokeBorder(.primary.opacity(0.14)) }

                Text(t("OpenAI uses Responses. Other servers need Chat Completions. Use a trusted address. It receives your key and requests. Usage may be billed. Local Docker admins can access the key.","OpenAI 官方地址使用 Responses，其他地址需兼容 Chat Completions。请只填写可信地址。密钥和请求会发送到该服务，可能产生费用。本机 Docker 管理员可访问密钥。"))
                    .foregroundStyle(.secondary)
                if !status.isEmpty { HStack { if busy { ProgressView().controlSize(.small) }; Text(status) } }
                Group {
                    if #available(macOS 26, *) { startButton.buttonStyle(.glassProminent) }
                    else { startButton.buttonStyle(.borderedProminent) }
                }.disabled(busy || password.isEmpty || modelName.isEmpty || baseURL.isEmpty)

            }
            if !busy && running {
                Button(t("Stop server and keep data","停止服务并保留数据")) {
                    busy = true
                    result = nil
                    status = t("Stopping the server…","正在停止服务…")
                    let deployment = Deployment(resources:Bundle.main.resourceURL!)
                    Task {
                        defer { busy = false }
                        do {
                            try await Task.detached { try deployment.stop() }.value
                            running = false
                            status = t("Server stopped. Start again to reconnect.","服务已停止。重新启动后即可连接。")
                        } catch { status = (error as? DeployError)?.localizedDescription ?? DeployError.launch.localizedDescription }
                    }
                }.buttonStyle(.link).font(.callout)
            }
        }.fixedSize(horizontal:false,vertical:true).controlSize(.large)
            .frame(width:420,alignment:.leading).padding(28).tint(accent)
            .background {
                ZStack(alignment:.topTrailing) {
                    LinearGradient(colors:[accent.opacity(0.13),.clear],startPoint:.topLeading,endPoint:.center)
                    Canvas { ctx,size in
                        for i in 0..<15 {
                            let r = Double(i)*11 + 22
                            let rect = CGRect(x:size.width-r+10,y:-r*0.68-20,width:r*2,height:r*1.36)
                            ctx.stroke(Path(ellipseIn:rect),with:.color(accent.opacity(0.15)),lineWidth:0.8)
                        }
                    }.allowsHitTesting(false)
                }.ignoresSafeArea()
            }
            .sheet(isPresented:$showTools) { ToolSettingsView() }
            .animation(reduceMotion ? nil : .smooth(duration:0.22), value:result != nil)
            .task {
                baseURL = UserDefaults.standard.string(forKey:"host.url") ?? provider.defaults.0
                modelName = UserDefaults.standard.string(forKey:"host.model") ?? provider.defaults.1
                running = await isRunning()
                if let activeHost { _ = await LocalBridge.shared.start(host:activeHost) }
            }
    }
    private var startButton: some View {
        Button(action:start) {
            Label(t("Start and pair","启动并配对"),systemImage:"qrcode")
                .font(.headline).frame(maxWidth:.infinity,minHeight:28)
        }.keyboardShortcut(.defaultAction)
    }
    private func isRunning() async -> Bool {
        let d = Deployment(resources:Bundle.main.resourceURL!)
        activeHost = await Task.detached { () -> String? in
            guard let host = try? d.checkHost(), (try? d.route(host)) == true else { return nil }
            return host
        }.value
        return activeHost != nil
    }
    func quickPair() {
        guard let activeHost, !busy else { return }
        busy = true
        status = t("Creating a one-time code…","正在生成一次性配对码…")
        Task { @MainActor in
            defer { busy = false }
            do {
                result = try await Deployment(resources:Bundle.main.resourceURL!).invite(host:activeHost)
                expiry = Date().addingTimeInterval(300)
                status = ""
            } catch { status = DeployError.launch.localizedDescription }
        }
    }
    func start() {
        let secret = password, key = apiKey, url = baseURL, id = modelName
        password = ""; apiKey = ""; busy = true
        status = t("Checking Docker and Tailscale…","正在检查 Docker 和 Tailscale…")
        Task { @MainActor in
            defer { busy = false }
            do {
                let host = Deployment(resources:Bundle.main.resourceURL!)
                result = try await host.start(password:secret,model:key,baseURL:url,modelName:id) { message in
                    Task { @MainActor in status = message }
                }
                UserDefaults.standard.set(url,forKey:"host.url")
                UserDefaults.standard.set(id,forKey:"host.model")
                activeHost = result?.0.components(separatedBy:":").first
                running = true
                expiry = Date().addingTimeInterval(300)
                status = ""
            } catch { status = (error as? DeployError)?.localizedDescription ?? DeployError.launch.localizedDescription }
        }
    }
    func makeCode(_ code: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(code.utf8)
        guard let image = filter.outputImage, let cg = CIContext().createCGImage(image,from:image.extent) else { return nil }
        return NSImage(cgImage:cg,size:.zero)
    }
}
