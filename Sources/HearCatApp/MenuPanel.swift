import AppKit
import HearCatKit
import SwiftUI

/// メニューバーから開くパネル。開始/停止・トグル・入力メーターをここに集約する。
/// (MenuBarExtra の .window スタイルで表示するリッチ版メニュー)
struct MenuPanel: View {
    @Environment(\.colorScheme) private var colorScheme
    let model: AppModel

    /// 「まだ決まっていないこと」カードの中身。UnresolvedDecisionsCard 側に
    /// .task を置くと、初期状態(pendingDecisions 空)では Group が EmptyView に
    /// 解決され、EmptyView に付いた .task/.onAppear は発火しないため
    /// 一度も読み込みが走らない(実機で再現済み)。activeSection の外側 VStack は
    /// セッション中は必ず実体を持つため、ここに .task を置いて確実に発火させる。
    @State private var pendingDecisions: [PendingDecision] = []

    var body: some View {
        let clay = model.settings.isClay
        return VStack(alignment: .leading, spacing: clay ? 10 : 0) {
            header
                .padding(.horizontal, clay ? 4 : 14)
                .padding(.top, clay ? 2 : 12)
                .padding(.bottom, clay ? 0 : 10)
            if !model.healthIssues.isEmpty {
                healthBannerSection
                    .padding(.horizontal, clay ? 0 : 14)
                    .padding(.bottom, clay ? 0 : 10)
            }
            if !clay { divider }
            Group {
                if model.status.active {
                    activeSection
                } else {
                    idleSection
                }
            }
            .padding(clay ? 0 : 14)
            if let error = model.lastError {
                if !clay { divider }
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(HCFont.caption)
                    .foregroundStyle(.orange)
                    // MenuBarExtra(.window) は中身の理想サイズで窓の高さを決めるため、
                    // 理想 1 行の Text は折り返されず末尾が省略される。縦だけ実寸で確保する。
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, clay ? 4 : 14)
                    .padding(.vertical, clay ? 0 : 8)
            }
            if !clay { divider }
            footer
                .padding(.horizontal, clay ? 0 : 14)
                .padding(.vertical, clay ? 0 : 8)
        }
        .padding(clay ? 14 : 0)
        .frame(width: clay ? 320 : 300)
        .background(clay ? HCClay.ground : HCColor.panel)
        .tint(clay ? HCClay.primary : HCColor.accent)
        .background(WindowAccessor { window in
            model.adoptPanelWindow(window)
        })
        // initial: true で初回表示から流し込む。窓の解決(WindowAccessor は非同期)と
        // どちらが先でも、モデル側で最後の値が適用される。
        .onChange(of: colorScheme, initial: true) { _, scheme in
            model.panelSchemeChanged(isDark: scheme == .dark)
        }
    }

    private var divider: some View {
        Rectangle().fill(HCColor.lift(0.1)).frame(height: 1)
    }

    private var rowDivider: some View {
        Rectangle().fill(HCClay.hairline).frame(height: 1)
    }

    // MARK: - ヘッダー

    private var header: some View {
        HStack(spacing: 9) {
            // マークが塗り1枚になったので、稼働中と待機の差は明度で付ける。
            HCLogoShape()
                .fill(
                    model.status.active
                        ? hcSkin(clay: HCClay.text, standard: HCColor.textPrimary)
                        : hcSkin(clay: HCClay.subText, standard: HCColor.textDim),
                    style: FillStyle(eoFill: true))
                .frame(width: 17, height: 17)
            Text("HearCat")
                .font(HCFont.brand)
                .foregroundStyle(hcSkin(clay: HCClay.text, standard: HCColor.textPrimary))
            Spacer()
            if model.status.active, let startedAt = model.status.startedAt {
                // 経過時間。Text(_:style: .timer) が毎秒勝手に進んでくれる。
                Text(startedAt, style: .timer)
                    .font(HCFont.monospacedDigit(.subheadline))
                    .foregroundStyle(hcSkin(clay: HCClay.subText, standard: HCColor.textDim))
                    .clayBadge()
            } else {
                Text("待機中")
                    .font(HCFont.subheadline)
                    .foregroundStyle(hcSkin(clay: HCClay.subText, standard: HCColor.textDim))
                    .clayBadge()
            }
        }
    }

    // MARK: - 異常バナー

    /// いま伝えるべき異常をすべて縦に並べる。複数同時にあり得るので個別に畳む/消せる。
    private var healthBannerSection: some View {
        VStack(spacing: 8) {
            ForEach(model.healthIssues) { issue in
                HealthIssueBanner(
                    issue: issue,
                    isOngoing: model.isOngoing(issue),
                    isCollapsed: model.collapsedHealthIssues.contains(issue.kind),
                    onToggleCollapsed: {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            model.toggleHealthIssueCollapsed(issue)
                        }
                    },
                    onDismiss: { model.dismissHealthIssue(issue) })
            }
        }
    }

    // MARK: - 待機中

    private var idleSection: some View {
        let clay = model.settings.isClay
        return VStack(spacing: 10) {
            // 標準は直前のセッション・スイッチ・開始ボタンの順、クレイは開始ボタンを先頭に置く。
            if clay {
                startButton
                savingDestinationRow.modifier(PanelCard(fillsWidth: true, standardSurface: false))
                idleToggles(clay: true).modifier(PanelCard(fillsWidth: true, standardSurface: false))
                    .skinToggleStyle()
                if let recent = model.recentlyEndedSession {
                    recentSessionCard(recent)
                }
            } else {
                if let recent = model.recentlyEndedSession {
                    recentSessionCard(recent)
                }
                idleToggles(clay: false)
                    .skinToggleStyle()
                startButton
                savingDestinationRow
            }
        }
        .disabled(model.busy)
    }

    /// 開始前の操作は、次に始める組み合わせとして保存される(進行中の操作は保存されない)。
    private func idleToggles(clay: Bool) -> some View {
        VStack(spacing: clay ? 10 : 12) {
            toggleRow("録音", isOn: startBinding(\.lastStartRecord))
            if clay { rowDivider }
            toggleRow("文字起こし", isOn: startBinding(\.lastStartTranscribe))
            if clay { rowDivider }
            toggleRow("録画", isOn: startBinding(\.lastStartScreen))
        }
    }

    /// 大きい開始ボタン。3つともオフのときは、始めても何も残らないので押せなくする。
    private var startButton: some View {
        Button {
            Task { await model.startSession(with: model.settings.lastStartSelection) }
        } label: {
            Label("開始する", systemImage: "record.circle")
                .frame(maxWidth: .infinity)
        }
        .skinButtonStyle(.primaryLarge, clay: .primaryLarge)
        .disabled(model.settings.lastStartSelection.isEmpty)
    }

    private func startBinding(_ keyPath: ReferenceWritableKeyPath<AppSettings, Bool>) -> Binding<Bool> {
        Binding(
            get: { model.settings[keyPath: keyPath] },
            set: { model.settings[keyPath: keyPath] = $0 })
    }

    /// 直前に終わったセッションへ戻るための行。停止したあと画面上では何も起きないため、
    /// 記録の終わりと「見返す」入口をここで繋ぐ。要約は停止から少し遅れて出来上がるので、
    /// 出来上がるまでは作成中であることを見せて、待てば要約が出ることを伝える。
    private func recentSessionCard(_ session: SessionInfo) -> some View {
        let awaitingSummary = model.isAwaitingSummary(session)
        let hasSummary = session.summaryURL != nil
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("直前のセッション")
                Spacer()
                Text(session.startDate.formatted(date: .omitted, time: .shortened))
            }
            .font(HCFont.caption)
            .foregroundStyle(hcSkin(clay: HCClay.subText, standard: HCColor.textDim))

            Text(session.name.isEmpty ? SessionRow.untitledPlaceholder : session.name)
                .font(HCFont.style(.callout, weight: .semibold))
                .foregroundStyle(hcSkin(clay: HCClay.text, standard: HCColor.textPrimary))
                .lineLimit(1)

            SessionGroupMenu(
                model: model, session: session,
                anchorWindow: { model.panelWindow },
                onMoved: { _ in })
                .font(HCFont.caption)

            if awaitingSummary {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("要約を作成中")
                }
                .font(HCFont.caption)
                .foregroundStyle(hcSkin(clay: HCClay.subText, standard: HCColor.textDim))
            }

            Button {
                model.showHistory(selecting: session.id)
            } label: {
                Label(
                    hasSummary ? "要約を見る" : "文字起こしを見る",
                    systemImage: hasSummary ? "list.bullet.rectangle" : "text.quote")
                    .frame(maxWidth: .infinity)
            }
            .skinButtonStyle(.secondary, clay: .secondary)
        }
        .modifier(PanelCard(fillsWidth: true, standardSurface: true))
    }

    /// 開始するセッションを入れるグループの選択。表示は「次のセッションが入る先」で、
    /// 保存先グループの確認・切替と資料フォルダ誘導を1行にまとめた控えめな行。
    /// 開始ボタンが主役なので、キャプション調のフォント・薄い色で脇役として添える。
    private var savingDestinationRow: some View {
        HStack(spacing: 4) {
            Text("保存先: ")
                .foregroundStyle(hcSkin(clay: HCClay.subText, standard: HCColor.textDim))

            // グループ名だけ本文色にして押せることを示す。この環境は Tab キーが
            // ボタンに止まらない設定のため、選択肢一覧は自前で組まず NSMenu 裏付けの
            // Menu にする(録画の行の対象選択と同じ理由)。
            Menu {
                // 素の Button の羅列だと選択中の印が出ない。Picker を入れ子にして、
                // 選択中項目へのチェックマーク描画をシステムに任せる。
                Picker("グループ", selection: groupBinding) {
                    Text("未分類").tag(String?.none)
                    ForEach(model.folders, id: \.self) { folder in
                        Text(folder).tag(String?.some(folder))
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                HStack(spacing: 2) {
                    Text(model.plannedFolder ?? "未分類")
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .medium))
                }
                .foregroundStyle(hcSkin(clay: HCClay.text, standard: HCColor.textPrimary))
                // 短いグループ名でも一定の幅を占め、後ろの資料フォルダ誘導の位置が
                // 名前の長さで動かないようにする。
                .frame(minWidth: 60, alignment: .leading)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            // 標準の矢印はラベル内の手動シェブロン(名前の後ろ)と二重になるため消す。
            // パネル全体の accent tint がラベルへ乗るのも、ここだけ本文色へ戻す。
            .menuIndicator(.hidden)
            .tint(model.settings.isClay ? HCClay.text : HCColor.textPrimary)
            // 行が狭いときはこのグループ名側から先に縮む(隣の固定文言は保つ)。
            .layoutPriority(-1)
            .pointingHandOnHover()

            if let target = referenceFolderLinkTarget {
                Text("・")
                    .foregroundStyle(hcSkin(clay: HCClay.subText, standard: HCColor.textDim))
                Button {
                    openReferenceFolderLink(target: target)
                } label: {
                    Text(target.label)
                        .underline(pattern: .dot)
                        // グループ名の最低幅と両立させる。幅が足りない極端な場面でも
                        // 2 行に折り返さず 1 行を維持する。
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .pointingHandOnHover()
                .foregroundStyle(hcSkin(clay: HCClay.subText, standard: HCColor.textDim))
            }
        }
        .font(HCFont.caption)
        // 行を左端に固定する。固定しないと VStack の中央寄せになり、グループ名の
        // 長さやリンクの有無で幅が変わるたびに行全体の位置がずれる。
        .frame(maxWidth: .infinity, alignment: .leading)
        // 今の予定に紐づくグループへ選択を寄せる。会議が始まっているのに
        // 前回のグループのままだと、そのまま開始して別のグループへ入ってしまう。
        .task {
            await model.syncGroupSelectionWithCurrentEvent()
            // 起動直後に検出が失敗していた場合の取り戻し(検出済みなら何もしない)。
            AgentCLIDetector.shared.detectIfNeeded()
        }
    }

    private var groupBinding: Binding<String?> {
        Binding(
            get: { model.plannedFolder },
            set: { model.selectFolder($0) })
    }

    /// 資料フォルダ紐付けの誘導を押した時の遷移先。既にグループを選んでいれば
    /// そのグループへ紐付けるだけ、「未分類」ならフォルダ選択から新規グループを作る
    /// (グループ機能を使っていないユーザーもこの導線に出会えるようにするため)。
    private enum ReferenceFolderLinkTarget {
        case existingGroup(String)
        case newGroupFromUnclassified

        /// 未分類から押した場合は紐付けだけで終わらず、選んだフォルダ名のグループが
        /// できて保存先もそこへ移る。起きることが違うので文言も分ける。
        var label: String {
            switch self {
            case .existingGroup: return "資料フォルダを紐付ける"
            case .newGroupFromUnclassified: return "フォルダを選んでグループを作成"
            }
        }
    }

    /// 資料フォルダの紐付けを勧める余地があるか。既に紐付け済みのグループでは出さない。
    /// エージェント CLI(claude/codex)がどちらも未検出なら紐付けても実益が無いため、
    /// 意味の無い項目を出さない(MainWindow.swift の同種の判定と同じ扱い)。
    private var referenceFolderLinkTarget: ReferenceFolderLinkTarget? {
        guard !AgentCLIDetector.shared.availableCLIs.isEmpty else { return nil }
        guard let folder = model.plannedFolder else {
            return .newGroupFromUnclassified
        }
        return model.settings.referenceFolders[folder] == nil ? .existingGroup(folder) : nil
    }

    /// 資料フォルダ誘導を押した時の遷移。このパネルはフォーカスが移ると閉じるため、
    /// パネルの親にはできない。貼り付け先を渡さず、FilePanel 側の保険
    /// (今フォーカスのあるスクリーンへ寄せる)に委ねる。
    private func openReferenceFolderLink(target: ReferenceFolderLinkTarget) {
        switch target {
        case .existingGroup(let folder):
            Task { await ReferenceFolderPicker.pick(forGroup: folder, from: nil) }
        case .newGroupFromUnclassified:
            // 選んだフォルダから新規グループを作り、次回からの既定グループにする。
            Task {
                guard let folder = await ReferenceFolderPicker.pickForNewGroup(from: nil)
                else { return }
                model.selectFolder(folder)
                model.refreshSessions()
            }
        }
    }

    // MARK: - セッション中

    private var activeSection: some View {
        let clay = model.settings.isClay
        return VStack(alignment: .leading, spacing: clay ? 10 : 12) {
            // 保存先グループはセッション中に変えられないため、確認のためだけに出す。
            activeFolderLabel
                .modifier(PanelCard(fillsWidth: true, standardSurface: false))

            if let folder = model.activeSessionFolder, !pendingDecisions.isEmpty {
                UnresolvedDecisionsCard(
                    model: model, folder: folder, pendingDecisions: pendingDecisions)
            }

            VStack(spacing: clay ? 10 : 12) {
                toggleRow("録音", isOn: recordingBinding)
                if clay { rowDivider }
                toggleRow("文字起こし", isOn: transcribingBinding)
                if clay { rowDivider }
                screenRow
            }
            .modifier(PanelCard(fillsWidth: true, standardSurface: false))

            VStack(alignment: .leading, spacing: clay ? 8 : 6) {
                meterRow(label: "自分", level: { model.micLevel })
                if model.status.systemAudioError == nil {
                    meterRow(label: "相手", level: { model.systemLevel })
                }
            }
            .padding(.top, clay ? 0 : 2)
            .modifier(PanelCard(fillsWidth: true, standardSurface: false))

            if model.status.systemAudioError != nil {
                Label("相手の音声: 取得できていません", systemImage: "speaker.slash")
                    .font(HCFont.caption)
                    .foregroundStyle(.orange)
                    .help(model.status.systemAudioError ?? "")
            }

            Button {
                model.showLiveSession(.main)
            } label: {
                Label("文字起こしを見る", systemImage: "text.quote")
                    .frame(maxWidth: .infinity)
            }
            .skinButtonStyle(.primaryLarge, clay: .primaryLarge)

            if hasCodeImpactAgent {
                Button {
                    model.showLiveSession(.chat)
                } label: {
                    Label("AI チャット", systemImage: "bubble.left.and.bubble.right")
                        .frame(maxWidth: .infinity)
                }
                .skinButtonStyle(.secondary, clay: .secondary)
                .disabled(!model.status.transcribing)
            }

            Button(role: .destructive) {
                Task { await model.stopSession() }
            } label: {
                Label("セッションを停止", systemImage: "stop.circle")
                    .frame(maxWidth: .infinity)
            }
            .skinButtonStyle(.secondary, clay: .secondary)
            .disabled(model.busy)
        }
        .skinToggleStyle()
        // body は状態変化のたびに再評価されるため、decisions.json の読み込みは
        // ここへ切り出し、.task(id:) で folder が変わった時だけ読んで @State に保つ
        // (body 内で毎回ディスクを読まない)。セッション中に決定記録が変わる頻度は
        // 低いため、パネルを開き直した時に読み直せば十分で、ファイル監視までは行わない。
        .task(id: model.activeSessionFolder) {
            guard let folder = model.activeSessionFolder else {
                pendingDecisions = []
                return
            }
            let log = DecisionLogStore.loadOrEmpty(folder: folder)
            pendingDecisions = log.unresolvedTopics().compactMap { topic in
                topic.current.map { PendingDecision(topic: topic, current: $0) }
            }
        }
    }

    private var activeFolderLabel: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder")
            Text(model.activeSessionFolder ?? "未分類")
        }
        .font(HCFont.caption)
        .foregroundStyle(hcSkin(clay: HCClay.subText, standard: HCColor.textDim))
    }

    /// ラベル左・スイッチ右端のトグル行。スイッチの縦の列を揃える。
    private func toggleRow(_ label: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(label)
                .clayForeground(HCClay.text)
            Spacer()
            Toggle(label, isOn: isOn)
                .labelsHidden()
                .pointingHandOnHover()
        }
    }

    /// 録画の行。録画中は対象の名前を出し、押すと選び直せる。選択画面が開いている間は、
    /// 選ばれるまで録画が始まっていないことをここで伝え続ける。
    private var screenRow: some View {
        HStack(spacing: 8) {
            Text("録画")
                .clayForeground(HCClay.text)
            if model.screenPhase == .choosing {
                Text("対象を選んでください")
                    .font(HCFont.caption)
                    .foregroundStyle(hcSkin(clay: HCClay.subText, standard: HCColor.textDim))
            } else if model.screenSwitchOn, let label = model.screenTargetLabel {
                screenTargetMenu(label: label)
            }
            Spacer()
            Toggle("録画", isOn: screenBinding)
                .labelsHidden()
                .pointingHandOnHover()
        }
    }

    /// 録画の対象の名前と、選び直しの入口。この環境は Tab キーがボタンに止まらない設定の
    /// ため、選択肢の一覧は自前で組まず NSMenu 裏付けの Menu にする。
    private func screenTargetMenu(label: String) -> some View {
        Menu {
            Button("対象を選び直す…") { model.chooseScreenTarget() }
        } label: {
            HStack(spacing: 2) {
                Text(label)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .medium))
            }
            .foregroundStyle(hcSkin(clay: HCClay.text, standard: HCColor.textPrimary))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .tint(model.settings.isClay ? HCClay.text : HCColor.textPrimary)
        .font(HCFont.caption)
        // 長いウィンドウ名でスイッチが押し出されないよう、名前の側を縮める。
        .frame(maxWidth: 160, alignment: .leading)
        .pointingHandOnHover()
    }

    /// 水準はクロージャで渡し、LevelMeter の body の中で読む。ここで値を読むと
    /// 水準が変わるたびにパネル全体の body が再評価される。
    private func meterRow(label: String, level: @escaping () -> Float) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(HCFont.caption)
                .foregroundStyle(hcSkin(clay: HCClay.subText, standard: HCColor.textDim))
                .frame(width: 28, alignment: .leading)
            LevelMeter(level: level)
        }
    }

    // MARK: - フッター

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                model.showHistory()
            } label: {
                Label("履歴", systemImage: "clock.arrow.circlepath")
                    .frame(maxWidth: .infinity)
            }
            Button {
                model.showSettings()
            } label: {
                Label("設定", systemImage: "gearshape")
                    .frame(maxWidth: .infinity)
            }
            // 終了は誤クリック1回で押されないよう、他の操作と同列には置かず
            // メニューの奥(NSMenu 裏付けの Menu)に隔離する。
            Menu {
                Button("HearCat を終了", role: .destructive) {
                    NSApp.terminate(nil)
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.button)
        }
        .skinButtonStyle(.secondary, clay: .secondary)
    }

    private var recordingBinding: Binding<Bool> {
        Binding(
            get: { model.status.recording },
            set: { model.setRecording($0) })
    }

    private var screenBinding: Binding<Bool> {
        Binding(
            get: { model.screenSwitchOn },
            set: { model.setScreenRecording($0) })
    }

    private var transcribingBinding: Binding<Bool> {
        Binding(
            get: { model.status.transcribing },
            set: { model.setTranscribing($0) })
    }
}

