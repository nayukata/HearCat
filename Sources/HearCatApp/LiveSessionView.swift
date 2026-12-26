import HearCatKit
import SwiftUI

/// 進行中セッションのライブ表示。LP のヒーローにある「HearCat — ライブ」ウィンドウと同じ見た目。
/// 確定した発話に加えて、喋っている途中の暫定テキストを薄い色で出す(ファイルには確定分しか書かれない)。
struct LiveSessionView: View {
    @Bindable var model: AppModel

    /// 質問応答パネルからのジャンプで、今フェード中にハイライトしている行(LiveTimeline.Row.id)。
    /// 収束スクロール・点灯・フェード消灯の一連の演出は RevealCoordinator
    /// (SessionDetailView と共有)に委ねる。
    @State private var revealCoordinator = RevealCoordinator<String>()

    @State private var atBottom = true
    private var clay: Bool { model.settings.isClay }

    var body: some View {
        VStack(spacing: 0) {
            bar
            if !clay { Rectangle().fill(HCColor.lift(0.1)).frame(height: 1) }
            if hasCodeImpactAgent {
                DetailTabBar(
                    options: [
                        (value: .main, title: "文字起こし"),
                        (value: .chat, title: "AI チャット"),
                        (value: .decisions, title: "決まったこと"),
                    ],
                    selection: $model.liveDetailTab, clay: model.settings.isClay)
                if !clay { Rectangle().fill(HCColor.lift(0.1)).frame(height: 1) }
            }
            // 文字起こしは AI チャットを開いている間も組み立てたままにする(時刻から飛ぶため)。
            ZStack {
                transcriptList
                    .detailTabVisibility(model.liveDetailTab == .main)
                CodeImpactChatTab(model: model, target: .live, active: model.liveDetailTab == .chat)
                if model.liveDetailTab == .decisions {
                    PanelDecisionsTab(model: model, session: nil)
                }
            }
        }
        .background(clay ? Color.clear : HCColor.panel)
        .clayForeground(HCClay.text)
        .modifier(ClayContainer())
    }

    private var bar: some View {
        HStack(spacing: 12) {
            HCLogoShape()
                .fill(HCColor.lift(0.6), style: FillStyle(eoFill: true))
                .frame(width: 15, height: 15)
            Text("HearCat — ライブ")
                .font(HCFont.callout)
                .foregroundStyle(HCSkinColor.textDim)
            EQBars(active: model.status.transcribing)
            if model.status.recording {
                RecBadge()
            }
            Spacer()
            Toggle("録音", isOn: Binding(
                get: { model.status.recording },
                set: { model.setRecording($0) }))
                .pointingHandOnHover()
            Toggle("文字起こし", isOn: Binding(
                get: { model.status.transcribing },
                set: { model.setTranscribing($0) }))
                .pointingHandOnHover()
            Toggle("録画", isOn: Binding(
                get: { model.screenSwitchOn },
                set: { model.setScreenRecording($0) }))
                .pointingHandOnHover()
            if !model.liveFinals.isEmpty {
                CopyButton {
                    model.liveFinals.map(TranscriptWriter.line(for:)).joined(separator: "\n")
                }
            }
            Button("停止", role: .destructive) {
                Task { await model.stopSession() }
            }
            .pointingHandOnHover()
        }
        .clayLabeledToggleStyle()
        .claySecondaryButtons()
        .toggleStyle(.switch)
        .controlSize(.small)
        .tint(HCColor.accent)
        .padding(.horizontal, clay ? 22 : 16)
        .padding(.top, clay ? 20 : 10)
        .padding(.bottom, clay ? 14 : 10)
    }

