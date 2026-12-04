import Foundation

public struct SubscriptionMeta: Hashable, Sendable {
    public var title: String?
    public var updateIntervalHours: Int?
    public var usage: Usage?
    public var supportURL: URL?
    public var webPageURL: URL?
    public var announce: String?

    public init() {}
}

public struct SkippedEntry: Hashable, Sendable {
    public var line: String
    public var reason: String
}

public struct SubscriptionResult: Sendable {
    public var servers: [ParsedServer]
    public var skipped: [SkippedEntry]
    public var meta: SubscriptionMeta
    /// `happ://routing/...` lines found in the body; read later by the routing importer.
    public var routingLines: [String]
    /// What came of asking for the provider's own groups; nil when the answer
    /// itself could have held them.
    public var groupsNote: String? = nil
}

public enum SubscriptionError: Error, LocalizedError, Equatable {
    case http(Int)
    case empty
    case noServers(String)
    case nothingSupported(String)
    case deviceLimit
    case deviceIDRefused

    public var errorDescription: String? {
        switch self {
        case .http(let code): return "Сервер подписки ответил \(code)"
        case .empty: return "Подписка без серверов: пустой ответ"
        case .noServers(let what): return "Подписка без серверов: \(what)"
        case .nothingSupported(let reason): return "В подписке нет поддерживаемых серверов (\(reason))"
        case .deviceLimit: return "Достигнут лимит устройств подписки: отвяжите старое устройство у провайдера"
        case .deviceIDRefused: return "Провайдер не принял ID устройства и не выдал серверы"
        }
    }
}

public enum SubscriptionParser {
    public static func parse(body: Data, headers: [String: String]) throws -> SubscriptionResult {
        // Device-limit panels answer 200 with a placeholder server and say why
        // in these headers (docs.rw/docs/features/hwid-device-limit).
        let flag = { (name: String) in
            headers.contains { $0.key.lowercased() == name && $0.value.lowercased() == "true" }
        }
        if flag("x-hwid-max-devices-reached") { throw SubscriptionError.deviceLimit }
        if flag("x-hwid-not-supported") { throw SubscriptionError.deviceIDRefused }
        var result = parseBody(body)
        result.meta = parseHeaders(headers)
        if result.servers.isEmpty {
            if let first = result.skipped.first { throw SubscriptionError.nothingSupported(first.reason) }
            throw noServers(in: body)
        }
        return result
    }

    /// What came instead of servers, told by its shape: a body can hold a token,
    /// so only a short line of plain words is quoted.
    static func noServers(in body: Data) -> SubscriptionError {
        guard let decoded = String(data: body, encoding: .utf8) else { return .noServers("пришли двоичные данные") }
        let text = unwrapped(decoded)
        if text.isEmpty { return .empty }
        if text.hasPrefix("<") { return .noServers("пришла веб-страница") }
        if isJSON(text) { return .noServers("пришли настройки без прокси") }
        if let range = text.range(of: "(?m)^[A-Za-z][A-Za-z0-9+.-]*://", options: .regularExpression) {
            return .noServers("пришли ссылки \(text[range])")
        }
        if text.count <= 120, text.contains(" "), !text.contains(where: \.isNewline) {
            return .noServers("сервер ответил «\(text)»")
        }
        return .noServers("пришёл текст, \(body.count) байт")
    }

    static func isJSON(_ text: String) -> Bool { text.hasPrefix("{") || text.hasPrefix("[") }

    /// The body without what panels put around it: `#profile-title: ...` lines
    /// above JSON, or base64 around all of it.
    static func unwrapped(_ body: String) -> String {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let uncommented = withoutLeadingComments(text)
        if isJSON(uncommented) { return uncommented }
        if !text.contains("://"), let decoded = Base64.decodeString(text) {
            let inner = unwrapped(decoded)
            if inner.contains("://") || isJSON(inner) { return inner }
        }
        return text
    }

    static func withoutLeadingComments(_ text: String) -> String {
        var rest = Substring(text)
        while rest.hasPrefix("#") || rest.hasPrefix("//") {
            guard let end = rest.firstIndex(where: \.isNewline) else { return "" }
            rest = rest[end...].drop(while: \.isWhitespace)
        }
        return String(rest)
    }