/// 議題1件ぶんの表示用の中間形。DecisionTopic.current は Optional なので、
/// 「current が無い(=history 空)議題は未決の対象にならない」を読み込み時点で
/// 確定させ、行の描画側では force unwrap しなくて済むようにする。
///
/// 読み込み(MenuPanel.activeSection の .task)と表示(UnresolvedDecisionsCard)の
/// 両方から参照するため、MenuPanel 直下の fileprivate な型として置く。
fileprivate struct PendingDecision: Identifiable {
    let topic: DecisionTopic
    let current: DecisionEntry
    var id: String { topic.id }
}

/// 「開始 30 秒ブリーフ」。セッション中、その保存先グループに未決(保留/仮)の議題が
/// 残っている場合だけ、活動セクションの折り込みグループ行の直下に出す。会議に入ってすぐ
/// 「前回までに決まっていないこと」を思い出せるようにするための入口で、経緯そのものは
/// ここでは見せず、履歴ウィンドウの「決まったこと」タブへ委ねる。
///
/// 表示専用のビュー。decisions.json の読み込みは MenuPanel.activeSection 側の
/// .task(id:) で行い、結果をここへ引数で渡す(このビュー自身に .task を持たせると、
/// 初期状態で pendingDecisions が空 → 呼び出し側の Group が EmptyView に解決され、
/// EmptyView に付いた .task/.onAppear は発火しない罠を踏む)。
private struct UnresolvedDecisionsCard: View {
    let model: AppModel
    let folder: String
    let pendingDecisions: [PendingDecision]

