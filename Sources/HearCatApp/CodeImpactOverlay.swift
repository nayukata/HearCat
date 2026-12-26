import AppKit
import HearCatKit
import Observation
import SwiftUI
import os

/// 「クリックしても反応しない」報告の切り分け用。セクション開閉など、パネル内の
/// クリックが実際に届いているかをログで確定させるためだけに使う。
private let codeImpactOverlayLogger = Logger(
    subsystem: SessionStore.bundleIdentifier, category: "code-impact-overlay")

struct CodeImpactAskPane: View {
    let model: AppModel
    let active: Bool
    @State private var awayFromBottom = false
    @State private var interruptedQuestion: String?
    @State private var scrollRevision = 0
    @State private var scrolling = false
    @State private var followOwnSubmission = false
    /// 入力欄(NSTextView)のフォーカス。どの SwiftUI ビューにも .focused で結ばないので @FocusState ではなく
    /// 通常の状態で持つ(結ばない @FocusState は、通常のウィンドウで SwiftUI に false へ戻されうる)。
    @State private var inputFocused: Bool = false

    /// Cmd+F のページ内検索バーを表示中か。履歴画面(SessionDetailView)と同じ流儀。
    @State private var searchBarVisible = false
    @State private var searchQuery = ""
    @FocusState private var searchFieldFocused: Bool
    /// 検索語に一致したターンの ID。ヒットはターン単位(同一ターン内の複数ヒットは1件に畳む)。
    /// 検索対象は codeImpactTurns(確定ターン)のみ。ストリーミング中の進行中ターンは、
    /// 本文が刻々と変わるため対象に含めない。
    @State private var searchMatchTurnIDs: [UUID] = []
    /// searchMatchTurnIDs 内での現在位置。0件、または未検索なら nil。
    @State private var currentMatchOrdinal: Int?
    /// Cmd+F・検索バー表示中の Cmd+G 系を拾う監視。この画面が表示されている間ずっと張る。
    @State private var searchKeyMonitor: Any?
    /// ヒットターンへの収束スクロールを実行中のタスク。新しいジャンプが割り込んだら
    /// 前回分をキャンセルする(RevealCoordinator.reveal と同じ理屈。ただし RevealCoordinator
    /// 自体はフェード点灯の演出込みの型のため流用しない)。
    @State private var searchScrollTask: Task<Void, Never>?
    /// turnsScrollView(ScrollViewReader)が持つ proxy。検索ジャンプに使う。turnsScrollView は
    /// content の switch で analyzing/completed のときだけ存在するビューのため、それ以外の
    /// 状態(idle 等)ではセットされない(その間は検索してもジャンプ先が無いだけ)。
    @State private var turnsScrollProxy: ScrollViewProxy?

    private var inputText: Binding<String> {
        Binding(get: { model.codeImpactChatDraft }, set: { model.codeImpactChatDraft = $0 })
    }

    private var clay: Bool { model.settings.isClay }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !clay { Rectangle().fill(HCSkinColor.divider).frame(height: 1) }
            if active { searchBar }
            content
                .padding(.top, 8)
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if active {
                if !clay { Rectangle().fill(HCSkinColor.divider).frame(height: 1) }
                VStack(alignment: .leading, spacing: 6) {
                    interruptedQuestionRow
                    inputField
                    keyHintRow
                }
                .padding(.horizontal, 24)
                .padding(.top, 12)
                .padding(.bottom, 10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: active, initial: true) {
            if active {
                inputFocused = true
                installSearchKeyMonitor()
            } else {
                closeSearch()
                inputFocused = false
                removeSearchKeyMonitor()
            }
        }
        .onDisappear {
            searchScrollTask?.cancel()
            removeSearchKeyMonitor()
        }
        .onChange(of: searchQuery) { updateSearchMatches() }
        .onChange(of: model.codeImpactTurns.map(\.id)) {
            if searchBarVisible { updateSearchMatches() }
        }
        .onChange(of: model.codeImpactInputFocusRequest) { inputFocused = true }
    }

    // MARK: - 検索

    /// Cmd+F で開くページ内検索バー。見た目は履歴画面(SessionDetailView)の検索バーに合わせる。
    /// 検索対象は codeImpactTurns の質問文・回答本文(Markdown の生文字列としての単純一致)。
    @ViewBuilder
    private var searchBar: some View {
        if searchBarVisible {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(HCSkinColor.textDim)
                    TextField("質問と回答を検索", text: $searchQuery)
                        .textFieldStyle(.plain)
                        .focused($searchFieldFocused)
                        .onSubmit {
                            let backwards = NSEvent.modifierFlags.contains(.shift)
                            jumpToMatch(direction: backwards ? -1 : 1)
                        }
                    Text(searchMatchCountLabel)
                        .font(HCFont.caption)
                        .foregroundStyle(HCSkinColor.textDim)
                        .fixedSize()
                    Button {
                        jumpToMatch(direction: -1)
                    } label: {
                        Image(systemName: "chevron.up")
                    }
                    .disabled(searchMatchTurnIDs.isEmpty)
                    .pointingHandOnHover(disabled: searchMatchTurnIDs.isEmpty)
                    Button {
                        jumpToMatch(direction: 1)
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .disabled(searchMatchTurnIDs.isEmpty)
                    .pointingHandOnHover(disabled: searchMatchTurnIDs.isEmpty)
                    Button {
                        closeSearch()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .pointingHandOnHover()
                }
                .buttonStyle(.plain)
                .controlSize(.small)
                .foregroundStyle(HCSkinColor.textDim)
                .skinSearchBarChrome(standardHorizontal: 24)
                if !clay { Rectangle().fill(HCSkinColor.divider).frame(height: 1) }
            }
        }
    }

    private var searchMatchCountLabel: String {
        guard !searchMatchTurnIDs.isEmpty else { return "0 件" }
        let ordinal = (currentMatchOrdinal ?? 0) + 1
        return "\(searchMatchTurnIDs.count) 件中 \(ordinal) 件目"
    }

    /// 現在ヒットしているターンの ID(持続点灯に使う)。
    private var currentSearchMatchTurnID: UUID? {
        guard let currentMatchOrdinal, searchMatchTurnIDs.indices.contains(currentMatchOrdinal)
        else { return nil }
        return searchMatchTurnIDs[currentMatchOrdinal]
    }

    private func openSearch() {
        inputFocused = false
        searchBarVisible = true
        searchFieldFocused = true
    }

    private func closeSearch() {
        searchScrollTask?.cancel()
        searchBarVisible = false
        searchFieldFocused = false
        searchQuery = ""
        searchMatchTurnIDs = []
        currentMatchOrdinal = nil
    }

    /// 検索語から一致ターンを作り直す。ヒットはターン単位(質問文・回答本文のどちらかに
    /// 含まれれば1件、同一ターン内の複数ヒットは1件に畳む)。検索語が変わるたびに
    /// 先頭のヒットへジャンプする。ストリーミング中の進行中ターン(まだ codeImpactTurns に
    /// 積まれていない)は本文が刻々と変わるため検索対象に含めない。
    private func updateSearchMatches() {
        let query = searchQuery.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else {
            searchMatchTurnIDs = []
            currentMatchOrdinal = nil
            return
        }
        searchMatchTurnIDs = model.codeImpactTurns.filter { turn in
            (turn.question?.localizedCaseInsensitiveContains(query) ?? false)
                || turn.result.localizedCaseInsensitiveContains(query)
        }.map(\.id)
        guard !searchMatchTurnIDs.isEmpty else {
            currentMatchOrdinal = nil
            return
        }
        currentMatchOrdinal = 0
        jumpToCurrentMatch()
    }

    /// 次(direction: 1)/前(direction: -1)のヒットへ移動する。末尾から次へ進むと先頭へ、
    /// 先頭から前へ戻ると末尾へ循環する(履歴画面の検索と同じ挙動)。
    private func jumpToMatch(direction: Int) {
        guard !searchMatchTurnIDs.isEmpty else { return }
        let count = searchMatchTurnIDs.count
        let current = currentMatchOrdinal ?? 0
        currentMatchOrdinal = (current + direction + count) % count
        jumpToCurrentMatch()
    }

