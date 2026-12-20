import Foundation

@main enum ProtocolChecks {
    static func main() async throws {
        let data = Data(#"{"data":[{"id":"old","created":1},{"id":"org/new:fast","created":30},{"id":"undated"},{"id":"old"},{"id":"bad id"}]}"#.utf8)
        let list = try ModelCatalog.parse(data)
        precondition(list.map(\.id) == ["org/new:fast","old","undated"])
        for bad in ["http://example.test", "https://user@example.test", "https://example.test?apikey=x", "https://example.test/v1/chat/completions"] {
            precondition((try? Endpoint.validURL(bad)) == nil)
        }
        let custom = try Endpoint("https://example.test/api/v1/",list[0].id)
        precondition(custom.url == "https://example.test/api/v1")
        // A field added to Host but missing from Compose would be silently ignored.
        let compose = try String(contentsOfFile:"compose.yaml",encoding:.utf8)
        let split = compose.components(separatedBy:"\n  api:\n")
        precondition(split.count == 2 && !split[0].contains("RM_TOOL_"))
        let keys = ToolGroup.allowed.union(["HARNESS_GOOGLE_ROUTES_ACCOUNT","HARNESS_DOUBAO_ACCOUNT"])
        for key in keys {
            precondition(split[1].contains("\(key): \"${RM_TOOL_\(key):-}\""),"Missing API field " + key)
        }
        precondition(split[1].components(separatedBy:"RM_TOOL_").count == keys.count+1)
        let owner = UUID().uuidString.lowercased()
        let empty = ToolSettings()
        for changes in [
            ["HARNESS_DAILY_BRIEF_OVERPASS_URL":"http://example.test"],
            ["HARNESS_DAILY_BRIEF_OVERPASS_URL":"https://example.test?key=bad"],
            ["HARNESS_DAILY_BRIEF_OVERPASS_FALLBACK_URL":"https://example.test"],
            ["DOUBAO_ASR_ACCESS_TOKEN":"fixture"],
            ["HARNESS_GOOGLE_ROUTES_ACCOUNT":owner],
            ["RM_MODEL_KEY":"bad"], ["TIKHUB_API_KEY":"bad\narg"]
        ] {
            precondition((try? empty.changing(changes,removing:[],for:owner)) == nil)
        }
        let region = ["HARNESS_DAILY_BRIEF_OVERPASS_URL":"https://main.example.test",
                      "HARNESS_COMPANION_OVERPASS_REGION_URL":"https://east.example.test",
                      "HARNESS_COMPANION_OVERPASS_BOUNDS":"67,0,146,49"]
        let regional = try empty.changing(region,removing:[],for:owner)
        for bad in ["146,49,67,0","0,0,NaN,45","67,0,146","-182,0,146,49"] {
            precondition((try? regional.changing(["HARNESS_COMPANION_OVERPASS_BOUNDS":bad],removing:[],for:owner)) == nil)
        }
        precondition((try? regional.changing([:],removing:[.nearby],for:owner)) == nil)
        let configured = try empty.changing(["GOOGLE_ROUTES_API_KEY":"fixture","DOUBAO_ASR_ACCESS_TOKEN":"fixture",
            "DOUBAO_ASR_APP_ID":"id","TAVILY_API_KEY":"preserved"],removing:[],for:owner)
        precondition(configured.environment["RM_TOOL_HARNESS_GOOGLE_ROUTES_ACCOUNT"] == owner)
        precondition(configured.environment["RM_TOOL_HARNESS_DOUBAO_ACCOUNT"] == owner)
        precondition((try? configured.changing([:],removing:[],for:UUID().uuidString.lowercased())) == nil)
        let cleared = try configured.changing(["TAVILY_API_KEY":""],removing:[.voice,.routes],for:owner)
        precondition(cleared.environment == ["RM_TOOL_TAVILY_API_KEY":"preserved"])
        print("Tool validation, scope, removal and retention passed")
        let ticket = String(repeating:"a",count:43)
        let text = "roamorrow://pair#fixture.ts.net:19487|" + ticket
        precondition(PrivateConnection(qr:text+"|192.168.10.9")?.lan == "192.168.10.9")
        for bad in ["127.0.0.1","169.254.1.1","8.8.8.8","10.1.1.1:8000","::1"] {
            precondition(PrivateConnection(qr:text+"|"+bad) == nil)
        }
        precondition(PrivateConnection(qr:text)?.ticket == ticket)
        print("Model catalog ordering, custom address and QR validation passed")
    }
}