    private static let maxVisibleRows = 3

    var body: some View {
        card
    }

    private var card: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                PawPrintShape()
                    .fill(hcSkin(clay: HCClay.primary, standard: HCColor.accent))
                    .frame(width: 12, height: 12)
                Text("まだ決まっていないこと")
                    .font(HCFont.style(.subheadline, weight: .bold))
                    .foregroundStyle(hcSkin(clay: HCClay.subText, standard: HCColor.textDim))
                Spacer()
            }

            VStack(spacing: 6) {
                ForEach(pendingDecisions.prefix(Self.maxVisibleRows)) { decision in
                    topicRow(decision)
                }
            }

            if pendingDecisions.count > Self.maxVisibleRows {
                Text("ほか \(pendingDecisions.count - Self.maxVisibleRows) 件")
                    .font(HCFont.caption)
                    .foregroundStyle(hcSkin(clay: HCClay.subText, standard: HCColor.textDim))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Button {
                model.showHistory(selecting: MainWindow.groupSelectionTag(folder))
            } label: {
                Text("経緯を開く")
                    .font(HCFont.callout)
                    .foregroundStyle(hcSkin(clay: HCClay.text, standard: HCColor.accentText))
                    .underline(model.settings.isClay)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .pointingHandOnHover()
        }
        .modifier(PanelCard(fillsWidth: false, standardSurface: true))
    }

    private func topicRow(_ decision: PendingDecision) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(decision.topic.title)
                .font(HCFont.callout)
                .foregroundStyle(hcSkin(clay: HCClay.text, standard: HCColor.textBody))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                Text(decision.current.text)
                    .font(HCFont.caption)
                    .foregroundStyle(hcSkin(clay: HCClay.subText, standard: HCColor.textDim))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 6)
                DecisionStatusChip(status: decision.current.status)
                Text(HCDate.list.string(from: decision.current.recordedAt))
                    .font(HCFont.monospacedDigit(.caption1))
                    .foregroundStyle(hcSkin(clay: HCClay.subText, standard: HCColor.textDim))
                    .frame(width: 40, alignment: .trailing)
            }
        }
    }
}

