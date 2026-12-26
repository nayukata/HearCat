import HearCatKit
import SwiftUI

/// 時刻チップ。押すと文字起こしのその行へ飛ぶ。表示は経過時間、飛び先は壁時計(revealTranscript の物差し)。
struct PanelTimeChip: View {
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(HCFont.monospaced(size: 10.5))
                .foregroundStyle(HCSkinColor.accentText)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .skinChip(standardRadius: HCRadius.chip)
        }
        .buttonStyle(.plain)
        .pointingHandOnHover()
    }
}

/// 文字起こしも決まったことも出せない対象(グループ全体)や、まだ何も無い状態の案内。
private struct PanelNotice: View {
    let icon: String
    let title: String
    var detail: String?
    /// 親が既に左右の余白を持っているときは false。
    var inset = true

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(HCFont.title3)
                .foregroundStyle(HCSkinColor.accentText)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(HCFont.style(.subheadline, weight: .semibold))
                    .foregroundStyle(HCSkinColor.textPrimary)
                if let detail {
                    Text(detail)
                        .font(HCFont.callout)
                        .foregroundStyle(HCSkinColor.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, inset ? 24 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 決まったことタブ

/// ライブ対象は押したときだけ AI にまとめさせ、保存済みセッションは記録済みの決まったことを並べる。
struct PanelDecisionsTab: View {
    let model: AppModel
    @State private var savedRows: [DecisionRow] = []
    @State private var carriedOver: [DecisionTopic] = []

    let session: SessionInfo?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let session { savedContent(session) } else { liveContent }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: session?.id ?? model.activeSessionFolder) { await loadRecorded() }
    }

    // MARK: 保存済みセッション

    @ViewBuilder
    private func savedContent(_ session: SessionInfo) -> some View {
        if savedRows.isEmpty {
            Text("このセッションで決まったことの記録はありません。")
                .font(HCFont.callout)
                .foregroundStyle(HCSkinColor.textDim)
        } else {
            sectionLabel("この会議で決まった・変わったこと")
            let start = session.startDate
            ForEach(savedRows) { row in
                decisionCard(
                    dot: row.status, title: row.title, detail: row.currentText,
                    chip: row.timeSeconds.map { seconds in
                        (Self.elapsed(seconds), {
                            model.transcriptRevealRequest = TranscriptRevealRequest(
                                sessionID: session.id, time: TranscriptWriter.timeString(
                                    from: start.addingTimeInterval(TimeInterval(seconds))))
                        })
                    })
            }
        }
    }

    // MARK: ライブ

    /// 別の会議や終了後に作ったまとめは「ライブ」として出さない。
    private var briefState: MeetingBriefState {
        if case .done = model.meetingBriefState, !model.meetingBriefMatchesLiveSession {
            return .idle
        }
        return model.meetingBriefState
    }

    @ViewBuilder
    private var liveContent: some View {
        if model.status.active {
            briefControls
            if case .done(let brief, let trimmed) = briefState {
                briefSections(brief, trimmed: trimmed)
            }
        } else {
            // 記録していないあいだはまとめる材料が無い。ボタンは出さない。
            PanelNotice(
                icon: "waveform.slash", title: "文字起こし中のセッションがありません", inset: false)
        }
        if !carriedOver.isEmpty {
            sectionLabel("これまでの会議から持ち越し").padding(.top, 10)
            ForEach(carriedOver, id: \.id) { topic in
                if let current = topic.current {
                    decisionCard(dot: current.status, title: topic.title, detail: current.text, chip: nil)
                }
            }
        }
    }

    @ViewBuilder
    private var briefControls: some View {
        switch briefState {
        case .idle, .done:
            HStack(spacing: 10) {
                Button(isDone ? "もう一度まとめる" : "ここまでをまとめる") {
                    model.requestMeetingBrief()
                }
                .skinButtonStyle(.secondary, clay: .secondary)
                .controlSize(.small)
                if !isDone {
                    Text("押したときだけ、ここまでの文字起こしから AI が抜き出します。")
                        .font(HCFont.caption)
                        .foregroundStyle(HCSkinColor.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        case .needsConsent(let cli):
            VStack(alignment: .leading, spacing: 8) {
                Text("文字起こしを \(cli.displayName) が読み取ってまとめます。初回のみ確認が必要です。コードは変更しません。")
                    .font(HCFont.callout)
                    .foregroundStyle(HCSkinColor.textDim)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("同意してまとめる") { model.confirmMeetingBrief(using: cli) }
                        .clayPrimaryButton()
                        .buttonStyle(.hcPrimary)
                    Button("やめる") { model.cancelMeetingBrief(discardResult: true) }
                        .buttonStyle(.plain)
                        .foregroundStyle(HCSkinColor.textBody)
                        .pointingHandOnHover()
                }
            }
        case .running(let cli):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("\(cli.displayName) がここまでをまとめています…")
                    .font(HCFont.callout)
                    .foregroundStyle(HCSkinColor.textDim)
                Spacer()
                Button("中止") { model.cancelMeetingBrief() }
                    .buttonStyle(.plain)
                    .foregroundStyle(HCSkinColor.textBody)
                    .pointingHandOnHover()
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 8) {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(HCFont.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Button("もう一度試す") { model.requestMeetingBrief() }
                    .skinButtonStyle(.secondary, clay: .secondary)
                    .controlSize(.small)
            }
        }
    }

    private var isDone: Bool {
        if case .done = briefState { return true }
        return false
    }

    @ViewBuilder
    private func briefSections(_ brief: MeetingBrief, trimmed: MeetingBriefTrim?) -> some View {
        let start = model.liveSessionStartDate
        if let trimmed {
            Text(
                trimmed.minutes.map { "長いので、直近の約 \($0) 分だけをまとめました。" }
                    ?? "長いので、直近の部分だけをまとめました。"
            )
            .font(HCFont.caption)
            .foregroundStyle(HCSkinColor.textDim)
        }
        if brief.isEmpty {
            Text("ここまでに、決まったことも、保留になっていることも見つかりませんでした。")
                .font(HCFont.callout)
                .foregroundStyle(HCSkinColor.textDim)
                .padding(.top, 6)
        }
        if !brief.decided.isEmpty {
            sectionLabel("この会議で決まったこと").padding(.top, 6)
            ForEach(Array(brief.decided.enumerated()), id: \.offset) { _, item in
                briefCard(item, decided: true, start: start)
            }
        }
        if !brief.open.isEmpty {
            sectionLabel("まだ決まっていないこと").padding(.top, 10)
            ForEach(Array(brief.open.enumerated()), id: \.offset) { _, item in
                briefCard(item, decided: false, start: start)
            }
        }
    }

    private func briefCard(_ item: MeetingBrief.Item, decided: Bool, start: Date?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            statusDot(decided: decided)
            Text(item.text)
                .font(HCFont.body)
                .foregroundStyle(HCSkinColor.textBody)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            if let time = item.time {
                PanelTimeChip(label: Self.chipLabel(forWallClock: time, start: start)) {
                    model.transcriptRevealRequest = TranscriptRevealRequest(sessionID: MainWindow.liveID, time: time)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .skinSurface(
            standardRadius: HCRadius.card, clayRadius: HCClay.radiusRow)
    }

    private func decisionCard(
        dot status: DecisionStatus, title: String, detail: String,
        chip: (label: String, action: () -> Void)?
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            statusDot(decided: status == .confirmed)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(HCFont.style(.body, weight: .semibold))
                    .foregroundStyle(HCSkinColor.textPrimary)
                Text(detail)
                    .font(HCFont.callout)
                    .foregroundStyle(HCSkinColor.textDim)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            DecisionStatusChip(status: status)
            if let chip {
                PanelTimeChip(label: chip.label, action: chip.action)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .skinSurface(
            standardRadius: HCRadius.card, clayRadius: HCClay.radiusRow)
    }

    private func statusDot(decided: Bool) -> some View {
        Group {
            if decided {
                Circle().fill(HCColor.confirmedTextLight)
            } else {
                Circle().stroke(HCColor.textDeeper, lineWidth: 1.5)
            }
        }
        .frame(width: 7, height: 7)
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(HCFont.caption)
            .foregroundStyle(HCColor.textDeeper)
    }

    private static func elapsed(_ seconds: Int) -> String {
        String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    /// 表示は経過時間、飛び先は壁時計。開始時刻が引けない・変換できないときは壁時計のまま出す。
    private static func chipLabel(forWallClock time: String, start: Date?) -> String {
        guard let start,
            let offset = TranscriptParser.offsetSeconds(
                forWallClock: time, sessionStart: start, allowDayCrossing: false)
        else { return time }
        return elapsed(offset)
    }

    /// 記録済みの決まったことを読む。保存済みセッションはそのセッション由来の行、
    /// ライブは所属グループから持ち越している未決。壊れた記録は画面を塞がず空のままにする。
    private func loadRecorded() async {
        if let session {
            guard let folder = session.folder,
                let log = try? DecisionLogStore.load(folder: folder)
            else {
                savedRows = []
                return
            }
            savedRows = DecisionRow.rows(
                from: log, sessionDirectoryName: session.directory.lastPathComponent)
            return
        }
        guard let folder = model.activeSessionFolder else {
            carriedOver = []
            return
        }
        carriedOver = DecisionLogStore.loadOrEmpty(folder: folder).unresolvedTopics()
    }
}
