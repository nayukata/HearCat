import Foundation

enum ChatSubmission: Equatable {
    case question(String)
    case followUp(String)

    init?(state: CodeImpactAnalysisState, draft: String, choice: String?) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        switch state {
        case .analyzing, .requiresConsent:
            return nil
        case .idle, .failed:
            guard !text.isEmpty else { return nil }
            self = .question(text)
        case .completed:
            let answer = text.isEmpty
                ? (choice ?? "").trimmingCharacters(in: .whitespacesAndNewlines) : text
            guard !answer.isEmpty else { return nil }
            self = .followUp(answer)
        }
    }
}