    /// 履歴画面(SessionDetailView.jumpToCurrentMatch)と同じ収束スクロール方式。ターン列も
    /// LazyVStack のため、未実体化の遠いターンへの単発 scrollTo は推定高さで着地し、行き過ぎ・
    /// 手前止まりが起きる(RevealCoordinator.reveal と同じ理屈)。RevealCoordinator 自体は
    /// フェード点灯の演出込みの型のため流用せず、ここでも個別に実装する。ヒット箇所が畳まれた
    /// セクションの中にある場合は、スクロールを積む前にそのセクションを開く。
    private func jumpToCurrentMatch() {
        guard let proxy = turnsScrollProxy, let target = currentSearchMatchTurnID else { return }
        let query = searchQuery.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty {
            openMatchingSections(forTurnID: target, query: query)
        }
        searchScrollTask?.cancel()
        searchScrollTask = Task {
            for _ in 0..<RevealTiming.convergeCount {
                guard !Task.isCancelled else { return }
                proxy.scrollTo(target, anchor: .center)
                try? await Task.sleep(for: RevealTiming.convergeInterval)
            }
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: RevealTiming.finalScrollDuration)) {
                proxy.scrollTo(target, anchor: .center)
            }
        }
    }

    /// ヒットターンの本文を見出し付きセクションへ分割し、検索語を含むセクション
    /// (「回答」「次の一手」は常時展開のため対象外)を model.codeImpactSectionOverrides で
    /// 開く。パース結果は CodeImpactSectionsCache 経由で既存のキャッシュを再利用する
    /// (turnsScrollView が確定ターンの描画時に同じキャッシュへ積んでいるため)。
    private func openMatchingSections(forTurnID turnID: UUID, query: String) {
        guard let turnIndex = model.codeImpactTurns.firstIndex(where: { $0.id == turnID }) else {
            return
        }
        let turn = model.codeImpactTurns[turnIndex]
        let parsed = CodeImpactSectionsCache.shared.parsed(for: turnID) {
            let extraction = DecisionHistoryFence.extractFirst(from: turn.result)
            return CodeImpactSectionsCache.Parsed(
                sections: CodeImpactResultView.parseSections(
                    from: extraction.body, sessionStartDate: model.codeImpactTargetSessionStartDate,
                    groupMeetings: turn.groupMeetings),
                decisionHistoryPrompt: extraction.prompt)
        }
        for section in parsed.sections {
            guard let title = section.title,
                title != AgentCodeImpactAnalyzer.answerSectionTitle,
                title != AgentCodeImpactAnalyzer.nextStepSectionTitle
            else { continue }
            let text = CodeImpactResultView.plainText(of: section.segments)
            if text.localizedCaseInsensitiveContains(query) {
                model.codeImpactSectionOverrides["\(turnIndex):\(title)"] = true
            }
        }
    }

    private func installSearchKeyMonitor() {
        guard searchKeyMonitor == nil else { return }
        searchKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let lowercasedCharacters = event.charactersIgnoringModifiers?.lowercased()
            let eventWindowID = event.window.map(ObjectIdentifier.init)
            let consumed = MainActor.assumeIsolated {
                handleChatSearchKeyDown(
                    flags: flags, lowercasedCharacters: lowercasedCharacters,
                    eventWindowID: eventWindowID)
            }
            return consumed ? nil : event
        }
    }

    private func removeSearchKeyMonitor() {
        if let searchKeyMonitor {
            NSEvent.removeMonitor(searchKeyMonitor)
        }
        searchKeyMonitor = nil
    }

    private func handleChatSearchKeyDown(
        flags: NSEvent.ModifierFlags, lowercasedCharacters: String?,
        eventWindowID: ObjectIdentifier?
    ) -> Bool {
        guard let ownWindow = model.mainWindow, eventWindowID == ObjectIdentifier(ownWindow) else {
            return false
        }
        if let editor = ownWindow.firstResponder as? NSTextView {
            if editor.hasMarkedText() { return false }
            if !searchFieldFocused && !(editor is IBeamTextView) { return false }
        }
        if searchBarVisible, lowercasedCharacters == "\u{1b}" {
            closeSearch()
            inputFocused = true
            return true
        }
        if flags == .command, lowercasedCharacters == "f" {
            openSearch()
            return true
        }
        guard searchBarVisible else { return false }
        if flags == [.command, .shift], lowercasedCharacters == "g" {
            jumpToMatch(direction: -1)
            return true
        }
        if flags == .command, lowercasedCharacters == "g" {
            jumpToMatch(direction: 1)
            return true
        }
        return false
    }

    // MARK: - 入力欄

    private var analyzing: Bool {
        if case .analyzing = model.codeImpactAnalysisState { return true }
        return false
    }

    private var waitingForConsent: Bool {
        if case .requiresConsent = model.codeImpactAnalysisState { return true }
        return false
    }

    private var submission: ChatSubmission? {
        ChatSubmission(
            state: model.codeImpactAnalysisState, draft: inputText.wrappedValue,
            choice: model.codeImpactPendingChoiceAnswer)
    }

    @ViewBuilder
    private var interruptedQuestionRow: some View {
        if let interruptedQuestion, interruptedQuestion == model.codeImpactQuestion, !analyzing {
            HStack(spacing: 8) {
                Text("中断した質問").foregroundStyle(HCSkinColor.textDim)
                Text(interruptedQuestion).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                CopyButton { interruptedQuestion }
                Button {
                    self.interruptedQuestion = nil
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("閉じる")
            }
            .font(HCFont.caption)
        }
    }

    private var inputField: some View {
        HStack(alignment: .bottom, spacing: 10) {
            MultilineInputField(
                text: inputText, placeholder: inputPlaceholder,
                isFocused: $inputFocused, onSubmit: submit
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6)
            .pointerStyle(.horizontalText)
            if analyzing {
                Button(action: stopAnswer) {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 28))
                        .frame(width: 32, height: 32)
                }
                .help("回答を停止")
                .accessibilityLabel("回答を停止")
            } else {
                Button(action: submit) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 28))
                        .frame(width: 32, height: 32)
                }
                .disabled(submission == nil)
                .opacity(submission == nil ? 0.35 : 1)
                .help("送信（Return）")
                .accessibilityLabel("送信")
            }
        }
        .onChange(of: analyzing) { if analyzing { interruptedQuestion = nil } }
        .onChange(of: model.codeImpactQuestion) { interruptedQuestion = nil }
        .buttonStyle(.plain)
        .foregroundStyle(HCSkinColor.accentText)
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .skinInput(
            standardFill: HCColor.surface,
            standardStroke: inputFocused ? HCColor.accentStroke : HCColor.strokeLine,
            standardLineWidth: inputFocused ? 1.2 : 1, focused: inputFocused)
    }

    private var inputPlaceholder: String {
        switch model.codeImpactAnalysisState {
        case .completed:
            return model.codeImpactPendingChoiceAnswer == nil ? "続けて質問する" : "選んだ回答を送信"
        case .analyzing, .requiresConsent:
            return "次の質問を下書き"
        default:
            return "質問や相談を入力"
        }
    }

    private func stopAnswer() {
        guard analyzing || waitingForConsent else { return }
        if inputText.wrappedValue.isEmpty && !composing {
            inputText.wrappedValue = model.codeImpactQuestion ?? ""
        } else {
            interruptedQuestion = model.codeImpactQuestion
        }
        model.cancelCodeImpactAnalysis()
        inputFocused = true
    }

    private var composing: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true
    }

    private func submit() {
        guard !composing, let submission else { return }
        switch submission {
        case .question(let text): model.requestCodeImpactAnalysis(question: text)
        case .followUp(let text):
            model.requestFollowUpCodeImpact(question: text)
            followOwnSubmission = analyzing
        }
        inputText.wrappedValue = ""
        inputFocused = true
    }

    // MARK: - 結果(state 別)

    @ViewBuilder
    private var content: some View {
        switch model.codeImpactAnalysisState {
        case .idle:
            idlePlaceholder
        case .requiresConsent(let cli):
            consentView(cli: cli)
        case .analyzing(let cli), .completed(let cli):
            // analyzing と completed を1つのケースにまとめ、同じ turnsScrollView(cli:)を
            // 呼ぶ。以前は state ごとに turnsScrollView(streaming:) / completedView を
            // 別々の switch ケースとして呼び分けていたが、ViewBuilder の switch は case が
            // 切り替わるたびに配下のビュー階層を作り直す(= ScrollView も含めて作り直され、
            // スクロール位置を失う)ため、ストリーミング完了の瞬間に表示が最新ターンの
            // 先頭へ飛び、選択肢が画面外に隠れる不具合があった。1 ケースにまとめることで
            // ScrollView 自身の識別が analyzing ⇄ completed の遷移をまたいで保たれ、
            // 位置が飛ばなくなる。streaming かどうか・資料フォルダ導線を出すかは
            // turnsScrollView 内部の値レベルの分岐に落とす。
            turnsScrollView(cli: cli)
        case .failed(let error):
            failedView(error: error)
        }
    }

    // idlePlaceholder / consentView / failedView は turnsScrollView(ScrollView)を通らないため、
    // content から外した左右余白(24pt)をここで付け直す。

    private var idlePlaceholder: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("何を聞きたいですか？")
                    .font(HCFont.title3)
                    .foregroundStyle(HCSkinColor.textPrimary)
                ForEach(["この会話の要点は？", "出てきた用語をやさしく説明して", "別のアイデアを3つ考えて", "会議の内容を共有する短いメールを書いて"], id: \.self) { prompt in
                    Button {
                        guard !composing, inputText.wrappedValue.isEmpty else { return }
                        inputText.wrappedValue = prompt
                        inputFocused = true
                    } label: {
                        HStack {
                            Text(prompt)
                            Spacer()
                            Image(systemName: "arrow.up.left")
                        }
                        .font(HCFont.body)
                        .padding(12)
                        .skinSurface(standardRadius: HCRadius.control)
                    }
                    .buttonStyle(.plain)
                    .disabled(!inputText.wrappedValue.isEmpty)
                    .help("入力欄に入れる")
                }
                Button("直近の会話を調査") {
                    guard !composing, case .idle = model.codeImpactAnalysisState else { return }
                    model.requestCodeImpactAnalysis()
                }
                .buttonStyle(.hcSecondary)
            }
            .frame(maxWidth: 520, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
        }
    }

    private func consentView(cli: AgentCLI) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    questionBubble(for: model.codeImpactQuestion)
                    messageBlock(
                        icon: "lock.shield",
                        title: "初回のみ確認が必要です",
                        detail: "文字起こしと、紐付けた資料フォルダがあればその中身を \(cli.displayName) が読み取ります。コードは変更しません。")
                }
            }
            HStack {
                Spacer()
                quietButton("キャンセル") { stopAnswer() }
                Button("同意して調べる") { model.confirmCodeImpactAnalysis(using: cli) }
                    .clayPrimaryButton()
                    .buttonStyle(.hcPrimary)
            }
        }
        .padding(.horizontal, 24)
    }

    @ViewBuilder
    private func progressRow(thinking: Bool) -> some View {
        if thinking || model.codeImpactActivity != nil {
            HStack(spacing: 8) {
                if thinking { ThinkingDots() }
                Text(model.codeImpactActivity ?? "回答を準備中…")
                    .font(HCFont.caption)
                    .foregroundStyle(HCSkinColor.textDim)
                    .lineLimit(1)
            }
            .padding(.leading, 12)
        }
    }

    private func turnsScrollView(cli: AgentCLI) -> some View {
        // 会議切替で codeImpactTurns がリセットされた分の古いパース結果を捨てる
        // (AppModel 側からキャッシュへ直接触れないため、生きている id 集合との
        // 突き合わせでここから間引く)。
        CodeImpactSectionsCache.shared.prune(keeping: Set(model.codeImpactTurns.map(\.id)))

        let streaming = analyzing
        // 資料フォルダ未紐付けのまま文字起こしだけで答えた回にだけ、そのまま資料と照合
        // したい場合の導線を出す。completed(結果が出揃った状態)のときだけで、
        // analyzing 中や資料フォルダ紐付け済みでは出さない。
        let showReferenceFolderLink: Bool = {
            guard case .completed = model.codeImpactAnalysisState else { return false }
            return model.codeImpactActiveReferenceFolder == nil
        }()

        return VStack(alignment: .leading, spacing: 8) {
            ScrollViewReader { proxy in
                ScrollView {
                    // 左右の余白はここ(スクロール内容側)に持たせる。ScrollView 自体は
                    // パネル幅いっぱいに広げ、スクロールバーがパネルの右端に付くようにする。
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(model.codeImpactTurns.enumerated()), id: \.element.id) { index, turn in
                            if index > 0 {
                                Rectangle().fill(HCSkinColor.divider).frame(height: 1)
                                    .padding(.vertical, 12)
                            }
                            let isLatest = !streaming && index == model.codeImpactTurns.count - 1
                            // 過去ターンの表示は、現在選択中のエンジンではなく、そのターンを
                            // 実際に処理したエンジン(turn.cli)に従う
                            // (エンジン切り替え後に過去回答の表示が変わってしまわないように)。
                            turnView(
                                turnIndex: index, turnID: turn.id, question: turn.question,
                                result: turn.result, isLatest: isLatest, cli: turn.cli,
                                groupMeetings: turn.groupMeetings)
                                .modifier(
                                    CodeImpactSearchMatchHighlight(
                                        isCurrentMatch: turn.id == currentSearchMatchTurnID))
                                .environment(\.revealChatTableRows, turn.id == currentSearchMatchTurnID)
                                .id(turn.id)
                        }
                        if streaming {
                            if !model.codeImpactTurns.isEmpty {
                                Rectangle().fill(HCSkinColor.divider).frame(height: 1)
                                    .padding(.vertical, 12)
                            }
                            turnView(
                                turnIndex: model.codeImpactTurns.count, turnID: nil,
                                question: model.codeImpactQuestion, result: model.codeImpactPartialText,
                                isLatest: true, cli: cli,
                                groupMeetings: model.codeImpactInFlightGroupMeetings)
                                .id(Self.streamingTurnAnchorID)
                        }
                        // 進行中のターンが失敗したとき、失敗した質問のバブルとエラーを
                        // 会話の続きとして描く(失敗のたびに履歴ごと全画面表示へ
                        // 切り替わらないように。履歴が無い初回失敗だけ failedView が出る)。
                        if let turnError = model.codeImpactTurnError {
                            if !model.codeImpactTurns.isEmpty {
                                Rectangle().fill(HCSkinColor.divider).frame(height: 1)
                                    .padding(.vertical, 12)
                            }
                            questionBubble(for: model.codeImpactQuestion)
                            turnErrorRow(turnError)
                        }
                        // 新しい質問の送信直後に下端へ寄せるための着地点(高さ 1 の透明ビュー)。
                        // ストリーミング中の追従自体は defaultScrollAnchor(.bottom) が担う。
                        Color.clear.frame(height: 1).id(Self.bottomAnchorID)
                    }
                    .padding(.horizontal, 24)
                }
                // proxy は検索ジャンプ(jumpToCurrentMatch)から使うために控える。この画面は
                // analyzing ⇄ completed の間ビュー階層が保たれる(コメント上部参照)ため、
                // 一度控えれば以後の遷移でも同じ proxy を使い続けられる。
                .onAppear { turnsScrollProxy = proxy }
                .defaultScrollAnchor(.bottom)
                .defaultScrollAnchor(.top, for: .alignment)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentSize.height - geometry.visibleRect.maxY > 44
                } action: { _, away in
                    awayFromBottom = away
                }
                .onScrollPhaseChange { _, phase in
                    scrolling = phase == .interacting || phase == .tracking || phase == .decelerating
                    if scrolling { scrollRevision += 1 }
                }
                .onChange(of: searchBarVisible) { scrollRevision += 1 }
                .onChange(of: streaming) { _, started in
                    let sentHere = started && followOwnSubmission
                    followOwnSubmission = false
                    guard !searchBarVisible, !scrolling, sentHere || !awayFromBottom else { return }
                    scrollRevision += 1
                    let revision = scrollRevision
                    proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                    // LazyVStack の高さが確定するまで補正する。読み返しを始めたら打ち切る。
                    Task { @MainActor in
                        for delay in [150, 300] {
                            do { try await Task.sleep(for: .milliseconds(delay)) }
                            catch { return }
                            guard scrollRevision == revision, !searchBarVisible else { return }
                            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                        }
                    }
                }
                .onDisappear {
                    scrolling = false
                    followOwnSubmission = false
                    scrollRevision += 1
                }
                .overlay(alignment: .bottom) {
                    if awayFromBottom {
                        Button {
                            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                        } label: {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 15, weight: .semibold))
                                .frame(width: 34, height: 34)
                                .background(.regularMaterial, in: Circle())
                                .overlay(Circle().stroke(HCSkinColor.strokeLine))
                        }
                        .buttonStyle(.plain)
                        .help("最新の回答へ")
                        .accessibilityLabel("最新の回答へ")
                        .padding(.bottom, 8)
                    }
                }
            }
            if showReferenceFolderLink {
                // turnsScrollView(ScrollView)は既に内側の LazyVStack で左右余白を持つため、
                // ここで VStack 全体に付けると二重になる。この行だけ個別に付け直す。
                // 行内では trailing(右下寄せ)にする。直前のターン履歴が左寄せの本文なので、
                // この導線を右へ寄せて「本文の続きではない、別枠の案内」だと分かるようにする。
                HStack {
                    Spacer()
                    Button {
                        model.linkReferenceFolderForCodeImpact()
                    } label: {
                        Text("資料フォルダを紐付けると、コードや資料とも照合できます")
                            .font(HCFont.caption)
                            .foregroundStyle(HCSkinColor.accentText)
                    }
                    .buttonStyle(.plain)
                    .pointingHandOnHover()
                }
                .padding(.top, 2)
                .padding(.horizontal, 24)
            }
        }
    }

    /// ストリーミングの部分テキストを、書きかけの最終行の閉じていない Markdown 記号
    /// (「**」「`」)だけ仮で閉じて返す。閉じが届く前から太字などの装飾が効いた状態で
    /// 文字単位に流れる(生の記号がほぼ見えない)。行確定まで描画を待つ方式は、行単位で
    /// 塊ごと現れてストリーミングがカクつくため不採用にした。
    /// 最終行が ``` フェンスの開始行の場合は segments(from:) 側が未完フェンスとして
    /// 扱う(choices は場所取りスピナー)ため、ここでは触らない。
    private static func optimisticStreamingText(_ partial: String) -> String {
        let tailStart = partial.lastIndex(of: "\n").map { partial.index(after: $0) }
            ?? partial.startIndex
        let tail = partial[tailStart...]
        guard !tail.isEmpty, !tail.hasPrefix("```") else { return partial }
        var completed = partial
        if (tail.components(separatedBy: "**").count - 1) % 2 == 1 {
            completed += "**"
        }
        if tail.filter({ $0 == "`" }).count % 2 == 1 {
            completed += "`"
        }
        return completed
    }

    /// 進行中のターン(まだ codeImpactTurns に積まれていない)を指すスクロール先の id。
    private static let streamingTurnAnchorID = "code-impact-streaming-turn"
    /// ストリーミング追従の着地点(LazyVStack 末尾の透明アンカー)を指す id。
    private static let bottomAnchorID = "code-impact-bottom-anchor"
    /// この距離(pt)以内なら「下端にいる」とみなし、自動追従を続ける/再開する。

    /// ターン 1 件分の共通レイアウト。質問バブルの下に、確定ターンならステータス行 +
    /// コピーボタン + 結果本文を、進行中ターン(turnID が nil)なら進捗行 +
    /// (届いていれば)結果本文を続ける。turnID が非 nil の確定ターンは、
    /// CodeImpactSectionsCache 経由でパース済み sections を使い回す(結果文字列は
    /// 確定後に変わらないため)。turnID が nil の進行中ターン(ストリーミングの断片)は
    /// 毎回パースし直す。
    private func turnView(
        turnIndex: Int, turnID: UUID?, question: String?, result: String, isLatest: Bool,
        cli: AgentCLI, groupMeetings: [String: PromiseMeeting]
    ) -> some View {
        // spacing はステータス行 ⇄ 本文の間にも効くため、8 では本文がステータス行に
        // 張り付いて見える。ブロックの切れ目をブロック内の行間より広く取るため 12 にする。
        VStack(alignment: .leading, spacing: 12) {
            questionBubble(for: question)
            if let turnID {
                statusBadgeRow(cli: cli, hasQuestion: !(question ?? "").isEmpty, result: result)
                resultView(
                    turnIndex: turnIndex, turnID: turnID, result: result, isLatest: isLatest,
                    groupMeetings: groupMeetings)
                    .textSelection(.enabled)
            } else {
                // 進行中ターン: バッジ・コピーは出さない。本文は文字単位で流しつつ、
                // 書きかけの最終行だけ閉じていない Markdown 記号を仮で閉じて描く
                // (optimisticStreamingText)。部分テキストが空の間はドットの進捗行が
                // 本文の代わりになり、届き始めたらドットは消す(もう「考え中」ではないため)。
                progressRow(thinking: result.isEmpty)
                if !result.isEmpty {
                    resultView(
                        turnIndex: turnIndex, turnID: nil,
                        result: Self.optimisticStreamingText(result), isLatest: isLatest,
                        groupMeetings: groupMeetings)
                        .textSelection(.enabled)
                }
            }
        }
    }

    /// ```choices(AI 側からの選択肢確認)を操作できるかの判定。確定ターン(turnID != nil)・
    /// 最新ターン・調査が完了済みの三拍子が揃ったときだけ true。過去ターンや調査中のターンは
    /// 選ばせても送信先が定まらない(調査中の追加送信は 2 重リクエストになる)ため false。
    private func isChoicesInteractive(turnID: UUID?, isLatest: Bool) -> Bool {
        guard case .completed = model.codeImpactAnalysisState else { return false }
        return turnID != nil && isLatest
    }

    @ViewBuilder
    private func resultView(
        turnIndex: Int, turnID: UUID?, result: String, isLatest: Bool,
        groupMeetings: [String: PromiseMeeting]
    ) -> some View {
        let isInteractive = isChoicesInteractive(turnID: turnID, isLatest: isLatest)
        if let turnID {
            // ```decision-history フェンスの抽出は parseSections より前に行う。フェンスを
            // 取り除いた本文だけを渡すことで、フェンスの生 JSON が通常のセクション本文に
            // 紛れ込まないようにする(choices は逆にセクション解析後に抜き出しているが、
            // decision-history はプロンプト側で単独フェンス・単一箇所出力を約束しているため
            // 前処理のほうが単純で、かつ HearCatKit 側でテストできる)。
            let parsed = CodeImpactSectionsCache.shared.parsed(for: turnID) {
                let extraction = DecisionHistoryFence.extractFirst(from: result)
                return CodeImpactSectionsCache.Parsed(
                    sections: CodeImpactResultView.parseSections(
                        from: extraction.body, sessionStartDate: model.codeImpactTargetSessionStartDate,
                        groupMeetings: groupMeetings),
                    decisionHistoryPrompt: extraction.prompt)
            }
            CodeImpactResultView(
                sections: parsed.sections, decisionHistoryPrompt: parsed.decisionHistoryPrompt,
                model: model, turnIndex: turnIndex, isInteractive: isInteractive)
        } else {
            CodeImpactResultView(
                result: result, model: model, turnIndex: turnIndex,
                isInteractive: isInteractive, groupMeetings: groupMeetings)
        }
    }

    /// 質問行をバブルにして描画する。バブルの見た目自体がユーザー発話であることを示すため、
    /// 旧来の「Q. 」プレフィックスは付けない。質問なし(ダイジェスト調査)のターンには、
    /// 質問文の代わりにこのラベルをそのままバブル内へ出す。
    /// チャットの慣習どおりバブルは右寄せにする(回答本文・ステータス行は turnView 側の
    /// VStack(alignment: .leading) のまま左寄せ)。実体は QuestionBubbleRow(下記)に持たせる。
    private func questionBubble(for question: String?) -> some View {
        let text = (question?.isEmpty == false) ? question! : "直近の会話を調査"
        return QuestionBubbleRow(text: text)
    }

    private func statusBadgeRow(
        cli: AgentCLI, hasQuestion: Bool, result: String
    ) -> some View {
        let statusText = hasQuestion ? cli.displayName : "\(cli.displayName) · 直近の文字起こしを調査"
        return HStack(spacing: 8) {
            Circle().fill(HCSkinColor.textDim).frame(width: 6, height: 6)
            Text(statusText)
                .font(HCFont.style(.caption1, weight: .semibold))
                .foregroundStyle(HCSkinColor.textDim)
            Spacer()
            CopyButton { result }
        }
    }

    /// 進行中のターンが失敗したときに、会話の流れの中(失敗した質問バブルの直下)へ出す
    /// エラー行。履歴ごと消える全画面の failedView は履歴が無い初回失敗専用で、
    /// 履歴があるときはこの行でエラーと再試行だけを示す。
    private func turnErrorRow(_ error: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(HCFont.style(.caption1, weight: .semibold))
                .foregroundStyle(HCSkinColor.accentText)
            VStack(alignment: .leading, spacing: 2) {
                Text("調査できませんでした")
                    .font(HCFont.style(.caption1, weight: .semibold))
                    .foregroundStyle(HCSkinColor.textPrimary)
                Text(error)
                    .font(HCFont.caption)
                    .foregroundStyle(HCSkinColor.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("再試行") { retryFailedTurn() }
                .buttonStyle(.plain)
                .font(HCFont.caption)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .foregroundStyle(HCSkinColor.accentText)
                .overlay(
                    HCRadius.shape(HCRadius.chip)
                        .stroke(HCSkinColor.accentStroke, lineWidth: 1))
                .pointingHandOnHover()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .skinSurface(standardRadius: HCRadius.control)
        .padding(.top, 8)
    }

    /// 会話内エラーからの再試行。失敗したのが追加質問なら follow-up(直前の結果を踏まえる)
    /// として投げ直し、質問なしのダイジェスト再調査ならそのまま投げ直す。
    private func retryFailedTurn() {
        let question = model.codeImpactQuestion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if question.isEmpty {
            model.requestCodeImpactAnalysis(question: nil)
        } else {
            model.requestFollowUpCodeImpact(question: question)
        }
    }

    private func failedView(error: String) -> some View {
        let question = model.codeImpactQuestion
        return VStack(alignment: .leading, spacing: 16) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let question { questionBubble(for: question) }
                    messageBlock(icon: "exclamationmark.triangle", title: "調査できませんでした", detail: error)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button("再試行") { model.requestCodeImpactAnalysis(question: question) }
                    .clayPrimaryButton()
                    .buttonStyle(.hcPrimary)
            }
        }
        .padding(.horizontal, 24)
    }

    private func quietButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(label, action: action)
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .foregroundStyle(HCSkinColor.textBody)
            .pointingHandOnHover()
    }

    private func messageBlock(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(HCFont.title3)
                .foregroundStyle(HCSkinColor.accentText)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(HCFont.style(.subheadline, weight: .semibold))
                    .foregroundStyle(HCSkinColor.textPrimary)
                Text(detail)
                    .font(HCFont.callout)
                    .foregroundStyle(HCSkinColor.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - キーヒント(入力欄の直下、入力欄と同じ段)

    private var keyHintRow: some View {
        HStack(spacing: 6) {
            ViewThatFits(in: .horizontal) {
                sendHints.fixedSize()
                Color.clear.frame(width: 0, height: 1)
            }
            .font(HCFont.caption)
            .foregroundStyle(HCSkinColor.textDim)
            Spacer(minLength: 4)
            engineSwitchMenu
        }
    }

    private var sendHints: some View {
        HStack(spacing: 6) {
            if !analyzing && !waitingForConsent {
                keyCap("↩")
                Text("送信")
            }
            keyCap("⇧↩")
            Text("改行")
        }
    }

    /// 現在のエンジン・モデル表示を兼ねた切替メニュー。クリックすると、エンジンを親項目
    /// (未検出は disabled)、モデルを子項目にした NSMenu(SwiftUI Menu は macOS では NSMenu で
    /// 描画される)が開く。設定を書き換えるだけで、その場では分析を再実行しない。
    private var engineSwitchMenu: some View {
        let busy = analyzing || waitingForConsent
        return Menu {
            ForEach(AgentCLI.allCases, id: \.self) { cli in
                engineSubmenu(for: cli)
            }
        } label: {
            Text(currentEngineLabel)
                .font(HCFont.caption)
                .foregroundStyle(HCSkinColor.accentText)
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        // 調査中は押させない(抑止そのものは AppModel.selectCodeImpactAgent 側)。
        .fixedSize()
        .disabled(busy)
        .pointingHandOnHover(disabled: busy)
    }

    private func engineSubmenu(for cli: AgentCLI) -> some View {
        let detected = AgentCLIDetector.shared.availableCLIs.contains(cli)
        return Menu(detected ? cli.displayName : "\(cli.displayName)(未検出)") {
            modelMenuItems(for: cli)
        }
        .disabled(!detected)
    }

    /// 「既定」+ 候補モデル + (候補に無い現在値があればそれも1件)を並べる。
    /// 「既定」は codeImpactAgentModels からそのエンジンのエントリを外す(= 既存の
    /// 「空なら CLI 側の既定に任せる」挙動)。
    @ViewBuilder
    private func modelMenuItems(for cli: AgentCLI) -> some View {
        let currentValue = model.settings.codeImpactAgentModel(for: cli)
        let isCurrentEngine = model.settings.codeImpactAgent == cli

        engineMenuButton(label: "既定", checked: isCurrentEngine && currentValue == nil) {
            model.selectCodeImpactAgent(cli, modelValue: nil)
        }

        let candidates = AgentModelCatalog.options(for: cli)
        ForEach(candidates) { option in
            engineMenuButton(label: option.label, checked: isCurrentEngine && currentValue == option.value) {
                model.selectCodeImpactAgent(cli, modelValue: option.value)
            }
        }

        if let currentValue, !candidates.contains(where: { $0.value == currentValue }) {
            engineMenuButton(label: currentValue, checked: isCurrentEngine) {
                model.selectCodeImpactAgent(cli, modelValue: currentValue)
            }
        }
    }

    private func engineMenuButton(label: String, checked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if checked {
                Label(label, systemImage: "checkmark")
            } else {
                Text(label)
            }
        }
    }

    /// 「エンジン名 (モデル名)」の形式(エンジン名と半角括弧の間に半角スペース 1 つ)。
    /// モデル名は、ストリーミングで実際に届いた値(codeImpactStreamedModel)を優先し、
    /// 届く前(まだ質問していない・応答の先頭が届く前)は設定値にフォールバックする。
    /// どちらも無ければエンジン名だけを出す。
    private var currentEngineLabel: String {
        let cli = model.selectedCodeImpactAgent
        guard
            let modelName = model.codeImpactStreamedModel ?? model.settings.codeImpactAgentModel(for: cli),
            !modelName.isEmpty
        else {
            return cli.displayName
        }
        return "\(cli.displayName) (\(modelName))"
    }

    private func keyCap(_ label: String) -> some View {
        Group {
            // 「↩」は文字グリフだと「Esc」の大文字より小さく見えるため、
            // 記号キーは SF Symbols で Esc の文字と見た目の大きさを揃える。
            if label == "↩" {
                Image(systemName: "return")
                    .font(.system(size: 10, weight: .medium))
            } else {
                Text(label)
                    .font(HCFont.monospaced(size: 11))
            }
        }
        .frame(height: 14)
        .foregroundStyle(hcSkin(clay: HCClay.subText, standard: HCColor.keyText))
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(
            HCRadius.shape(HCRadius.keycap)
                .fill(AppSettings.shared.isClay ? HCClay.troughFill : HCColor.keyCap))
    }
}

/// inputField(質問入力欄)の実体。NSTextView をラップした薄い NSViewRepresentable。
///
/// なぜ SwiftUI 標準の TextField ではなく NSTextView なのか: TextField(axis: .vertical) +
/// onKeyPress(.return) で組んだ初版は、日本語 IME の変換中に Return を押すと変換確定より
/// 先に onKeyPress が発火し、入力欄が空扱いのまま送信されてしまう実害があった。SwiftUI の
/// onKeyPress には「marked text(変換中の未確定文字列)があるか」を判定する API が無く、
/// SwiftUI 側では原理的に直せない。一方 NSTextView は、変換中の Return を IME 自身が
/// 変換確定に使ってしまうため、そもそも NSTextViewDelegate.doCommandBy: まで届かない
/// (doCommandBy 側で追加の判定が要らない理由もこれ)。この性質を使うために NSTextView
/// ベースへ置き換えている。
///
/// 高さは 1〜8 行ぶんに収まるよう sizeThatFits(_:nsView:context:) で都度計算し、
/// それを超える入力は NSScrollView(スクロールバー非表示)が内部でスクロールを引き受ける。
/// プレースホルダは NSTextField(labelWithString:) を NSTextView の下に敷き、
/// NSTextView 側を drawsBackground = false にすることで、本文が空の間だけ透けて見える
/// (本文の描画順が上のため、クリックは常に NSTextView が受けてフォーカスに入れる)。
/// 入力欄の余白や行の外側をクリックしても NSTextView にフォーカスを渡す容器。
/// SwiftUI のホスティングビューがマウス移動のたびにカーソルを矢印へ戻すため、
/// 編集できる間は移動のたびに I ビームを出し直す。
private final class IBeamTextView: NSTextView {
    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        if isSelectable { NSCursor.iBeam.set() }
    }

    override func cursorUpdate(with event: NSEvent) {
        if isSelectable { NSCursor.iBeam.set() } else { super.cursorUpdate(with: event) }
    }
}

