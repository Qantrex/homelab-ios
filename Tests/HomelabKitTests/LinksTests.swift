import Foundation
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import HomelabKit

/// A server with links, and the PC two of them run on.
final class LinksServer: @unchecked Sendable {
    let base = FakeServer()
    private let lock = NSLock()
    private var _services = #"{"services": [{"name": "Wiki", "url": "https://wiki.example.ts.net", "group": "Notes"}, {"name": "Viewer", "url": "https://pc.example.ts.net:8443/", "group": "Home", "runs_on": "PC"}]}"#
    private var _pc: FakeTransport.Reply = .init()
    private var _status = 200
    private var _asked: [URLRequest] = []
    var services: String { get { lock.withLock { _services } } set { lock.withLock { _services = newValue } } }
    var pc: FakeTransport.Reply { get { lock.withLock { _pc } } set { lock.withLock { _pc = newValue } } }
    var status: Int { get { lock.withLock { _status } } set { lock.withLock { _status = newValue } } }
    /// Requests to the links' own addresses.
    var asked: [URLRequest] { lock.withLock { _asked } }

    lazy var transport = FakeTransport { r in
        if r.url?.path == "/api/v1/services" { return .init(status: self.status, body: Data(self.services.utf8)) }
        if r.url?.host == "pc.example.ts.net" || r.url?.host == "wiki.example.ts.net" {
            return self.lock.withLock { self._asked.append(r); return self._pc }
        }
        return self.base.answer(r)
    }
}

