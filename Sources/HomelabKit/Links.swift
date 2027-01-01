import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Whether a link's address answers right now. Asked only for links whose server says `runs_on` (a PC that is often
/// off): an address on a machine that always runs needs no question.
public enum LinkState: Sendable, Equatable {
    case answers
    /// Nothing answers at the address: the machine is off, asleep or out of reach.
    case off
    /// The machine answers, but not the program behind the address (502 to 504 from a proxy in front of it).
    case notRunning

    /// Any answer counts, a login page (401) or a 404 too: the page is there. A proxy's 502 to 504 means it isn't.
    public init(status: Int) { self = (502...504).contains(status) ? .notRunning : .answers }

    /// Nil when the failure says nothing about the machine (no network on the iPhone, a
    /// connection cut while the app went to the background, a certificate, a blocked load).
    public init?(failure: any Error) {
        guard let e = failure as? URLError else { return nil }
        switch e.code {
        case .timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed: self = .off
        default: return nil
        }
    }

    /// The words at the row: nil while there is nothing to say. `serverAnswers`: the Companion server was reached, so
    /// the iPhone is in the right network and the silent machine is really off; otherwise only "not reachable" is true.
    public func note(machine: String, serverAnswers: Bool) -> String? {
        switch self {
        case .answers: nil
        case .off: serverAnswers ? "\(machine) is off" : "\(machine) is not reachable"
        case .notRunning: "Not running"
        }
    }
}

public enum LinkList {
    /// The last list per server, for a start while the server is out of reach.
    static func fileName(_ id: UUID) -> String { "services-\(id.uuidString).json" }

    public struct Group: Equatable, Sendable, Identifiable {
        public let name: String
        public let links: [Service]
        public var id: String { name }
    }

    /// The links by group, both in the server's order. `query` keeps the links whose name, group, description or host
    /// has every word of it (case and accents don't matter).
    public static func groups(_ services: [Service], query: String = "") -> [Group] {
        let words = query.split(whereSeparator: \.isWhitespace).map { fold(String($0)) }
        var order: [String] = []
        var byGroup: [String: [Service]] = [:]
        for s in services {
            let group = s.group ?? "Services"
            let text = fold([s.name, group, s.description ?? "", s.url.host ?? ""].joined(separator: " "))
            guard words.allSatisfy({ text.contains($0) }) else { continue }
            if byGroup[group] == nil { order.append(group) }
            byGroup[group, default: []].append(s)
        }
        return order.map { Group(name: $0, links: byGroup[$0] ?? []) }
    }

    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}