/// 入力レベル(RMS)を dB に直して出す横バー。
struct LevelMeter: View {
    let level: () -> Float

    var body: some View {
        let clay = AppSettings.shared.isClay
        let level = level()
        let normalized = Self.normalized(level)
        return GeometryReader { geo in
            ZStack(alignment: .leading) {
                // 高さ 8 では内側の影が潰れるため、クレイの溝は単色にする。
                Capsule().fill(clay ? HCClay.troughFill : HCColor.lift(0.12))
                Capsule().fill(clay ? HCClay.primary : HCColor.accent)
                    .frame(width: max(0, geo.size.width * normalized))
            }
        }
        .frame(height: clay ? 8 : 5)
        .animation(.linear(duration: 0.1), value: level)
    }

    /// RMS を -60dB〜0dB のレンジで 0〜1 に写す(耳の感覚に近い対数スケール)。
    private static func normalized(_ level: Float) -> CGFloat {
        guard level > 0 else { return 0 }
        let db = 20 * log10(level)
        return CGFloat(min(1, max(0, (db + 60) / 60)))
    }
}

/// パネル内のカードの面。クレイは浮いた面。標準は standardSurface のときだけ薄く持ち上げた面、
/// そうでなければ何も足さない(標準では面にまとめない所がある)。
private struct PanelCard: ViewModifier {
    let fillsWidth: Bool
    let standardSurface: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if AppSettings.shared.isClay {
            if fillsWidth {
                content
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .clay(radius: HCClay.radiusCard)
            } else {
                content
                    .padding(12)
                    .clay(radius: HCClay.radiusCard)
            }
        } else if standardSurface {
            content
                .padding(10)
                .background(
                    HCRadius.shape(HCRadius.card)
                        .fill(HCColor.lift(0.06)))
        } else {
            content
        }
    }
}
