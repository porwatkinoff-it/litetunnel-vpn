import XCTest
@testable import LiteKit

final class SubscriptionTests: XCTestCase {
    static let lines = [
        "vless://id-1@nl.example.com:443?security=reality&pbk=key&sni=www.microsoft.com&flow=xtls-rprx-vision#NL",
        "hysteria2://pw@de.example.com:443?sni=de.example.com#DE",
        "ssr://c3NyLmV4YW1wbGUuY29tOjQ0Mw#FI ssr",
        "happ://routing/add/eyJOYW1lIjoiUlUifQ==",
        "# comment",
    ]

    func testBase64BodyWithHeaders() throws {
        let body = Data(Self.lines.joined(separator: "\n").utf8).base64EncodedData()
        let headers = [
            "Profile-Title": "base64:" + Data("Мой VPN".utf8).base64EncodedString(),
            "Profile-Update-Interval": "12",
            "Subscription-Userinfo": "upload=100; download=900; total=10000; expire=1893456000",
            "Support-Url": "https://t.me/support",
            "Announce": "%D0%9F%D1%80%D0%B8%D0%B2%D0%B5%D1%82",
        ]
        let result = try SubscriptionParser.parse(body: body, headers: headers)
        XCTAssertEqual(result.servers.map(\.name), ["NL", "DE"])
        XCTAssertEqual(result.skipped.count, 1)
        XCTAssertTrue(result.skipped[0].reason.contains("ssr"))
        XCTAssertEqual(result.routingLines.count, 1)
        XCTAssertEqual(result.meta.title, "Мой VPN")
        XCTAssertEqual(result.meta.updateIntervalHours, 12)
        XCTAssertEqual(result.meta.usage?.used, 1000)
        XCTAssertEqual(result.meta.usage?.fraction, 0.1)
        XCTAssertEqual(result.meta.usage?.expire, Date(timeIntervalSince1970: 1893456000))
        XCTAssertEqual(result.meta.supportURL?.absoluteString, "https://t.me/support")
        XCTAssertEqual(result.meta.announce, "Привет")
    }

