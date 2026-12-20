import Foundation
import Network
import Darwin

// Narrow HTTP CONNECT listener. TLS terminates at this Mac's own private
// HTTPS service. Never resolve, connect to, or relay an arbitrary target.
final class LocalBridge: @unchecked Sendable {
    static let shared = LocalBridge()
    private let queue = DispatchQueue(label:"com.roamorrow.local")
    private var listener: NWListener?
    private var address: String?
    private var target: String?
    private var links: [UUID: LocalLink] = [:]

    static func localIPv4() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let head = list else { return nil }
        defer { freeifaddrs(head) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let item = cursor?.pointee {
            cursor = item.ifa_next
            guard String(cString:item.ifa_name).hasPrefix("en"),
                  let a = item.ifa_addr, a.pointee.sa_family == AF_INET else { continue }
            var buf = [CChar](repeating:0,count:Int(INET_ADDRSTRLEN))
            guard getnameinfo(a,socklen_t(a.pointee.sa_len),&buf,socklen_t(buf.count),nil,0,NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString:buf)
            if isPrivate(ip) { return ip }
        }
        return nil
    }

    static func isPrivate(_ ip:String) -> Bool {
        let p = ip.split(separator:".").compactMap { UInt8($0) }
        guard p.count == 4 else { return false }
        return p[0] == 10 || p[0] == 192 && p[1] == 168 || p[0] == 172 && (16...31).contains(p[1])
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            address = nil
            for link in Array(links.values) { link.close() }
        }
    }

    func start(host: String) async -> String? {
        guard let ip = Self.localIPv4(), host.hasSuffix(".ts.net") else { return nil }
        return await withCheckedContinuation { pending in
            queue.async { [self] in
                if listener != nil, address == ip, target == host { pending.resume(returning:ip); return }
                listener?.cancel()
                address = nil
                let params = NWParameters.tcp
                params.requiredLocalEndpoint = .hostPort(host:NWEndpoint.Host(ip),port:19488)
                params.allowLocalEndpointReuse = true
                guard let socket = try? NWListener(using:params) else { pending.resume(returning:nil); return }
                listener = socket
                target = host
                var waiting = true
                socket.stateUpdateHandler = { [weak self,weak socket] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.address = ip
                        if waiting { waiting = false; pending.resume(returning:ip) }
                    case .failed, .cancelled, .waiting:
                        if self.listener === socket { self.address = nil; self.listener = nil }
                        socket?.cancel()
                        if waiting { waiting = false; pending.resume(returning:nil) }
                    default: break
                    }
                }
                socket.newConnectionHandler = { [weak self] incoming in
                    guard let self, self.links.count < 64,
                          case let .hostPort(.ipv4(peer),_) = incoming.endpoint,
                          Self.isPrivate(peer.debugDescription) else { incoming.cancel(); return }
                    let id = UUID()
                    let link = LocalLink(incoming,host:host,queue:self.queue) { [weak self] in self?.links[id] = nil }
                    self.links[id] = link
                    link.start()
                }
                socket.start(queue:queue)
            }
        }
    }
}

private final class LocalLink: @unchecked Sendable {
    let client: NWConnection
    let remote: NWConnection
    let host: String
    let queue: DispatchQueue
    let finished: () -> Void
    var established = false
    var closed = false
    init(_ client:NWConnection,host:String,queue:DispatchQueue,finished:@escaping ()->Void) {
        self.client = client
        self.host = host
        self.queue = queue
        self.finished = finished
        remote = NWConnection(host:NWEndpoint.Host(host),port:19487,using:.tcp)
    }
    func close() {
        guard !closed else { return }
        closed = true
        client.cancel()
        remote.cancel()
        finished()
    }
    func start() {
        client.start(queue:queue)
        queue.asyncAfter(deadline:.now()+10) { [weak self] in if self?.established == false { self?.close() } }
        header(Data())
    }
    private func header(_ partial:Data) {
        client.receive(minimumIncompleteLength:1,maximumLength:8192) { [weak self] next,_,end,error in
            guard let self else { return }
            guard let next, !end, error == nil, partial.count+next.count <= 8192 else { close();return }
            let bytes = partial+next
            guard let marker = bytes.range(of:Data("\r\n\r\n".utf8)) else { header(bytes);return }
            let line = String(decoding:bytes.prefix(while:{$0 != 13}),as:UTF8.self)
            guard marker.upperBound == bytes.count,
                  line == "CONNECT "+host+":19487 HTTP/1.1" || line == "CONNECT "+host+":19487 HTTP/1.0" else { close(); return }
            remote.stateUpdateHandler = { [weak self] state in
                guard let self else {return}
                switch state {
                case .ready:
                    guard !self.established else { return }
                    self.established = true
                    self.client.send(content:Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8),completion:.contentProcessed { [weak self] error in
                        guard let self else { return }
                        guard error == nil else {self.close();return}
                        self.forward(self.client,self.remote)
                        self.forward(self.remote,self.client)
                    })
                case .failed,.cancelled: self.close()
                default: break
                }
            }
            remote.start(queue:queue)
        }
    }
    private func forward(_ source:NWConnection,_ destination:NWConnection) {
        source.receive(minimumIncompleteLength:1,maximumLength:65536) { [weak self] data,_,end,error in
            guard let self else {return}
            guard let data,error == nil else {self.close();return}
            destination.send(content:data,completion:.contentProcessed { [weak self] err in
                if err != nil || end { self?.close() } else { self?.forward(source,destination) }
            })
        }
    }
}