    public static func parseBody(_ body: Data) -> SubscriptionResult {
        var result = SubscriptionResult(servers: [], skipped: [], meta: SubscriptionMeta(), routingLines: [])
        guard let decoded = String(data: body, encoding: .utf8) else { return result }
        let text = unwrapped(decoded)
        if text.isEmpty { return result }

        if isJSON(text) {
            parseJSON(text, into: &result)
            return result
        }
        var unknown: [SkippedEntry] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("//") { continue }
            if line.lowercased().hasPrefix("happ://routing/") {
                result.routingLines.append(line)
                continue
            }
            if ShareLink.scheme(of: line) == nil {
                // Some panels put a base64 block per line.
                if let decoded = Base64.decodeString(line), decoded.contains("://") {
                    let inner = parseBody(Data(decoded.utf8))
                    result.servers += inner.servers
                    result.skipped += inner.skipped
                    result.routingLines += inner.routingLines
                } else if let scheme = serverScheme(of: line) {
                    unknown.append(SkippedEntry(line: line, reason: ShareLinkError.unsupportedScheme(scheme).localizedDescription))
                }
                continue
            }
            do {
                result.servers.append(try ShareLink.parse(line))
            } catch {
                result.skipped.append(SkippedEntry(line: line, reason: error.localizedDescription))
            }
        }
        // On their own they are no server list: `noServers` says what came.
        if !result.servers.isEmpty || !result.skipped.isEmpty { result.skipped += unknown }
        return result
    }

    /// The scheme of a link to a server of a kind the app does not know, so
    /// that it is counted as skipped. Web links, and those of other apps'
    /// routing and settings, are not servers.
    static func serverScheme(of line: String) -> String? {
        guard let range = line.range(of: "^[A-Za-z][A-Za-z0-9+.-]*(?=://)", options: .regularExpression) else { return nil }
        let scheme = line[range].lowercased()
        return notServers.contains(scheme) ? nil : scheme
    }

    private static let notServers: Set<String> = ["http", "https", "happ", "incy", "tg", "mailto", "litetunnel"]

    /// sing-box outbounds that are not servers.
    private static let notProxies: Set<String> = ["direct", "block", "dns", "selector", "urltest"]

    /// sing-box JSON: proxy outbounds taken as they are. Xray JSON (an array of
    /// configs, one per server, or one config): converted by XrayConfig.
    static func parseJSON(_ text: String, into result: inout SubscriptionResult) {
        let unknown = SkippedEntry(line: String(text.prefix(80)), reason: "Неизвестный формат JSON")
        guard let json = try? JSONValue.parse(Data(text.utf8)) else {
            result.skipped.append(unknown)
            return
        }
        let configs = json.arrayValue ?? [json]
        if !configs.contains(where: { $0["outbounds"]?.arrayValue != nil }) { result.skipped.append(unknown) }
        for config in configs {
            let outbounds = config["outbounds"]?.arrayValue ?? []
            if outbounds.contains(where: { $0["protocol"] != nil }) {
                XrayConfig.parse(config, into: &result)
            } else {
                parseSingBox(outbounds, into: &result)
            }
        }
    }

    static func parseSingBox(_ outbounds: [JSONValue], into result: inout SubscriptionResult) {
        for outbound in outbounds {
            if let type = outbound["type"]?.stringValue, ProxyProtocol(rawValue: type) == nil, !notProxies.contains(type) {
                result.skipped.append(SkippedEntry(line: outbound["tag"]?.stringValue ?? type,
                                                   reason: ShareLinkError.unsupportedScheme(type).localizedDescription))
                continue
            }
            guard let type = outbound["type"]?.stringValue,
                  let proto = ProxyProtocol(rawValue: type),
                  let host = outbound["server"]?.stringValue,
                  let port = outbound["server_port"]?.intValue ?? outbound["server_ports"]?.arrayValue?.first?.stringValue
                      .flatMap({ Int($0.split(separator: ":")[0]) })
            else { continue }
            var stripped = outbound
            stripped["tag"] = nil
            stripped["detour"] = nil
            let name = outbound["tag"]?.stringValue ?? "\(host):\(port)"
            result.servers.append(ParsedServer(name: name, proto: proto, host: host, port: port, outbound: stripped, shareLink: nil))
        }
    }

    public static func parseHeaders(_ headers: [String: String]) -> SubscriptionMeta {
        var lower: [String: String] = [:]
        for (key, value) in headers { lower[key.lowercased()] = value }
        var meta = SubscriptionMeta()
        meta.title = lower["profile-title"].map(decodeHeaderText)
        meta.updateIntervalHours = lower["profile-update-interval"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            .map { max(1, $0) }
        meta.usage = lower["subscription-userinfo"].flatMap(parseUserInfo)
        meta.supportURL = lower["support-url"].flatMap { URL(string: $0.trimmingCharacters(in: .whitespaces)) }
        meta.webPageURL = lower["profile-web-page-url"].flatMap { URL(string: $0.trimmingCharacters(in: .whitespaces)) }
        meta.announce = lower["announce"].map(decodeHeaderText).flatMap { $0.isEmpty ? nil : $0 }
        return meta
    }

    /// `upload=1; download=2; total=3; expire=1700000000`
    static func parseUserInfo(_ value: String) -> Usage? {
        var fields: [String: Int64] = [:]
        for part in value.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let key = kv[0].trimmingCharacters(in: .whitespaces).lowercased()
            let number = kv[1].trimmingCharacters(in: .whitespaces)
            fields[key] = Int64(number) ?? Double(number).map { Int64($0) }
        }
        guard !fields.isEmpty else { return nil }
        let expire = fields["expire"].flatMap { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil }
        return Usage(upload: fields["upload"] ?? 0, download: fields["download"] ?? 0, total: fields["total"] ?? 0, expire: expire)
    }

    /// Header text is plain, percent-encoded, or `base64:...`.
    static func decodeHeaderText(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if trimmed.lowercased().hasPrefix("base64:") {
            return Base64.decodeString(String(trimmed.dropFirst(7)))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? trimmed
        }
        return trimmed.removingPercentEncoding ?? trimmed
    }
}

