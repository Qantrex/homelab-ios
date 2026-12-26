import Foundation
import Testing
@testable import HomelabKit

/// What the chat shows when something goes wrong on the way: a lost answer, a reply that dies, a clear mid-reply.
@Suite struct ChatTroubleTests {
    private func message(_ id: Int64, _ from: ChatMessage.Sender, _ text: String, partial: Bool = false) -> ChatMessage {
        var m = ChatMessage(id: id, ts: nil, from: from, job: nil, status: nil, text: text)
        m.partial = partial
        return m
    }

    private func page(_ messages: [ChatMessage], busy: [String] = []) -> MessagePage {
        MessagePage(messages: messages, busy: busy)
    }

    @Test func aSendThatTimedOutButArrivedIsNotCalledUnsent() {
        var t = ChatTimeline()
        t.merge(page([message(5, .agent, "hi")]))
        let local = t.begin("/run backup")
        t.fail(local, message: "timeout")
        t.merge(page([message(6, .me, "/run backup"), message(7, .agent, "done")]))
        #expect(t.outgoing.isEmpty)
    }

    @Test func aSendListedBeforeItsTimeoutIsNotCalledUnsent() {
        var t = ChatTimeline()
        t.merge(page([message(5, .agent, "hi")]))
        let local = t.begin("/run backup")
        t.merge(page([message(6, .me, "/run backup")], busy: ["chat"]))
        t.fail(local, message: "timeout")
        #expect(t.outgoing.isEmpty)
    }

    /// The same words twice: the first went out, the second was refused. The second must stay as "Not sent".
    @Test func aRefusedSecondSendIsNotTakenForTheFirst() {
        for listedFirst in [true, false] {
            var t = ChatTimeline()
            t.merge(page([message(5, .agent, "hi")]))
            let first = t.begin("status"), second = t.begin("status")
            t.confirm(first, serverID: 6)
            if listedFirst { t.merge(page([message(6, .me, "status")])) }
            t.fail(second, message: "busy")
            t.merge(page([message(6, .me, "status"), message(7, .agent, "ok")]))
            #expect(t.outgoing.map(\.id) == [second], "listed first: \(listedFirst)")
        }
    }

    /// The first is still on its way when the server lists it, or the server gives no ids: a refusal decides alone.
    @Test func aRefusedSendStaysUnsentWhateverIsListed() {
        for givesID in [true, false] {
            var t = ChatTimeline()
            t.merge(page([message(5, .agent, "hi")]))
            let first = t.begin("status"), second = t.begin("status")
            t.merge(page([message(6, .me, "status")]))
            t.fail(second, message: "busy", mayHaveArrived: false)
            t.confirm(first, serverID: givesID ? 6 : nil)
            t.merge(page([message(6, .me, "status"), message(7, .agent, "ok")]))
            #expect(t.outgoing.map(\.id) == [second])
        }
        var t = ChatTimeline()   // a lost answer while the same words are still on their way: wait for theirs
        t.merge(page([message(5, .agent, "hi")]))
        let first = t.begin("status"), second = t.begin("status")
        t.fail(second, message: "timeout")
        t.merge(page([message(6, .me, "status")]))
        t.confirm(first, serverID: 6)
        t.merge(page([]))
        #expect(t.outgoing.map(\.id) == [second])
    }

    /// An old message with the same words is not the failed one.
    @Test func aFailedSendStaysWhenOnlyAnOlderMessageHasItsWords() {
        var t = ChatTimeline()
        t.merge(page([message(5, .me, "status"), message(6, .agent, "ok")]))
        let local = t.begin("status")
        t.fail(local, message: "offline")
        t.merge(page([message(7, .agent, "report")]))
        #expect(t.outgoing.count == 1)
        var unloaded = ChatTimeline()   // nothing was loaded at the send: it can't tell old from new
        unloaded.fail(unloaded.begin("status"), message: "offline")
        unloaded.merge(page([message(5, .me, "status")]))
        #expect(unloaded.outgoing.count == 1)
    }

    @Test func aReplyTheServerGaveUpIsNotWritingForEver() {
        var t = ChatTimeline()
        t.merge(page([message(7, .me, "q"), message(8, .agent, "half", partial: true)], busy: ["chat"]))
        t.merge(page([], busy: ["chat"]))
        #expect(t.messages.contains { $0.partial })   // still at work: keep it
        t.merge(page([]))
        #expect(t.messages.map(\.id) == [7])
        #expect(t.cursor == 7)
    }

    @Test func clearDuringAReplyKeepsLaterMessagesHidden() throws {
        var t = ChatTimeline()
        let report = message(9, .agent, "report")
        t.merge(page([message(7, .me, "q"), message(8, .agent, "half", partial: true), report], busy: ["chat"]))
        t.clear()
        t.merge(page([message(8, .agent, "whole"), report, message(10, .agent, "new")]))
        #expect(t.messages.map(\.id) == [8, 10])

        var clears = ChatClears()   // the app starts again
        clears.set(t.clearedThrough, hidden: t.hidden, for: "lab")
        let saved = try JSONDecoder().decode(ChatClears.self, from: JSONEncoder().encode(clears))
        var again = ChatTimeline()
        again.restore(clearedThrough: saved.mark(for: "lab"), hidden: saved.hidden(for: "lab"))
        again.merge(page([message(8, .agent, "whole"), report, message(10, .agent, "new")]))
        #expect(again.messages.map(\.id) == [8, 10])
        #expect(try JSONDecoder().decode(ChatClears.self, from: Data(#"{"through":{"lab":3}}"#.utf8)).mark(for: "lab") == 3)
        t.unclear()
        t.merge(page([message(8, .agent, "whole"), report]))
        #expect(t.messages.map(\.id) == [8, 9])
    }

    @Test func editingAFailedSendKeepsWhatIsTyped() {
        #expect(ChatTimeline.editing("restart the server", draft: "") == "restart the server")
        #expect(ChatTimeline.editing("restart the server", draft: " ") == "restart the server")
        #expect(ChatTimeline.editing("restart the server", draft: "and then") == "and then\nrestart the server")
    }
}
