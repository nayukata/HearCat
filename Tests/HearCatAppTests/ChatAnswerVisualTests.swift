import Testing
@testable import HearCatApp

struct ChatAnswerVisualTests {
    private func visual(_ source: String) -> ChatAnswerVisual? {
        let lines = source.split(separator: "\n")
        return ChatAnswerTable.parse(lines, at: 0).flatMap(ChatAnswerVisual.init)
    }

    @Test func 要点と経緯は別の表示にする() {
        #expect(visual("|話題|要点|\n|---|---|\n|場所|水族館|") == .points)
        #expect(visual("|時期|出来事|\n|---|---|\n|当初|昼|\n|下見後|夜|") == .timeline)
        #expect(visual("|時期|出来事|\n|---|---|\n|当初|昼|") == nil)
    }

    @Test func 比較表や作業表を変換しない() {
        #expect(visual("|案|特徴|\n|---|---|\n|昼|親子向け|\n|夜|静か|") == nil)
        #expect(visual("|作業|担当|期限|\n|---|---|---|\n|確認|田中|金曜|") == nil)
        #expect(visual("|話題|要点|\n|---|---|\n|照明||") == nil)
    }

    @Test func 数量は元の順序を守りゼロと小数を扱う() {
        #expect(visual("|項目|時間|\n|---|---|\n|A|0秒|\n|B|2.5秒|\n|C|5秒|") == .bars([0, 0.5, 1]))
    }

    @Test func 不確かな数値や単位の違う値はグラフにしない() {
        for value in ["不明", "-1人", "1.2.3人", "2件", "3", "約8人", "1e9人", "0人", String(repeating: "9", count: 500) + "人"] {
            #expect(visual("|項目|人数|\n|---|---|\n|A|0人|\n|B|\(value)|") == nil)
        }
    }

    @Test func 列名と単位が食い違う場合や長い一覧は元の表を使う() {
        #expect(visual("|項目|人数|\n|---|---|\n|A|2件|\n|B|4件|") == nil)
        #expect(visual("|項目|日付|\n|---|---|\n|A|1日|\n|B|2日|") == nil)
        #expect(visual("|項目|得票数|\n|---|---|\n|A|2票|\n|B|4票|") == .bars([0.5, 1]))
        #expect(visual("|話題|要点|\n|---|---|\n" + String(repeating: "|A|B|\n", count: 13)) == nil)
    }

    @Test func 割合は百を基準にする() {
        #expect(visual("|項目|割合|\n|---|---|\n|A|0%|\n|B|0％|") == .bars([0, 0]))
        #expect(visual("|項目|割合|\n|---|---|\n|A|20%|\n|B|50％|") == .bars([0.2, 0.5]))
        #expect(visual("|項目|割合|\n|---|---|\n|A|20%|\n|B|50人|") == nil)
        #expect(visual("|項目|割合|\n|---|---|\n|A|20%|\n|B|50%|") == .bars([0.2, 0.5]))
        #expect(visual("|項目|割合|\n|---|---|\n|A|20%|\n|B|101%|") == nil)
    }

    @Test func 会議の種類にかかわらず回答形式を案内する() {
        for scope in [AgentCodeImpactAnalyzer.TargetScope.live, .pastSession, .group] {
            let prompt = AgentCodeImpactAnalyzer.questionPrompt(
                question: "何が決まった？", hasReferenceFolder: false,
                hasDecisionIndex: false, meetingDate: nil, includesPriorMeetings: false, scope: scope)
            for rule in ["| 話題 | 要点 |", "| 時期 | 出来事 |", "| 項目 | 人数 |", "短い回答は普通の文章", "比較表", "mermaid", "分析", "choices"] {
                #expect(prompt.contains(rule))
            }
        }
    }
}