private final class FocusForwardingContainer: NSView {
    weak var textView: NSTextView?

    // 入力欄の幅は配置が決まったこの時点の幅に合わせる(sizeThatFits の仮の幅を使わない)。
    override func layout() {
        super.layout()
        guard let textView, let scrollView = textView.enclosingScrollView else { return }
        let width = scrollView.contentSize.width
        guard width > 0 else { return }
        textView.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        if textView.frame.width != width {
            textView.setFrameSize(NSSize(width: width, height: max(textView.frame.height, 1)))
        }
    }

    override func mouseDown(with event: NSEvent) {
        if let textView, textView.isEditable {
            window?.makeFirstResponder(textView)
        } else {
            super.mouseDown(with: event)
        }
    }

    // 文字の無い余白(プレースホルダの上や、1 行より下の部分)でもクリックで入力に入れるため、
    // カーソルも I ビームにそろえる。そろえないと SwiftUI 側の I ビームと奪い合って点滅する。
    override func resetCursorRects() {
        if textView?.isSelectable == true { addCursorRect(bounds, cursor: .iBeam) }
    }

    override func cursorUpdate(with event: NSEvent) {
        if textView?.isSelectable == true { NSCursor.iBeam.set() } else { super.cursorUpdate(with: event) }
    }
}

