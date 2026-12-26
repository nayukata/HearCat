import Testing
@testable import HearCatApp

struct ChatAnswerTableTests {
    @Test func 前後の本文を残し空欄や縦線を含む表を読む() throws {
        let source = """
        | 作業 | 担当 | 期限 |
        | :--- | :---: | ---: |
        | A\\|B | 田中 | |
        | 資料 | | 金曜 |
        """
        let lines = ("要点\n" + source + "\n補足").split(separator: "\n")
        let table = try #require(ChatAnswerTable.parse(lines, at: 1))
        #expect(table.headers == ["作業", "担当", "期限"])
        #expect(table.rows == [["A|B", "田中", ""], ["資料", "", "金曜"]])
        #expect(table.markdown == source)
    }

    @Test func 未完成や列数の違う表は本文として残す() {
        for source in ["", "|作業|担当|\n|---|---|", "|作業|担当|\n|---|---|\n|作業|田",
                       "|a|b|\n|---|---|\n|a|b|c|", "|a|b|\n|---|x|\n|1|2|",
                       "|a|b|\n|---|---|\n|1|2\\|"] {
            #expect(ChatAnswerTable.parse(source.split(separator: "\n"), at: 0) == nil)
        }
    }

    @Test func 末尾が生成中でも完成した行を残す() throws {
        let text = "|作業|担当|\n|---|---|\n|資料|田中|\n|見積|佐"
        let table = try #require(ChatAnswerTable.parse(text.split(separator: "\n"), at: 0))
        #expect(table.rows == [["資料", "田中"]])
    }

    @Test func 長い一覧も省略せずに保持する() throws {
        let text = "|作業|担当|\n|---|---|\n" + String(repeating: "|資料|田中|\n", count: 120)
        let table = try #require(ChatAnswerTable.parse(text.split(separator: "\n"), at: 0))
        #expect(table.rows.count == 120)
    }

    @Test func どの会議でも表と不明項目の扱いを伝える() {
        for scope in [AgentCodeImpactAnalyzer.TargetScope.live, .pastSession, .group] {
            let prompt = AgentCodeImpactAnalyzer.buildPrompt(
                question: "担当者は？", priorConversation: nil, continuity: .fresh,
                hasReferenceFolder: false, meetingDate: "2026-10-06",
                includesPriorMeetings: false, scope: scope)
            #expect(prompt.contains("Markdown の表"))
            #expect(prompt.contains("担当や期限は「不明」"))
            #expect(!prompt.contains("表 (| 区切り) は使わない"))
        }
    }
}
