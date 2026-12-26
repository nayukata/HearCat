import Testing
@testable import HearCatApp

struct ChatSubmissionTests {
    @Test func 空白では調査を始めない() {
        for state in [CodeImpactAnalysisState.idle, .completed(.claude), .failed("error")] {
            #expect(ChatSubmission(state: state, draft: " \n　", choice: nil) == nil)
        }
    }

    @Test func 回答中と同意待ちには送信しない() {
        for state in [CodeImpactAnalysisState.analyzing(.codex), .requiresConsent(.claude)] {
            #expect(ChatSubmission(state: state, draft: "次の質問", choice: "はい") == nil)
        }
    }

    @Test func 選択肢より入力した質問を優先する() {
        let state = CodeImpactAnalysisState.completed(.codex)
        #expect(ChatSubmission(state: state, draft: "", choice: "はい") == .followUp("はい"))
        #expect(ChatSubmission(state: state, draft: " 他には？ ", choice: "はい") == .followUp("他には？"))
        #expect(ChatSubmission(state: .idle, draft: "", choice: "はい") == nil)
    }

    @Test func 長い質問でも改行を保つ() {
        let text = String(repeating: "誰が？\n", count: 500) + "いつまで？"
        #expect(ChatSubmission(state: .failed("error"), draft: text, choice: nil) == .question(text))
    }
}