private struct MultilineInputField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    var isFocused: Binding<Bool>
    let onSubmit: () -> Void

    private static let maxVisibleLines = 8

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSView {
        let coordinator = context.coordinator
        let textView = coordinator.textView
        textView.delegate = coordinator
        textView.isRichText = false
        textView.isFieldEditor = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        // 初期フレームが 0 幅のままだとクリックが NSTextView に届かず、フォーカスできない。
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.containerSize = NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude)
        textView.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
        textView.font = HCFont.nsFont(forTextStyle: .callout)
        textView.textColor = NSColor(HCColor.textBody)
        textView.insertionPointColor = NSColor(HCColor.textBody)
        textView.string = text

        let scrollView = NSScrollView()
        scrollView.documentView = textView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder
        scrollView.documentCursor = .iBeam
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let placeholderLabel = coordinator.placeholderLabel
        placeholderLabel.font = textView.font
        placeholderLabel.textColor = NSColor(HCColor.placeholderText)
        placeholderLabel.maximumNumberOfLines = 1
        placeholderLabel.lineBreakMode = .byTruncatingTail
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false

        // z順: プレースホルダを先に(下に)、NSScrollView を後に(上に)追加する。
        // NSScrollView を drawsBackground = false にしていても、クリックは常にこの
        // 最前面のビューが受けるため、プレースホルダが見えている間もクリックで
        // 迷わず NSTextView にフォーカスできる。
        let container = FocusForwardingContainer()
        container.textView = textView
        container.addSubview(placeholderLabel)
        container.addSubview(scrollView)
        NSLayoutConstraint.activate([
            placeholderLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            placeholderLabel.topAnchor.constraint(equalTo: container.topAnchor),
            placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor),

            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: container.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.parent = self
        let textView = context.coordinator.textView
        // text バインディングと textView.string が既に一致している時は書き戻さない。
        // 無条件に代入すると IME 変換中の marked text を巻き戻してしまう恐れがあるため
        // (textDidChange 経由で text 側は既に textView.string と同じ値になっているはずで、
        // ここに来るのは主に外部要因(送信後の input = "" クリア等)で text が変わった時)。
        if textView.string != text, !textView.hasMarkedText() {
            textView.string = text
        }
        // 同じ値でも代入するとカーソル領域が作り直され、親の再描画のたびにカーソルが矢印へ戻る。
        context.coordinator.placeholderLabel.stringValue = placeholder
        context.coordinator.updatePlaceholderVisibility()

        if isFocused.wrappedValue, textView.window?.firstResponder !== textView {
            DispatchQueue.main.async {
                textView.window?.makeFirstResponder(textView)
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let textView = context.coordinator.textView
        guard let layoutManager = textView.layoutManager else { return nil }
        // SwiftUI は配置を決める前に仮の幅でも何度か問い合わせる。ここで入力欄の幅を書き換えると
        // 仮の狭い幅が残って途中で折り返すため、高さは別に組んだ文字列で測るだけにする。
        // 実際の幅は FocusForwardingContainer.layout() が決める。
        let font = textView.font ?? HCFont.nsFont(forTextStyle: .callout)
        let value = textView.string
        let measured = (value.isEmpty || value.hasSuffix("\n") ? value + " " : value) as NSString
        let usedHeight = measured.boundingRect(
            with: NSSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        ).height
        let lineHeight = layoutManager.defaultLineHeight(for: textView.font ?? HCFont.nsFont(forTextStyle: .callout))
        let minHeight = lineHeight
        let maxHeight = lineHeight * CGFloat(Self.maxVisibleLines)
        let height = min(max(usedHeight, minHeight), maxHeight)
        return CGSize(width: width, height: height.rounded(.up))
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MultilineInputField
        let textView = IBeamTextView()
        let placeholderLabel = NSTextField(labelWithString: "")

        init(parent: MultilineInputField) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            parent.text = textView.string
            updatePlaceholderVisibility()
            // 行数に合わせて入力欄の高さを測り直させる。
            textView.enclosingScrollView?.superview?.invalidateIntrinsicContentSize()
        }

        /// 変換中(未確定)の文字は「文書の変更」ではないため textDidChange が発火しない。
        /// 変換中でも発火する選択位置の変更でプレースホルダを更新し、未確定文字の上に
        /// プレースホルダが重なって見えるデグレを防ぐ。
        func textViewDidChangeSelection(_ notification: Notification) {
            updatePlaceholderVisibility()
        }

        /// プレースホルダは「確定文字も未確定(変換中)文字も無い」時だけ見せる。
        func updatePlaceholderVisibility() {
            placeholderLabel.isHidden = !textView.string.isEmpty || textView.hasMarkedText()
        }

        func textDidBeginEditing(_ notification: Notification) {
            if !parent.isFocused.wrappedValue { parent.isFocused.wrappedValue = true }
        }

        func textDidEndEditing(_ notification: Notification) {
            if parent.isFocused.wrappedValue { parent.isFocused.wrappedValue = false }
        }

        /// Return と Esc をここで横取りする。Cmd+A/C/V/X/Z 等の標準編集操作は
        /// ここで扱っていないセレクタなので NSTextView の既定実装にそのまま渡る。
        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                // 修飾なし Return と Shift+Return は、どちらも insertNewline: として届く
                // (AppKit の標準キーバインドでは Shift は別セレクタに割り当たっていない)。
                // ここで NSApp.currentEvent の修飾キーを見て初めて区別できる。
                //
                // 日本語 IME の変換中に押した Return は、確定操作として IME 自身が
                // 消費するため、そもそもこのメソッドまで届かない。したがって
                // 「変換中かどうか」を追加で判定する必要が無い(このクラスへ
                // 置き換えた理由そのもの。上の MultilineInputField のコメント参照)。
                let hasShift = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
                if hasShift {
                    // 既定動作(カーソル位置への改行挿入)に委ねる。Option+Return は
                    // 別セレクタ(insertNewlineIgnoringFieldEditor:)で届き、ここでは
                    // 扱っていないので同様に既定動作(改行)のまま素通しになる。
                    return false
                }
                parent.onSubmit()
                return true
            }
            return false
        }
    }
}

/// progressRow が使う「調査中」表示。チャットでおなじみの、3 つの点が位相をずらして
/// 順に明滅するアニメーション(iMessage / ChatGPT の入力中表示のイメージ)。
/// スピナーより主張が弱く、質問応答パネルのチャット的な見た目に馴染むため採用した。
/// StreamingText(TranscriptRowView.swift)と同じく `.task` ループで自前に時間を進める
/// (SwiftUI 標準の async/await のみで完結させ、外部依存は足さない)。
private struct ThinkingDots: View {
    /// タイマーで litIndex を切り替える階段駆動(300ms ごとに1つだけ点灯を移す)は、実機で
    /// 「カクカクして体験が悪い」という報告があった。ドットが 1 段ずつ切り替わる瞬間だけ
    /// アニメーションが効く駆動方式のため、opacity と scaleEffect の変化が段差として
    /// 目立っていた。`.animation(_:value:)` + `repeatForever` による連続した往復駆動
    /// (EQBars・RecBadge と同じ方式)に変え、ドットごとに delay をずらして波のように
    /// 順番に脈動させる(iMessage の入力中表示と同じ見た目)。
    @State private var pulsing = false

    private static let dotCount = 3
    private static let dotSize: CGFloat = 6
    /// 隣り合うドットの位相差。3 つで 1 周期(0.45s の往復)の半分弱ずらす。
    private static let dotDelayStep: Double = 0.15

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<Self.dotCount, id: \.self) { index in
                Circle()
                    .fill(HCSkinColor.textDim)
                    .frame(width: Self.dotSize, height: Self.dotSize)
                    .opacity(pulsing ? 1 : 0.3)
                    // 明滅だけだと変化が乏しいため、点灯側で少しだけ大きくして脈動させる。
                    .scaleEffect(pulsing ? 1.15 : 0.8)
                    .animation(
                        .easeInOut(duration: 0.45)
                            .repeatForever(autoreverses: true)
                            .delay(Double(index) * Self.dotDelayStep),
                        value: pulsing)
            }
        }
        // ThinkingDots は progressRow(thinking:) から `if thinking { ThinkingDots() }` の
        // 形でしか使われず(呼び出し元 progressRow 参照)、進行中ターンの本文が届き始めた
        // 時点(thinking = false)や、ターンが確定して turnView の分岐が切り替わった時点で
        // このビュー自体が階層から外れる。repeatForever は稀にビュー消滅後も残ることが
        // あるとされるが、EQBars(常時表示のロゴ演出)と違い、このビューはそもそも
        // 短命(1ターンの「thinking 中」だけ)で使い回されないため、残留しても実害は無い。
        .onAppear { pulsing = true }
    }
}

/// 検索の現在ヒットターンの目印。履歴画面(SessionDetailView.SearchMatchHighlight)と同じ
/// 流儀(フェードせず持続点灯。次のヒットへ移動するまで、または検索バーを閉じるまで点いたまま)。
private struct CodeImpactSearchMatchHighlight: ViewModifier {
    let isCurrentMatch: Bool

    func body(content: Content) -> some View {
        content
            .background {
                if isCurrentMatch {
                    HCRadius.shape(HCRadius.control)
                        .fill(HCColor.cinnamon.opacity(0.14))
                }
            }
            .animation(.easeInOut(duration: 0.15), value: isCurrentMatch)
    }
}

/// questionBubble(for:) の実体。バブルを行の右端に寄せ、長文でも横幅いっぱいに
/// 伸びないよう最大幅を行の幅の8割程度に抑えて折り返す。
/// 自分の親からどれだけ幅を貰えるかは実行時にしか分からないため、`.frame(maxWidth: .infinity)`
/// で行いっぱいに広がった状態を GeometryReader を .background として重ねて計測し
/// (LevelMeter と同じ「幅だけ読む」書き方)、その8割を折り返しの上限として
/// バブル側の `.frame(maxWidth:)` に渡す。計測前(初回描画)は上限なしで一旦描画し、
/// 幅が判明した次のフレームで上限が効く。
private struct QuestionBubbleRow: View {
    let text: String
    @State private var rowWidth: CGFloat?

    var body: some View {
        Text(text)
            .textSelection(.enabled)
            .font(HCFont.body)
            .lineSpacing(3)
            .foregroundStyle(HCSkinColor.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .skinSurface(standardRadius: HCRadius.control)
            .frame(maxWidth: rowWidth.map { $0 * 0.8 }, alignment: .trailing)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .background(
                GeometryReader { geometry in
                    Color.clear
                        .onAppear { rowWidth = geometry.size.width }
                        .onChange(of: geometry.size.width) { _, newWidth in rowWidth = newWidth }
                }
            )
    }
}

/// エージェント出力を `## セクション` 見出し単位でアコーディオン表示する。
/// 要約側の SummaryParser は 4 セクション固定のスキーマ判定で流用できないため、
/// この画面専用の最小実装を持つ。
///
/// 最初の `## ` より前に本文があれば、それを見出し無しのセクションとして常時表示する。
/// 見出し付きセクションの開閉は、ビューの @State ではなく model.codeImpactSectionOverrides に
/// 持たせる。ストリーミング表示と完了表示でこのビューの実体が作り直されても
/// (ユーザーが開いた・畳んだセクションが)引き継がれるようにするため。
/// key は「ターン番号:見出しタイトル」("\(turnIndex):\(title)")にし、複数ターンをまたいで
/// 同じ見出し("根拠と補足" など)が出ても開閉状態が衝突しないようにする。
/// 未操作なら、最新ターン・過去ターンとも折りたたみを初期値にする(結果を一望できるよう
/// 本文を畳んでおき、必要な見出しだけユーザーが開く)。
///
/// タイトルが「回答」のセクションは見出し行(chevron 含む)を出さず、本文だけを常時展開で
/// 表示する。質問バブルの直下に答えがそのまま続く見た目にするための特例。
///
/// タイトルが「次の一手」のセクションも同様にアコーディオンにせず常時表示するが、こちらは
/// 「回答」と違って面を持つアクションブロックとして目立たせる(質問の目的に対して実際に
/// 確認・作業すべきことがあるときだけ AI が出力するセクションのため)。プロンプト側
/// (AgentCodeImpactAnalyzer.questionPrompt)が該当なしでは丸ごとセクションを出力しない
/// 仕様なので、このビュー側では「無ければ表示しない」を別途分岐する必要はなく、
/// sections に含まれていなければ自然に描画されない。
///
/// セクション本文は行単位で流す前にフェンスブロック(```)を切り出す。```mermaid だけ図として
/// 描画対象にし、それ以外のフェンスは言語名を捨ててコード表示にする(詳細は Segment 参照)。
private struct CodeImpactResultView: View {
    let model: AppModel
    /// このターンが codeImpactTurns の何番目か(進行中のターンは turns.count)。
    /// セクション開閉の overrides キーをターンごとに分けるために使う。
    let turnIndex: Int
    /// このターンの ```choices(AI 側からの選択肢確認)を操作できるか。確定ターン
    /// (turnID != nil)かつ最新ターンかつ model.codeImpactAnalysisState が .completed の
    /// ときだけ true になる(呼び出し側の resultView(turnIndex:turnID:result:isLatest:)が
    /// 判定して渡す)。false の間は ChoicesView 側で全体を disabled + 半透明にする。
    let isInteractive: Bool
    /// 質問応答パネルの対象セッション開始時刻。elapsedChipDisplay / convertWallClockTokens が
    /// 壁時計→経過時間の変換に使う。model.codeImpactTargetSessionStartDate は内部で
    /// sessions.first(where:) の線形探索を伴うため、トークン・行ごとに呼び直さず、
    /// このビューの生成時に 1 回だけ取得しておく。
    private let sessionStartDate: Date?
    /// init 時に一度だけパースした結果。View の body は result が変わるたびに
    /// (ストリーミングの断片・完了時の確定結果それぞれで)このビュー自体が作り直されるため、
    /// computed property にして body 評価ごとに全文パースし直す必要はない。
    /// 確定ターンは呼び出し側(turnsScrollView)が CodeImpactSectionsCache 経由で
    /// パース済みの sections を渡す(下の sections: init)ため、ここでの再パースは
    /// 進行中のターン(ストリーミングの断片)だけで起きる。
    private let sections: [Section]
    /// ```decision-history フェンス(経緯回答が該当議題を指定するもの)の抽出結果。
    /// 非 nil ならタイムラインカード(DecisionHistoryCardsView)を本文の下に描く。
    /// フェンスの抽出は sections のパースより前に行う(DecisionHistoryFence 参照)ため、
    /// sections にはフェンスの生 JSON は含まれない。
    private let decisionHistoryPrompt: DecisionHistoryFence.Prompt?
    /// ```decision-history フェンスの開始行はあるが閉じていない(ストリーミング途中)。
    /// 確定ターン(sections: init)はこの状態を経由しないため常に false。
    private let isDecisionHistoryPending: Bool

    init(
        result: String, model: AppModel, turnIndex: Int, isInteractive: Bool,
        groupMeetings: [String: PromiseMeeting]
    ) {
        self.model = model
        self.turnIndex = turnIndex
        self.isInteractive = isInteractive
        self.sessionStartDate = model.codeImpactTargetSessionStartDate
        let extraction = DecisionHistoryFence.extractFirst(from: result)
        self.sections = Self.parseSections(
            from: extraction.body, sessionStartDate: sessionStartDate,
            groupMeetings: groupMeetings)
        self.decisionHistoryPrompt = extraction.prompt
        self.isDecisionHistoryPending = extraction.isPending
    }