public struct SubscriptionClient: Sendable {
    public static let defaultUserAgent = "LiteTunnel/0.1"
    public var timeout: TimeInterval = 15

    public init() {}

    public func fetch(_ subscription: Subscription) async throws -> SubscriptionResult {
        let result = try await Self.withJSONFallback(subscription.url) { try await load(subscription, from: $0) }
        return await Self.withProviderGroups(result, url: subscription.url) { url in
            try await load(subscription, from: url, timeout: Self.groupsTimeout)
        }
    }

    /// For an answer worth having only when it comes quickly.
    private static let groupsTimeout: TimeInterval = 6

    /// Panels choose the format by the app's name and give one they do not
    /// know a list of links, which cannot hold the provider's groups (Xray
    /// balancers). The same servers with the groups are at an address any app
    /// may ask: `<address>/json` in Remnawave, `<address>/v2ray-json` in
    /// Marzban. Its answer is used when it has groups and no fewer servers.
    static func withProviderGroups(_ plain: SubscriptionResult, url: URL,
                                   load: (URL) async throws -> SubscriptionResult) async -> SubscriptionResult {
        guard plain.servers.contains(where: { $0.shareLink != nil }),
              !plain.servers.contains(where: { ServerGroup.members(of: $0.outbound) != nil })
        else { return plain }
        var result = plain
        var refusal = "панель не отдаёт формат Xray JSON"
        for format in ["json", "v2ray-json"] {
            guard let address = formatURL(url, format) else { break }
            let json: SubscriptionResult
            do {
                json = try await load(address)
            } catch SubscriptionError.http(let code) {
                refusal = "панель не отдаёт формат Xray JSON (ответ \(code))"
                continue
            } catch let error as SubscriptionError {
                refusal = error.localizedDescription
                continue
            } catch {
                // No connection or no answer in time: the second would be the same.
                refusal = "адрес Xray JSON не ответил"
                break
            }
            let groups = json.servers.filter { ServerGroup.members(of: $0.outbound) != nil }
            guard !groups.isEmpty else {
                refusal = "в формате Xray JSON их нет"
                continue
            }
            guard json.servers.count - groups.count >= plain.servers.count else {
                // Fewer servers of their own: only the groups are new.
                result.servers = groups + plain.servers
                return result
            }
            result.servers = json.servers
            result.skipped = json.skipped
            return result
        }
        result.groupsNote = refusal
        return result
    }

    /// Some Remnawave panels answer blank on the plain address and serve the
    /// servers at `<address>/json` (docs.rs/crate/remnawave). A panel without that
    /// format answers with an HTTP error: then the blank answer is the news.
    static func withJSONFallback<T>(_ url: URL, load: (URL) async throws -> T) async throws -> T {
        do {
            return try await load(url)
        } catch SubscriptionError.empty {
            guard let json = jsonFormatURL(url) else { throw SubscriptionError.empty }
            do {
                return try await load(json)
            } catch SubscriptionError.http {
                throw SubscriptionError.empty
            }
        }
    }

    /// Nil when the address already asks for JSON or has no path to add it to.
    static func jsonFormatURL(_ url: URL) -> URL? { formatURL(url, "json") }

    static func formatURL(_ url: URL, _ format: String) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        guard !path.isEmpty, !path.hasSuffix("/json"), !path.hasSuffix("/v2ray-json") else { return nil }
        parts.percentEncodedPath = path + "/" + format
        return parts.url
    }

    private func load(_ subscription: Subscription, from url: URL, timeout: TimeInterval? = nil) async throws -> SubscriptionResult {
        let timeout = timeout ?? self.timeout
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout * 2
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.setValue(subscription.userAgent ?? Self.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        for (name, value) in DeviceInfo.headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await session.data(for: request)
        var headers: [String: String] = [:]
        if let http = response as? HTTPURLResponse {
            guard (200..<300).contains(http.statusCode) else { throw SubscriptionError.http(http.statusCode) }
            for (key, value) in http.allHeaderFields {
                if let key = key as? String, let value = value as? String { headers[key] = value }
            }
        }
        return try SubscriptionParser.parse(body: data, headers: headers)
    }
}
