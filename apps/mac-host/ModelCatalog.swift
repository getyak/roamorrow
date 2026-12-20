import Foundation
import SwiftUI

struct CatalogModel: Decodable, Identifiable, Sendable {
    let id: String
    let created: Int64?
    private enum CodingKeys: CodingKey { case id, created }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy:CodingKeys.self)
        id = (try? fields.decode(String.self,forKey:.id)) ?? ""
        created = try? fields.decode(Int64.self,forKey:.created)
    }
}

final class ModelCatalog: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,
                    newRequest request:URLRequest,completionHandler:@escaping (URLRequest?)->Void) {
        completionHandler(nil)
    }
    enum Failure: Error { case key, unavailable }
    static func parse(_ data:Data) throws -> [CatalogModel] {
        struct Page: Decodable { let data: [CatalogModel] }
        let items = try JSONDecoder().decode(Page.self,from:data).data
        var seen = Set<String>()
        let sorted = items.sorted {
            if $0.created != $1.created { return ($0.created ?? Int64.min) > ($1.created ?? Int64.min) }
            return $0.id.localizedStandardCompare($1.id) == .orderedAscending
        }.filter { Endpoint.validModel($0.id) && seen.insert($0.id).inserted }
        guard !sorted.isEmpty else { throw Failure.unavailable }
        return sorted
    }
    static func fetch(base:String,key:String,config:URLSessionConfiguration = .ephemeral) async throws -> [CatalogModel] {
        let url = try Endpoint.validURL(base)
        guard let endpoint = URL(string:url + "/models"), !key.isEmpty, !key.contains(where:{$0.isWhitespace}) else { throw Failure.key }
        config.urlCache = nil
        config.httpShouldSetCookies = false
        let session = URLSession(configuration:config,delegate:ModelCatalog(),delegateQueue:nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url:endpoint,timeoutInterval:15)
        request.setValue("Bearer "+key,forHTTPHeaderField:"Authorization")
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        let (data,response) = try await session.data(for:request)
        guard let http = response as? HTTPURLResponse, http.url == endpoint else {throw Failure.unavailable}
        if [401,403].contains(http.statusCode) { throw Failure.key }
        guard http.statusCode == 200, data.count < 12*1024*1024 else { throw Failure.unavailable }
        return try parse(data)
    }
}

struct ModelPicker: View {
    @Binding var base: String
    @Binding var apiKey: String
    @Binding var selected: String
    @State private var items = [CatalogModel]()
    @State private var search = ""
    @State private var showing = false
    @State private var issue = ""
    @State private var loading = false
    @State private var job: Task<Void,Never>?
    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            HStack {
                Text(t("Model","模型")).foregroundStyle(.secondary).frame(width:72,alignment:.leading)
                TextField(t("Choose or enter model ID","选择或输入模型 ID"),text:$selected)
                if loading { ProgressView().controlSize(.small) }
                else {
                    Button(items.isEmpty ? t("Get models","获取模型") : t("Choose","选择")) {
                        if items.isEmpty { load() } else { showing = true }
                    }.buttonStyle(.link)
                }
            }
            .popover(isPresented:$showing,arrowEdge:.bottom) {
                VStack(spacing:10) {
                    HStack {
                        TextField(t("Search models","搜索模型"),text:$search).textFieldStyle(.roundedBorder)
                        Button { showing = false; load() } label:{ Image(systemName:"arrow.clockwise") }
                        .help(t("Refresh","刷新"))
                    }
                    Text(t("Newest first when dates are available. Check chat and tool support.","有日期的模型按新到旧排列，请确认支持对话和工具调用。"))
                        .font(.caption).foregroundStyle(.secondary)
                    List(items.filter { search.isEmpty || $0.id.localizedCaseInsensitiveContains(search) }) { model in
                        Button {
                            selected = model.id
                            showing = false
                        } label:{
                            HStack {
                                Text(model.id).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                if let created = model.created, created > 0 {
                                    Text(Date(timeIntervalSince1970:TimeInterval(created)),style:.date).font(.caption).foregroundStyle(.secondary)
                                }
                                if model.id == selected {Image(systemName:"checkmark")}
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).help(model.id)
                    }
                }.padding(14).frame(width:406,height:340)
            }
            if !issue.isEmpty { Text(issue).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true) }
        }.padding(12)
            .onChange(of:base) { reset() }
            .onChange(of:apiKey) { reset() }
            .onDisappear { job?.cancel() }
    }
    func reset() {
        job?.cancel(); loading = false; issue = ""; showing = false; items = []
    }
    func load() {
        reset()
        loading = true
        search = ""
        let address = base, token = apiKey
        job = Task { @MainActor in
            defer { if !Task.isCancelled { loading = false } }
            do {
                let value = try Endpoint.validURL(address)
                var credential = token
                if credential.isEmpty {
                    let stored = try Deployment(resources:Bundle.main.resourceURL!).credentials("")
                    guard stored["RM_MODEL_URL"] == value, let saved = stored["RM_MODEL_KEY"] else { throw ModelCatalog.Failure.key }
                    credential = saved
                }
                let models = try await ModelCatalog.fetch(base:value,key:credential)
                try Task.checkCancellation()
                items = models
                showing = true
            } catch {
                if Task.isCancelled {return}
                switch error {
                case ModelCatalog.Failure.key, DeployError.key: issue = t("Enter a valid API key with model list access.","请填写有权读取模型列表的 API Key。")
                case DeployError.endpoint: issue = t("Check the HTTPS Base URL.","请检查 HTTPS 基础地址。")
                default: issue = t("Couldn’t list models. Retry or enter a model ID.","无法获取列表，请重试或手动输入模型 ID。")
                }
            }
        }
    }
}