    /// 確定ターン用: 呼び出し側(CodeImpactSectionsCache 経由)で既にパース済みの sections と
    /// decisionHistoryPrompt を受け取り、再パースを省く。
    init(
        sections: [Section], decisionHistoryPrompt: DecisionHistoryFence.Prompt?,
        model: AppModel, turnIndex: Int, isInteractive: Bool
    ) {
        self.model = model
        self.turnIndex = turnIndex
        self.isInteractive = isInteractive
        self.sessionStartDate = model.codeImpactTargetSessionStartDate
        self.sections = sections
        self.decisionHistoryPrompt = decisionHistoryPrompt
        self.isDecisionHistoryPending = false
    }

    fileprivate struct Section {
        let title: String?
        let segments: [Segment]
    }

    /// セクション本文をフェンスブロック単位で切り出したもの。
    /// ```mermaid フェンスと ```choices フェンスだけ特別扱いし、それ以外のフェンスは言語名を
    /// 捨てて一律コード表示にする。フェンスに挟まれていない行は従来どおり行単位で描画する。
    fileprivate enum Segment {
        case text([Substring])
        case table(ChatAnswerTable)
        case code(String)
        case mermaid(String)
        case choices(ChoicePrompt)
        /// ```weights フェンス(重みの棒)。パース済みの話題と時間。
        case weights(TopicWeights)
        /// ```deadlines フェンス(期限の暦)。パース済みの期限・予定。weights と同じく
        /// ```回答 の直後に置く契約で、セクション内の元の位置にそのまま描かれる
        /// (choices のようにターンの一番下へ引き上げはしない)。
        case deadlines(DeadlineCalendar)
        /// ```promises フェンス(約束の追跡)。グループ対象だけで、deadlines と同じく
        /// セクション内の元の位置に描かれる。
        case promises(PromiseTracker)
        /// ストリーミング途中の書きかけ ```choices / ```weights / ```deadlines フェンス。
        /// 生 JSON は見せず、「準備中」の合図(中央スピナー)だけを出すための場所取り。
        /// choices と同じくターンの一番下へ引き上げて表示する(hasPendingChoices /
        /// sectionsWithoutChoices が対象にする)。weights・deadlines は ```回答 の直後に置く
        /// 契約だが、フェンスが閉じるまでは後続セクション自体がまだ届いていないため、
        /// 「ターンの一番下」は結果として「回答の直後」とほぼ一致する。フェンスが閉じて
        /// .weights / .deadlines に切り替わってからは、他のセグメントと同じくセクション内の
        /// 元の位置にそのまま描かれる(引き上げの対象外)。
        case choicesPending
    }

    /// ```choices フェンスの中身(JSON)をパースした結果。AI 側から選択肢を提示して
    /// 確認するための構造(AgentCodeImpactAnalyzer.questionPrompt の choicesParagraph 参照)。
    fileprivate struct ChoicePrompt {
        struct Option {
            let label: String
            let detail: String?
        }
        let question: String
        let options: [Option]
    }

    /// ```choices フェンスの JSON 本文と対応する Decodable。キー名はプロンプト側
    /// (choicesParagraph)と一致させること。
    private struct ChoicesJSON: Decodable {
        struct Option: Decodable {
            let label: String
            let detail: String?
        }
        let question: String
        let options: [Option]
    }

    /// choices フェンスの中身を ChoicePrompt にパースする。JSON として壊れている・
    /// question が空・options が 0 個のいずれかなら nil を返し、呼び出し側(segments(from:))は
    /// 通常のコード表示にフォールバックする(ストリーミング中の未完フェンスもここで弾かれる)。
    private static func parseChoicePrompt(_ json: String) -> ChoicePrompt? {
        guard let data = json.data(using: .utf8),
            let decoded = try? JSONDecoder().decode(ChoicesJSON.self, from: data)
        else { return nil }
        let question = decoded.question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return nil }
        let options = decoded.options.compactMap { option -> ChoicePrompt.Option? in
            let label = option.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty else { return nil }
            let detail = option.detail?.trimmingCharacters(in: .whitespacesAndNewlines)
            return ChoicePrompt.Option(label: label, detail: (detail?.isEmpty == false) ? detail : nil)
        }
        guard !options.isEmpty else { return nil }
        return ChoicePrompt(question: question, options: options)
    }