@MainActor @Suite(.serialized) struct LinksTests {
    func make(_ server: LinksServer, features: String = #""status", "hosts", "actions", "services""#) async throws -> (AppModel, ServerConfig) {
        server.base.info = Data(#"{"api": 1, "features": [\#(features)]}"#.utf8)
        let m = AppModel(storage: Storage(directory: temporaryDirectory()), tokens: MemoryTokenStore(),
                         transport: server.transport, arguments: [])
        try m.save(ServerConfig(name: "lab", kind: .companion, baseURL: labURL, auth: .identity), token: nil)
        await m.refresh()
        return (m, try #require(m.selected))
    }

    @Test func groupsKeepTheServersOrderAndSearch() throws {
        let list = [("Wiki", "Notes"), ("Café", "School"), ("Docs", "Notes")].map {
            Service(name: $0.0, url: URL(string: "https://\($0.0 == "Docs" ? "papers" : "x").example.com")!, group: $0.1)
        }
        #expect(LinkList.groups(list).map(\.name) == ["Notes", "School"])
        #expect(LinkList.groups(list).first?.links.map(\.name) == ["Wiki", "Docs"])
        #expect(LinkList.groups(list, query: "cafe").flatMap(\.links).map(\.name) == ["Café"])
        #expect(LinkList.groups(list, query: " papers  NOTES ").flatMap(\.links).map(\.name) == ["Docs"])
        #expect(LinkList.groups(list, query: "nothing").isEmpty)
    }

    @Test func runsOnIsReadAndOptional() throws {
        let list = try decode(ServiceList.self, #"[{"name": "a", "url": "https://a.example.com", "runs_on": "PC"}, {"name": "b", "url": "https://b.example.com"}, {"name": "c", "url": "https://c.example.com", "runs_on": 5}]"#).services
        #expect(list.count == 3 && list[0].runsOn == "PC" && list[1].runsOn == nil)
        let back = try JSONDecoder().decode(Service.self, from: JSONEncoder().encode(list[0]))
        #expect(back == list[0])
    }

    @Test func statesAndTheirWords() {
        #expect(LinkState(status: 200) == .answers && LinkState(status: 401) == .answers && LinkState(status: 500) == .answers)
        #expect(LinkState(status: 502) == .notRunning && LinkState(status: 504) == .notRunning)
        #expect(LinkState(failure: URLError(.timedOut)) == .off && LinkState(failure: URLError(.cannotFindHost)) == .off)
        #expect(LinkState(failure: URLError(.notConnectedToInternet)) == nil && LinkState(failure: URLError(.networkConnectionLost)) == nil)
        #expect(LinkState.off.note(machine: "PC", serverAnswers: true) == "PC is off")
        #expect(LinkState.off.note(machine: "PC", serverAnswers: false) == "PC is not reachable")
        #expect(LinkState.notRunning.note(machine: "PC", serverAnswers: true) == "Not running")
        #expect(LinkState.answers.note(machine: "PC", serverAnswers: true) == nil)
    }

    @Test func onlyLinksWithAMachineAreAsked() async throws {
        let server = LinksServer()
        let (m, lab) = try await make(server)
        #expect(m.selectedStatus.hasLinks)
        let viewer = try #require(m.selectedStatus.services.last)
        await m.checkLinks(on: lab)
        #expect(m.linkStates == [viewer.id: .answers])
        let r = try #require(server.asked.first)
        #expect(server.asked.count == 1 && r.url == viewer.url && r.httpMethod == "HEAD")
        #expect(r.value(forHTTPHeaderField: "Authorization") == nil)
        server.pc = .init(error: URLError(.timedOut))
        await m.checkLinks(on: lab)
        #expect(m.linkStates[viewer.id] == .off)
        server.pc = .init(status: 502)
        await m.checkLinks(on: lab)
        #expect(m.linkStates[viewer.id] == .notRunning)
        server.pc = .init(error: URLError(.notConnectedToInternet))   // says nothing about the PC
        await m.checkLinks(on: lab)
        #expect(m.linkStates.isEmpty)
    }

    @Test func aNewLinkShowsWithoutWaitingForThePoll() async throws {
        let server = LinksServer()
        let (m, lab) = try await make(server)
        server.services = #"{"services": [{"name": "New", "url": "https://new.example.com"}]}"#
        await m.refresh()
        #expect(m.selectedStatus.services.count == 2)                 // the poll asks every 10 minutes
        #expect(await m.reloadServices(on: lab) == nil)
        #expect(m.selectedStatus.services.map(\.name) == ["New"])
        await m.refresh()
        #expect(m.selectedStatus.services.map(\.name) == ["New"])
        server.status = 500
        #expect(await m.reloadServices(on: lab) != nil)
        #expect(m.selectedStatus.services.map(\.name) == ["New"])     // the list stays
    }
    @Test func theLinksAreThereAfterAStartWithoutTheServer() async throws {
        let server = LinksServer()
        let storage = Storage(directory: temporaryDirectory()), tokens = MemoryTokenStore()
        let m = AppModel(storage: storage, tokens: tokens, transport: server.transport, arguments: [])
        try m.save(ServerConfig(name: "lab", kind: .companion, baseURL: labURL, auth: .identity), token: nil)
        await m.refresh()
        let known = m.selectedStatus.services
        #expect(known.count == 2)
        let again = AppModel(storage: storage, tokens: tokens, transport: server.transport, arguments: [])
        #expect(again.selectedStatus.hasLinks && again.selectedStatus.services == known)
        again.remove(try #require(again.selected).id)
        let file = storage.url(LinkList.fileName(try #require(m.selected).id)).path
        #expect(!FileManager.default.fileExists(atPath: file))
    }

    @Test func theLinkOpensTheScreenOnce() async throws {
        let (m, _) = try await make(LinksServer())
        m.open(URL(string: "homelab://links")!)
        #expect(m.tab == .actions && m.takeOpenLinks())
        #expect(!m.openLinks && !m.takeOpenLinks())
        m.open(URL(string: "homelab://links")!)
        m.pick(.lab)
        #expect(!m.openLinks)
    }

    @Test func theLinkIsDroppedOnAServerWithoutLinks() async throws {
        let (m, _) = try await make(LinksServer(), features: #""status", "hosts", "actions""#)
        m.open(URL(string: "homelab://links")!)
        #expect(!m.takeOpenLinks() && !m.openLinks)
    }

    @Test func theDemoShowsAPCThatIsOff() async throws {
        let m = AppModel(storage: Storage(directory: temporaryDirectory()), tokens: MemoryTokenStore(),
                         transport: FakeServer().transport, arguments: ["app", "-HomelabDemo", "YES", "-HomelabLinks", "YES"])
        await m.refresh()
        #expect(m.takeOpenLinks())
        await m.checkLinks(on: try #require(m.selected))
        #expect(Array(m.linkStates.values) == [.off])
    }
}