    private var transcriptList: some View {
        // 行ごとに model.liveSessionStartDate(内部で sessions.first(where:) の線形探索を
        // 伴う)を呼び直さないよう、行の描画に入る前に 1 回だけ取得して segmentLine へ渡す。
        let startDate = model.liveSessionStartDate
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    // 並びは LiveTimeline が管理する(一度出た行はその場から動かさない)。
                    ForEach(model.liveTimeline.rows) { row in
                        TranscriptRowView(
                            timeLabel: row.volatile
                                ? nil : elapsedLabel(for: row.time, startDate: startDate),
                            speaker: row.speaker, text: row.text, volatile: row.volatile,
                            isRevealed: row.id == revealCoordinator.revealedID)
                            .id(row.id)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // 開いた瞬間から最新の発話が見えるよう、初期位置は最下部にする。
            .defaultScrollAnchor(.bottom)
            .overlay {
                if model.liveTimeline.rows.isEmpty {
                    if model.status.transcribing {
                        ContentUnavailableView("発話を待っています", systemImage: "waveform")
                    } else {
                        ContentUnavailableView(
                            "文字起こしはオフです", systemImage: "waveform.slash",
                            description: Text("画面上部の「文字起こし」をオンにすると、ここに発言が表示されます。"))
                    }
                }
            }
            .safeAreaInset(edge: .top) {
                if let error = model.status.systemAudioError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .padding(12)
                }
            }
            .defaultScrollAnchor(atBottom ? .bottom : .top, for: .sizeChanges)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 24
            } action: { _, newValue in
                atBottom = newValue
            }
            .overlay(alignment: .bottomTrailing) {
                if !atBottom && !model.liveTimeline.rows.isEmpty {
                    Button {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            proxy.scrollTo("bottom", anchor: .bottom)
                        }
                    } label: {
                        Label("最新へ", systemImage: "arrow.down.circle")
                    }
                    .skinButtonStyle(.secondary, clay: .secondary)
                    .controlSize(.small)
                    .padding(12)
                }
            }
            // ライブ画面は選択が切り替わるたびに作り直される(履歴側の SessionDetailView と違い
            // インスタンスを使い回さない)ため、初回表示の時点で既にジャンプ要求が
            // 積まれている場合(履歴が閉じている状態からのジャンプ)は onAppear で拾える。
            .onAppear { revealIfRequested(proxy: proxy) }
            // 既にライブ画面を表示中に続けてジャンプされた場合。
            .onChange(of: model.transcriptRevealRequest) { revealIfRequested(proxy: proxy) }
        }
    }

    /// 質問応答パネルの「根拠と補足」からのジャンプ要求を消費する。ライブ対象
    /// (sessionID == MainWindow.liveID)宛てでなければ何もしない(過去セッション側の
    /// SessionDetailView に委ねる)。
    private func revealIfRequested(proxy: ScrollViewProxy) {
        guard let request = model.transcriptRevealRequest, request.sessionID == MainWindow.liveID
        else { return }
        model.transcriptRevealRequest = nil
        // AI チャットから飛んできたときは、文字起こしのタブへ戻す。
        model.liveDetailTab = .main

        let rows = model.liveTimeline.rows.filter { !$0.volatile }
        guard let start = model.liveSessionStartDate ?? model.status.startedAt ?? rows.map(\.time).min(),
            let id = request.targetID(in: rows, start: start, offset: {
                $0.time.timeIntervalSince1970.rounded(.down) - start.timeIntervalSince1970.rounded(.down)
            })
        else { return }
        revealCoordinator.reveal(id, proxy: proxy)
    }

    /// 行頭に出す経過時間のラベル。time が nil(認識中の行)ならそのまま「認識中」。
    /// formatPlaybackTime は SessionDetailView.swift 側の共有関数(同じ書式にするため)。
    /// startDate は呼び出し元(transcriptList)が model.liveSessionStartDate を行の描画前に
    /// 1 回だけ取得して渡す(内部で sessions.first(where:) の線形探索を伴うため)。
    /// 開始時刻が引けない(セッション開始直後の一瞬、sessions のキャッシュがまだ追いついて
    /// いない場合など)は、壁時計へフォールバックせず "--:--" にする
    /// (単位が面によって混在すると、今回の「ズレて見える」不具合と同種の混乱を再発するため)。
    private func elapsedLabel(for time: Date?, startDate: Date?) -> String {
        guard let time else { return "認識中" }
        guard let startDate else { return "--:--" }
        let elapsed = max(0, time.timeIntervalSince(startDate))
        return formatPlaybackTime(elapsed)
    }
}