    /// 行の並びをテキスト/コード/mermaid のセグメントに分割する。
    /// 閉じフェンスが無いまま入力が終わる(ストリーミング途中)場合は、開始行の言語に関わらず
    /// そこまでをコードセグメントとして扱う(mermaid として確定させない)。
    ///
    /// sessionStartDate は ```weights フェンスの壁時計(HH:MM:SS)を経過秒へ変換するために使う
    /// (TopicWeights.parse の offset クロージャの元)。取得できない(グループ対象など)場合は
    /// ```weights は .code へフォールバックするか、JSON 自体は壊れていなければ何も描画しない
    /// (下の分岐参照)。
    private static func segments(
        from lines: [Substring], sessionStartDate: Date?, groupMeetings: [String: PromiseMeeting]
    ) -> [Segment] {
        var result: [Segment] = []
        var textBuffer: [Substring] = []

        func flushText() {
            guard !textBuffer.isEmpty else { return }
            var start = 0
            var index = 0
            while index < textBuffer.count {
                if let table = ChatAnswerTable.parse(textBuffer, at: index) {
                    if start < index { result.append(.text(Array(textBuffer[start..<index]))) }
                    result.append(.table(table))
                    index += table.rows.count + 2
                    start = index
                } else {
                    index += 1
                }
            }
            if start < index { result.append(.text(Array(textBuffer[start...]))) }
            textBuffer = []
        }

        var index = 0
        while index < lines.count {
            let line = lines[index]
            guard line.hasPrefix("```") else {
                textBuffer.append(line)
                index += 1
                continue
            }
            let language = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces).lowercased()
            var body: [Substring] = []
            var cursor = index + 1
            var closed = false
            while cursor < lines.count {
                if lines[cursor].hasPrefix("```") {
                    closed = true
                    break
                }
                body.append(lines[cursor])
                cursor += 1
            }
            flushText()
            let joined = body.joined(separator: "\n")
            if closed {
                if language == "mermaid" {
                    result.append(.mermaid(joined))
                } else if language == "choices" {
                    // パースできた時だけ選択肢 UI として出す。壊れた JSON をコード表示へ
                    // 落とすと AI の内部形式(生 JSON)がそのまま画面に漏れるため、
                    // 失敗時は何も描画しない。
                    if let prompt = parseChoicePrompt(joined) {
                        result.append(.choices(prompt))
                    }
                } else if language == "weights" {
                    if let sessionStartDate {
                        if let weights = TopicWeights.parse(joined, offset: { stamp in
                            TranscriptParser.offsetSeconds(
                                forWallClock: stamp, sessionStart: sessionStartDate,
                                allowDayCrossing: false
                            ).map(TimeInterval.init)
                        }) {
                            result.append(.weights(weights))
                        } else {
                            // JSON 自体が壊れている(choices と同じ方針で .code へ落とす)。
                            result.append(.code(joined))
                        }
                    } else if TopicWeights.isWellFormed(joined) {
                        // JSON 自体は壊れていないが、対象セッションの開始時刻が引けず
                        // (グループ対象、またはライブでまだ sessions に載っていない等)
                        // 経過秒へ変換できない。生 JSON を .code で見せるのも不適切なため、
                        // 何も描画しない(choices の壊れた JSON と同じ「場所取りなし」)。
                    } else {
                        result.append(.code(joined))
                    }
                } else if language == "deadlines" {
                    if let sessionStartDate {
                        if let calendar = DeadlineCalendar.parse(joined, offset: { stamp in
                            TranscriptParser.offsetSeconds(
                                forWallClock: stamp, sessionStart: sessionStartDate,
                                allowDayCrossing: false
                            ).map(TimeInterval.init)
                        }) {
                            result.append(.deadlines(calendar))
                        } else {
                            result.append(.code(joined))
                        }
                    } else if DeadlineCalendar.isWellFormed(joined) {
                        // weights と同じ理由(sessionStartDate が引けず経過秒へ変換できない)で
                        // 何も描画しない。
                    } else {
                        result.append(.code(joined))
                    }
                } else if language == "promises" {
                    if !groupMeetings.isEmpty {
                        if let tracker = PromiseTracker.parse(joined, meeting: { groupMeetings[$0] }) {
                            result.append(.promises(tracker))
                        } else if !PromiseTracker.isWellFormed(joined) {
                            // JSON として読めるのに項目が全部落ちた場合は、生 JSON を見せず何も描かない。
                            result.append(.code(joined))
                        }
                    } else if PromiseTracker.isWellFormed(joined) {
                        // グループ対象でない(識別子の表が空)。AI が単一セッションで出してしまっても
                        // 生 JSON は見せず、何も描画しない。
                    } else {
                        result.append(.code(joined))
                    }
                } else {
                    result.append(.code(joined))
                }
                index = cursor + 1
            } else if language == "choices" || language == "weights" || language == "deadlines"
                || language == "promises"
            {
                // ストリーミング途中の書きかけフェンス。生 JSON を見せず、中央スピナー
                // (choicesPending)で場所だけ知らせる。フェンスが閉じてパースできた時に
                // それぞれの表示へ置き換わる。
                result.append(.choicesPending)
                index = lines.count
            } else {
                result.append(.code(joined))
                index = lines.count
            }
        }
        flushText()
        return result
    }

    fileprivate static func parseSections(
        from result: String, sessionStartDate: Date?, groupMeetings: [String: PromiseMeeting] = [:]
    ) -> [Section] {
        var sections: [Section] = []
        var title: String?
        var lines: [Substring] = []
        var started = false

        func flush() {
            guard started else { return }
            sections.append(
                Section(
                    title: title,
                    segments: Self.segments(
                        from: lines, sessionStartDate: sessionStartDate, groupMeetings: groupMeetings)))
        }

        for line in result.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("## ") {
                flush()
                title = String(line.dropFirst(3))
                lines = []
                started = true
            } else {
                started = true
                lines.append(line)
            }
        }
        flush()
        return sections
    }

    /// セクション本文をプレーンテキストへ結合する(ページ内検索がセクション単位で検索語を
    /// 含むか判定するために使う。CodeImpactAskPane.openMatchingSections 参照)。
    /// choices/weights/choicesPending は生 JSON を検索対象にしないため除く。
    fileprivate static func plainText(of segments: [Segment]) -> String {
        segments.map { segment -> String in
            switch segment {
            case .text(let lines): return lines.joined(separator: "\n")
            case .table(let table): return table.markdown
            case .code(let code): return code
            case .mermaid(let code): return code
            case .choices, .weights, .deadlines, .promises, .choicesPending: return ""
            }
        }.joined(separator: "\n")
    }

    /// AI は ```choices フェンスを回答の末尾に置くため、パース結果ではそのまま最後の
    /// セクション(たとえば「根拠と補足」)の本文に紛れ込む。そのセクションが折りたたまれて
    /// いると選択肢が見えなくなってしまうため、描画側(body)で choices セグメントだけを
    /// 全セクションから抜き出し、セクション本文からは除いたうえでターンの一番下に
    /// 常時表示で出す。パース結果(CodeImpactSectionsCache のキャッシュ)自体はそのまま
    /// 使い回し、この組み替えは毎回の body 評価内で行う。
    private var sectionsWithoutChoices: [Section] {
        sections.compactMap { section in
            let filtered = section.segments.filter { segment in
                switch segment {
                case .choices, .choicesPending: return false
                default: return true
                }
            }
            // choices を抜いた結果すべて空になったセクション(中身が choices だけだった)は、
            // 見出しだけの空アコーディオンを残さない。
            if filtered.isEmpty, !section.segments.isEmpty { return nil }
            return Section(title: section.title, segments: filtered)
        }
    }

    /// 全セクションから抜き出した choices セグメント。プロンプト上は 1 個だけ出す約束
    /// (AgentCodeImpactAnalyzer.questionPrompt の choicesParagraph)だが、複数出力された
    /// 場合に備えて出現順に全部拾う。
    private var trailingChoicePrompts: [ChoicePrompt] {
        sections.flatMap { section in
            section.segments.compactMap { segment -> ChoicePrompt? in
                if case .choices(let prompt) = segment { return prompt }
                return nil
            }
        }
    }

    /// ストリーミング途中の書きかけ choices フェンスがあるか。choices と同じ理由で
    /// セクションの外(ターンの一番下)へ引き上げ、中央スピナーとして描く。
    private var hasPendingChoices: Bool {
        sections.contains { section in
            section.segments.contains { segment in
                if case .choicesPending = segment { return true }
                return false
            }
        }
    }

    var body: some View {
        // セクション同士の切れ目(例: 回答 ⇄ 次の一手、根拠と補足 ⇄ 選択肢)には、
        // セクション内部の行間(segmentBlock の spacing 8 や lineSpacing)より広い余白を
        // 追加で挟み、「ブロックの切れ目 > ブロック内の行間」の階層を作る。各セクション・
        // choices は自前で見出し直後の padding(.top, 10 前後)を持つため、ここでは
        // 先頭以外の要素にだけ追加で 8pt 足す(2 つ合わせて 18pt 前後がセクション区切りの
        // 目安になる)。
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(sectionsWithoutChoices.enumerated()), id: \.offset) { index, section in
                sectionView(section: section)
                    .padding(.top, index == 0 ? 0 : 8)
            }
            if let decisionHistoryPrompt {
                // 経緯回答のタイムラインカード。AI の文章ではなく decisions.json の記録を
                // そのまま描く(DecisionHistoryCardsView 参照)。
                DecisionHistoryCardsView(topicIds: decisionHistoryPrompt.topicIds, model: model)
                    .padding(.top, sectionsWithoutChoices.isEmpty ? 0 : 18)
            } else if isDecisionHistoryPending {
                // カードの生成待ち(```decision-history フェンスの生成中)。choices の
                // 生成待ちと同じ、場所取りのスピナーだけを出す。
                HStack {
                    Spacer()
                    ProgressView()
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                    Spacer()
                }
                .padding(.vertical, 10)
            }
            ForEach(Array(trailingChoicePrompts.enumerated()), id: \.offset) { index, prompt in
                ChoicesView(prompt: prompt, model: model, isInteractive: isInteractive)
                    .padding(.top, index == 0 ? 18 : 8)
            }
            if hasPendingChoices {
                // 選択肢の生成待ち。本文の下・中央で小さく回して「ここに何か出る」と伝える。
                HStack {
                    Spacer()
                    ProgressView()
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                    Spacer()
                }
                .padding(.vertical, 14)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // 本文中のファイルパスをクリックで開けるようにする(下の linkedInlineMarkdown が
        // .link にセットした file:// URL だけを対象にする)。http 等が AI 出力に混ざっても
        // 会議中に勝手にブラウザを開かないよう、file URL 以外は discarded にする。
        // タイムスタンプのジャンプ(model.revealTranscript(atTime:))は、以前はここを
        // 経由するリンク(hearcat-reveal スキーム)だったが、チップを Button 化した
        // ことで直接 model を呼べるようになり、このハンドラを経由しなくなった
        // (timestampBulletRow 参照)。
        .environment(\.openURL, OpenURLAction { url in
            guard url.isFileURL else { return .discarded }
            NSWorkspace.shared.open(url)
            return .handled
        })
    }

    /// 「(なし)」相当として実質空とみなす文字列。半角括弧・全角括弧・括弧無しの「なし」単体を
    /// すべて許容する(モデルの出力揺れを吸収するため)。
    private static let emptyNextStepPlaceholders: Set<String> = ["(なし)", "\u{FF08}なし\u{FF09}", "なし"]

    /// 「次の一手」セクションが実質空かどうか。.text セグメントの中身をすべて結合して
    /// trim した結果が、空文字か emptyNextStepPlaceholders のいずれかに一致する場合だけ
    /// true を返す。.code / .mermaid / .choices が 1 つでも含まれる場合は、実体のある
    /// コンテンツとみなして false(空扱いしない)。
    private static func isEffectivelyEmptyNextStep(_ segments: [Segment]) -> Bool {
        var combinedText = ""
        for segment in segments {
            switch segment {
            case .text(let lines):
                combinedText += lines.joined(separator: "\n")
            case .table, .code, .mermaid, .choices, .weights, .deadlines, .promises, .choicesPending:
                return false
            }
        }
        let trimmed = combinedText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || Self.emptyNextStepPlaceholders.contains(trimmed)
    }

    @ViewBuilder
    private func sectionView(section: Section) -> some View {
        if let title = section.title {
            if title == AgentCodeImpactAnalyzer.answerSectionTitle {
                segmentBlock(section.segments, answer: true)
            } else if title == AgentCodeImpactAnalyzer.nextStepSectionTitle {
                // プロンプト側(AgentCodeImpactAnalyzer.questionPrompt)は「次に確認・作業
                // すべきことが無ければ見出しごと出力しない」と指示済みだが、モデルが指示を
                // 誤って見出しだけ残し、本文に「(なし)」とだけ書いてくることが実機で
                // 発生した。プロンプト指示だけでは再発するため、表示側でも実質空なら
                // actionBlock(面を持つ強調ブロック)を描画しない保険を入れる。
                if !Self.isEffectivelyEmptyNextStep(section.segments) {
                    actionBlock(section.segments)
                }
            } else {
                // 見出しと本文の間(spacing)は詰めすぎない。ラベル直下に本文が張り付くと
                // 「根拠と補足」のような複数行リストが窮屈に見える。
                VStack(alignment: .leading, spacing: 10) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { toggle(title: title) }
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "chevron.right")
                                .font(HCFont.style(.caption1, weight: .semibold))
                                .foregroundStyle(HCSkinColor.textDim)
                                .rotationEffect(.degrees(isExpanded(title: title) ? 90 : 0))
                            Text(title)
                                .font(HCFont.style(.callout, weight: .semibold))
                                .foregroundStyle(HCSkinColor.textPrimary)
                            Spacer(minLength: 0)
                        }
                        .padding(.top, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .pointingHandOnHover()

                    if isExpanded(title: title) {
                        segmentBlock(section.segments)
                            .padding(.leading, 18)
                    }
                }
            }
        } else {
            segmentBlock(section.segments, answer: true)
        }
    }

    /// このターム内で見出しタイトルを一意にする key(ターンをまたいだ同名見出しの衝突防止)。
    private func overrideKey(title: String) -> String {
        "\(turnIndex):\(title)"
    }

    /// 開閉判定。ユーザーが未操作なら、最新・過去ターンとも折りたたみを初期値にする
    /// (根拠と補足のような補足情報は、読みたい人だけが開けばよい)。
    private func isExpanded(title: String) -> Bool {
        model.codeImpactSectionOverrides[overrideKey(title: title)] ?? false
    }

    private func toggle(title: String) {
        model.codeImpactSectionOverrides[overrideKey(title: title)] = !isExpanded(title: title)
        codeImpactOverlayLogger.info(
            "セクション開閉: key=\(overrideKey(title: title), privacy: .public) 新値=\(isExpanded(title: title), privacy: .public)"
        )
    }

    /// 「次の一手」セクション専用の見た目。他のセクションの見出し行(`.padding(.top, 10)`)と
    /// 上マージンを揃えつつ、面を持つブロックとして本文を囲む。
    private func actionBlock(_ segments: [Segment]) -> some View {
        HStack(alignment: .top, spacing: 8) {
            // 唯一の強調ブロック。本文と同じ白系だとラベルが埋もれて読み分けづらいため、
            // ここのラベルと矢印だけアクセント色にする(押せる要素ではないが、パネルで
            // 一番見せたい行としての例外)。
            Image(systemName: "arrow.right")
                .font(HCFont.style(.callout, weight: .semibold))
                .foregroundStyle(HCSkinColor.accentText)
            VStack(alignment: .leading, spacing: 4) {
                Text("次の一手")
                    .font(HCFont.style(.caption1, weight: .semibold))
                    .foregroundStyle(HCSkinColor.accentText)
                segmentBlock(segments)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .skinSurface(standardRadius: HCRadius.control)
        .padding(.top, 10)
    }

    @ViewBuilder
    private func segmentBlock(_ segments: [Segment], answer: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                segmentView(segment, highlightConclusion: answer && index == 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func segmentView(_ segment: Segment, highlightConclusion: Bool) -> some View {
        switch segment {
        case .text(let lines):
            VStack(alignment: .leading, spacing: 6) {
                let first = highlightConclusion ? lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) : nil
                ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                    let text = line.trimmingCharacters(in: .whitespaces)
                    if index == first, text.hasPrefix("**"), text.hasSuffix("**"), text.count > 4 {
                        Text(linkedInlineMarkdown(text))
                            .font(HCFont.title3)
                            .foregroundStyle(HCSkinColor.textPrimary)
                            .lineSpacing(4)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 12)
                            .overlay(alignment: .leading) {
                                Capsule().fill(HCSkinColor.accentText).frame(width: 3)
                            }
                            .padding(.vertical, 4)
                    } else {
                        lineView(String(line))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .table(let table):
            if let visual = ChatAnswerVisual(table: table) {
                ChatAnswerVisualView(table: table, visual: visual, markdown: linkedInlineMarkdown)
            } else {
                ChatAnswerTableView(table: table, markdown: linkedInlineMarkdown)
            }
        case .code(let code):
            fenceCodeView(code)
        case .mermaid(let code):
            mermaidSegmentView(code)
        case .choices(let prompt):
            ChoicesView(prompt: prompt, model: model, isInteractive: isInteractive)
        case .weights(let weights):
            TopicWeightsView(weights: weights, model: model)
                .padding(.top, 4)
        case .deadlines(let calendar):
            if let sessionStartDate {
                DeadlineCalendarView(calendar: calendar, sessionStartDate: sessionStartDate, model: model)
                    .padding(.top, 4)
            }
        case .promises(let tracker):
            PromiseTrackerView(tracker: tracker, model: model)
                .padding(.top, 4)
        case .choicesPending:
            // body 側でターンの一番下へ引き上げて中央スピナーとして描くため、
            // セクション内では何も出さない(sectionsWithoutChoices で除外済みのはずだが網羅用)。
            EmptyView()
        }
    }

    /// mermaid セグメントの描画。閉じフェンスが無い間はセグメント分割の時点で `.code` 扱いに
    /// なる(segments(from:) 参照)ため、ここに来るのは常に閉じフェンス済みの確定した mermaid。
    /// 描画は MermaidBlockView に委ね、そちらが描画失敗時のフォールバック
    /// (コードと同じ見た目の raw 表示)を持つ。
    @ViewBuilder
    private func mermaidSegmentView(_ code: String) -> some View {
        MermaidBlockView(code: code)
    }

    /// セクション本文 1 行分の描画。箇条書き(`- ` / `* `)・番号付きリスト(`1. ` 等)は先頭に
    /// マーカーを置き、行頭の空白 2 文字ごとに 12pt のインデントを足す。`> ` は引用行、
    /// `### ` は小見出し、前後の空白だけを許して `---` のみの行は水平線(`***` `___` は対象外。
    /// AI にも `---` だけを使うよう指示しているため、他の区切り記法までは見ない)、
    /// それ以外は本文段落として折り返し表示する。
    @ViewBuilder
    private func lineView(_ raw: String) -> some View {
        let leadingSpaces = raw.prefix(while: { $0 == " " }).count
        let text = raw.drop(while: { $0 == " " })
        if text.hasPrefix("- ") || text.hasPrefix("* ") {
            let bulletContent = String(text.dropFirst(2))
            if let path = Self.pathBulletComponents(
                bulletContent, referenceFolder: model.codeImpactActiveReferenceFolder)
            {
                pathBulletRow(pathToken: path.path, description: path.description, url: path.url)
                    .padding(.leading, CGFloat(leadingSpaces / 2) * 12)
            } else if let timestamp = Self.timestampBulletComponents(bulletContent) {
                timestampBulletRow(chip: timestamp.chip, rest: timestamp.rest)
                    .padding(.leading, CGFloat(leadingSpaces / 2) * 12)
            } else {
                bulletRow(body: bulletContent) { EmptyView() }
                    .padding(.leading, CGFloat(leadingSpaces / 2) * 12)
            }
        } else if let numbered = Self.numberedListComponents(String(text)) {
            bulletRow(marker: numbered.marker, body: numbered.rest) { EmptyView() }
                .padding(.leading, CGFloat(leadingSpaces / 2) * 12)
        } else if text.hasPrefix("> ") || text == ">" {
            let quoteContent = text.hasPrefix("> ") ? String(text.dropFirst(2)) : ""
            quoteRow(quoteContent)
                .padding(.leading, CGFloat(leadingSpaces / 2) * 12)
        } else if text.hasPrefix("### ") {
            Text(String(text.dropFirst(4)))
                .font(HCFont.style(.title3, weight: .bold))
                .foregroundStyle(HCSkinColor.textPrimary)
                .padding(.top, 16)
        } else if raw.trimmingCharacters(in: .whitespaces) == "---" {
            Rectangle()
                .fill(HCSkinColor.divider)
                .frame(height: 1)
                .padding(.vertical, 8)
        } else if raw.trimmingCharacters(in: .whitespaces).isEmpty {
            Spacer().frame(height: 8)
        } else {
            Text(linkedInlineMarkdown(raw))
                .font(HCFont.body)
                .foregroundStyle(HCSkinColor.textBody)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// `> ` 引用行の描画。左に縦バーを添え、本文は控えめな色にして地の文と区別する。
    /// 連続する引用行はそれぞれ独立して描画する(縦バーが行ごとに切れても、引用であることは
    /// 伝わるため、複数行を跨いで 1 本に繋げる特別な処理はしない)。
    private func quoteRow(_ body: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            HCRadius.shape(1.5)
                .fill(HCColor.accentStroke)
                .frame(width: 3)
            Text(linkedInlineMarkdown(body))
                .font(HCFont.body)
                .foregroundStyle(HCSkinColor.textDim)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    /// 行頭の `数字 1〜2 桁 + ". "` を番号付きリストのマーカーとして検出する。
    private static let numberedListRegex = try! NSRegularExpression(pattern: #"^(\d{1,2})\.\s"#)

    /// 番号付きリスト行のマーカー(`1.` 等)と、それ以降の本文に分ける。マッチしなければ nil。
    private static func numberedListComponents(_ text: String) -> (marker: String, rest: String)? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = numberedListRegex.firstMatch(in: text, options: [], range: range),
            let numberRange = Range(match.range(at: 1), in: text),
            let matchRange = Range(match.range, in: text)
        else { return nil }
        return ("\(text[numberRange]).", String(text[matchRange.upperBound...]))
    }

    /// 箇条書き 1 行の共通の骨組み(マーカー + 先頭の特別要素(あれば)+ 本文)。マーカーは
    /// 既定で「•」だが、番号付きリスト(numberedListComponents)は自分の番号を渡す。
    /// デフォルトの箇条書き(leading が EmptyView)と timestampBulletRow(leading にチップ
    /// ボタン)の 2 箇所がここを使う。pathBulletRow だけは、行頭要素(パス)と本文を別列に分けると
    /// 長い行で折り返しが崩れる問題があったため、1 本の AttributedString に流し込む
    /// 専用実装に切り替えており、ここは経由しない(パスは長くなりがちだが、タイムスタンプは
    /// elapsedChipDisplay の経過時間表記で最長 11 文字程度に収まるため、2 列構造でも崩れない)。
    private func bulletRow<Leading: View>(
        marker: String = "•", body: String, @ViewBuilder leading: () -> Leading
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(marker)
                .font(HCFont.body)
                .foregroundStyle(HCColor.placeholderText)
            leading()
            Text(linkedInlineMarkdown(body))
                .font(HCFont.body)
                .foregroundStyle(HCSkinColor.textBody)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 「- 相対パス — 説明」形式の箇条書き行専用のレイアウト。
    /// パス部分をボタン化した旧実装は、パスと説明をそれぞれ別列(2 列)として個別に
    /// 折り返していたため、パスが長いとリンクが千切れて説明文が右の狭い列に押し込まれる
    /// レイアウト崩れが起きていた。「パス — 説明」を 1 本の AttributedString にまとめ、
    /// bulletRow と同じ 1 本のテキストとして流し込み、通常の文章と同じ自然な折り返しに
    /// する(2 列構造をやめたので、この行専用に bulletRow は使わず直接組む)。
    /// パスのクリックは Button ではなく AttributedString の .link に任せる。開く処理は
    /// CodeImpactResultView.body の .environment(\.openURL, ...) が file URL を検知して
    /// NSWorkspace で開く。
    /// トレードオフ: Button をやめたため、パス部分にホバーしても指カーソルではなく I ビームに
    /// なる(以前は「.link のままだと I ビームになるため Button にした」という理由で
    /// Button 化していたが、長いパスで 2 列レイアウトが崩れる問題のほうを優先し、
    /// カーソル表現よりも折り返しの自然さを取った)。
    private func pathBulletRow(pathToken: String, description: String, url: URL) -> some View {
        var pathRun = AttributedString(pathToken)
        pathRun.font = HCFont.monospaced(size: 12)
        pathRun.foregroundColor = AppSettings.shared.isClay ? HCClay.primary : HCColor.accentText
        pathRun.underlineStyle = Text.LineStyle.single
        pathRun.link = url

        var descriptionRun = AttributedString(" — \(description)")
        descriptionRun.font = HCFont.body
        descriptionRun.foregroundColor = AppSettings.shared.isClay ? HCClay.text : HCColor.textBody

        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("•")
                .font(HCFont.body)
                .foregroundStyle(HCColor.placeholderText)
            Text(pathRun + descriptionRun)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 箇条書き 1 行の中身(先頭の「- 」を除いた文字列)が「相対パス — 説明」の形になっていて、
    /// かつ先頭トークン(区切りより前の全体)が資料フォルダを基準に実在解決できる場合だけ、
    /// パス部分と説明部分を分けて返す。それ以外(区切りが無い/パスが実在しない)は nil を返し、
    /// 呼び出し側は従来どおりの行全体を1本のテキストとして扱う。
    private static func pathBulletComponents(
        _ content: String, referenceFolder: String?
    ) -> (path: String, description: String, url: URL)? {
        guard let separatorRange = content.range(of: " — ") else { return nil }
        let pathToken = String(content[content.startIndex..<separatorRange.lowerBound])
            .trimmingCharacters(in: .whitespaces)
        guard !pathToken.isEmpty,
            let url = ResolvedPathCache.shared.resolvedURL(for: pathToken, referenceFolder: referenceFolder)
        else { return nil }
        let description = String(content[separatorRange.upperBound...])
        return (pathToken, description, url)
    }

    /// 箇条書き行頭のタイムスタンプ(`HH:MM` / `HH:MM:SS`、または `〜` `~` `-` で繋いだ範囲)を
    /// 検出する正規表現。`^` で行頭に固定し、直後が数字・コロン以外(または文字列終端)の
    /// 場合だけマッチさせる。空白限定にしないのは、`16:31:47「発言…」` のように時刻の直後に
    /// かぎ括弧が続く行もチップにするため。数字とコロンを除外しておけば、`12:345` のような
    /// 数字列の続きや `1:23:456` の部分一致を誤って時刻と見なすことはない。
    private static let timestampBulletRegex = try! NSRegularExpression(
        pattern: #"^\s*\d{1,2}:\d{2}(?::\d{2})?(\s*[〜~\-]\s*\d{1,2}:\d{2}(?::\d{2})?)?(?=[^\d:]|$)"#)

    /// 箇条書き 1 行の中身が行頭タイムスタンプで始まる場合、チップにする部分(chip)と
    /// 残りの本文(rest)に分けて返す。始まらない場合は nil(呼び出し側は従来どおりの
    /// 1本のテキストとして扱う)。
    private static func timestampBulletComponents(_ content: String) -> (chip: String, rest: String)? {
        let range = NSRange(content.startIndex..., in: content)
        guard let match = timestampBulletRegex.firstMatch(in: content, options: [], range: range),
            let matchRange = Range(match.range, in: content)
        else { return nil }
        let chip = content[matchRange].trimmingCharacters(in: .whitespaces)
        guard !chip.isEmpty else { return nil }
        let rest = String(content[matchRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        return (chip, rest)
    }

    /// タイムスタンプ行専用のレイアウト。
    /// 一時期、チップ(背景付きの別ビュー)をやめて本文と 1 本の AttributedString に
    /// インライン化していた。時刻部分をチップとして本文と別列に分けると、折り返し行が
    /// 本文列の頭に揃ってしまい、範囲表記(例 13:29:41〜13:30:11)のような長い壁時計表記
    /// だと左に太い溝ができて本文が痩せるレイアウト崩れが起きていたため。その後、チップの
    /// 表示を経過時間表記(elapsedChipDisplay、最長 11 文字程度)に変えたことで幅の問題が
    /// 解消したため、視認性の良いチップ表示(bulletRow の leading にチップボタンを渡す
    /// 2 列構成)に戻した。チップは押せる要素で、クリックすると model.revealTranscript(atTime:)
    /// で文字起こしの該当時刻へジャンプする(押せることが分かるよう、文字色はリンクと
    /// 同じ accentText にする)。

    /// チップの開始時刻(範囲表記なら前半)を取り出す。model.revealTranscript(atTime:) は
    /// 文字起こしの stamp(壁時計)と突き合わせて該当行へジャンプするため、経過時間表示
    /// (elapsedChipDisplay)とは別に、元の壁時計表記のまま渡す必要がある。
    private static func startWallClock(forChip chip: String) -> String? {
        guard let start = chip.split(whereSeparator: { "〜~-".contains($0) }).first else { return nil }
        return start.trimmingCharacters(in: .whitespaces)
    }

    /// "HH:MM" または "HH:MM:SS"(AI が引用する壁時計時刻)を、startDate を基準にした
    /// 経過時間(分:秒)へ変換する薄い層。変換の実体(妥当性検証・秒への変換)は
    /// TranscriptParser.offsetSeconds に一元化されている。ここでは allowDayCrossing: false を
    /// 渡し、日をまたぐ場合の 24 時間補正はしない(TranscriptParser.lines の offset 計算と違い、
    /// こちらは transcript の全行を必ずどれかの offset へ解決する必要はなく、チップ表示のための
    /// ベストエフォートな変換のため、自信が持てない時は壁時計のまま出す方が安全)。パースできない・
    /// 範囲外・経過が負のいずれかに該当すれば nil を返し、呼び出し側は元の壁時計表記のまま出す。
    ///
    /// 書式は SessionDetailView / LiveSessionView の formatPlaybackTime(分を 0 埋めしない
    /// "4:38" 形式)とは違い、分を 2 桁に 0 埋めした "%02d:%02d" にする(60 分超は分が
    /// 3 桁になってよい)。"根拠と補足" などのチップは "4:38〜5:34" のように縦に並ぶため、
    /// 桁が揃わないとズレて見える(実機で報告あり)。
    private static func elapsedTimeString(forWallClock stamp: String, startDate: Date) -> String? {
        guard let offset = TranscriptParser.offsetSeconds(
            forWallClock: stamp, sessionStart: startDate, allowDayCrossing: false)
        else { return nil }
        return String(format: "%02d:%02d", offset / 60, offset % 60)
    }

    /// チップの表示だけを経過時間へ変換する(ジャンプ先は startWallClock(forChip:) 側で
    /// 元の壁時計時刻のまま持つ。ジャンプの一致判定は transcript の stamp = 壁時計で行うため、
    /// ジャンプ先まで経過時間に変えると比較が壊れる。表示とジャンプ先の基準をあえて分けている)。
    /// 開始時刻が引けない場合は元のチップ表記のまま返す。要素の変換可否の判定自体は
    /// elapsedDisplay(forToken:startDate:) に委ねる(convertWallClockTokens と共通のロジック)。
    /// startDate はビュー生成時に 1 回だけ取得した sessionStartDate をそのまま渡す
    /// (プロパティ宣言のコメント参照)。
    private func elapsedChipDisplay(forChip chip: String) -> String {
        guard let sessionStartDate else { return chip }
        return Self.elapsedDisplay(forToken: chip, startDate: sessionStartDate)
    }

    /// 壁時計トークン 1 件分(単一時刻、または「〜」「~」「-」で繋いだ範囲)を経過時間表記へ
    /// 変換する共通ロジック。elapsedChipDisplay(行頭チップ)と convertWallClockTokens
    /// (本文中のトークン)の双方から呼ばれる。範囲の要素が 1 つでも時刻として解釈できない・
    /// 経過が負になる場合は、トークン全体を元の表記のまま返す(範囲表記の片方だけ変換すると
    /// 余計に紛らわしいため)。
    private static func elapsedDisplay(forToken token: String, startDate: Date) -> String {
        let rawParts = token.split(whereSeparator: { "〜~-".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard !rawParts.isEmpty else { return token }
        let converted = rawParts.map { elapsedTimeString(forWallClock: $0, startDate: startDate) }
        guard converted.allSatisfy({ $0 != nil }) else { return token }
        return converted.compactMap { $0 }.joined(separator: "〜")
    }

    /// 本文中に現れる秒付き壁時計トークン(`HH:MM:SS`、範囲 `HH:MM:SS[〜~-]HH:MM:SS` 含む)を
    /// 検出する正規表現。timestampBulletRegex(行頭チップ検出用)と違い `^` で行頭に固定せず、
    /// 文字列中のどこにでもマッチする。境界条件(直前が数字・コロンでない/直後が数字・コロン
    /// でない)は timestampBulletRegex と同じ考え方で、`12:345` のような部分一致を誤って
    /// 時刻と見なさないようにする。
    ///
    /// 秒(2 つ目の `:\d{2}`)を必須にしているのは、`HH:MM`(秒なし)を意図的に変換対象から
    /// 除外するため: 発言の引用(「6 時に集合」「13:30 からの会議」等)をここで書き換えてしまう
    /// 事故を防ぐ。壁時計の「時刻らしさ」だけでは発言中の時刻表現と区別できないが、この
    /// アプリが AI に指示している時刻引用の書式(秒付き `HH:MM:SS`、questionPrompt 参照)は
    /// 発言中の時刻表現とほぼ衝突しないため、秒の有無を安全な境界線として使っている。
    ///
    /// 範囲の後半だけ秒なし(例 `16:56:08-16:56`)の場合、後半はこの正規表現にマッチせず、
    /// 前半の `16:56:08` だけが独立したトークンとして変換対象になる。中途半端に見えるが、
    /// 秒なし側を書き換えないという安全側の挙動として許容する。
    private static let wallClockTokenRegex = try! NSRegularExpression(
        pattern: #"(?<![\d:])\d{1,2}:\d{2}:\d{2}(?:\s*[〜~\-]\s*\d{1,2}:\d{2}:\d{2})?(?![\d:])"#)

    /// 本文テキスト中の秒付き壁時計トークンを、セッション開始からの経過時間表記へ変換する。
    /// 行頭チップ(elapsedChipDisplay/timestampBulletRow)は既に変換済みだが、AI が本文の
    /// 途中にも時刻を書いてしまうことがあり(実機で `- 16:55:38, 16:56:08-16:56:23 削り…`
    /// のように 2 個目以降の時刻が壁時計のまま残る不具合が発生)、その対策として本文側にも
    /// 同じ変換を適用する。呼び出し元(linkedInlineMarkdown)が Markdown パース・パスの
    /// リンク化を行う前に呼ぶことで、パース対象の文字列自体を書き換えてから既存パースに渡す
    /// (文字列変換 → 既存パースの順を守る。パスのリンク化はコロンを含む文字列を候補にしない
    /// ため、時刻トークンの書き換えとは衝突しない)。
    /// 開始時刻が引けない場合は変換せずそのまま返す。startDate はビュー生成時に 1 回だけ
    /// 取得した sessionStartDate をそのまま使う(プロパティ宣言のコメント参照)。
    private func convertWallClockTokens(in text: String) -> String {
        guard let sessionStartDate else { return text }
        let range = NSRange(text.startIndex..., in: text)
        let matches = Self.wallClockTokenRegex.matches(in: text, options: [], range: range)
        guard !matches.isEmpty else { return text }

        var result = ""
        var cursor = text.startIndex
        for match in matches {
            guard let matchRange = Range(match.range, in: text) else { continue }
            result += text[cursor..<matchRange.lowerBound]
            let token = String(text[matchRange])
            result += Self.elapsedDisplay(forToken: token, startDate: sessionStartDate)
            cursor = matchRange.upperBound
        }
        result += text[cursor...]
        return result
    }

    private func timestampBulletRow(chip: String, rest: String) -> some View {
        let displayText = elapsedChipDisplay(forChip: chip)
        return bulletRow(body: rest) {
            if let start = Self.startWallClock(forChip: chip) {
                Button {
                    model.revealTranscript(atTime: start)
                } label: {
                    chipLabel(displayText)
                }
                .buttonStyle(.plain)
                .pointingHandOnHover()
            } else {
                // 開始時刻が取り出せない場合(timestampBulletComponents が空でない chip を
                // 保証しているため通常は起きない)は、押せない表示だけのチップにフォールバックする。
                chipLabel(displayText)
            }
        }
    }

    /// タイムスタンプチップの見た目そのもの(押せる/押せないの両方から使う)。
    /// 押せる要素として文字色は accentText にする。角丸面は HCRadius.chip(チップ寸法の面)。
    private func chipLabel(_ text: String) -> some View {
        Text(text)
            .font(HCFont.monospaced(size: 10.5))
            .foregroundStyle(HCSkinColor.accentText)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .skinChip(standardRadius: HCRadius.chip)
    }

    /// inlineMarkdownText(SummaryView.swift 側の共通実装)に加えて、本文中の
    /// ファイルパスらしきトークンを実在確認のうえクリック可能なリンクにする。
    /// 実在しないトークンは見た目を変えない(誤リンクで存在しない場所を開いてしまうことを避けるため)。
    ///
    /// 太字・パスリンクの Markdown パースより先に convertWallClockTokens で秒付き壁時計
    /// トークンを経過時間表記へ書き換える(文字列変換 → 既存パースの順)。この関数は
    /// lineView の本文段落・bulletRow(timestampBulletRow の rest を含む)からしか呼ばれず、
    /// .code / .mermaid / choices の JSON はそもそも別経路(fenceCodeView 等)で描画されるため
    /// この変換を通らない。
    private func linkedInlineMarkdown(_ text: String) -> AttributedString {
        let text = convertWallClockTokens(in: text)
        let tokens = Self.pathTokens(in: text, referenceFolder: model.codeImpactActiveReferenceFolder)
        guard !tokens.isEmpty else { return inlineMarkdownText(text) }

        var result = AttributedString()
        var cursor = text.startIndex
        for token in tokens {
            if cursor < token.range.lowerBound {
                result += inlineMarkdownText(String(text[cursor..<token.range.lowerBound]))
            }
            var linkRun = AttributedString(String(text[token.range]))
            linkRun.link = token.url
            linkRun.foregroundColor = AppSettings.shared.isClay ? HCClay.primary : HCColor.accentText
            linkRun.underlineStyle = Text.LineStyle.single
            result += linkRun
            cursor = token.range.upperBound
        }
        if cursor < text.endIndex {
            result += inlineMarkdownText(String(text[cursor...]))
        }
        return result
    }

    /// パスらしきトークン1件分(元テキスト中の範囲と、実在確認が取れた file URL)。
    private struct PathToken {
        let range: Range<String.Index>
        let url: URL
    }

    /// パスらしきトークンの候補文字だけを拾う正規表現。日本語の文中に混ざる想定のため、
    /// 許可する文字を ASCII のパス構成要素(英数字・`_@.-/`)に絞る。マッチが `/` を含まず
    /// 拡張子(`.拡張子`)でも終わらない場合は候補から外す(isPathCandidate)。
    private static let pathTokenRegex = try! NSRegularExpression(pattern: #"[A-Za-z0-9_@.\-/]+"#)
    /// トークンの末尾が「. + 英数字」で終わっているか(拡張子らしさの判定)。
    private static let extensionSuffixRegex = try! NSRegularExpression(pattern: #"\.[A-Za-z0-9]+$"#)

    private static func isPathCandidate(_ token: String) -> Bool {
        if token.contains("/") { return true }
        let range = NSRange(token.startIndex..., in: token)
        return extensionSuffixRegex.firstMatch(in: token, range: range) != nil
    }

    /// text 中からパス候補トークンを拾い、実在確認が取れたものだけを返す
    /// (実在しないものはリンク化せず、今までどおりの文字列表示にするため)。
    private static func pathTokens(in text: String, referenceFolder: String?) -> [PathToken] {
        guard !text.isEmpty else { return [] }
        let fullRange = NSRange(text.startIndex..., in: text)
        var tokens: [PathToken] = []
        pathTokenRegex.enumerateMatches(in: text, range: fullRange) { match, _, _ in
            guard let match, let range = Range(match.range, in: text) else { return }
            let token = String(text[range])
            guard isPathCandidate(token),
                let url = ResolvedPathCache.shared.resolvedURL(for: token, referenceFolder: referenceFolder)
            else { return }
            tokens.append(PathToken(range: range, url: url))
        }
        return tokens
    }
}

/// AI 側が ```choices フェンスで出した選択肢を提示し、ユーザーの回答(選択肢のラベル、
/// または「その他」の自由入力)を追加質問として model.requestFollowUpCodeImpact(question:) に
/// 渡す。Claude Code の AskUserQuestion に近い見た目(質問文 + ラジオ風の選択行 + 送信)を、
/// パネルのトーン(surface の面・accent のアクセント)に合わせて描く。
///
/// isInteractive が false の間(過去ターン・最新でも調査中・未完了)は全体を disabled にし、
/// 既存の過去ターン opacity(0.75)に馴染むよう半透明にする。選択状態はこのビューの @State
/// だけで持ち、送信後に view が作り直されて選択が消えることは許容する(新しいターンが
/// 積まれてこのターンは isLatest でなくなり、自動的に disabled 側の見た目に切り替わるため)。
private struct ChoicesView: View {
    let prompt: CodeImpactResultView.ChoicePrompt
    let model: AppModel
    let isInteractive: Bool
    /// 選択中の通常オプションの label。「その他」を選ぶとこちらは nil に戻す
    /// (通常オプションと「その他」は排他)。
    @State private var selectedLabel: String?
    @State private var isOtherSelected = false
    @State private var otherText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(prompt.question)
                .font(HCFont.style(.callout, weight: .semibold))
                .foregroundStyle(HCSkinColor.textPrimary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 6) {
                ForEach(Array(prompt.options.enumerated()), id: \.offset) { _, option in
                    optionRow(
                        label: option.label, detail: option.detail,
                        isSelected: !isOtherSelected && selectedLabel == option.label
                    ) {
                        selectedLabel = option.label
                        isOtherSelected = false
                        // AI チャットでは既定ボタンを張らないので、入力欄へフォーカスを戻して
                        // Return を入力欄の送信(選んだ回答の送信)に届ける。
                        model.codeImpactInputFocusRequest += 1
                    }
                }
                otherRow
            }

            HStack {
                Spacer()
                Button("送信", action: submit)
                    .clayPrimaryButton()
                    .buttonStyle(.hcPrimary)
                    .controlSize(.small)
                    .disabled(!canSubmit)
            }
        }
        .disabled(!isInteractive)
        .opacity(isInteractive ? 1 : 0.75)
        // 選択状態を model.codeImpactPendingChoiceAnswer へ反映し、入力欄の Enter 送信
        // (CodeImpactAskPane.submit())からも同じ回答を送れるようにする。isInteractive が
        // false になった(新しいターンが積まれて過去ターン扱いになった等)場合や、このビュー
        // 自体が消える場合は、他ターンの選択を誤って引き継がないよう nil に戻す。
        .onChange(of: selectedLabel) { _, _ in syncPendingAnswer() }
        .onChange(of: isOtherSelected) { _, _ in syncPendingAnswer() }
        .onChange(of: otherText) { _, _ in syncPendingAnswer() }
        .onChange(of: isInteractive) { _, _ in syncPendingAnswer() }
        .onDisappear { model.codeImpactPendingChoiceAnswer = nil }
    }

    private var canSubmit: Bool {
        if isOtherSelected {
            return !otherText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return selectedLabel != nil
    }

    private func submit() {
        let answer: String
        if isOtherSelected {
            answer = otherText.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let selectedLabel {
            answer = selectedLabel
        } else {
            return
        }
        guard !answer.isEmpty else { return }
        model.requestFollowUpCodeImpact(question: answer)
    }

    /// canSubmit と同じ判定で pending answer を更新する(未選択・空文字は nil)。
    /// isInteractive が false の間は選択自体できない(disabled)ため、選択状態に関わらず nil。
    private func syncPendingAnswer() {
        guard isInteractive else {
            model.codeImpactPendingChoiceAnswer = nil
            return
        }
        if isOtherSelected {
            let trimmed = otherText.trimmingCharacters(in: .whitespacesAndNewlines)
            model.codeImpactPendingChoiceAnswer = trimmed.isEmpty ? nil : trimmed
        } else {
            model.codeImpactPendingChoiceAnswer = selectedLabel
        }
    }

    /// 通常の選択肢 1 行。ラジオ風の丸 + label + 薄い detail。選択中は枠(accentStroke)+
    /// 丸の塗り(accent)で示す(押せる要素なのでアクセント色ルールに適合)。
    private func optionRow(
        label: String, detail: String?, isSelected: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            // 丸はラベルの文字行ではなく、カード(行全体)の縦中央に置く(Claude Code 本家の
            // AskUserQuestion と同じ配置)。説明付きの行だけ丸が 1 行目に張り付いて
            // 上ズレに見える問題は、文字行への光学合わせでは解決しなかった
            // (求められていたのはカード基準の中央だった)。
            HStack(alignment: .center, spacing: 10) {
                radioMark(isSelected: isSelected)
                VStack(alignment: .leading, spacing: 2) {
                    Text(label)
                        .font(HCFont.style(.callout, weight: .semibold))
                        .foregroundStyle(HCSkinColor.textPrimary)
                    if let detail {
                        Text(detail)
                            .font(HCFont.caption)
                            .foregroundStyle(HCSkinColor.textDim)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .skinSurface(standardRadius: HCRadius.control)
            .overlay(
                HCRadius.shape(clayOptionRadius)
                    .stroke(isSelected ? HCSkinColor.accentStroke : Color.clear, lineWidth: 1.2))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointingHandOnHover(disabled: !isInteractive)
    }

    /// 最後の「その他」行。選ぶとインラインの TextField(自由入力)が下に現れる。
    /// アプリ側が自動で付ける行のため、プロンプト側の options には含めない
    /// (AgentCodeImpactAnalyzer.questionPrompt の choicesParagraph 参照)。
    private var otherRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                isOtherSelected = true
                selectedLabel = nil
            } label: {
                HStack(spacing: 10) {
                    radioMark(isSelected: isOtherSelected)
                    Text("その他")
                        .font(HCFont.style(.callout, weight: .semibold))
                        .foregroundStyle(HCSkinColor.textPrimary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .skinSurface(standardRadius: HCRadius.control)
                .overlay(
                    HCRadius.shape(clayOptionRadius)
                        .stroke(isOtherSelected ? HCSkinColor.accentStroke : Color.clear, lineWidth: 1.2))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointingHandOnHover(disabled: !isInteractive)

            if isOtherSelected {
                TextField("自由に入力", text: $otherText)
                    .textFieldStyle(.plain)
                    .font(HCFont.callout)
                    .foregroundStyle(HCSkinColor.textBody)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .skinInput(standardFill: HCColor.panel, standardStroke: HCColor.strokeLine)
                    .padding(.leading, 26)
                    .onSubmit {
                        if canSubmit { submit() }
                    }
            }
        }
    }

    /// 選択中の枠線は面の角丸に合わせる。標準は元の HCRadius.control のまま。
    private var clayOptionRadius: CGFloat {
        AppSettings.shared.isClay ? HCClay.radiusRow : HCRadius.control
    }

    private func radioMark(isSelected: Bool) -> some View {
        ZStack {
            Circle()
                .stroke(isSelected ? HCSkinColor.accentStroke : HCSkinColor.strokeLine, lineWidth: 1.2)
                .frame(width: 16, height: 16)
            if isSelected {
                Circle()
                    .fill(HCColor.accent)
                    .frame(width: 8, height: 8)
            }
        }
    }
}

/// 確定ターンのパース結果のキャッシュ。ストリーミング中(120ms ごと)の再描画では、
/// 進行中のターン以外は結果文字列が変わらないため、過去ターンぶんの
/// DecisionHistoryFence.extractFirst → parseSections を毎回やり直す必要はない。
/// turn.id(UUID)をキーに持つだけの単純な Dictionary(要素数は高々数十件なので、
/// ResolvedPathCache のように NSCache に任せるほどの規模ではない)。
@MainActor
private final class CodeImpactSectionsCache {
    static let shared = CodeImpactSectionsCache()

    /// sections(```choices 等を含むセクション本文)と decisionHistoryPrompt
    /// (```decision-history フェンスの抽出結果)は同じ1回のパースで確定するため、セットで持つ。
    struct Parsed {
        let sections: [CodeImpactResultView.Section]
        let decisionHistoryPrompt: DecisionHistoryFence.Prompt?
    }

    private var storage: [UUID: Parsed] = [:]

    /// 既にパース済みならそれを返し、無ければ parse() の結果を格納してから返す。
    func parsed(for turnID: UUID, parse: () -> Parsed) -> Parsed {
        if let cached = storage[turnID] { return cached }
        let parsed = parse()
        storage[turnID] = parsed
        return parsed
    }

    /// 会議切替で codeImpactTurns がリセットされると、古いターンの id はもう描画に
    /// 現れなくなる。AppModel 側からこのキャッシュへ直接触れないため、いま生きている
    /// ターンの id 集合と突き合わせて古いエントリを間引く形でクリアする。
    func prune(keeping liveIDs: Set<UUID>) {
        storage = storage.filter { liveIDs.contains($0.key) }
    }
}

/// 「トークン文字列(+ 資料フォルダ) → 実在する file URL」のキャッシュ。
/// 行の描画は再レンダリングのたびに走るため、同じトークンで毎回 FileManager.fileExists を
/// 呼び直さずに済ませる。結果テキストは高々数十行なので、NSCache 任せの簡素な実装でよい。
@MainActor
private final class ResolvedPathCache {
    static let shared = ResolvedPathCache()

    /// NSCache は値に nil を持てないため、「実在しない」という結果自体も
    /// このボックスに包んで持たせる(存在確認そのものを再実行しないため)。
    private final class Box {
        let url: URL?
        init(url: URL?) { self.url = url }
    }

    private let cache = NSCache<NSString, Box>()

    func resolvedURL(for token: String, referenceFolder: String?) -> URL? {
        let key = "\(referenceFolder ?? "")\u{0}\(token)" as NSString
        if let box = cache.object(forKey: key) {
            return box.url
        }
        let url = Self.resolve(token: token, referenceFolder: referenceFolder)
        cache.setObject(Box(url: url), forKey: key)
        return url
    }

    /// 絶対パスはそのまま、相対パスは referenceFolder を基準に解決する。末尾の「/」は
    /// (「Sources/HearCatApp/*」や「Sources/HearCatApp/…」のようなグロブの手前までを
    /// 正規表現が拾った結果として付くことがあるため)取り除いてから存在確認する。
    private static func resolve(token: String, referenceFolder: String?) -> URL? {
        var path = token
        while path.hasSuffix("/") { path.removeLast() }
        guard !path.isEmpty else { return nil }
        let fileManager = FileManager.default
        guard let referenceFolder else { return nil }
        let candidatePath = path.hasPrefix("/")
            ? path
            : (referenceFolder as NSString).appendingPathComponent(path)
        // 相対パスの「..」を含め、ここで正規化してから資料フォルダとの位置関係を見る。
        // 正規化前の文字列比較だけだと、"資料フォルダ/sub/../../secrets" のような
        // 相対パスが「フォルダ配下」の見た目のまま外へ抜けてしまう。
        let normalizedCandidate = (candidatePath as NSString).standardizingPath
        let normalizedFolder = (referenceFolder as NSString).standardizingPath
        // 文字起こし(外部音声由来)が混ざった出力を扱うため、資料フォルダの外を指すパスは
        // (相対・絶対を問わず)リンク化しない。フォルダ外のファイルを開かせる導線を
        // 作らないことを、開く便利さより優先する。
        guard normalizedCandidate == normalizedFolder
            || normalizedCandidate.hasPrefix(normalizedFolder + "/")
        else { return nil }
        return fileManager.fileExists(atPath: normalizedCandidate)
            ? URL(fileURLWithPath: normalizedCandidate) : nil
    }
}

/// フェンスをそのまま表示するときの共通の見た目。コードセグメントと、mermaid の
/// 描画失敗時のフォールバック(MermaidBlockView)の両方から使う。フェンス記号(```)自体は
/// 呼び出し側で既に取り除かれているので、ここでは中身だけを描画する。
@MainActor private func fenceCodeView(_ code: String) -> some View {
    Text(code)
        .font(HCFont.monospaced(size: 11))
        .foregroundStyle(HCSkinColor.textBody)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .skinSurface(standardRadius: HCRadius.control)
}

/// mermaid セグメント 1 つ分の描画。MermaidDiagramView(WKWebView)に描画を任せ、
/// 構文エラー等で失敗したら fenceCodeView と同じ見た目の raw コード表示に落とす。
/// 高さは初期値のまま描画開始し、`document.body.scrollHeight` が届き次第ぴったりに合わせる。
private struct MermaidBlockView: View {
    let code: String
    @State private var height: CGFloat = 160
    @State private var failed = false

    var body: some View {
        if failed {
            fenceCodeView(code)
        } else {
            MermaidDiagramView(code: code, height: $height, failed: $failed)
                .frame(height: height)
        }
    }
}