    func testPlainBodyAndURLSafeBase64() throws {
        let plain = try SubscriptionParser.parse(body: Data(Self.lines.joined(separator: "\r\n").utf8), headers: [:])
        XCTAssertEqual(plain.servers.count, 2)
        let urlSafe = Data(Self.lines[1].utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        XCTAssertEqual(try SubscriptionParser.parse(body: Data(urlSafe.utf8), headers: [:]).servers.first?.proto, .hysteria2)
    }

    func testSingBoxJSONBody() throws {
        let json = #"""
        {"outbounds":[
          {"type":"hysteria2","tag":"JP","server":"jp.example.com","server_port":443,"password":"x","detour":"other"},
          {"type":"direct","tag":"direct"},
          {"type":"selector","tag":"auto","outbounds":["JP"]}
        ]}
        """#
        let result = try SubscriptionParser.parse(body: Data(json.utf8), headers: [:])
        XCTAssertEqual(result.servers.count, 1)
        XCTAssertEqual(result.servers[0].name, "JP")
        XCTAssertNil(result.servers[0].outbound["tag"])
        XCTAssertNil(result.servers[0].outbound["detour"])
    }

    func testXrayJSONBody() throws {
        // As Remnawave serves it to Happ: one full Xray config per server.
        let json = #"""
        [
          {"remarks":"🇳🇱 NL","dns":{},"routing":{},"inbounds":[{"protocol":"socks","port":10808}],"outbounds":[
            {"tag":"proxy","protocol":"vless","settings":{"vnext":[{"address":"nl.example.com","port":443,
              "users":[{"id":"id-1","encryption":"none","flow":"xtls-rprx-vision"}]}]},
             "streamSettings":{"network":"tcp","security":"reality","realitySettings":{"serverName":"www.microsoft.com",
              "fingerprint":"chrome","publicKey":"key","shortId":"ab","spiderX":""}}},
            {"tag":"direct","protocol":"freedom"},{"tag":"block","protocol":"blackhole"}]},
          {"remarks":"DE ws","outbounds":[
            {"tag":"proxy","protocol":"vless","settings":{"address":"de.example.com","port":8443,"id":"id-2","encryption":"none"},
             "streamSettings":{"network":"ws","security":"tls","tlsSettings":{"serverName":"cdn.example.com","alpn":["h2","http/1.1"],
              "allowInsecure":true},"wsSettings":{"path":"/ws?ed=2048","headers":{"Host":"cdn.example.com"}}}}]},
          {"remarks":"FI","outbounds":[
            {"tag":"proxy","protocol":"trojan","settings":{"servers":[{"address":"fi.example.com","port":443,"password":"pw"}]},
             "streamSettings":{"network":"grpc","security":"tls","grpcSettings":{"serviceName":"svc"}}},
            {"tag":"proxy-2","protocol":"shadowsocks","settings":{"servers":[{"address":"1.2.3.4","port":8388,
              "method":"2022-BLAKE3-AES-128-GCM","password":"AAAAAAAAAAAAAAAAAAAAAA=="}]}}]},
          {"remarks":"JP hy2","outbounds":[
            {"tag":"proxy","protocol":"hysteria","settings":{"version":2,"address":"jp.example.com","port":443},
             "streamSettings":{"network":"hysteria","security":"tls","tlsSettings":{"serverName":"jp.example.com","alpn":["h3"],
              "fingerprint":"chrome"},"hysteriaSettings":{"version":2,"auth":"secret"}}}]},
          {"remarks":"US xhttp","outbounds":[
            {"tag":"proxy","protocol":"vless","settings":{"vnext":[{"address":"us.example.com","port":443,"users":[{"id":"id-3"}]}]},
             "streamSettings":{"network":"xhttp","security":"reality","realitySettings":{"publicKey":"key"}}}]},
          {"remarks":"KR hy1","outbounds":[
            {"tag":"proxy","protocol":"hysteria","settings":{"version":1,"address":"kr.example.com","port":443}}]}
        ]
        """#
        let result = try SubscriptionParser.parse(body: Data(json.utf8), headers: [:])
        XCTAssertEqual(result.servers.map(\.name), ["🇳🇱 NL", "DE ws", "FI · proxy", "FI · proxy-2", "JP hy2", "US xhttp"])
        XCTAssertEqual(result.servers.map(\.proto), [.vless, .vless, .trojan, .shadowsocks, .hysteria2, .vless])
        XCTAssertEqual(result.skipped.map(\.line), ["KR hy1"])
        XCTAssertTrue(result.skipped[0].reason.contains("Hysteria 1"))

        // sing-box has no XHTTP: the outbound runs through Xray as the config wrote it.
        let us = result.servers[5]
        XCTAssertEqual(us.outbound["type"], "xray")
        XCTAssertEqual(us.outbound["outbound"]?["streamSettings"]?["network"], "xhttp")
        XCTAssertNil(us.outbound["outbound"]?["tag"])
        XCTAssertEqual(us.host, "us.example.com")
        XCTAssertEqual(us.port, 443)
        XCTAssertEqual(Server(subscriptionID: nil, parsed: us).subtitle, "VLESS · Reality · XHTTP · Xray")

        let nl = result.servers[0].outbound
        XCTAssertEqual(nl["uuid"], "id-1")
        XCTAssertEqual(nl["flow"], "xtls-rprx-vision")
        XCTAssertEqual(nl["tls"]?["server_name"], "www.microsoft.com")
        XCTAssertEqual(nl["tls"]?["reality"]?["public_key"], "key")
        XCTAssertEqual(nl["tls"]?["reality"]?["short_id"], "ab")
        XCTAssertNil(nl["transport"])

        let de = result.servers[1].outbound
        XCTAssertEqual(de["server_port"], 8443)
        XCTAssertEqual(de["tls"]?["insecure"], true)
        XCTAssertEqual(de["tls"]?["alpn"], .strings(["h2", "http/1.1"]))
        XCTAssertEqual(de["transport"]?["path"], "/ws")
        XCTAssertEqual(de["transport"]?["max_early_data"], 2048)
        XCTAssertEqual(de["transport"]?["headers"]?["Host"], "cdn.example.com")

        XCTAssertEqual(result.servers[2].outbound["transport"]?["service_name"], "svc")
        XCTAssertEqual(result.servers[2].outbound["tls"]?["server_name"], "fi.example.com")
        XCTAssertEqual(result.servers[3].outbound["method"], "2022-blake3-aes-128-gcm")

        let jp = result.servers[4].outbound
        XCTAssertEqual(jp["password"], "secret")
        XCTAssertEqual(jp["tls"]?["alpn"], .strings(["h3"]))
        XCTAssertNil(jp["tls"]?["utls"])
    }

    func testXrayJSONSingleConfig() throws {
        let json = #"""
        {"outbounds":[{"tag":"proxy","protocol":"vmess","settings":{"vnext":[{"address":"vm.example.com","port":443,
          "users":[{"id":"id","alterId":0,"security":"auto"}]}]},"streamSettings":{"network":"tcp"}},
          {"protocol":"freedom","tag":"direct"}]}
        """#
        let result = try SubscriptionParser.parse(body: Data(json.utf8), headers: [:])
        XCTAssertEqual(result.servers.map(\.name), ["proxy"])
        XCTAssertEqual(result.servers[0].outbound["uuid"], "id")
        XCTAssertNil(result.servers[0].outbound["tls"])
        XCTAssertThrowsError(try SubscriptionParser.parse(body: Data(#"{"foo":1}"#.utf8), headers: [:])) { error in
            XCTAssertEqual(error as? SubscriptionError, .nothingSupported("Неизвестный формат JSON"))
        }
    }

    func testXrayJSONFinalmaskStaysXray() throws {
        // sing-box has Hysteria 2, but not finalmask: the outbound stays Xray's.
        let json = #"""
        {"remarks":"HY fm","outbounds":[{"tag":"proxy","protocol":"hysteria","settings":{"version":2,"address":"hy.example.com","port":443},
          "streamSettings":{"network":"hysteria","security":"tls","tlsSettings":{"serverName":"hy.example.com","alpn":["h3"]},
            "hysteriaSettings":{"version":2,"auth":"pw"},
            "finalmask":{"udp":[{"type":"salamander","settings":{"password":"mask"}}]}}}]}
        """#
        let result = try SubscriptionParser.parse(body: Data(json.utf8), headers: [:])
        XCTAssertEqual(result.servers.map(\.name), ["HY fm"])
        let server = result.servers[0]
        XCTAssertEqual(server.proto, .hysteria2)
        XCTAssertEqual(server.host, "hy.example.com")
        XCTAssertEqual(server.outbound["type"], "xray")
        XCTAssertEqual(server.outbound["outbound"]?["streamSettings"]?["finalmask"]?["udp"]?[0]?["type"], "salamander")
        XCTAssertEqual(Server(subscriptionID: nil, parsed: server).detail, "TLS · finalmask · Xray")
    }

    func testAutoRowTakesXrayServers() throws {
        var state = AppState()
        let xray = try ShareLink.parse("vless://id@x.example.com:443?security=reality&pbk=k&type=xhttp#x")
        _ = subscription(&state, try parsed("a") + [xray])
        XCTAssertEqual(state.servers.map(\.name), ["Авто-выбор", "a", "x"])
        let members = state.servers[0].members
        XCTAssertEqual(members.map(\.name), ["a", "x"])
        XCTAssertEqual(members[1].host, "x.example.com")
        XCTAssertEqual(members[1].proto, .vless)
        XCTAssertEqual(members[1].detail, "Reality · XHTTP · Xray")

        let config = ConfigBuilder.build(server: state.servers[0], settings: AppSettings(), ruleSetDirectory: nil)
        let outbounds = config["outbounds"]?.arrayValue ?? []
        XCTAssertEqual(outbounds.compactMap { $0["tag"]?.stringValue }, ["proxy", "proxy-1", "proxy-2", "direct"])
        XCTAssertEqual(outbounds[2]["type"], "xray")
        // The inner Xray outbound carries no tag of its own; sing-box tags the wrapper.
        XCTAssertNil(outbounds[2]["outbound"]?["tag"])
    }

    func testXrayJSONBalancer() throws {
        let reality = #""security":"reality","realitySettings":{"serverName":"sni.example.com","publicKey":"pbk","shortId":"ab","fingerprint":"chrome"}"#
        let json = #"""
        [{"remarks":"Авто-выбор","outbounds":[
          {"tag":"proxy-1","protocol":"vless","settings":{"vnext":[{"address":"a.example.com","port":443,"users":[{"id":"id","encryption":"none"}]}]},
           "streamSettings":{"network":"grpc","grpcSettings":{"serviceName":"g"},\#(reality)}},
          {"tag":"proxy-2","protocol":"vless","settings":{"vnext":[{"address":"b.example.com","port":443,"users":[{"id":"id","flow":"xtls-rprx-vision","encryption":"none"}]}]},
           "streamSettings":{"network":"tcp",\#(reality)}},
          {"tag":"proxy-3","protocol":"vless","settings":{"vnext":[{"address":"c.example.com","port":443,"users":[{"id":"id","encryption":"none"}]}]},
           "streamSettings":{"network":"xhttp",\#(reality)}},
          {"protocol":"freedom","tag":"direct"}],
          "routing":{"balancers":[{"tag":"auto","selector":["proxy"]}]}}]
        """#
        let result = try SubscriptionParser.parse(body: Data(json.utf8), headers: [:])
        XCTAssertEqual(result.servers.map(\.name), ["Авто-выбор"])
        XCTAssertEqual(result.skipped, [])

        let server = Server(subscriptionID: nil, parsed: result.servers[0])
        XCTAssertEqual(server.members.map(\.host), ["a.example.com", "b.example.com", "c.example.com"])
        XCTAssertEqual(server.detail, "Самый быстрый из 3")
        XCTAssertEqual(server.subtitle, "Самый быстрый из 3")

        let config = ConfigBuilder.build(server: server, settings: AppSettings(), ruleSetDirectory: nil)
        let outbounds = config["outbounds"]?.arrayValue ?? []
        XCTAssertEqual(outbounds.compactMap { $0["tag"]?.stringValue }, ["proxy", "proxy-1", "proxy-2", "proxy-3", "direct"])
        XCTAssertEqual(outbounds[0]["type"], "urltest")
        XCTAssertEqual(outbounds[0]["outbounds"], .strings(["proxy-1", "proxy-2", "proxy-3"]))
        XCTAssertEqual(outbounds[2]["flow"], "xtls-rprx-vision")
        XCTAssertEqual(outbounds[3]["type"], "xray")
    }

    func testEmptyAndUnsupportedBodies() {
        XCTAssertThrowsError(try SubscriptionParser.parse(body: Data(), headers: [:])) { error in
            XCTAssertEqual(error as? SubscriptionError, .empty)
        }
        XCTAssertThrowsError(try SubscriptionParser.parse(body: Data("wireguard://a@b:1".utf8), headers: [:])) { error in
            guard case .nothingSupported = error as? SubscriptionError else { return XCTFail("\(error)") }
        }
    }

    func testXrayJSONBehindCommentsOrBase64() throws {
        let config = #"[{"remarks":"A","outbounds":[{"tag":"proxy","protocol":"vless","settings":{"vnext":[{"address":"a.example.com","port":443,"users":[{"id":"00000000-0000-0000-0000-000000000000","encryption":"none"}]}]}}]}]"#
        let commented = "#profile-title: X\r\n#announce: Y\r\n\r\n" + config
        for body in [
            commented,
            "\u{FEFF}" + commented,
            Data(config.utf8).base64EncodedString(),
            Data(commented.utf8).base64EncodedString(),
        ] {
            let result = try SubscriptionParser.parse(body: Data(body.utf8), headers: [:])
            XCTAssertEqual(result.servers.map(\.name), ["A"])
        }
    }

    func testNoServersSaysWhatCameInstead() {
        let cases: [(Data, SubscriptionError)] = [
            (Data(" \n".utf8), .empty),
            (Data([0xFF, 0xFE, 0x00]), .noServers("пришли двоичные данные")),
            (Data("<!doctype html><html></html>".utf8), .noServers("пришла веб-страница")),
            (Data(#"[{"outbounds":[{"tag":"direct","protocol":"freedom"}]}]"#.utf8), .noServers("пришли настройки без прокси")),
            (Data("someapp://crypt/AAAA\nsomeapp://crypt/BBBB".utf8), .noServers("пришли ссылки someapp://")),
            (Data("Client not supported".utf8), .noServers("сервер ответил «Client not supported»")),
            (Data("AAAA\nBBBB".utf8), .noServers("пришёл текст, 9 байт")),
        ]
        for (body, expected) in cases {
            XCTAssertThrowsError(try SubscriptionParser.parse(body: body, headers: [:])) { error in
                XCTAssertEqual(error as? SubscriptionError, expected)
            }
        }
    }

    func testApplyKeepsIDsSelectionAndPosition() throws {
        var state = AppState()
        let manual = try ShareLink.parse("trojan://pw@m.example.com:443#Manual")
        state.addManual([manual])
        let sub = Subscription(name: "sub", url: URL(string: "https://s.example.com/x")!)
        state.subscriptions.append(sub)

        let first = try SubscriptionParser.parse(body: Data(Self.lines.joined(separator: "\n").utf8), headers: [:])
        state.apply(first, to: sub.id)
        XCTAssertEqual(state.servers.map(\.name), ["Manual", "Авто-выбор", "NL", "DE"])
        let de = state.servers[3]
        state.selectedServerID = de.id
        state.servers[3].lastPing = .ms(42)

        // Provider drops NL, keeps DE, adds US.
        let second = try SubscriptionParser.parse(body: Data([
            "hysteria2://pw@de.example.com:443?sni=de.example.com#DE",
            "vless://id-3@us.example.com:443?security=tls#US",
        ].joined(separator: "\n").utf8), headers: ["profile-title": "Renamed"])
        state.apply(second, to: sub.id)
        XCTAssertEqual(state.servers.map(\.name), ["Manual", "Авто-выбор", "DE", "US"])
        XCTAssertEqual(state.servers[2].id, de.id)
        XCTAssertEqual(state.servers[2].lastPing, .ms(42))
        XCTAssertEqual(state.selectedServerID, de.id)
        XCTAssertEqual(state.subscriptions[0].name, "Renamed")

        // Provider drops the selected server: selection moves to its first server.
        let third = try SubscriptionParser.parse(body: Data("vless://id-3@us.example.com:443?security=tls#US".utf8), headers: [:])
        state.apply(third, to: sub.id)
        XCTAssertEqual(state.selectedServer?.name, "US")

        state.removeSubscription(sub.id)
        XCTAssertEqual(state.servers.map(\.name), ["Manual"])
        XCTAssertEqual(state.selectedServer?.name, "Manual")
    }

    // MARK: auto row

    private func parsed(_ names: String...) throws -> [ParsedServer] {
        try names.map { try ShareLink.parse("trojan://pw@\($0).example.com:443#\($0)") }
    }

    private func result(_ servers: [ParsedServer]) -> SubscriptionResult {
        SubscriptionResult(servers: servers, skipped: [], meta: SubscriptionMeta(), routingLines: [])
    }

    private func subscription(_ state: inout AppState, _ servers: [ParsedServer]) -> UUID {
        let sub = Subscription(name: "sub", url: URL(string: "https://s.example.com/x")!)
        state.subscriptions.append(sub)
        state.apply(result(servers), to: sub.id)
        return sub.id
    }

    func testEverySubscriptionGetsAnAutoRow() throws {
        var state = AppState()
        let id = subscription(&state, try parsed("a", "b"))
        XCTAssertEqual(state.servers.map(\.name), ["Авто-выбор", "a", "b"])

        // A new subscription starts on it, and it lists the servers by name.
        let auto = state.servers[0]
        XCTAssertTrue(auto.isAuto)
        XCTAssertEqual(state.selectedServerID, auto.id)
        XCTAssertNil(auto.shareLink)
        XCTAssertEqual(auto.subtitle, "Самый быстрый из 2")
        XCTAssertEqual(auto.members.map(\.name), ["a", "b"])
        XCTAssertEqual(state.serverCount(in: id), 2)

        // A refresh keeps the row and adds the new server to it.
        state.servers[0].lastPing = .ms(30)
        state.apply(result(try parsed("a", "b", "c")), to: id)
        XCTAssertEqual(state.servers[0].id, auto.id)
        XCTAssertEqual(state.servers[0].lastPing, .ms(30))
        XCTAssertEqual(state.servers[0].members.map(\.name), ["a", "b", "c"])
        XCTAssertEqual(state.selectedServerID, auto.id)

        // With one server left there is nothing to choose from.
        state.apply(result(try parsed("c")), to: id)
        XCTAssertEqual(state.servers.map(\.name), ["c"])
        XCTAssertEqual(state.selectedServer?.name, "c")
    }

    func testAutoRowRunsAsAPlainGroup() throws {
        var state = AppState()
        _ = subscription(&state, try parsed("a", "b"))
        let config = ConfigBuilder.build(server: state.servers[0], settings: AppSettings(), ruleSetDirectory: nil)
        let outbounds = config["outbounds"]?.arrayValue ?? []
        XCTAssertEqual(outbounds.compactMap { $0["tag"]?.stringValue }, ["proxy", "proxy-1", "proxy-2", "direct"])
        XCTAssertEqual(outbounds[0]["type"], "urltest")
        XCTAssertEqual(outbounds[0]["interval"], "5m")
        XCTAssertEqual(outbounds[0]["tolerance"]?.intValue, 150)
        XCTAssertNil(outbounds[0]["auto"])
    }

    func testProviderGroupCoveringEverythingIsEnough() throws {
        let singles = try parsed("a", "b")
        var state = AppState()
        let id = subscription(&state, [ServerGroup.make(singles, name: "Группа")] + singles)
        XCTAssertEqual(state.servers.map(\.name), ["Группа", "a", "b"])
        XCTAssertEqual(state.serverCount(in: id), 2)

        // The same with nothing but the group in the subscription.
        var only = AppState()
        let onlyID = subscription(&only, [ServerGroup.make(singles, name: "Группа")])
        XCTAssertEqual(only.servers.map(\.name), ["Группа"])
        XCTAssertEqual(only.serverCount(in: onlyID), 2)
    }

    func testProviderGroupOverSomeServersGetsAnAutoRowOverAll() throws {
        let members = try parsed("a", "b")
        var state = AppState()
        let id = subscription(&state, [ServerGroup.make(members, name: "Группа")] + (try parsed("a", "c")))
        XCTAssertEqual(state.servers.map(\.name), ["Авто-выбор", "Группа", "a", "c"])
        XCTAssertEqual(state.servers[0].members.map(\.name), ["a", "c", "b.example.com:443"])
        XCTAssertEqual(state.serverCount(in: id), 3)
    }

    func testSyncAddsAutoRowToOlderStateOnce() throws {
        var state = AppState()
        let id = UUID()
        state.subscriptions = [Subscription(id: id, name: "sub", url: URL(string: "https://s.example.com/x")!)]
        state.servers = try parsed("a", "b").map { Server(subscriptionID: id, parsed: $0) }
        state.selectedServerID = state.servers[1].id

        XCTAssertTrue(state.syncAutoGroups())
        XCTAssertEqual(state.servers.map(\.name), ["Авто-выбор", "a", "b"])
        XCTAssertEqual(state.selectedServer?.name, "b")

        let auto = state.servers[0]
        XCTAssertFalse(state.syncAutoGroups())
        XCTAssertEqual(state.servers[0].id, auto.id)
    }

    func testSortKeepsGroupsOnTop() throws {
        var state = AppState()
        _ = subscription(&state, try parsed("b", "a"))
        state.servers[1].lastPing = .ms(90)
        state.servers[2].lastPing = .ms(10)
        state.servers[0].lastPing = .ms(10)
        state.settings.sortMode = .name
        XCTAssertEqual(state.sorted(state.servers).map(\.name), ["Авто-выбор", "a", "b"])
        state.settings.sortMode = .ping
        XCTAssertEqual(state.sorted(state.servers).map(\.name), ["Авто-выбор", "a", "b"])
    }

    func testGroupIsPingedThroughItsRows() throws {
        var state = AppState()
        let id = subscription(&state, try parsed("a", "b"))
        let (auto, a, b) = (state.servers[0], state.servers[1], state.servers[2])

        // Each server once, whatever is asked for.
        XCTAssertEqual(state.pingTargets([auto]).map(\.id), [a.id, b.id])
        XCTAssertEqual(state.pingTargets(state.servers(in: id)).map(\.id), [a.id, b.id])
        XCTAssertEqual(state.pingTargets([b]).map(\.id), [b.id])

        // The group shows its fastest as results come in.
        state.setPing(.ms(80), for: a.id)
        XCTAssertEqual(state.servers[0].lastPing, .ms(80))
        state.setPing(.ms(20), for: b.id)
        XCTAssertEqual(state.servers[0].lastPing, .ms(20))
        state.setPing(.failed, for: b.id)
        XCTAssertEqual(state.servers[0].lastPing, .ms(80))
        state.setPing(.failed, for: a.id)
        XCTAssertEqual(state.servers[0].lastPing, .failed)
    }

    func testGroupWithoutItsRowsIsPingedItself() throws {
        var state = AppState()
        let group = ServerGroup.make(try parsed("a", "b"), name: "Группа")
        _ = subscription(&state, [group])
        let row = state.servers[0]
        XCTAssertEqual(state.pingTargets([row]).map(\.id), [row.id])
        state.setPing(.ms(50), for: row.id)
        XCTAssertEqual(state.servers[0].lastPing, .ms(50))

        // Servers added by hand are never treated as a group's rows.
        var manual = AppState()
        manual.addManual([group] + (try parsed("a", "b")))
        XCTAssertEqual(manual.pingTargets([manual.servers[0]]).map(\.id), [manual.servers[0].id])
    }

    func testSortByPingIsStable() throws {
        var state = AppState()
        state.addManual(try ["a", "b", "c", "d"].map { try ShareLink.parse("trojan://pw@\($0).example.com:443#\($0)") })
        state.servers[0].lastPing = .failed
        state.servers[1].lastPing = .ms(80)
        state.servers[3].lastPing = .ms(20)
        state.settings.sortMode = .ping
        XCTAssertEqual(state.sorted(state.servers).map(\.name), ["d", "b", "a", "c"])
    }

    func testStateRoundTripsThroughStore() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SharedStore(container: dir)
        XCTAssertTrue(store.loadState().servers.isEmpty)

        var state = AppState()
        state.addManual([try ShareLink.parse("hy2://pw@h.example.com:443?obfs=salamander&obfs-password=x#H")])
        state.settings.blockAds = true
        try store.save(state)
        let loaded = store.loadState()
        XCTAssertEqual(loaded.servers, state.servers)
        XCTAssertEqual(loaded.selectedServerID, state.selectedServerID)
        XCTAssertTrue(loaded.settings.blockAds)
        XCTAssertTrue(try store.writeConfig(for: loaded))
        XCTAssertTrue(try store.readConfig().contains("\"salamander\""))
    }

    func testDeviceLimitHeaders() {
        let placeholder = Data("vless://00000000-0000-0000-0000-000000000000@0.0.0.0:1#App not supported".utf8)
        XCTAssertThrowsError(try SubscriptionParser.parse(body: placeholder, headers: ["X-Hwid-Active": "true", "X-Hwid-Not-Supported": "true"])) {
            XCTAssertEqual($0 as? SubscriptionError, .deviceIDRefused)
        }
        XCTAssertThrowsError(try SubscriptionParser.parse(body: placeholder, headers: ["x-hwid-max-devices-reached": "true"])) {
            XCTAssertEqual($0 as? SubscriptionError, .deviceLimit)
        }
        XCTAssertNoThrow(try SubscriptionParser.parse(body: placeholder, headers: ["x-hwid-active": "true", "x-hwid-not-supported": "false"]))
    }

    func testDeviceInfo() {
        XCTAssertNotNil(DeviceInfo.hwid.range(of: "^[A-Za-z0-9=-]{10,64}$", options: .regularExpression))
        XCTAssertEqual(DeviceInfo.headers["x-hwid"], DeviceInfo.hwid)
        XCTAssertFalse(DeviceInfo.model.isEmpty)
        XCTAssertFalse(DeviceInfo.osVersion.isEmpty)
    }

    func testImporter() {
        XCTAssertEqual(Importer.classify(" https://sub.example.com/abc \n"),
                       .subscription(URL(string: "https://sub.example.com/abc")!, name: nil))
        XCTAssertEqual(Importer.classify("litetunnel://add/https%3A%2F%2Fsub.example.com%2Fabc"),
                       .subscription(URL(string: "https://sub.example.com/abc")!, name: nil))
        XCTAssertEqual(Importer.classify("litetunnel://import?url=https%3A%2F%2Fs.example.com%2F1&name=Home"),
                       .subscription(URL(string: "https://s.example.com/1")!, name: "Home"))
        guard case .servers(let servers, _) = Importer.classify("hy2://pw@h.example.com:443#H\nvless://id@v.example.com:443#V")
        else { return XCTFail() }
        XCTAssertEqual(servers.map(\.proto), [.hysteria2, .vless])
        guard case .nothing = Importer.classify("hello") else { return XCTFail() }
    }

    func testJSONFormatURL() {
        let cases = [
            ("https://s.example.com/abc/", "https://s.example.com/abc/json"),
            ("https://s.example.com/abc", "https://s.example.com/abc/json"),
            ("https://s.example.com:8443/a%20b/?k=1", "https://s.example.com:8443/a%20b/json?k=1"),
        ]
        for (plain, json) in cases {
            XCTAssertEqual(SubscriptionClient.jsonFormatURL(URL(string: plain)!)?.absoluteString, json)
        }
        for address in ["https://s.example.com/abc/json", "https://s.example.com/abc/json/", "https://s.example.com", "https://s.example.com/"] {
            XCTAssertNil(SubscriptionClient.jsonFormatURL(URL(string: address)!), address)
        }
    }

    func testBlankAnswerAsksForJSON() async throws {
        var asked: [String] = []
        let answer = try await SubscriptionClient.withJSONFallback(URL(string: "https://s.example.com/abc/")!) { url -> Int in
            asked.append(url.absoluteString)
            if asked.count == 1 { throw SubscriptionError.empty }
            return 7
        }
        XCTAssertEqual(answer, 7)
        XCTAssertEqual(asked, ["https://s.example.com/abc/", "https://s.example.com/abc/json"])
    }

    func testJSONFallbackKeepsTheErrorWorthTelling() async {
        func outcome(_ address: String, _ answers: [SubscriptionError]) async -> (SubscriptionError?, Int) {
            var count = 0
            do {
                _ = try await SubscriptionClient.withJSONFallback(URL(string: address)!) { _ -> Int in
                    count += 1
                    throw answers[count - 1]
                }
                return (nil, count)
            } catch {
                return (error as? SubscriptionError, count)
            }
        }
        let plain = "https://s.example.com/abc/"
        var result = await outcome(plain, [.empty, .http(404)])
        XCTAssertEqual(result.0, .empty)
        XCTAssertEqual(result.1, 2)
        result = await outcome(plain, [.empty, .deviceLimit])
        XCTAssertEqual(result.0, .deviceLimit)
        result = await outcome(plain, [.http(500)])
        XCTAssertEqual(result.0, .http(500))
        XCTAssertEqual(result.1, 1, "only a blank answer asks again")
        result = await outcome(plain + "json", [.empty])
        XCTAssertEqual(result.0, .empty)
        XCTAssertEqual(result.1, 1, "the address already asks for JSON")
    }

    func testApplyKeepsWhySkippedWithoutTheLines() throws {
        var state = AppState()
        let sub = Subscription(name: "sub", url: URL(string: "https://s.example.com/x")!)
        state.subscriptions.append(sub)
        let parsed = try SubscriptionParser.parse(body: Data(Self.lines.joined(separator: "\n").utf8), headers: [:])
        state.apply(parsed, to: sub.id)
        XCTAssertEqual(state.subscriptions[0].skippedCount, 1)
        let reason = try XCTUnwrap(state.subscriptions[0].skippedReasons?.first)
        XCTAssertTrue(reason.contains("ssr"))
        XCTAssertFalse(reason.contains("c3Ny"), "the skipped line holds keys")
    }

    func testSavedSubscriptionWithoutReasonsStillLoads() throws {
        let saved = try JSONEncoder().encode(Subscription(name: "sub", url: URL(string: "https://s.example.com/x")!))
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("skippedReasons"))
        XCTAssertNil(try JSONDecoder().decode(Subscription.self, from: saved).skippedReasons)
    }

    private func threeSubscriptions() throws -> AppState {
        var state = AppState()
        for name in ["A", "B", "C"] {
            let sub = Subscription(name: name, url: URL(string: "https://\(name).example.com/x")!)
            state.subscriptions.append(sub)
            state.apply(try SubscriptionParser.parse(body: Data(Self.lines[1].utf8), headers: [:]), to: sub.id)
        }
        return state
    }

    func testMoveSubscriptionSwapsNeighboursAndStopsAtTheEnds() throws {
        var state = try threeSubscriptions()
        let ids = state.subscriptions.map(\.id)
        XCTAssertTrue(state.moveSubscription(ids[2], by: -1))
        XCTAssertEqual(state.subscriptions.map(\.name), ["A", "C", "B"])
        XCTAssertTrue(state.moveSubscription(ids[0], by: 1))
        XCTAssertEqual(state.subscriptions.map(\.name), ["C", "A", "B"])
        XCTAssertFalse(state.moveSubscription(ids[2], by: -1), "already first")
        XCTAssertFalse(state.moveSubscription(ids[1], by: 1), "already last")
        XCTAssertEqual(state.subscriptions.map(\.name), ["C", "A", "B"])
    }

    func testSubscriptionInUseRisesOnceSoAHandMadeOrderStays() throws {
        var state = try threeSubscriptions()
        state.selectedServerID = state.servers(in: state.subscriptions[2].id).first?.id
        XCTAssertTrue(state.raiseSubscriptionInUse())
        XCTAssertEqual(state.subscriptions.map(\.name), ["C", "A", "B"])

        // Moved down by hand while still in use: it stays down.
        state.moveSubscription(state.subscriptions[0].id, by: 1)
        XCTAssertFalse(state.raiseSubscriptionInUse())
        XCTAssertEqual(state.subscriptions.map(\.name), ["A", "C", "B"])

        // Another subscription used: that one rises.
        state.selectedServerID = state.servers(in: state.subscriptions[2].id).first?.id
        XCTAssertTrue(state.raiseSubscriptionInUse())
        XCTAssertEqual(state.subscriptions.map(\.name), ["B", "A", "C"])
    }

    func testOlderStateWithoutLastUsedLoads() throws {
        let state = try threeSubscriptions()
        let saved = try JSONEncoder().encode(state)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("lastUsedSubscriptionID"))
        XCTAssertNil(try JSONDecoder().decode(AppState.self, from: saved).lastUsedSubscriptionID)
    }

    func testServersOfUnknownKindAreCounted() {
        let links = SubscriptionParser.parseBody(Data("""
        wireguard://key@example.com:51820#WG
        https://example.com/help
        happ://routing/add/e30=
        trojan://secret@example.com:443#ok
        """.utf8))
        XCTAssertEqual(links.servers.count, 1)
        XCTAssertEqual(links.skipped.count, 1)
        XCTAssertTrue(links.skipped[0].reason.contains("wireguard"))

        let json = SubscriptionParser.parseBody(Data("""
        {"outbounds": [{"type": "selector", "tag": "s", "outbounds": ["a"]}, {"type": "direct", "tag": "d"},
        {"type": "anytls", "tag": "a", "server": "example.com", "server_port": 443},
        {"type": "trojan", "tag": "t", "server": "example.com", "server_port": 443, "password": "x"}]}
        """.utf8))
        XCTAssertEqual(json.servers.count, 1)
        XCTAssertEqual(json.skipped.map(\.line), ["a"])
    }

    func testVLESSWithoutEncryptionGetsNone() throws {
        let body = """
        [{"remarks": "x", "outbounds": [{"tag": "proxy", "protocol": "vless",
        "settings": {"vnext": [{"address": "example.com", "port": 443, "users": [{"id": "11111111-2222-3333-4444-555555555555"}]}]},
        "streamSettings": {"network": "xhttp", "security": "tls"}}]},
        {"remarks": "flat", "outbounds": [{"tag": "proxy", "protocol": "vless",
        "settings": {"address": "example.org", "port": 443, "id": "11111111-2222-3333-4444-555555555555"},
        "streamSettings": {"network": "xhttp", "security": "tls"}}]}]
        """
        let servers = SubscriptionParser.parseBody(Data(body.utf8)).servers
        XCTAssertEqual(servers.count, 2)
        XCTAssertEqual(servers[0].outbound["outbound"]?["settings"]?["vnext"]?[0]?["users"]?[0]?["encryption"]?.stringValue, "none")
        XCTAssertEqual(servers[1].outbound["outbound"]?["settings"]?["encryption"]?.stringValue, "none")
    }

    // MARK: provider groups

    private static let plainLinks = SubscriptionParser.parseBody(Data("""
    trojan://secret@a.example.com:443#A
    trojan://secret@b.example.com:443#B
    """.utf8))

    private static func xrayJSON(singles: Int) -> SubscriptionResult {
        func proxy(_ tag: String, _ host: String) -> String {
            """
            {"tag": "\(tag)", "protocol": "trojan", "settings": {"servers": [{"address": "\(host)", "port": 443, "password": "secret"}]},
            "streamSettings": {"network": "tcp", "security": "tls"}}
            """
        }
        let rows = ["a", "b", "c"].prefix(singles).map { "{\"remarks\": \"\($0)\", \"outbounds\": [\(proxy("proxy", "\($0).example.com"))]}" }
        let group = """
        {"remarks": "Авто", "outbounds": [\(proxy("p-1", "a.example.com")), \(proxy("p-2", "b.example.com"))],
        "routing": {"balancers": [{"tag": "b", "selector": ["p-"]}]}}
        """
        return SubscriptionParser.parseBody(Data("[\(([group] + rows).joined(separator: ","))]".utf8))
    }

    private func groups(_ result: SubscriptionResult) -> [String] {
        result.servers.filter { ServerGroup.members(of: $0.outbound) != nil }.map(\.name)
    }

    func testProviderGroupsComeFromTheJSONAddress() async throws {
        var asked: [String] = []
        let result = await SubscriptionClient.withProviderGroups(Self.plainLinks, url: URL(string: "https://s.example.com/abc")!) { url in
            asked.append(url.absoluteString)
            return Self.xrayJSON(singles: 2)
        }
        XCTAssertEqual(asked, ["https://s.example.com/abc/json"])
        XCTAssertEqual(groups(result), ["Авто"])
        XCTAssertEqual(result.servers.count, 3)
        XCTAssertNil(result.groupsNote)
        var state = AppState()
        let sub = Subscription(name: "s", url: URL(string: "https://s.example.com/abc")!)
        state.subscriptions = [sub]
        state.apply(result, to: sub.id)
        XCTAssertEqual(state.providerGroupCount(in: sub.id), 1)
        XCTAssertEqual(state.serverCount(in: sub.id), 2, "a group repeats the servers")
    }

    func testMarzbanAddressIsTriedNext() async {
        var asked: [String] = []
        let result = await SubscriptionClient.withProviderGroups(Self.plainLinks, url: URL(string: "https://s.example.com/abc/")!) { url in
            asked.append(url.absoluteString)
            if asked.count == 1 { throw SubscriptionError.http(404) }
            return Self.xrayJSON(singles: 2)
        }
        XCTAssertEqual(asked, ["https://s.example.com/abc/json", "https://s.example.com/abc/v2ray-json"])
        XCTAssertEqual(groups(result), ["Авто"])
    }

    func testNoServerIsLostForAGroup() async {
        let result = await SubscriptionClient.withProviderGroups(Self.plainLinks, url: URL(string: "https://s.example.com/abc")!) { _ in
            Self.xrayJSON(singles: 1)
        }
        XCTAssertEqual(groups(result), ["Авто"])
        XCTAssertEqual(result.servers.map(\.name), ["Авто", "A", "B"])
    }

    func testPlainListStaysWhenThereIsNoJSON() async {
        let url = URL(string: "https://s.example.com/abc")!
        let refused = await SubscriptionClient.withProviderGroups(Self.plainLinks, url: url) { _ in throw SubscriptionError.http(404) }
        XCTAssertEqual(refused.servers, Self.plainLinks.servers)
        XCTAssertEqual(refused.groupsNote, "панель не отдаёт формат Xray JSON (ответ 404)")
        var asked = 0
        let silent = await SubscriptionClient.withProviderGroups(Self.plainLinks, url: url) { _ in
            asked += 1
            throw URLError(.timedOut)
        }
        XCTAssertEqual(silent.servers, Self.plainLinks.servers)
        XCTAssertEqual(asked, 1)
    }

    func testJSONAnswerIsNotAskedForAgain() async {
        var asked = 0
        let json = Self.xrayJSON(singles: 2)
        let result = await SubscriptionClient.withProviderGroups(json, url: URL(string: "https://s.example.com/abc")!) { _ in
            asked += 1
            return json
        }
        XCTAssertEqual(asked, 0)
        XCTAssertEqual(result.servers, json.servers)
    }
}
