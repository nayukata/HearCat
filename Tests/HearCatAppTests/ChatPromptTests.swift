import Testing

@testable import HearCatApp

struct ChatPromptTests {
    typealias Analyzer = AgentCodeImpactAnalyzer

    @Test func 初回と継続のどちらでも会議外の知識や提案を使える() {
        for scope in [Analyzer.TargetScope.live, .pastSession, .group] {
            for continuity in [Analyzer.TranscriptContinuity.fresh, .resumedFullResend, .resumedWithDelta, .resumedNoDelta] {
                for linked in [true, false] {
                    let prompt = Analyzer.buildPrompt(
                        question: "この案をもっとよくするには？", priorConversation: "前の提案の例",
                        continuity: continuity, hasReferenceFolder: linked, scope: scope)
                    #expect(prompt.contains("一般知識で直接答える"))
                    #expect(prompt.contains("新しい案や具体例"))
                    #expect(prompt.contains("記録で確認できる範囲だけ"))
                    #expect(prompt.contains("ファイルの変更・作成、コマンド実行、外部サービスへの送信はしない"))
                    #expect(prompt.contains("カレントディレクトリの資料") == linked)
                    #expect(!prompt.contains("事実は文字起こしにある内容だけ"))
                    #expect(!prompt.contains("主張は文字起こしの発言に基づかせ"))
                    #expect(!prompt.contains("無ければ「(なし)」"))
                    if case .fresh = continuity {
                        #expect(prompt.contains("前の提案の例"))
                    } else {
                        #expect(!prompt.contains("前の提案の例"))
                    }
                }
            }
        }
    }

    @Test func 記録と提案を分けて混合質問に答える() {
        let prompt = Analyzer.buildPrompt(
            question: "参加費は決まった？未定ならどう決める？", priorConversation: nil,
            continuity: .fresh, hasReferenceFolder: false, decisionContext: "議題の索引",
            meetingDate: "2026-12-01", includesPriorMeetings: true, scope: .pastSession)
        #expect(prompt.contains("事実確認と相談が混ざっていれば両方に答える"))
        #expect(prompt.contains("記録にないことを「未決定」と断言しない"))
        #expect(prompt.contains("利用者が記録だけを求めた場合はその範囲を守る"))
        #expect(prompt.contains("代表的な発言や資料を最大4件"))
        #expect(prompt.contains("各項目への根拠の提示を指定されたら、その依頼を優先"))
        #expect(prompt.contains("試算を頼まれたら前提を明示して計算する"))
        #expect(!prompt.contains("実測値だけ"))
        #expect(prompt.contains("一般的な質問や文案だけの依頼では、この見出しごと省く"))
        #expect(prompt.contains("次回までに何をすればいいか"))
        #expect(prompt.contains("```decision-history"))
        #expect(prompt.contains("```promises"))
        #expect(prompt.contains("```deadlines"))
    }

    @Test func 質問なしの調査には会議外の提案を混ぜない() {
        for question in [nil, "", "  \n"] as [String?] {
            let prompt = Analyzer.buildPrompt(
                question: question, priorConversation: nil, continuity: .fresh,
                hasReferenceFolder: false, scope: .live)
            #expect(prompt.contains("会議で明示されていない要件を推測で補わない"))
            #expect(!prompt.contains("一般知識"))
            #expect(!prompt.contains("新しい案や具体例"))
        }
    }
}
