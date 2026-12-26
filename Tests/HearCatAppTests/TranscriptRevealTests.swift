import Foundation
import HearCatKit
import Testing
@testable import HearCatApp

struct TranscriptRevealTests {
    private let start = Calendar.current.date(
        from: DateComponents(year: 2026, month: 1, day: 10, hour: 23, minute: 58))!

    @Test func 日付をまたいでも録音開始からの順で探す() {
        let lines = TranscriptParser.lines(
            from: "[23:58:30] 自分: A\n[00:00:10] 相手: B\n[00:01:20] 自分: C",
            sessionStart: start)
        let request = TranscriptRevealRequest(sessionID: "test", time: "00:01")
        #expect(request.targetID(in: Array(lines.reversed()), start: start, offset: \.offset) == 2)
        #expect(request.targetID(in: Array(lines.prefix(2)), start: start, offset: \.offset) == 1)
    }

    @Test func 開始した分を秒なしで指定したら先頭へ移動する() {
        let meetingStart = start.addingTimeInterval(30)
        let lines = TranscriptParser.lines(
            from: "[23:58:35] 自分: A\n[00:00:10] 相手: B", sessionStart: meetingStart)
        let minute = TranscriptRevealRequest(sessionID: "test", time: "23:58")
        let exact = TranscriptRevealRequest(sessionID: "test", time: "23:58:00")
        #expect(minute.targetID(in: lines, start: meetingStart, offset: \.offset) == 0)
        #expect(exact.targetID(in: lines, start: meetingStart, offset: \.offset) == 1)
    }

    @Test func 時刻がない場合は移動しない() {
        let request = TranscriptRevealRequest(sessionID: "test", time: "00:01:00")
        let lines = TranscriptParser.lines(from: "時刻のない行", sessionStart: start)
        #expect(request.targetID(in: lines, start: start, offset: \.offset) == nil)
        #expect(request.targetID(in: [TranscriptLine](), start: start, offset: \.offset) == nil)
    }
}
