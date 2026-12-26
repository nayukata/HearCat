import AppKit
import Foundation
import Observation
import HearCatKit
import HearCatSummarize
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers
import os

/// 決定事項ログ(DecisionLogStore)の抽出(要約成功後の専用呼び出し・バックフィル)まわりの
/// 内部ログ。デコード失敗・マージ失敗は要約自体を失敗させない(記録は要約の付録のため)ので、
/// 握りつぶす代わりにここへ残す。
private let decisionExtractionLogger = Logger(
    subsystem: SessionStore.bundleIdentifier, category: "decision-extraction")

/// 決定事項の変遷チップ・経緯カードからのジャンプ、履歴ウィンドウの表示まわりの内部ログ。
/// 「クリックしても反応しない」報告の切り分け用(SessionDetailView / GroupDetailView の
/// decisionInspectionLogger / groupDetailLogger と同じ category)。
private let decisionInspectionLogger = Logger(
    subsystem: SessionStore.bundleIdentifier, category: "decision-inspection")

/// セッションのリネームに伴う決定記録の参照追従(DecisionLogStore.retargetSessionDirectory)の
/// 内部ログ。追従に失敗してもリネーム自体は成功扱いにするため、握りつぶす代わりにここへ残す。
private let decisionLogRetargetLogger = Logger(
    subsystem: SessionStore.bundleIdentifier, category: "decision-log-retarget")

enum CodeImpactAnalysisState {
    case idle
    case requiresConsent(AgentCLI)
    case analyzing(AgentCLI)
    case completed(AgentCLI)
    case failed(String)
}

/// 「ここまでをまとめる」の状態。ライブ対象でだけ使う。
enum MeetingBriefState {
    case idle
    case needsConsent(AgentCLI)
    case running(AgentCLI)
    case failed(String)
    /// trimmed が非 nil なら、長すぎて前半を落としたうえでまとめたもの(minutes は残した範囲の長さ。不明なら nil)。
    case done(MeetingBrief, trimmed: MeetingBriefTrim?)
}

struct MeetingBriefTrim {
    let minutes: Int?
}

/// 「関連資料との照合」オーバーレイの Q&A 1 往復分。同じ会議のあいだの履歴として積み上げる
/// (codeImpactTurns 参照)。question が nil なのは、質問なしのダイジェスト調査。
struct CodeImpactTurn: Identifiable {
    let id = UUID()
    let question: String?
    let result: String
    let cli: AgentCLI
    /// 質問を送った時点の ```promises の識別子表。描画のたびに現在の sessions から引き直すと、
    /// セッションの増減で識別子と会議の対応がずれ、過去ターンの絵が別の会議を指してしまう。
    var groupMeetings: [String: PromiseMeeting] = [:]
}

/// 質問応答パネルの「根拠と補足」内のタイムスタンプから、履歴側の文字起こしの該当時刻へ
/// ジャンプしてほしいという一方向リクエスト。mainWindowSelectionRequest と同じ「受け取った側が
/// 消費して nil に戻す」方式(SessionDetailView / LiveSessionView 側が、自分の表示している
/// セッションと sessionID が一致する時だけ消費する)。
/// 分単位の引用と秒まで指定された引用を区別できるよう、時刻は元の精度で渡す。
/// タプルではなく struct にしているのは、SwiftUI の onChange(of:) が Equatable を要求するため
/// (素のタプルは == 演算子は使えても Equatable 適合そのものは持たない)。
struct TranscriptRevealRequest: Equatable {
    let sessionID: String
    let time: String

    // 日付をまたぐ会議では、時計の表示順と発言順が一致しない。
    func targetID<Row: Identifiable>(
        in rows: [Row], start: Date, offset: (Row) -> TimeInterval?
    ) -> Row.ID? {
        guard let seconds = TranscriptParser.offsetSeconds(
            forWallClock: time, sessionStart: start, allowDayCrossing: true)
        else { return nil }
        let timed = rows.compactMap { row in offset(row).map { (row.id, $0) } }
        let ordered = timed.sorted { $0.1 < $1.1 }
        // 例: 12:00:30 開始の会議で、秒を省いた 12:00 は翌日ではなく最初の発言を指す。
        if seconds > 24 * 60 * 60 - 60, time.split(separator: ":").count == 2,
            let last = ordered.last, last.1 < Double(seconds)
        {
            return ordered.first?.0
        }
        return (ordered.first { $0.1 >= Double(seconds) } ?? ordered.last)?.0
    }
}

/// セッション開始時にどのグループへ入れるかの指示。
/// - auto: カレンダーの予定名と履歴から推測し、推測できなければ未分類にする。
/// - explicit: 呼び出し側(ホットキーのグループ選択画面など)が確定した値。nil は未分類。
enum SessionFolder: Sendable {
    case auto
    case explicit(String?)
}

/// 自動要約の前提が揃っていない場合の理由。手動実行では起きない
/// (ボタン側が使えないエンジンを出さない)ため、自動経路のためだけに持つ。
private enum AutoSummaryError: LocalizedError {
    case onDeviceUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .onDeviceUnavailable(let reason):
            return "Apple Intelligence が使えません(\(reason))"
        }
    }
}

/// 録音・文字起こしの異常の種類。同じ種類の異常が続けて起きても、パネルには
/// 常に最新の1件だけを出す(古い理由文言のまま積み上がらないようにするため)。
enum HealthIssueKind: Hashable {
    case micPermissionDenied
    case speechPermissionDenied
    case systemAudioUnavailable
    /// 相手のチャンネルだけが長く無音のまま。取得自体は動いているが中身が来ていない状態。
    case systemAudioSilent
    case recordingWriteFailed
    case recordingConversionFailed
    case screenPermissionDenied
    /// 録画が途中で止まった、または始められなかった(対象が閉じた・書き込み失敗など)。
    case screenStopped
    case screenCloseFailed

    /// いまも続いている不調か。続いているものは、読んだだけで画面から消せないようにする。
    /// 消せてしまうと、自分の声が1文字も残らないまま見た目だけ正常に戻り、
    /// あとで気づいても録り直せない(消す代わりに、畳んで小さくできる)。
    var isOngoing: Bool {
        switch self {
        case .micPermissionDenied, .speechPermissionDenied, .systemAudioUnavailable,
            .systemAudioSilent, .recordingWriteFailed:
            return true
        // 録音ファイルの仕上げ失敗は、起きた時点で終わっている出来事。元の録音データは
        // 残っていて、以後の記録にも影響しないため、読んだら消してよい。
        case .recordingConversionFailed:
            return false
        // 録画の失敗は、録画のスイッチがオフに戻った時点で終わっている出来事。
        // 録音と文字起こしには影響しないので、読んだら消してよい。
        case .screenPermissionDenied, .screenStopped, .screenCloseFailed:
            return false
        }
    }

    /// セッションが動いている間だけ成り立つ知らせか。止めた時点で事実として残らないものは、
    /// 停止と同時に引っ込める(終わった会議の知らせが待機中も出たままになるため)。
    var isLiveOnly: Bool {
        switch self {
        // 相手の音声が届いていないのは、取得が続いている間だけの状態。止めれば届く相手も
        // いなくなるので、そのまま残すと「今も何かおかしい」と誤って読める。
        case .systemAudioSilent:
            return true
        // 許可の不足はセッションを止めても直らず、録音・録音ファイルの不具合は
        // そのセッションに起きた事実として残る。
        case .micPermissionDenied, .speechPermissionDenied, .systemAudioUnavailable,
            .recordingWriteFailed, .recordingConversionFailed,
            .screenPermissionDenied, .screenStopped, .screenCloseFailed:
            return false
        }
    }
}

/// メニューバーのパネルに出す異常1件分。
struct HealthIssue: Identifiable, Equatable {
    let kind: HealthIssueKind
    let title: String
    let detail: String
    /// 対処として開くべきシステム設定のペイン名。nil なら対処ボタンを出さない
    /// (権限拒否以外は設定を開いても直せないため)。
    let settingsPane: String?

    var id: HealthIssueKind { kind }
}

/// 過去セッションからの決定事項の一括取り込み(バックフィル)の進捗。UI 側はこれの有無
/// (nil = 未実行)と completed / total で進捗バー・完了表示を組み立てる。
struct DecisionBackfillProgress: Equatable {
    var total: Int
    var completed: Int
    var currentSessionName: String?
    var failedSessions: [String]
}

private enum CodeImpactContextError: LocalizedError {
    case inactive
    case sessionNotFound
    /// グループ対象で、所属セッションのどれからも要約・文字起こしが1つも取れなかった。
    case groupHasNoMaterial

    var errorDescription: String? {
        switch self {
        case .inactive:
            return "文字起こし中のセッションで使えます"
        case .sessionNotFound:
            return "進行中のセッションを読み込めませんでした"
        case .groupHasNoMaterial:
            return "このグループには質問できる材料(要約や文字起こし)がありません"
        }
    }
}

/// アプリ全体の状態。エンジンと IPC サーバーを1個ずつ持つ。
/// CLI(agent skill)からの命令も、メニューバーからの操作も、必ずここを経由する
/// (操作経路が2系統あっても状態が食い違わないようにするため)。
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    let engine = SessionEngine()
    let settings = AppSettings.shared
    /// Google Drive のログイン状態と、書き出しの実行係。
    let driveAccount = GoogleDriveAccount()
    let driveExports: DriveExportCoordinator
    private var ipcServer: IPCServer?

    private(set) var status = SessionEngine.Status()
    /// 現在進行中のセッションで起きている異常。複数同時にあり得るため配列で持つ。
    /// 新しいセッションを始めたらクリアする(前のセッションの異常を持ち越さない)。
    private(set) var healthIssues: [HealthIssue] = []
    /// 畳んで1行にしている異常。パネルはメニューを開くたびに作り直されるため、
    /// 畳んだかどうかはビューではなくここで覚える。
    private(set) var collapsedHealthIssues: Set<HealthIssueKind> = []
    private(set) var sessions: [SessionInfo] = []
    /// プロジェクトフォルダの一覧(空のフォルダも含む)。履歴のセクション表示に使う。
    private(set) var folders: [String] = []
    var lastError: String?
    /// 開始/停止処理の実行中。パネルのボタン連打で二重開始しないよう UI を無効化する。
    private(set) var busy = false

    /// 画面録画をオンにする操作の進み具合。選択画面を出している間も、
    /// 選ばれた対象で録画を始めている間も、スイッチはオンのままに見せる。
    enum ScreenPhase: Equatable {
        case idle
        /// 録画の対象を選んでもらっている(macOS の選択画面が開いている)。
        case choosing
        /// 対象が決まり、録画を始めている最中。
        case starting
    }
    private(set) var screenPhase: ScreenPhase = .idle
    /// 録画の行に出す、いま録画している(直近に録画した)対象の名前。セッションが終わるまで持つ。
    private(set) var screenTargetLabel: String?
    /// いまの録画開始の操作を指す印。選択画面の結果が、取り消された操作や終わったセッションの
    /// ものとして遅れて届いた時に、無視するために照合する。
    @ObservationIgnored private var screenRequestID: UUID?
    /// 録画だけで始めたセッションの最初の選択を指す(request id とセッション ID)。
    /// 選択画面が開いている間にスイッチを切られた時、取り消しと同じく空のセッションを破棄するために覚える。
    @ObservationIgnored private var firstScreenPick: (requestID: UUID, sessionID: String?)?

    /// 録画のスイッチの見た目。録画中に加え、選択画面を待っている間と開始中もオンとして見せる。
    var screenSwitchOn: Bool { status.screenRecording || screenPhase != .idle }

    /// 質問パネル(関連資料との照合)の対象。nil ならライブ(進行中の会議)、非 nil なら
    /// その過去セッションのディレクトリパス(status.sessionDirectory と同じ形式)。
    /// パネルの表示(ヘッダーの対象名)に使うため観測可能にする。
    /// codeImpactTargetGroup と同時に非 nil にはならない(switchCodeImpactTarget が排他的に管理する)。
    private(set) var codeImpactTargetDirectory: String?
    /// 質問パネルの対象がグループ全体のときの、そのグループ名。nil ならセッション単体
    /// (codeImpactTargetDirectory)かライブが対象。パネルのヘッダー表示に使うため観測可能にする。
    private(set) var codeImpactTargetGroup: String?
    /// 進行中の会議と関連コードを照合した結果。専用オーバーレイだけが表示する。
    private(set) var codeImpactAnalysisState: CodeImpactAnalysisState = .idle
    /// いま調査対象になっている質問。ホットキー・メニューからの初回調査(質問なし)なら nil、
    /// 入力欄に質問を入れて送った場合はその文字列。requiresCodeImpactAnalysis /
    /// requestFollowUpCodeImpact の開始時に更新し、以後 confirm・retry・resume の
    /// あいだはここを読むだけにする(state の enum に持たせると同じ組み立てが
    /// 呼び出し側ごとに重複するため、1 箇所に集約している)。
    private(set) var codeImpactQuestion: String?
    /// 同じ会議のあいだの Q&A 履歴。追加質問で前のやり取りが画面から消えないよう、完了した調査を積んでいく。
    private(set) var codeImpactTurns: [CodeImpactTurn] = []
    /// 対象ごとの会話を、アプリを終了するまでメモリに預けておく置き場(鍵は effectiveCodeImpactTargetKey)。
    /// 対象を切り替えて戻ったときに続きから話せるようにする。ディスクには書かない。
    @ObservationIgnored private var codeImpactConversations: [String: CodeImpactConversation] = [:]
    /// 履歴がある状態で進行中のターンが完了しなかった(失敗した)ときのエラー文言。
    /// 全画面の失敗表示ではなく会話の流れの中に出し、次の調査開始で消す。
    private(set) var codeImpactTurnError: String?
    @ObservationIgnored private var codeImpactTask: Task<Void, Never>?
    @ObservationIgnored private var codeImpactRequestID: UUID?
    /// claude/codex の会話セッション ID(--resume / exec resume で継続する)。
    /// 同じ会議のあいだだけ持ち回す。
    @ObservationIgnored private var codeImpactSessionID: String?
    /// codeImpactSessionID がどの CLI(claude/codex)で作られたセッションかの記録。
    /// 質問パネルは会話の途中でエンジンを切り替えられるため、これが無いと片方のエンジンの
    /// セッション ID をもう片方の --resume / exec resume に渡してしまう
    /// (実害: 資料フォルダの有無で挙動が変わるのと同種の事故を、エンジン跨ぎでも起こす)。
    /// codeImpactSessionID と同じタイミングでリセットする。
    @ObservationIgnored private var codeImpactSessionEngine: AgentCLI?
    /// codeImpactSessionID がどの対象(会議・過去セッション・グループ)のものかの記録。
    /// effectiveCodeImpactTargetKey と同じ形式の鍵を持つ。対象が変わったら全てリセットする。
    @ObservationIgnored private var codeImpactSessionTargetKey: String?
    /// claude セッションを継続する際、直近の成功実行時点で標準入力へ渡した transcript
    /// 全文の文字数。次回の追加質問はこの位置以降だけを差分として送る
    /// (AgentCodeImpactAnalyzer.incrementalTranscript)。codeImpactSessionID と同じ
    /// タイミング(対象切替・セッションディレクトリ変更)でリセットする。nil は
    /// 「送信済み位置が不明」を意味し、その場合は全量を渡し直す。
    @ObservationIgnored private var codeImpactSentTranscriptLength: Int?
    /// 結果内のファイルパスをクリックで開くために、いま表示中の調査が使った資料フォルダを覚えておく。
    private(set) var codeImpactActiveReferenceFolder: String?
    /// 未分類のまま録音中のセッションは資料フォルダに紐付くグループへ動かせないため、
    /// この会議のあいだだけメモリ上で資料フォルダを覚える一時的な紐付け。
    /// アプリ再起動や別セッションでは引き継がない(sessionDirectory が変われば無効)。
    @ObservationIgnored private var codeImpactReferenceFolderOverride: (sessionDirectory: String, path: String)?
    /// ストリーミングで届いた assistant テキストの断片を蓄積したもの。
    /// completed になったら使わなくなり、次の analyzing 開始時にクリアする。
    private(set) var codeImpactPartialText: String = ""
    /// ストリーミング中に実測できた、実際に使われているモデル名。system/init(claude)等の
    /// イベントから拾えた場合だけ入る。拾えなければ nil のままで、その場合はターン確定時に
    /// settings.codeImpactAgentModel(for:) の設定値へフォールバックする。
    private(set) var codeImpactStreamedModel: String?
    /// ストリーミング中の進捗行(例: "Read: AppModel.swift")。オーバーレイの上端に出す。
    private(set) var codeImpactActivity: String?
    /// 結果セクション(見出しタイトル)ごとの開閉のユーザー操作。ストリーミング表示と完了表示で
    /// ビューの実体が変わっても開閉が引き継がれるよう、ビューの @State ではなくここに持つ。
    /// 新しい調査の開始時にクリアする。
    var codeImpactSectionOverrides: [String: Bool] = [:]
    /// ChoicesView(AI からの選択肢確認 UI)で選択中の回答。入力欄が空のまま Enter を
    /// 押しても選んだ回答を送れるよう、選択肢の選択状態と入力欄の submit() を橋渡しする
    /// (ChoicesView 参照)。通常オプションを選べば label、「その他」なら入力テキストの
    /// trim、未選択・空・ChoicesView が isInteractive でない間は nil。
    var codeImpactPendingChoiceAnswer: String?

    /// 「決まったこと」タブの「ここまでをまとめる」の状態。ボタンを押したときだけ動かす。
    private(set) var meetingBriefState: MeetingBriefState = .idle
    @ObservationIgnored private var meetingBriefTask: Task<Void, Never>?
    @ObservationIgnored private var meetingBriefRequestID: UUID?
    /// 結果を作った会議のディレクトリ。別の会議でパネルを開いたとき、前の会議の結果を捨てる判定に使う。
    @ObservationIgnored private var meetingBriefSessionDirectory: String?
    /// 「もう一度まとめる」の実行前にあった結果。実行中に中止したらこれに戻す。
    @ObservationIgnored private var meetingBriefPrevious: MeetingBriefState?

    /// 手元のまとめが、いま進行中の会議のものか。会議が終わった後や別の会議では false。
    var meetingBriefMatchesLiveSession: Bool {
        status.active && meetingBriefSessionDirectory != nil
            && meetingBriefSessionDirectory == status.sessionDirectory
    }

    /// 入力レベル(RMS)。メニューバーのパネルにメーターとして出す。
    private(set) var micLevel: Float = 0
    private(set) var systemLevel: Float = 0

    /// 設定画面のレベルメーター用に、セッション外でもマイクを一時的に拾う「プローブ」。
    /// セッション中は engine.onLevel が既に micLevel を更新しているため、プローブとして
    /// 同じマイクを二重にキャプチャしない(掴んだままのデバイスは初期化に失敗し得る)。
    @ObservationIgnored private var micProbe: MicSource?
    @ObservationIgnored private var micProbeTask: Task<Void, Never>?
    /// 設定画面のメーターが今表示されているか。updateMicProbe の判定に使う
    /// (プローブを動かすべきかは「表示中 && セッション非アクティブ」で決まる)。
    @ObservationIgnored private var micMeterVisible = false

    /// メニューバーに出す現在のフレーム。セッション中は Timer で回して動かす
    /// (MenuBarExtra のラベルは SwiftUI アニメーションが効かないため、フレーム切替方式)。
    private(set) var menuIcon = HCIcon.menuIdle[0]
    @ObservationIgnored private var menuIconTimer: Timer?
    @ObservationIgnored private var menuIconFrame = 0

    /// 各ウィンドウの実体。確実に前面へ出すために保持する
    /// (SwiftUI の openWindow は既に開いているウィンドウには何もしないため)。
    @ObservationIgnored weak var mainWindow: NSWindow?
    @ObservationIgnored weak var settingsWindow: NSWindow?
    /// メニューバーのパネル。ウィンドウを開く前に明示的に閉じるために保持する。
    @ObservationIgnored weak var panelWindow: NSWindow?
    /// パネルの中身が SwiftUI の描画に使っている明暗。窓より後から届いても反映できるよう保持する。
    @ObservationIgnored private var panelIsDark: Bool?

    /// メニューバーのパネルの窓の外観を、SwiftUI の描画と同じ明暗へ揃える。
    /// MenuBarExtra の窓はメニューバー(壁紙の明暗で決まる)の外観を継ぎ、SwiftUI 側の
    /// 描画(システム外観に追従)と食い違うことがある。選択肢の文字などの AppKit 部品は
    /// 窓の外観で描かれるため、割れたままだと「暗い地に黒文字」の混成になる。
    /// NSApp.effectiveAppearance は常駐アプリだと更新がイベント待ちで遅れ、開いた瞬間に
    /// 古い値を掴むため使わない。SwiftUI が描画に使った colorScheme を正とし、
    /// 窓と明暗のどちらが後から届いても最後の値で揃うよう、両方の入口から同じ適用を通す。
    func adoptPanelWindow(_ window: NSWindow?) {
        panelWindow = window
        applyPanelAppearance()
    }

    func panelSchemeChanged(isDark: Bool) {
        panelIsDark = isDark
        applyPanelAppearance()
    }

    private func applyPanelAppearance() {
        guard let isDark = panelIsDark else { return }
        panelWindow?.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
    }

    /// openWindow は SwiftUI の Environment からしか取れないため、
    /// 常に生きているメニューバーのラベルビューから注入してもらう。
    /// 注入より前に来た履歴ウィンドウの表示要求は、注入された時点で改めて実行する。
    @ObservationIgnored var openWindowAction: ((String) -> Void)? {
        didSet {
            guard needsHistoryWindow, openWindowAction != nil else { return }
            needsHistoryWindow = false
            showHistory(selecting: mainWindowSelectionRequest)
        }
    }

    /// 履歴ウィンドウを開こうとしたが、openWindowAction がまだ注入されていなかった。
    /// Finder で .hearcat を開いてアプリ自体がそこで起動した場合、
    /// application(_:open:) はメニューバーのラベルビューが現れるより先に走る。
    /// ここで覚えておかないと、取り込みの確認画面が出ないまま終わってしまう。
    @ObservationIgnored private var needsHistoryWindow = false

    /// ライブ表示用。liveTimeline は画面の並び(行の席は固定)、liveFinals は
    /// 確定分の時系列(コピー用。ファイルと同じ発話開始時刻順)。
    private(set) var liveFinals: [TranscriptSegment] = []
    private(set) var liveTimeline = LiveTimeline()
    var liveDetailTab: DetailScreenTab = .main

    /// MainWindow へ「この選択にしてほしい」と伝えるための一方向リクエスト。
    /// MainWindow が受け取ったら nil に戻す(ウィンドウを開き直しても再送されないように)。
    var mainWindowSelectionRequest: String?
    /// SessionDetailView / LiveSessionView へ「この時刻の行を表示してほしい」と伝えるための
    /// 一方向リクエスト。revealTranscript(atTime:) が積み、対象の画面が消費したら nil に戻す。
    var transcriptRevealRequest: TranscriptRevealRequest?
    /// 直前に終了したセッションの ID。停止直後、ライブ画面からその詳細へ
    /// 自然に遷移させるために MainWindow が参照する。
    private(set) var lastEndedSessionID: String?

    /// 直前に終わったセッション。停止しても画面上では何も起きず、履歴ウィンドウを
    /// 開いていなければ要約が出来たことにも気づけなかったため、次にパネルを開いた時に
    /// 「見返す」導線として出す。次のセッションを始めるまで残る。
    var recentlyEndedSession: SessionInfo? {
        guard !status.active, let id = lastEndedSessionID else { return nil }
        return sessions.first { $0.id == id }
    }

    /// そのセッションの要約が、いま作られている途中か(停止直後の待ち時間、他セッションの
    /// 要約が終わるまでの順番待ちも含む)。
    func isAwaitingSummary(_ session: SessionInfo) -> Bool {
        summarizingSessionID == session.id || pendingAutoSummarySessionIDs.contains(session.id)
    }
    /// refreshSessions が呼ばれるたびに増える版数。停止直後は最終行の書き込みが
    /// 完了直前まで遅れるため、SessionDetailView が読み直すきっかけに使う。
    private(set) var sessionsVersion = 0

    /// 次のセッションが入るグループ(未分類なら nil)。パネルのグループ表示と、
    /// 実際の保存先はこれ1本で決める。
    ///
    /// この値は保存しない。以前は「既定グループ」として設定に残していたが、
    /// 一度どこかへ入れると以後のセッションが黙って同じグループへ吸い込まれ、
    /// ユーザーが選んでいない場所へ会議の記録が溜まっていた。グループを覚えるのは
    /// 予定名ごと(inferSessionFolder が履歴から引く)に限り、それ以外は未分類にする。
    private(set) var plannedFolder: String?
    /// plannedFolder をどの予定に合わせたか(予定が無ければ nil)。
    @ObservationIgnored private var appliedGroupCalendarTitle: String?
    /// その予定の間に、ユーザーが手でグループを選び直したか。
    /// 選び直した分は、パネルを開き直しても推測で上書きしない。
    @ObservationIgnored private var folderChosenManually = false

    /// カレンダーの会議に合わせて録音を始める見張り役。設定がオフの間は止めておく。
    @ObservationIgnored private var meetingAutoStartScheduler: MeetingAutoStartScheduler?
    /// いま録音の確認を出している会議。「録音する」「録らない」のどちらかで空になる。
    @ObservationIgnored private var pendingMeeting: CalendarMeeting?
    /// 会議の確認に場所を譲った、更新のお知らせ。会議の確認が閉じたあとに出し直す。
    @ObservationIgnored private var deferredUpdateLatest: String?
    /// 直近に出した更新のお知らせの内容。会議の確認に上書きされたとき、これを控えに回す。
    @ObservationIgnored private var shownUpdateLatest: String?
    /// いま浮遊パネルに出している確認の種類。別の用件の確認を、あとから来た
    /// 無関係な合図で消してしまわないために持つ。
    @ObservationIgnored private var activeNudge: NudgeKind?

    /// 締めの確認を出している間に届いた、無音の知らせ。
    /// エンジンは一度知らせたら、発話が戻るまで同じ知らせを繰り返さない。
    /// ここで受け止めておかないと、締めの確認を閉じた後にどちらの確認も出なくなる。
    @ObservationIgnored private var silenceNudgeDeferred = false

    /// 終わりの挨拶での確認を、このセッションではもう出さないか。
    /// 一度「録音を続ける」を選んだ人に、締めの言葉のたびに聞き直すのは邪魔になる。
    /// 無音の確認は別枠なので、こちらを伏せても止め忘れの受け皿は残る。
    @ObservationIgnored private var closingNudgeSilenced = false

    /// 1日1回、新しいバージョンが出ていないかを見に行く見張り役。設定がオフの間は止めておく。
    @ObservationIgnored private var updateCheckScheduler: UpdateCheckScheduler?

    private enum NudgeKind {
        /// 会議がもうすぐ始まるので録音するか、という確認。
        case meetingStart
        /// 無音が続いたので止めるか、という確認。
        case silence
        /// 会議の終わりの挨拶が聞こえたので止めるか、という確認。
        case closing
        /// 新しいバージョンが出ている、という知らせ。
        case updateAvailable
    }

    /// 直前の自動要約の失敗。詳細画面で理由を出し、手動で作り直せるようにする
    /// (握りつぶすと「要約が出ない」以上のことがユーザーに何も伝わらない)。
    private(set) var autoSummaryFailure: AutoSummaryFailure?

    struct AutoSummaryFailure: Equatable {
        let sessionID: String
        let message: String
    }

    private init() {
        let account = driveAccount
        driveExports = DriveExportCoordinator(
            lookup: { id in SessionStore.list().first { $0.id == id } },
            makeExporter: {
                account.isSignedIn ? account.makeAPI().map { DriveExporter(api: $0) } : nil
            })
        driveExports.onSignedOut = { [weak account] in account?.noteSignedOut() }
        driveExports.onTransferFinished = { [weak self] id, kinds, completed, automatic in
            self?.driveTransferFinished(
                sessionID: id, kinds: kinds, completed: completed, automatic: automatic)
        }
        engine.onStatusChange = { [weak self] status in
            guard let self else { return }
            self.status = status
            if !status.active {
                liveDetailTab = .main
                if mainWindowSelectionRequest == MainWindow.liveID { mainWindowSelectionRequest = nil }
                if transcriptRevealRequest?.sessionID == MainWindow.liveID { transcriptRevealRequest = nil }
                resolveLiveOnlyHealthIssues()
                cancelScreenRequest()
                screenTargetLabel = nil
            }
            self.updateMenuIcon()
            // ここで status は倒れているが後始末はまだ続いている(isTearingDown)ため、
            // プローブの再開は onTeardownFinished 側に任せる。
            self.updateMicProbe()
        }
        // 後始末が終わってから改めてプローブを起こす
        // (status の変化だけを見ると、まだ前のセッションが掴んでいるマイクへ
        // プローブが割り込んで失敗し、そのまま復帰できなくなるため)。
        engine.onTeardownFinished = { [weak self] in
            self?.updateMicProbe()
        }
        engine.onEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .volatile(let speaker, let text, let startedAt):
                liveTimeline.setVolatile(speaker: speaker, text: text, startedAt: startedAt)
            case .final(let segment):
                insertLiveFinal(segment)
                liveTimeline.finalize(segment)
            }
        }
        engine.onHealthEvent = { [weak self] event in
            self?.handleHealthEvent(event)
        }
        engine.onLevel = { [weak self] speaker, level in
            Task { @MainActor in
                guard let self else { return }
                if speaker == "自分" {
                    self.micLevel = level
                } else {
                    self.systemLevel = level
                }
            }
        }
        engine.setGains(mic: Float(settings.micGain), system: Float(settings.systemGain))
        settings.gainsChanged = { [weak self] in
            guard let self else { return }
            engine.setGains(mic: Float(settings.micGain), system: Float(settings.systemGain))
        }
        applyMicGate()
        settings.micGateChanged = { [weak self] in
            self?.applyMicGate()
        }
        applyMicDevice()
        settings.micDeviceChanged = { [weak self] in
            self?.applyMicDevice()
        }
        engine.setSilenceWatch(enabled: settings.confirmStopOnSilence)
        settings.silenceWatchChanged = { [weak self] in
            guard let self else { return }
            engine.setSilenceWatch(enabled: settings.confirmStopOnSilence)
        }
        // 無音が続いても勝手には止めない。止めるかどうかを画面で確かめ、
        // 止める場合は手動停止と同じ経路(stopSession)を通す
        // (自動要約などの後処理を素通りさせないため)。
        engine.onProlongedSilence = { [weak self] in
            self?.presentSilenceNudge()
        }
        engine.onSilenceEnded = { [weak self] in
            self?.silenceNudgeDeferred = false
            self?.dismissNudge(.silence)
        }
        engine.onClosingDetected = { [weak self] in
            self?.presentClosingNudge()
        }
        engine.onClosingCancelled = { [weak self] in
            // 会話が戻った証拠なので、伏せておいた無音の知らせもここで捨てる。
            self?.silenceNudgeDeferred = false
            self?.dismissNudge(.closing)
        }
        // 相手だけが無音のまま続くのは、耳では気づけない片側だけの欠落の兆候。
        // 会議中に割り込むほどではないので、パネルのバナーとしてだけ出す。
        engine.onSystemAudioSilent = { [weak self] in
            self?.presentSystemAudioSilentIssue()
        }
        engine.onSystemAudioResumed = { [weak self] in
            self?.resolveHealthIssue(.systemAudioSilent)
        }
        let meetingScheduler = MeetingAutoStartScheduler()
        meetingScheduler.onDue = { [weak self] meeting in
            self?.presentMeetingStartNudge(for: meeting)
        }
        meetingScheduler.onInvalidated = { [weak self] meeting in
            // 古い確認の後始末だけ。同じ ID の確認が既に別の会議に替わっていたら触らない。
            guard self?.pendingMeeting?.id == meeting.id else { return }
            self?.cancelPendingMeetingStart()
        }
        meetingScheduler.exclusions = { [weak self] in
            guard let self else { return (ids: [], keywords: []) }
            return (
                ids: Set(settings.excludedMeetings.keys),
                keywords: settings.excludedMeetingKeywords)
        }
        meetingAutoStartScheduler = meetingScheduler
        meetingScheduler.setEnabled(settings.meetingAutoStart)
        settings.meetingAutoStartChanged = { [weak self] in
            guard let self else { return }
            meetingScheduler.setEnabled(settings.meetingAutoStart)
            if !settings.meetingAutoStart { cancelPendingMeetingStart() }
        }
        let updateScheduler = UpdateCheckScheduler()
        updateScheduler.onUpdateFound = { [weak self] latest in
            self?.presentUpdateNudge(latest: latest)
        }
        updateCheckScheduler = updateScheduler
        updateScheduler.setEnabled(settings.autoUpdateCheck)
        settings.autoUpdateCheckChanged = { [weak self] in
            guard let self else { return }
            updateScheduler.setEnabled(settings.autoUpdateCheck)
            if !settings.autoUpdateCheck {
                deferredUpdateLatest = nil
                dismissNudge(.updateAvailable)
            }
        }
        settings.hotkeysChanged = { [weak self] in
            guard let self else { return }
            HotkeyCenter.shared.apply(settings.hotkeys)
        }
        HotkeyCenter.shared.onAction = { [weak self] action in
            self?.handleHotkey(action)
        }
        HotkeyCenter.shared.apply(settings.hotkeys)
        refreshSessions()
        startIPCServer()
        // アプリ更新で新しくなった SKILL.md / CLI を、導入済みなら起動時に反映する。
        SkillInstaller.refreshIfInstalled()
        // claude/codex の検出は zsh -lc 経由で数百 ms かかり得るため、起動をブロックしない
        // バックグラウンド検出に回す(結果はキャッシュされ、以後は即座に読める)。
        AgentCLIDetector.shared.detectIfNeeded()
        // 前回の強制終了で変換されずに残った録音を拾う。起動をブロックしないよう
        // 非同期で行い、1件以上救えたら通知センターで知らせる
        // (パネルを開かない限り気づけない静かな回収のため)。
        Task { await recoverOrphanedRecordings() }
    }

    private func recoverOrphanedRecordings() async {
        let results = await RecordingRecovery.recoverAll()
        guard results.contains(where: \.succeeded) else { return }
        HealthNotifier.notify(title: "前回の録音を復旧しました", body: nil)
    }

    /// エンジンからの健全性イベントを、パネルに出す文言と対処導線に組み立てる。
    /// 録音が止まっても文字起こしは独立して続く(SessionRecorder.writeBlock 参照)ため、
    /// 録音系の異常は「録音は止まったが記録自体は続いている」ことが伝わる文言にする。
    private func handleHealthEvent(_ event: SessionHealthEvent) {
        let issue: HealthIssue
        // 権限拒否はセッション開始直後にパネルを見れば気づける想定のため通知はしない。
        // セッション中に無言で止まり得るものだけ通知センターにも出す。
        var shouldNotify = false
        switch event {
        case .micPermissionDenied:
            issue = HealthIssue(
                kind: .micPermissionDenied,
                title: "マイクが許可されていません",
                detail: "自分の声が録音・文字起こしされません。",
                settingsPane: "Privacy_Microphone")
        case .speechPermissionDenied:
            issue = HealthIssue(
                kind: .speechPermissionDenied,
                title: "音声認識が許可されていません",
                detail: "文字起こしが行われません。",
                settingsPane: "Privacy_SpeechRecognition")
        case .systemAudioUnavailable(let reason):
            issue = HealthIssue(
                kind: .systemAudioUnavailable,
                title: "相手の音声を取得できませんでした",
                detail: reason,
                settingsPane: nil)
            shouldNotify = true
        case .recordingWriteFailed:
            issue = HealthIssue(
                kind: .recordingWriteFailed,
                title: "録音が停止しました",
                detail: "文字起こしは引き続き行われます。",
                settingsPane: nil)
            shouldNotify = true
        case .recordingConversionFailed:
            issue = HealthIssue(
                kind: .recordingConversionFailed,
                title: "録音ファイルの仕上げに失敗しました",
                detail: "元の録音データは残っています。",
                settingsPane: nil)
            shouldNotify = true
        case .screenRecordingStopped(let reason):
            issue = Self.screenIssue(for: reason, whileStarting: false)
            // 録画は止まったが、録音と文字起こしは続いている。パネルを閉じていると気づけない。
            shouldNotify = true
            screenTargetLabel = nil
        case .screenRecordingCloseFailed:
            issue = HealthIssue(
                kind: .screenCloseFailed,
                title: "録画ファイルを最後まで仕上げられませんでした",
                detail: "確定済みの分までは再生できます。",
                settingsPane: nil)
            shouldNotify = true
        }
        present(issue, notify: shouldNotify)
    }

    /// 相手のチャンネルだけが長く無音になっている、という知らせ。取得自体は動いているため、
    /// 断定はせず「届いていない」という事実と、直し方だけを伝える。
    /// 通知センターにも出す(パネルを開かない限り気づけない静かな欠落のため)。
    private func presentSystemAudioSilentIssue() {
        present(
            HealthIssue(
                kind: .systemAudioSilent,
                title: "相手の音声が10分以上届いていません",
                detail: "相手が話しているのにこの表示が出る場合は、いったん停止して開始し直してください。",
                settingsPane: nil),
            notify: true)
    }

    /// 異常を1件出す。「同じ種類は最新の1件だけ」「再発したら畳んだ状態は引き継がない」
    /// という規則を守る唯一の場所(規則を足す時にここだけ見ればよくする)。
    private func present(_ issue: HealthIssue, notify: Bool) {
        healthIssues.removeAll { $0.kind == issue.kind }
        healthIssues.append(issue)
        collapsedHealthIssues.remove(issue.kind)
        if notify {
            HealthNotifier.notify(title: issue.title, body: issue.detail)
        }
    }

    /// 異常の原因が解消したので引っ込める。ユーザーの「了解」ではなく、状態の回復で消す経路。
    private func resolveHealthIssue(_ kind: HealthIssueKind) {
        healthIssues.removeAll { $0.kind == kind }
        collapsedHealthIssues.remove(kind)
    }

    /// セッションが止まった時点で、進行中であることが前提の知らせを引っ込める。
    /// 停止の入口が手動・IPC・ホットキーと複数あるため、経路ごとではなく
    /// 「セッションが動いていない」という状態だけを見て消す。
    private func resolveLiveOnlyHealthIssues() {
        for kind in healthIssues.map(\.kind) where kind.isLiveOnly {
            resolveHealthIssue(kind)
        }
    }

    /// その異常がいま続いているか。種類だけでは決まらず、セッションが動いているかで変わる。
    /// 止まっていればどれも終わった出来事なので、読んだら消せるようにする。
    func isOngoing(_ issue: HealthIssue) -> Bool {
        status.active && issue.kind.isOngoing
    }

    /// パネルのバナーで「了解」を押した時に、その異常だけを引っ込める。
    /// 続いている異常は消さない(消せる導線をバナー側が出さないが、二重の歯止めとして
    /// ここでも弾く)。続いているものを引っ込めたい場合は畳む方を使う。
    func dismissHealthIssue(_ issue: HealthIssue) {
        guard !isOngoing(issue) else { return }
        resolveHealthIssue(issue.kind)
    }

    /// 続いている異常の表示を、1行に畳む/元に戻す。畳んでもメニューバーの印は残るため、
    /// 「いま何かおかしい」こと自体は見えたままになる。
    func toggleHealthIssueCollapsed(_ issue: HealthIssue) {
        if collapsedHealthIssues.contains(issue.kind) {
            collapsedHealthIssues.remove(issue.kind)
        } else {
            collapsedHealthIssues.insert(issue.kind)
        }
    }

    /// エコー除去/入力感度の設定をエンジンへ反映する。自動時は threshold を nil にして
    /// エンジン側の既定値(SilenceGate.defaultThreshold)に委ねる。
    private func applyMicGate() {
        let threshold = settings.micSensitivityAuto ? nil : Float(settings.micSensitivity)
        engine.setMicGate(echoRemoval: settings.echoRemoval, threshold: threshold)
    }

    /// 入力デバイスの設定をエンジンへ反映する。次にセッションを開始した時から有効になる。
    private func applyMicDevice() {
        engine.setMicDevice(uid: settings.micDeviceUID)
        // プローブが動いていればデバイス変更を即反映したいので、選び直したデバイスで作り直す。
        updateMicProbe()
    }

    // MARK: - マイクプローブ(設定画面のレベルメーター用)

    /// 設定画面のメーターが表示されているかを伝える唯一の入口。SettingsView は
    /// startMicProbe/stopMicProbe を直接呼ばず、必ずこちらを経由する。
    func setMicMeterVisible(_ visible: Bool) {
        micMeterVisible = visible
        updateMicProbe()
    }

    /// プローブが動くべきか(「メーター表示中」かつ「セッション非アクティブ」)を
    /// 一箇所で判定する。表示フラグの変化・セッション状態の変化・デバイス変更の
    /// すべてがここを経由するため、開始/終了/デバイス切り替えの分岐がここに集約される。
    private func updateMicProbe() {
        stopMicProbe()
        // 後始末中はまだ前のセッションがマイクを掴んでいるため、ここで手を出さない
        // (onTeardownFinished が完了後に改めて呼び直す)。
        guard micMeterVisible, !status.active, !engine.isTearingDown else { return }
        startMicProbe()
    }

    /// セッション中は何もしない(engine.onLevel が動いている上に、マイクを
    /// 二重に掴むと失敗するデバイスがあるため)。呼び出しは updateMicProbe に集約する。
    private func startMicProbe() {
        guard !status.active else { return }
        let probe = MicSource(deviceUID: settings.micDeviceUID)
        do {
            try probe.start()
        } catch {
            // プローブはメーター表示の補助でしかないため、失敗してもエラー表示はしない。
            return
        }
        micProbe = probe
        let buffers = probe.buffers
        micProbeTask = Task.detached(priority: .userInitiated) { [weak self] in
            for await item in buffers {
                let level = rmsLevel(item.buffer)
                await MainActor.run {
                    self?.micLevel = level
                }
            }
        }
    }

    private func stopMicProbe() {
        micProbeTask?.cancel()
        micProbeTask = nil
        micProbe?.stop()
        micProbe = nil
        micLevel = 0
    }

    // MARK: - セッション操作

    /// folder 省略時(.auto)は、カレンダーの今の予定名と履歴からグループを推測する。
    /// 同名の履歴が無ければ未分類に入れる(autoFolder 参照)。
    /// IPC(hearcat start)経由・メニューの録音ボタン・ホットキー(選択画面オフ)も
    /// folder を渡さずに呼ぶことで、同じ推測経路を通る。
    /// ホットキーの選択画面で確定した値は .explicit で渡す。
    func startSession(
        record: Bool = true, transcribe: Bool = true, screen: Bool = false,
        folder: SessionFolder = .auto
    ) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        // 録音が始まる以上、会議の確認は役目を終える(手動で先に始めた場合も同じ)。
        let hadPendingMeeting = pendingMeeting != nil
        cancelPendingMeetingStart(resumeUpdate: false)
        // 過去の無関係なエラーを引きずって「開始失敗」と誤報告しないようにする。
        lastError = nil
        // 前のセッションの異常を持ち越さない。
        healthIssues = []
        collapsedHealthIssues = []
        // 終わりの挨拶での確認も、前の会議で伏せたままにしない。
        closingNudgeSilenced = false
        silenceNudgeDeferred = false
        // プローブ稼働中(設定画面のメーターが動いている)にセッションを始めると、
        // 同じマイクを二重に掴んでしまうため、セッション側を優先してプローブを止める。
        stopMicProbe()
        do {
            liveFinals = []
            liveTimeline.removeAll()
            // カレンダーの今の予定名をセッション名にする(設定でオフにできる)。
            // 判定に使う一覧を最新にしてから引く(直前に止めた1本目を数え漏らさないため)。
            refreshSessions()
            let calendarTitle = await currentEventTitleForNewSession()
            let resolvedFolder: String?
            switch folder {
            case .explicit(let f):
                resolvedFolder = f
            case .auto:
                resolvedFolder = autoFolder(forCalendarTitle: calendarTitle)
            }
            try await engine.start(
                record: record, transcribe: transcribe,
                name: calendarTitle ?? "", folder: resolvedFolder)
            // 開始の途中で出た確認は、冒頭の取り消しでは閉じられない。
            cancelPendingMeetingStart(resumeUpdate: false)
            // 録音と文字起こしは選択画面を待たずに先に始めてある。録画は選択画面が出たところで
            // 戻るので、ここで busy を握り続けない(選択中でも停止できる)。
            // 録画だけで始めた場合、最初の選択が取り消し・失敗で終わったらセッションごと破棄する。
            if screen {
                _ = await startScreenRecording(discardSessionIfFirstPickFails: !record && !transcribe)
            }
            // 実際の保存先をパネルの表示にも反映する。ここを揃えないと、
            // 会議名から推測して別グループへ保存したのに、パネルは前回のグループを
            // 出したままになり「切り替わっていない」ように見える。
            plannedFolder = resolvedFolder
            appliedGroupCalendarTitle = Self.eventKey(calendarTitle)
            folderChosenManually = false
            refreshSessions()
        } catch {
            lastError = error.localizedDescription
            // 確認に場所を譲った更新のお知らせを戻す。busy の間は出せないため、
            // この関数が抜けて busy が解けた後に回す。
            if hadPendingMeeting && !status.active {
                Task { [weak self] in self?.resumeDeferredUpdateNudge() }
            }
        }
    }

    /// 保存済みの組み合わせなど、選んだ内容でセッションを始める。
    /// 何もオンでなければ始めない(始めても何も残らない)。理由は画面に出す。
    func startSession(with selection: SessionStartSelection, folder: SessionFolder = .auto) async {
        guard !selection.isEmpty else {
            lastError = Self.nothingToStartMessage
            HealthNotifier.notify(title: Self.nothingToStartMessage, body: nil)
            return
        }
        await startSession(
            record: selection.record, transcribe: selection.transcribe, screen: selection.screen,
            folder: folder)
    }

    static let nothingToStartMessage = "録音・文字起こし・録画がすべてオフのため、始められません"

    /// 予定名の有無を1つの値にそろえる。空文字と nil はどちらも「予定なし」。
    private static func eventKey(_ title: String?) -> String? {
        guard let title, !title.isEmpty else { return nil }
        return title
    }

    /// これから始めるセッションに付ける、カレンダー由来の名前。
    ///
    /// 同じ予定の枠内で既に1本録れている場合は名前を引き継がない。会議が予定より早く
    /// 終わったあとの雑談や別件を続けて録ると、中身と関係のない会議名が付き、
    /// その名前の履歴からその会議のグループへ保存されてしまうため。
    /// 2本目以降は日時だけの名前・未分類になり、後から自分で名前とグループを決められる。
    private func currentEventTitleForNewSession() async -> String? {
        guard settings.calendarNaming,
            let event = await CalendarNamer.currentEvent(
                excludedIDs: Set(settings.excludedMeetings.keys),
                keywords: settings.excludedMeetingKeywords)
        else {
            return nil
        }
        // 予定の開始ちょうどではなく先読みぶん手前から数える。先読みで名前が付いた1本目は
        // 予定より数秒〜数分早く始まっているので、開始時刻で区切ると数え落として
        // 2本目にも同じ名前とグループが付いてしまう。
        let recorded = Self.hasSession(
            named: event.title,
            startedAfter: event.startDate.addingTimeInterval(-CalendarNamer.lookahead),
            in: sessions)
        return recorded ? nil : event.title
    }

    /// その予定が始まって以降に、同じ名前で保存されたセッションがあるか。
    /// 開始時刻で区切るのは、週次定例のように過去に同名のセッションが並ぶ予定でも
    /// 「今回の枠で録ったか」だけを見るため。
    static func hasSession(
        named title: String, startedAfter eventStart: Date, in sessions: [SessionInfo]
    ) -> Bool {
        let key = normalizeSessionTitle(title)
        guard !key.isEmpty else { return false }
        return sessions.contains {
            normalizeSessionTitle($0.name) == key && $0.startDate >= eventStart
        }
    }

    /// この予定のときの保存先。
    /// - その予定の間に手で選び直していれば、その選択を尊重する
    /// - 予定があれば、同じ名前の過去セッションが入っているグループ。無ければ未分類
    /// - 予定が無ければ未分類
    ///
    /// 推測できないものを既定のグループへ落とさないのは、無関係なグループの資料フォルダを
    /// 要約が読みにいってしまうため。分類できないものは分類しないでおく。
    private func autoFolder(forCalendarTitle rawTitle: String?) -> String? {
        let title = Self.eventKey(rawTitle)
        if folderChosenManually, title == appliedGroupCalendarTitle { return plannedFolder }
        guard let title else { return nil }
        return Self.inferSessionFolder(forCalendarTitle: title, in: sessions)
    }

    /// 待機中に、今の(またはまもなく始まる)予定に紐づくグループへ表示を寄せる。
    /// メニューバーのパネルを開くたびに呼ばれる。予定が変わったタイミングで、
    /// 手で選び直した分の記憶も一緒に捨てる(前の会議の選択を次の会議へ持ち越さない)。
    func syncGroupSelectionWithCurrentEvent() async {
        guard !status.active else { return }
        let rawTitle = await currentEventTitleForNewSession()
        let title = Self.eventKey(rawTitle)
        if title != appliedGroupCalendarTitle {
            appliedGroupCalendarTitle = title
            folderChosenManually = false
        }
        plannedFolder = autoFolder(forCalendarTitle: title)
    }

    /// パネルでユーザーがグループを選び直した。この選択が効くのは、次に始める
    /// 1セッションだけ(正確には、今の予定が変わるかセッションが始まるまで)。
    /// 選択を既定として持ち越さないのは、覚えた先が「自分で選んでいないのに
    /// 会議の記録が溜まる場所」になるため。次からも同じグループに入れたい会議は、
    /// 予定名ごとの履歴(inferSessionFolder)が自動で拾う。
    func selectFolder(_ folder: String?) {
        plannedFolder = folder
        folderChosenManually = true
    }

    /// 進行中セッションの保存先グループ(未分類なら nil)。パネルに出して、
    /// 「今どこへ保存されているか」をセッション中でも確かめられるようにする。
    var activeSessionFolder: String? {
        guard status.active, let id = status.sessionID else { return nil }
        let parts = id.split(separator: "/")
        return parts.count > 1 ? String(parts[0]) : nil
    }

    /// カレンダーの予定名と同じ名前で過去に保存されたセッションから、最も多く入っているグループを返す。
    /// 同数なら直近のセッションのグループ(=最近の運用に寄せる)。
    /// 同名の履歴が無ければ未分類(nil)。
    /// 判定は lowercased + 前後空白トリムで揃える(半角/全角の細かい正規化まではしない。
    /// カレンダーの予定名は毎回同じ表記で入っている前提)。
    static func inferSessionFolder(
        forCalendarTitle title: String,
        in sessions: [SessionInfo]
    ) -> String? {
        let key = normalizeSessionTitle(title)
        guard !key.isEmpty else { return nil }
        let matched = sessions.filter { normalizeSessionTitle($0.name) == key }
        guard !matched.isEmpty else { return nil }
        // 未分類(nil)も「その名前でよく使われている置き場所」の1つとして数える。
        var counts: [String?: Int] = [:]
        var latest: [String?: Date] = [:]
        for s in matched {
            counts[s.folder, default: 0] += 1
            if (latest[s.folder] ?? .distantPast) < s.startDate {
                latest[s.folder] = s.startDate
            }
        }
        guard let best = counts.max(by: { a, b in
            if a.value != b.value { return a.value < b.value }
            return (latest[a.key] ?? .distantPast) < (latest[b.key] ?? .distantPast)
        }) else { return nil }
        return best.key
    }

    /// 突き合わせは「保存されるときの名前」に揃える。セッション名は保存時に
    /// 「/」「:」が「-」へ置換されるため、生の予定名のまま比べると、それらを含む
    /// 予定(「A / B 定例」など)が履歴と一致せず、常に未分類へ落ちてしまう。
    /// storedName が既に前後の空白を落としているため、ここでは小文字化だけでよい。
    private static func normalizeSessionTitle(_ s: String) -> String {
        SessionStore.storedName(for: s).lowercased()
    }

    // MARK: - 確認パネル(会議の録音確認 / 無音の確認)

    /// 会議がもうすぐ始まるので、録音するかを確かめる。押されたときだけ録音を始める。
    /// 何も押されなければ録音せず、予定の終了(または予定の削除・時刻変更)で確認を消す。
    private func presentMeetingStartNudge(for meeting: CalendarMeeting) {
        // 既に録音中なら、その会議の分はもう録れている。何も言わない。
        // 開始・停止の処理中も出さない(押された時点で始められず、確認だけが残るため)。
        // 停止処理中にちょうど開始 30 秒前を迎えた会議は、確認が出ないまま処理済みになる。許容する。
        guard !status.active, !busy else {
            meetingAutoStartScheduler?.shown = nil
            return
        }
        // 押しボタンの操作は、そのまま次回以降の既定として保存する。
        let choice = NudgeStartChoice(initial: settings.lastStartSelection) { [weak self] selection in
            guard let self else { return }
            settings.lastStartRecord = selection.record
            settings.lastStartTranscribe = selection.transcribe
            settings.lastStartScreen = selection.screen
        }
        pendingMeeting = meeting
        // 更新のお知らせを押し出す場合は、あとで出し直せるよう控える。
        if activeNudge == .updateAvailable { deferredUpdateLatest = shownUpdateLatest }
        // 別の確認を置き換えた直後は、押そうとした対象が入れ替わる誤操作を避けて少し待たせる。
        let replacing = activeNudge != nil
        let name = meeting.title.isEmpty ? "会議" : meeting.title
        presentNudge(
            .meetingStart,
            prompt: NudgePrompt(
                icon: "calendar.badge.clock",
                title: "「\(name)」を録音しますか",
                detail: "「録音する」を押したときだけ始めます。予定が終わると、この確認は消えます。",
                deadline: nil,
                startChoice: choice,
                lockedUntil: replacing ? Date().addingTimeInterval(1) : nil,
                emptyChoiceDetail: "録音・文字起こし・録画がすべてオフのため、始められません。",
                actions: [
                    // 毎回「録らない」を押させないための逃げ道。繰り返しの予定は
                    // ID が全回で共通なので、一度押せば以後この予定では確認も出ない。
                    NudgeAction(title: "今後録らない") { [weak self] in
                        guard let self else { return }
                        settings.excludedMeetings[meeting.seriesID] = name
                        cancelPendingMeetingStart()
                    },
                    NudgeAction(title: "録らない") { [weak self] in
                        self?.cancelPendingMeetingStart()
                    },
                    NudgeAction(title: "録音する", isPrimary: true, needsStartChoice: true) {
                        [weak self] in
                        self?.confirmMeetingRecording(meeting, selection: choice.selection)
                    },
                ]))
    }

    /// 「録音する」が押された。確認を閉じてから始める。
    private func confirmMeetingRecording(_ meeting: CalendarMeeting, selection: SessionStartSelection) {
        // 二度押し、または確認が置き換わった後に古いボタンが押された場合は何もしない。
        guard pendingMeeting?.id == meeting.id, !selection.isEmpty else { return }
        // 確認を出している間に、メニューやホットキーで先に始めていた場合。
        if status.active {
            cancelPendingMeetingStart(resumeUpdate: false)
            return
        }
        // 停止処理中などは始められない。確認を残して、押し直せるようにする。
        guard !busy else { return }
        cancelPendingMeetingStart(resumeUpdate: false)
        Task { [weak self] in
            guard let self else { return }
            await startSession(with: selection)
            if status.active { return }
            // 確認はもう消えている。マイクの権限なしなどで始められなかったときに、
            // 押したのに何も起きないように見えないよう通知で知らせる。
            if let message = lastError {
                HealthNotifier.notify(title: "録音を始められませんでした", body: message)
            }
            resumeDeferredUpdateNudge()
        }
    }

    /// 確認を閉じて、この会議では録音を始めない。
    /// resumeUpdate: 確認に場所を譲った更新のお知らせを出し直すか。録音を始める場合は出さない
    /// (録音中は割り込まない)。
    private func cancelPendingMeetingStart(resumeUpdate: Bool = true) {
        let wasShowing = pendingMeeting != nil
        pendingMeeting = nil
        meetingAutoStartScheduler?.shown = nil
        dismissNudge(.meetingStart)
        if resumeUpdate && wasShowing { resumeDeferredUpdateNudge() }
    }

    private func resumeDeferredUpdateNudge() {
        guard let latest = deferredUpdateLatest, activeNudge == nil else { return }
        deferredUpdateLatest = nil
        presentUpdateNudge(latest: latest)
    }

    /// 無音が続いたので止めるか確認する。返事があるまで録音は続く。
    private func presentSilenceNudge() {
        guard status.active else { return }
        // 締めの挨拶の確認が先に出ているなら、そちらに任せる。用件は同じなので、
        // 差し替えると押そうとしていたボタンが入れ替わる。
        guard activeNudge != .closing else {
            silenceNudgeDeferred = true
            return
        }
        silenceNudgeDeferred = false
        presentNudge(
            .silence,
            prompt: NudgePrompt(
                icon: "moon.zzz",
                title: "5分ほど声が聞こえていません",
                detail: "録音は続いています。会議が終わっているなら、ここで止めて要約まで進めます。",
                deadline: nil,
                actions: [
                    NudgeAction(title: "録音を続ける") { [weak self] in
                        self?.dismissNudge(.silence)
                    },
                    NudgeAction(title: "停止して要約", isPrimary: true) { [weak self] in
                        guard let self else { return }
                        self.dismissNudge(.silence)
                        Task { await self.stopSession() }
                    },
                ]))
    }

    /// 会議の終わりの挨拶が聞こえたので、止めるか確認する。返事があるまで録音は続く。
    private func presentClosingNudge() {
        guard status.active, settings.confirmStopOnClosing, !closingNudgeSilenced else { return }
        guard activeNudge != .silence else { return }
        presentNudge(
            .closing,
            prompt: NudgePrompt(
                icon: "hand.wave",
                title: "会議が終わったようです",
                detail: "終わりの挨拶が聞こえました。録音は続いています。ここで止めて要約まで進められます。",
                deadline: nil,
                actions: [
                    NudgeAction(title: "録音を続ける") { [weak self] in
                        guard let self else { return }
                        self.closingNudgeSilenced = true
                        self.dismissNudge(.closing)
                        if self.silenceNudgeDeferred { self.presentSilenceNudge() }
                    },
                    NudgeAction(title: "停止して要約", isPrimary: true) { [weak self] in
                        guard let self else { return }
                        self.dismissNudge(.closing)
                        Task { await self.stopSession() }
                    },
                ]))
    }

    /// 新しいバージョンが出ていることを知らせる。更新はコマンドの再実行で行うため、
    /// ここではその場でコマンドを渡すところまでを引き受ける。
    private func presentUpdateNudge(latest: String) {
        // 録音中に割り込まない。更新には HearCat の終了が要るので、いま伝えても押せない。
        guard !status.active else { return }
        // 開始・停止の処理中は出さず控える。停止の後と、開始の失敗の後に出し直す。
        guard !busy else {
            deferredUpdateLatest = latest
            return
        }
        // 会議の録音確認のほうが急ぎ。閉じたあとに出し直す。
        guard pendingMeeting == nil else {
            deferredUpdateLatest = latest
            return
        }
        shownUpdateLatest = latest
        presentNudge(
            .updateAvailable,
            prompt: NudgePrompt(
                icon: "arrow.down.circle",
                title: "新しい \(latest) があります",
                detail: "「コマンドをコピー」を押すと、更新用のコマンドをクリップボードに入れます。ターミナルに貼り付けて実行してください。",
                deadline: nil,
                actions: [
                    NudgeAction(title: "あとで") { [weak self] in
                        self?.dismissNudge(.updateAvailable)
                    },
                    NudgeAction(title: "コマンドをコピー", isPrimary: true) { [weak self] in
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(UpdateCheck.command, forType: .string)
                        self?.dismissNudge(.updateAvailable)
                    },
                ]))
    }

    private func presentNudge(_ kind: NudgeKind, prompt: NudgePrompt) {
        activeNudge = kind
        NudgeOverlayController.shared.present(prompt)
    }

    /// 指定した用件の確認だけを引っ込める。別の用件が出ている場合は触らない。
    private func dismissNudge(_ kind: NudgeKind) {
        guard activeNudge == kind else { return }
        activeNudge = nil
        NudgeOverlayController.shared.dismiss()
    }

    func stopSession() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        // 録画の対象を選んでいる最中なら、その結果はもう要らない。
        cancelScreenRequest()
        // 止めた以上、止めるかどうかの確認は用済み。
        dismissNudge(.silence)
        dismissNudge(.closing)
        // 止めた会議のまとめは、もうライブのものではない。
        cancelMeetingBrief(discardResult: true)
        // 停止完了後は status.sessionID が消えるため、遷移先として使えるよう先に控える。
        lastEndedSessionID = status.sessionID
        let startedAt = status.startedAt
        // ライブ対象の質問は、止めたあとも同じ会議の過去セッションとして続ける。
        // 停止でライブの鍵(進行中のセッションのパス)が消える前に対象を固定しないと、
        // 会話を預ける先が無くなり、終わった会議を開いても見えなくなる。
        if codeImpactTargetGroup == nil, codeImpactTargetDirectory == nil,
            let liveDirectory = status.sessionDirectory
        {
            codeImpactTargetDirectory = liveDirectory
        }
        await engine.stop()
        liveTimeline.clearVolatiles()
        micLevel = 0
        systemLevel = 0
        refreshSessions()
        if let lastEndedSessionID {
            if Self.shouldAutoSummarize(startedAt: startedAt, endedAt: Date()) {
                autoSummarize(sessionID: lastEndedSessionID)
            } else {
                scheduleDriveAutoExport(sessionID: lastEndedSessionID, settle: true)
            }
        }
        // 録音中に控えた更新のお知らせを、busy が解けた後に出す。
        if deferredUpdateLatest != nil {
            Task { [weak self] in self?.resumeDeferredUpdateNudge() }
        }
    }

    /// 何も記録していないセッションを履歴に残さず止める。停止や開始の処理中は譲る
    /// (その処理がセッションの行き先を決める)。
    private func discardSessionIfEmpty(sessionID: String?) async {
        guard !busy, status.active, status.sessionID == sessionID else { return }
        busy = true
        defer { busy = false }
        // 選択画面は、呼び出し元が結果を受けた後か取り消した後なので、ここでは閉じない。
        guard await engine.discardIfNothingRecorded() else { return }
        dismissNudge(.silence)
        dismissNudge(.closing)
        liveTimeline.clearVolatiles()
        micLevel = 0
        systemLevel = 0
        refreshSessions()
    }

    // MARK: - 要約

    /// いま要約を生成中のセッション ID(自動・手動共通)。詳細画面の
    /// ボタン表示と二重実行の防止に使う。
    private(set) var summarizingSessionID: String?

    /// 停止直後の自動要約を待っているセッション ID の集合。生成が始まるまでに数秒の間があり、
    /// summarizingSessionID だけを見ると、その間だけ「要約なし」に見えてしまう
    /// (パネルの直前セッションの表示が「文字起こしを見る」→「作成中」と揺れる)。
    /// 複数セッションが立て続けに終わると同時に待つことがあるため、集合で持つ。
    private(set) var pendingAutoSummarySessionIDs: Set<String> = []

    /// 決定事項の一括取り込み(バックフィル)の進捗。nil は実行していない。
    /// 完了後も次の start / cancel まではそのまま残す(UI が「完了」を出せるように)。
    private(set) var decisionBackfillProgress: DecisionBackfillProgress?
    /// 現在バックフィル中のグループ。UI が「どのグループを処理しているか」を出すために公開する。
    private(set) var decisionBackfillFolder: String?
    @ObservationIgnored private var decisionBackfillTask: Task<Void, Never>?

    /// 要約を生成して summary.md に保存し、履歴を読み直す。
    /// 停止直後の自動生成と詳細画面のボタンの共通経路。
    func generateSummary(for session: SessionInfo, transcript: String) async throws -> String {
        summarizingSessionID = session.id
        defer {
            summarizingSessionID = nil
            flushPendingMove(sessionID: session.id)
        }
        let result = try await TranscriptSummarizer.summarize(transcript: transcript)
        let url = session.directory.appendingPathComponent("summary.md")
        try result.write(to: url, atomically: true, encoding: .utf8)
        clearAutoSummaryFailure(for: session)
        // チップ表示用にエンジン種別を固定する。失敗しても要約自体は生成できているので
        // 握りつぶす(チップが出ないだけで実害はない)。
        try? SessionStore.writeSummaryEngine(.appleIntelligence, for: session)
        refreshSessions()
        scheduleDriveSummaryExport(for: session)
        return result
    }

    /// エージェント CLI(claude/codex)で高精度要約を生成し、summary.md に保存する。
    /// 入力は cleaned.md(あれば)を優先し、無ければ生の文字起こしを使う
    /// (清書済みのほうが音声認識の誤変換が少なく、要約の質が上がるため)。
    /// 自動要約(autoSummarize)・詳細画面からの手動再生成の両方がここを通るため、
    /// 決定事項ログへの抽出(グループ所属セッションのみ、専用の2回目呼び出し)も
    /// ここに実装すれば両方に効く。
    func generateAgentSummary(for session: SessionInfo, using cli: AgentCLI) async throws -> String {
        summarizingSessionID = session.id
        defer {
            summarizingSessionID = nil
            flushPendingMove(sessionID: session.id)
        }
        guard let sourceURL = session.cleanedURL ?? session.transcriptURL,
            let transcript = try? String(contentsOf: sourceURL, encoding: .utf8),
            !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw AgentSummarizeError.noTranscript
        }
        let referenceFolder = session.folder.flatMap { settings.referenceFolders[$0] }
        let model = settings.summaryAgentModel(for: cli)

        let summaryBody = try await AgentSummarizer.summarize(
            using: cli, model: model, transcript: transcript, referenceFolder: referenceFolder)

        let url = session.directory.appendingPathComponent("summary.md")
        try summaryBody.write(to: url, atomically: true, encoding: .utf8)
        try? SessionStore.writeSummaryEngine(cli.summaryEngine, for: session)
        clearAutoSummaryFailure(for: session)

        // 決定事項の抽出は要約に相乗りさせず、専用の2回目の呼び出しにする(相乗りは実測で
        // 捕捉率が低かったため)。グループ(セッションフォルダ)に属さないセッションには
        // decisions.json の記録先が無いため呼ばない。失敗しても要約は既に保存済みなので、
        // ここでは例外を投げずログに残すだけにする。
        if let folder = session.folder {
            await extractAndMergeDecisions(
                for: session, folder: folder, cli: cli, model: model,
                transcript: transcript, referenceFolder: referenceFolder)
        }

        refreshSessions()
        scheduleDriveSummaryExport(for: session)
        return summaryBody
    }

    /// generateAgentSummary から要約成功後に呼ぶ、決定事項だけの抽出とログへの取り込み。
    /// バックフィル(startDecisionBackfill)と同じ AgentSummarizer.extractDecisions を使い、
    /// 挙動を揃える。
    private func extractAndMergeDecisions(
        for session: SessionInfo, folder: String, cli: AgentCLI, model: String?,
        transcript: String, referenceFolder: String?
    ) async {
        let existingLog = DecisionLogStore.loadOrEmpty(folder: folder)
        let decisionExtraction = DecisionExtractionContext(
            existingTopics: DecisionLogStore.promptTopicList(existingLog))
        do {
            guard
                let json = try await AgentSummarizer.extractDecisions(
                    using: cli, model: model, transcript: transcript,
                    referenceFolder: referenceFolder, decisionExtraction: decisionExtraction),
                let jsonData = json.data(using: .utf8)
            else {
                decisionExtractionLogger.error(
                    "decisions フェンスが出力されませんでした (\(session.directory.lastPathComponent, privacy: .public))"
                )
                return
            }
            let delta = try JSONDecoder().decode(DecisionDelta.self, from: jsonData)
            try DecisionLogStore.merge(
                delta: delta, folder: folder,
                sessionDirectoryName: session.directory.lastPathComponent,
                sessionName: session.name, sessionStartedAt: session.startDate)
        } catch {
            // 記録は要約の付録であり、ここで要約自体を失敗扱いにはしない。
            decisionExtractionLogger.error(
                "decisions フェンスの取り込みに失敗: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 手動で作り直せたセッションについては、自動要約の失敗表示を取り下げる。
    private func clearAutoSummaryFailure(for session: SessionInfo) {
        guard autoSummaryFailure?.sessionID == session.id else { return }
        autoSummaryFailure = nil
    }

    // MARK: - 決定事項の一括取り込み(バックフィル)

    /// 過去セッションから決定事項ログへ一括で取り込む。対象は folder 所属セッションのうち
    /// decisions.json の extractedSessionDirectories に無いものだけで、開始日時の古い順に
    /// 逐次実行する(先に生まれた議題一覧を後のセッションの抽出プロンプトへ渡すことで、
    /// 同名議題の別名増殖を防ぐ狙いがあるため、並列にはしない)。
    /// 文字起こしを外部 AI へ送信するため、settings.agentSummaryConsented が false のときは
    /// 何もしない(初回同意ダイアログを挟むのは呼び出し側の UI の役目)。
    func startDecisionBackfill(folder: String, using cli: AgentCLI) {
        guard settings.agentSummaryConsented else { return }

        // 実行中に再度呼ばれたら、先行するバックフィルを止めてから新しく始める。
        decisionBackfillTask?.cancel()

        let extracted = Set(DecisionLogStore.loadOrEmpty(folder: folder).extractedSessionDirectories)
        let pending = sessions
            .filter { $0.folder == folder && !extracted.contains($0.directory.lastPathComponent) }
            .sorted { $0.startDate < $1.startDate }

        decisionBackfillFolder = folder
        decisionBackfillProgress = DecisionBackfillProgress(
            total: pending.count, completed: 0, currentSessionName: nil, failedSessions: [])
        guard !pending.isEmpty else { return }

        let model = settings.summaryAgentModel(for: cli)
        let referenceFolder = settings.referenceFolders[folder]

        decisionBackfillTask = Task { [weak self] in
            guard let self else { return }
            for session in pending {
                if Task.isCancelled { break }

                let displayName = session.name.isEmpty ? SessionRow.untitledPlaceholder : session.name
                self.decisionBackfillProgress?.currentSessionName = displayName
                // 成功・失敗・スキップのいずれでも completed は進める。extractedSessionDirectories へ
                // 積むかどうかは各分岐で個別に判断する。
                defer { self.decisionBackfillProgress?.completed += 1 }

                guard let sourceURL = session.cleanedURL ?? session.transcriptURL,
                    let transcript = try? String(contentsOf: sourceURL, encoding: .utf8),
                    !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else {
                    // 文字起こし自体が無いセッションはスキップ。extractedSessionDirectories には
                    // 入れず、後で文字起こしが揃ったときに再挑戦できる余地を残す。
                    continue
                }

                // 直前のセッションで議題が増えている可能性があるため、毎回読み直して渡す。
                let currentLog = DecisionLogStore.loadOrEmpty(folder: folder)
                let context = DecisionExtractionContext(
                    existingTopics: DecisionLogStore.promptTopicList(currentLog))

                do {
                    guard
                        let json = try await AgentSummarizer.extractDecisions(
                            using: cli, model: model, transcript: transcript,
                            referenceFolder: referenceFolder, decisionExtraction: context),
                        let jsonData = json.data(using: .utf8)
                    else {
                        decisionExtractionLogger.error(
                            "バックフィル: decisions フェンスが見つかりませんでした (\(session.directory.lastPathComponent, privacy: .public))"
                        )
                        self.decisionBackfillProgress?.failedSessions.append(displayName)
                        continue
                    }
                    let delta = try JSONDecoder().decode(DecisionDelta.self, from: jsonData)
                    try DecisionLogStore.merge(
                        delta: delta, folder: folder,
                        sessionDirectoryName: session.directory.lastPathComponent,
                        sessionName: session.name, sessionStartedAt: session.startDate)
                } catch {
                    decisionExtractionLogger.error(
                        "バックフィルに失敗しました (\(session.directory.lastPathComponent, privacy: .public)): \(error.localizedDescription, privacy: .public)"
                    )
                    self.decisionBackfillProgress?.failedSessions.append(displayName)
                }
            }
            // completed == total のまま progress は残す(UI が「完了」を出せるように)。
            // 次の start か cancel で消える。
            self.decisionBackfillTask = nil
            self.refreshSessions()
        }
    }

    /// 実行中のバックフィルを止める。Task をキャンセルするだけで、実行中のプロセスごと止まる
    /// (AgentSummarizer.execute は withTaskCancellationHandler で、動いている Process へ
    /// terminate() を送る作りになっている)。進捗はここで消す(中断状態を次の start まで
    /// UI に持ち越さない)。
    func cancelDecisionBackfill() {
        decisionBackfillTask?.cancel()
        decisionBackfillTask = nil
        decisionBackfillProgress = nil
        decisionBackfillFolder = nil
    }

    // MARK: - 進行中の会議を関連資料と照合する

    /// 質問パネルの実効対象セッションディレクトリ。過去セッション対象ならそのディレクトリ、
    /// ライブ対象なら進行中セッションのディレクトリ(無ければ nil)。グループ対象には
    /// 単一のディレクトリが無いため常に nil を返す
    /// (codeImpactTargetSessionStartDate / codeImpactTargetSessionFolder が使う)。
    private var effectiveCodeImpactSessionDirectory: String? {
        guard codeImpactTargetGroup == nil else { return nil }
        return codeImpactTargetDirectory ?? status.sessionDirectory
    }

    /// 進行中の会議・過去セッション・グループのいずれかを一意に表す鍵。会議切り替わり判定・
    /// 対象切り替え判定(switchCodeImpactTarget・startCodeImpactAnalysis の継続可否)は
    /// 両方ともここを基準にする。グループは "group:" を前置してセッションディレクトリの
    /// パス(常に "/" から始まる絶対パス)と衝突しないようにしている。
    private var effectiveCodeImpactTargetKey: String? {
        if let group = codeImpactTargetGroup { return "group:\(group)" }
        return effectiveCodeImpactSessionDirectory
    }

    /// 質問パネルの対象。状態そのものは codeImpactTargetDirectory / codeImpactTargetGroup の
    /// 2つの optional で持ち、これは切り替えの引数にだけ使う。
    enum CodeImpactTargetKind: Hashable {
        case live
        case session(String)
        case group(String)
    }

    /// 1つの対象が持つ会話の状態。対象を離れるときに預け、戻ったときに書き戻す。
    private struct CodeImpactConversation {
        var turns: [CodeImpactTurn]
        var question: String?
        var sessionID: String?
        var sessionEngine: AgentCLI?
        var sessionTargetKey: String?
        var sentTranscriptLength: Int?
        var sectionOverrides: [String: Bool]
        var activeReferenceFolder: String?
    }

    /// セッションのディレクトリやグループ名が変わったとき、預けた会話と現在の対象の鍵を
    /// 新しい名前へ付け替える。付け替えないと、名前変更や移動のたびに会話が見えなくなり、
    /// 古い鍵の預かりだけが残る。
    private func retargetCodeImpactKeys(_ map: (String) -> String) {
        var rekeyed: [String: CodeImpactConversation] = [:]
        for (key, conversation) in codeImpactConversations {
            var conversation = conversation
            conversation.sessionTargetKey = conversation.sessionTargetKey.map(map)
            rekeyed[map(key)] = conversation
        }
        codeImpactConversations = rekeyed
        codeImpactChatDrafts = Dictionary(
            codeImpactChatDrafts.map { (map($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        codeImpactTargetDirectory = codeImpactTargetDirectory.map(map)
        codeImpactSessionTargetKey = codeImpactSessionTargetKey.map(map)
    }

    /// 質問パネルの対象を切り替える。実効対象(effectiveCodeImpactTargetKey)が実際に変わる
    /// 場合だけ、進行中の調査をキャンセルし、いまの会話を預けて切替先の会話に差し替える。
    /// 実効対象が変わらないなら何もしない(同じセッション/グループのボタンを連打しても、
    /// 進行中の調査や完了済みスレッドが消えないようにするため)。
    ///
    /// 進行中の調査は預ける前に必ず止める。調査の Task は完了時に「いまの」会話へ結果を
    /// 書き込む作りなので、走らせたまま切り替えると A の回答が B の履歴に混ざる。
    private func switchCodeImpactTarget(to newTarget: CodeImpactTargetKind) {
        let previousKey = effectiveCodeImpactTargetKey
        switch newTarget {
        case .live:
            codeImpactTargetDirectory = nil
            codeImpactTargetGroup = nil
        case .session(let path):
            codeImpactTargetDirectory = path
            codeImpactTargetGroup = nil
        case .group(let folder):
            codeImpactTargetDirectory = nil
            codeImpactTargetGroup = folder
        }
        let newKey = effectiveCodeImpactTargetKey
        guard newKey != previousKey else { return }
        cancelCodeImpactAnalysis()
        // 進行中の会議が無いライブ対象は鍵が無く、預け先も取り出し元も無い。
        // 何も話していない対象は預けない(対象を眺めただけの鍵が溜まるのを避ける)。
        if let previousKey, !(codeImpactTurns.isEmpty && (codeImpactQuestion ?? "").isEmpty) {
            codeImpactConversations[previousKey] = CodeImpactConversation(
                turns: codeImpactTurns, question: codeImpactQuestion,
                sessionID: codeImpactSessionID, sessionEngine: codeImpactSessionEngine,
                sessionTargetKey: codeImpactSessionTargetKey,
                sentTranscriptLength: codeImpactSentTranscriptLength,
                sectionOverrides: codeImpactSectionOverrides,
                activeReferenceFolder: codeImpactActiveReferenceFolder)
        }
        if let previousKey, codeImpactTurns.isEmpty, (codeImpactQuestion ?? "").isEmpty {
            codeImpactConversations[previousKey] = nil
        }
        let restored = newKey.flatMap { codeImpactConversations[$0] }
        codeImpactTurns = restored?.turns ?? []
        codeImpactQuestion = restored?.question
        codeImpactSessionID = restored?.sessionID
        codeImpactSessionEngine = restored?.sessionEngine
        codeImpactSessionTargetKey = restored?.sessionTargetKey
        codeImpactSentTranscriptLength = restored?.sentTranscriptLength
        codeImpactSectionOverrides = restored?.sectionOverrides ?? [:]
        codeImpactActiveReferenceFolder = restored?.activeReferenceFolder
        codeImpactPartialText = ""
        codeImpactStreamedModel = nil
        codeImpactActivity = nil
        // 会話が残っていれば続きの表示(completed)で、無ければ入力待ちで始める。
        if let last = codeImpactTurns.last {
            codeImpactAnalysisState = .completed(last.cli)
        } else {
            codeImpactAnalysisState = .idle
        }
    }

    func followCodeImpactTarget(_ target: CodeImpactTargetKind) {
        // 進行中の会議を履歴から選んでも、同じ会話を引き継ぐ。
        if case .session(let path) = target, path == status.sessionDirectory {
            switchCodeImpactTarget(to: .live)
        } else {
            switchCodeImpactTarget(to: target)
        }
        // 調べられるかの確認(セッション一覧の走査と文字起こしの読み込み)はここでしない。
        // 矢印キーで選択を動かすたびに走ると重く、実行で出た失敗表示も消えてしまう。
        // 使えない対象は、質問を送った時点で従来どおり知らせる。
    }

    /// 履歴ウィンドウの AI チャットタブで入力途中の文章。対象の鍵ごとに持つ。
    private var codeImpactChatDrafts: [String: String] = [:]
    /// いまの対象の入力途中の文章。空にすると預かりも消す。
    var codeImpactChatDraft: String {
        get { codeImpactChatDrafts[effectiveCodeImpactTargetKey ?? ""] ?? "" }
        set {
            let key = effectiveCodeImpactTargetKey ?? ""
            codeImpactChatDrafts[key] = newValue.isEmpty ? nil : newValue
        }
    }
    /// AI チャットで選択肢を選んだあと、入力欄へフォーカスを戻す合図(ビュー側が数の変化を見る)。
    var codeImpactInputFocusRequest = 0

    /// 質問の対象が、引数の対象と同じものを指しているか。進行中のセッションは
    /// ライブと過去セッションの二通りで表せるため、どちらもライブとして比べる。
    func isCodeImpactTarget(_ target: CodeImpactTargetKind) -> Bool {
        func normalized(_ kind: CodeImpactTargetKind) -> CodeImpactTargetKind {
            if case .session(let path) = kind, path == status.sessionDirectory { return .live }
            return kind
        }
        let current: CodeImpactTargetKind
        if let group = codeImpactTargetGroup {
            current = .group(group)
        } else if let directory = codeImpactTargetDirectory {
            current = .session(directory)
        } else {
            current = .live
        }
        return normalized(current) == normalized(target)
    }

    /// 入力待ち・失敗表示のとき、対象がいま調べられる状態かを反映する。
    private func refreshCodeImpactIdleState() {
        switch codeImpactAnalysisState {
        case .idle, .failed:
            do {
                _ = try codeImpactContext()
                // 前回の失敗表示が残っていても、いま使える状態なら入力待ちへ戻す。
                codeImpactAnalysisState = .idle
            } catch {
                // ライブ対象で文字起こしが動いているなら、開いた瞬間にまだ発話が無い
                // (transcript が空)だけの状態は失敗にしない。入力待ちのまま開き、
                // 実際に質問した時点でまだ空ならそこで知らせる。過去セッション対象の
                // 「文字起こしが無い」は待っても増えないので、これまでどおり先に知らせる。
                if case AgentSummarizeError.noTranscript = error,
                    codeImpactTargetDirectory == nil, status.transcribing
                {
                    codeImpactAnalysisState = .idle
                } else {
                    codeImpactAnalysisState = .failed(error.localizedDescription)
                }
            }
        case .requiresConsent, .analyzing, .completed:
            break
        }
    }

    /// question を渡すと質問特化のプロンプト、nil ならダイジェスト調査で走らせる。
    func requestCodeImpactAnalysis(question: String? = nil) {
        // nil も含めて上書きする。同意待ち・失敗からの再試行など、以後の続行処理は
        // すべてこの codeImpactQuestion を読むだけにするため、他のどのチェックよりも先に確定させる。
        codeImpactQuestion = question
        if case .analyzing = codeImpactAnalysisState { return }

        let cli = selectedCodeImpactAgent
        do {
            _ = try codeImpactContext()
        } catch {
            failCodeImpactAnalysis(error.localizedDescription, using: cli)
            return
        }
        guard settings.codeImpactConsented else {
            codeImpactAnalysisState = .requiresConsent(cli)
            return
        }
        startCodeImpactAnalysis(using: cli)
    }

    /// 外部 AI へ文字起こしを送る初回確認後、そのまま同じ操作を続行する。
    /// requiresConsent の間も codeImpactQuestion は変わらないため、同意で入力が失われない。
    /// 同意は関連資料との照合に限定した codeImpactConsented を立てる。
    /// 要約側(agentSummaryConsented)には波及させない(片方の同意で
    /// もう片方が外部送信され得るプライバシー越境を防ぐため)。
    func confirmCodeImpactAnalysis(using cli: AgentCLI) {
        settings.codeImpactConsented = true
        startCodeImpactAnalysis(using: cli)
    }

    func cancelCodeImpactAnalysis() {
        // キャンセル前の状態から使用中の CLI を取り出しておく(過去ターンがある場合、
        // .idle に落とすとパネルがターン履歴ごと初期表示に戻ってしまうため、
        // 履歴があるときは .completed へ戻して会話の続きとして表示し続ける)。
        let cli: AgentCLI? = {
            if case .analyzing(let cli) = codeImpactAnalysisState { return cli }
            if case .completed(let cli) = codeImpactAnalysisState { return cli }
            return nil
        }()
        codeImpactTask?.cancel()
        codeImpactTask = nil
        codeImpactRequestID = nil
        codeImpactPartialText = ""
        codeImpactStreamedModel = nil
        codeImpactActivity = nil
        // 対象切り替え(switchCodeImpactTarget)経由でも呼ばれるため、失敗表示も一緒に片づける。
        codeImpactTurnError = nil
        if let cli, !codeImpactTurns.isEmpty {
            codeImpactAnalysisState = .completed(cli)
        } else {
            codeImpactAnalysisState = .idle
        }
    }

    /// 進行中のターンが失敗したときの遷移。会話履歴が無ければ従来どおり全画面の失敗表示、
    /// 履歴があれば会話表示(completed)を保ったまま codeImpactTurnError で会話内に知らせる
    /// (キャンセル時と同じく、完了済みの履歴を画面から消さないため)。
    private func failCodeImpactAnalysis(_ message: String, using cli: AgentCLI) {
        if codeImpactTurns.isEmpty {
            codeImpactAnalysisState = .failed(message)
        } else {
            codeImpactTurnError = message
            codeImpactAnalysisState = .completed(cli)
        }
    }

    /// 進行中の会議のここまでを、決まったこと・まだ決まっていないことに分けて AI に抜き出させる。
    /// ボタンを押したときだけ呼ぶ(定期実行しない)。押し直すと作り直す。
    func requestMeetingBrief() {
        guard status.active else { return }
        if case .running = meetingBriefState { return }
        let cli = selectedCodeImpactAgent
        guard settings.codeImpactConsented else {
            meetingBriefState = .needsConsent(cli)
            return
        }
        startMeetingBrief(using: cli)
    }

    func confirmMeetingBrief(using cli: AgentCLI) {
        guard status.active, case .needsConsent(cli) = meetingBriefState else { return }
        settings.codeImpactConsented = true
        startMeetingBrief(using: cli)
    }

    /// 実行中の抜き出しを止める。できあがった結果は残す(パネルを閉じて開き直しても見られるように)。
    /// 対象が変わったときだけ discardResult: true で結果ごと捨てる(前の会議の結果を見せないため)。
    func cancelMeetingBrief(discardResult: Bool = false) {
        meetingBriefTask?.cancel()
        meetingBriefTask = nil
        meetingBriefRequestID = nil
        if discardResult {
            meetingBriefState = .idle
        } else if case .running = meetingBriefState {
            meetingBriefState = meetingBriefPrevious ?? .idle
        }
        meetingBriefPrevious = nil
    }

    private func startMeetingBrief(using cli: AgentCLI) {
        let transcript: String
        do {
            // チャットで別の会議を調査していても、まとめの対象は録音中の会議に限る。
            guard status.active, status.transcribing, let directory = status.sessionDirectory else {
                throw CodeImpactContextError.inactive
            }
            transcript = try sessionTranscript(directory: directory).text
        } catch {
            meetingBriefState = .failed(error.localizedDescription)
            return
        }
        let input = MeetingBriefPrompt.trimmedTranscript(
            transcript, maxCharacters: AgentCodeImpactAnalyzer.maximumTranscriptCharacters)
        let modelName = settings.codeImpactAgentModel(for: cli)
        meetingBriefTask?.cancel()
        let requestID = UUID()
        meetingBriefRequestID = requestID
        let keepPrevious = meetingBriefMatchesLiveSession
        meetingBriefSessionDirectory = status.sessionDirectory
        if keepPrevious, case .done = meetingBriefState { meetingBriefPrevious = meetingBriefState }
        meetingBriefState = .running(cli)
        let wasTrimmed = input.count < transcript.count
        let trim = wasTrimmed
            ? MeetingBriefTrim(minutes: MeetingBriefPrompt.coveredMinutes(of: input)) : nil
        meetingBriefTask = Task { [weak self] in
            let outcome: MeetingBriefState
            do {
                let raw = try await AgentSummarizer.execute(
                    using: cli, input: input, referenceFolder: nil,
                    prompt: MeetingBriefPrompt.build(), outputPrefix: "brief",
                    model: modelName, extraction: AgentSummarizer.extractCodeImpactMarkdown)
                if let brief = MeetingBriefParser.parse(raw) {
                    outcome = .done(brief, trimmed: trim)
                } else {
                    outcome = .failed("AI の返答を読み取れませんでした。もう一度お試しください")
                }
            } catch {
                outcome = .failed(error.localizedDescription)
            }
            // キャンセル後や、押し直しで別の要求に替わった後の結果は捨てる。
            guard let self, !Task.isCancelled, self.meetingBriefRequestID == requestID else { return }
            self.meetingBriefState = outcome
            self.meetingBriefPrevious = nil
            self.meetingBriefTask = nil
            self.meetingBriefRequestID = nil
        }
    }

    /// 資料フォルダ未紐付けのまま調べた結果(完了表示の下の導線、または過去の失敗表示)から、
    /// その場で資料フォルダを選んで照合をやり直す。セッションがグループ所属ならそのグループへ
    /// 紐付け、未分類なら新規グループを作らずこの会議(または過去セッション)だけの一時紐付け
    /// (codeImpactReferenceFolderOverride)にする(録音中のセッションはディレクトリを
    /// 移動できないため。過去セッションも、この画面から動かす必要はないので同じ扱いにする)。
    /// question は codeImpactQuestion を読む。
    func linkReferenceFolderForCodeImpact() {
        // グループ対象はセッションを経由せず、グループ名そのものが紐付け先。
        if let group = codeImpactTargetGroup {
            Task { [weak self] in
                guard let self else { return }
                await ReferenceFolderPicker.pick(forGroup: group, from: nil)
                // キャンセル等で紐付かなかった場合は failed 表示のまま何もしない。
                guard self.settings.referenceFolders[group] != nil else { return }
                self.resumeAfterCodeImpactReferenceFolderLink()
            }
            return
        }
        let sessionDirectory: String?
        if let targetDirectory = codeImpactTargetDirectory {
            sessionDirectory = targetDirectory
        } else {
            // ライブ対象は文字起こし中でなければ調査自体ができないため、従来どおり要求する。
            sessionDirectory = (status.active && status.transcribing) ? status.sessionDirectory : nil
        }
        guard let sessionDirectory,
            let session = SessionStore.list().first(where: { $0.directory.path == sessionDirectory })
        else {
            // ここに来るはずのボタンは調査が使える対象でしか出ないが、念のため
            // 崩れていた場合は通常の調査要求に任せて、そちらのエラー表示に委ねる。
            requestCodeImpactAnalysis(question: codeImpactQuestion)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            if let folder = session.folder {
                await ReferenceFolderPicker.pick(forGroup: folder, from: nil)
                // キャンセル等で紐付かなかった場合は failed 表示のまま何もしない。
                guard self.settings.referenceFolders[folder] != nil else { return }
            } else {
                guard let newFolder = await ReferenceFolderPicker.pickForNewGroup(from: nil),
                    let path = self.settings.referenceFolders[newFolder]
                else { return }
                // セッションはグループへ移さず(進行中は不可)、この会議だけ覚える。
                // 既定グループ(plannedFolder)も変更しない。
                self.codeImpactReferenceFolderOverride = (sessionDirectory, path)
            }
            self.resumeAfterCodeImpactReferenceFolderLink()
        }
    }

    /// linkReferenceFolderForCodeImpact の3経路(グループ紐付け・既存グループへの紐付け・
    /// 新規グループ作成)が共有する、紐付け成功後の再開処理。質問を入力していた場合だけ
    /// その質問で自動再開し、未入力なら外部送信(調査)を勝手に始めず入力待ちへ戻す。
    private func resumeAfterCodeImpactReferenceFolderLink() {
        let trimmedQuestion = codeImpactQuestion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedQuestion.isEmpty {
            codeImpactAnalysisState = .idle
        } else {
            requestCodeImpactAnalysis(question: trimmedQuestion)
        }
    }

    // 質問パネルのキーヒント行が、送信前(まだ turn も session も無い状態)でも
    // 「これから使うエンジン」を表示するために参照する。private のままだと
    // CodeImpactOverlay.swift から見えないため internal にしている。
    var selectedCodeImpactAgent: AgentCLI {
        let preferred = settings.codeImpactAgent
        let available = AgentCLIDetector.shared.availableCLIs
        guard !available.isEmpty, !available.contains(preferred) else { return preferred }
        return available[0]
    }

    /// 質問パネルのエンジン切替メニューから呼ぶ。設定を書き換えるだけで分析は再実行しない
    /// (次に送る質問から新しいエンジン・モデルが使われる)。modelValue が nil なら
    /// 「既定」選択(codeImpactAgentModels からそのエンジンのエントリを外す)。
    /// codeImpactStreamedModel は直前の応答で届いた「前のエンジンのモデル名」なので、
    /// ここで捨てないと切替直後もフッターに旧エンジンのモデル名が残ってしまう。
    func selectCodeImpactAgent(_ cli: AgentCLI, modelValue: String?) {
        // 調査中は受け付けない。走っている回答は始めたときのエンジンが最後まで書くので、
        // ここで設定だけ変わると表示と実際に答えているエンジンが食い違う。メニュー側でも
        // 押せなくしてあるが、抑止の主体はこちら(requestCodeImpactAnalysis の二重実行
        // 防止と同じ作法)。
        if case .analyzing = codeImpactAnalysisState { return }
        settings.codeImpactAgent = cli
        if let modelValue {
            settings.codeImpactAgentModels[cli] = modelValue
        } else {
            settings.codeImpactAgentModels.removeValue(forKey: cli)
        }
        codeImpactStreamedModel = nil
    }

    /// これまでのやり取りを踏まえた追加質問を投げる。completed 状態からのみ可能で、
    /// 質問文字列が空(またはトリムで空になる)なら誤送信として無視する。
    /// 初回の consent は完了済みなので再確認しない。
    func requestFollowUpCodeImpact(question: String) {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard case .completed(let cli) = codeImpactAnalysisState else { return }
        guard !codeImpactTurns.isEmpty else { return }
        codeImpactQuestion = trimmed
        startCodeImpactAnalysis(using: cli)
    }

    /// question は引数に取らず、常に codeImpactQuestion(呼び出し側が事前に設定済み)を読む。
    private func startCodeImpactAnalysis(using cli: AgentCLI) {
        let context: (
            transcript: String, referenceFolder: String?, decisionContext: String?,
            groupMeetings: [String: PromiseMeeting]
        )
        do {
            context = try codeImpactContext(question: codeImpactQuestion)
        } catch {
            failCodeImpactAnalysis(error.localizedDescription, using: cli)
            return
        }
        codeImpactActiveReferenceFolder = context.referenceFolder
        codeImpactInFlightGroupMeetings = context.groupMeetings

        // 対象(会議、過去セッション、またはグループ)が変わっていたら、前の対象の claude/codex
        // セッションを引き継がない。同じ対象のあいだは維持し、--resume / exec resume で会話を続ける。
        if effectiveCodeImpactTargetKey != codeImpactSessionTargetKey {
            codeImpactSessionID = nil
            codeImpactSessionEngine = nil
            codeImpactSessionTargetKey = effectiveCodeImpactTargetKey
            codeImpactSentTranscriptLength = nil
            // 対象が変われば Q&A 履歴も前の対象のものなので持ち越さない。
            codeImpactTurns = []
        } else if let sessionEngine = codeImpactSessionEngine, sessionEngine != cli {
            // 対象は同じだが、保存済みセッション ID は別エンジンで作られたもの。
            // 質問パネルはターンの途中でエンジンを切り替えられるため、ここで引き継ぐと
            // 片方のエンジンのセッション ID をもう片方の --resume / exec resume に渡してしまう。
            // Q&A 履歴(codeImpactTurns)はエンジンをまたいで会話の記録として残してよいので消さない。
            codeImpactSessionID = nil
            codeImpactSentTranscriptLength = nil
        }

        // 継続が使えるかどうかはこの時点では確定しない(セッション期限切れで実行中に新規会話へ
        // 落ちることがある)ため、やり取りは常に組み立てて渡し、使うかどうかはプロンプト側に
        // 任せる。対象切替でやり取りを捨てた直後は空になるので、ここより前では組み立てない。
        let priorConversation = AgentCodeImpactAnalyzer.priorConversation(
            from: codeImpactTurns.map { (question: $0.question, answer: $0.result) })

        // ここでは settings.codeImpactAgent へは書かない。
        // selectedCodeImpactAgent は「保存された希望が使えない時に available[0] へ
        // フォールバックする」経路のため、この時の cli を保存し戻すと、フォールバック値が
        // ユーザーの選択として固定化されてしまう(希望の CLI が復帰しても Codex のまま等)。
        let model = settings.codeImpactAgentModel(for: cli)
        let question = codeImpactQuestion
        let scope: AgentCodeImpactAnalyzer.TargetScope =
            codeImpactTargetGroup != nil
            ? .group : (codeImpactTargetDirectory != nil ? .pastSession : .live)
        // ```deadlines フェンス(AgentCodeImpactAnalyzer.deadlinesParagraph)が「来週金曜」の
        // ような相対表現を絶対日付へ直せるよう、対象セッションの開始日を渡す。文字起こし
        // 自体には絶対日付が出てこないため、材料(標準入力)ではなくプロンプト側の
        // meetingDate として渡す(buildPrompt のコメント参照)。グループ対象は単一の会議日を
        // 持たないため、codeImpactTargetSessionStartDate 自体が nil を返す。
        let meetingDate = codeImpactTargetSessionStartDate.map(Self.groupSessionDateFormatter.string(from:))
        // グループ対象は groupCodeImpactContext 側で既に予算管理済みの材料を渡しているため、
        // ストリーム側の recentTranscript(行単位・末尾優先の切り詰め)を確実に発動させない
        // よう、実際に組み立てた材料の長さ以上を limit として渡す(固定値だけを渡すと、
        // 万一 groupCodeImpactContext 側の予算計算に将来ズレが生じたときに、行単位の
        // 末尾優先トリムが「新しい順」の材料の先頭=最新会議を誤って削ってしまう)。
        // 単一セッション対象でも、約束・宿題の質問で前の会議を足した材料(codeImpactContext)は
        // グループ材料と同じ組み立てなので、同じ扱いにする(行単位の切り詰め・差分送信をしない)。
        let includesPriorMeetings = scope != .group && !context.groupMeetings.isEmpty
        let isGroupShapedMaterial = scope == .group || includesPriorMeetings
        let transcriptCharacterLimit =
            isGroupShapedMaterial
            ? max(context.transcript.count, AgentCodeImpactAnalyzer.maximumGroupTranscriptCharacters)
            : AgentCodeImpactAnalyzer.maximumTranscriptCharacters
        codeImpactAnalysisState = .analyzing(cli)
        codeImpactPartialText = ""
        codeImpactStreamedModel = nil
        // 前回の失敗表示が残っていても、新しい調査を始めた時点で消す。
        codeImpactTurnError = nil
        codeImpactActivity = nil
        codeImpactSectionOverrides = [:]
        codeImpactTask?.cancel()
        let requestID = UUID()
        codeImpactRequestID = requestID
        codeImpactTask = Task { [weak self] in
            do {
                // claude・codex とも、ストリーミング + セッション継続(--resume / exec resume)の
                // 経路を使う。cli ごとの実行そのものの差は AgentCodeImpactStream /
                // AgentCodexImpactStream 側に閉じ込めてあり、ここでは選ぶだけにする。
                let resumeSessionID = self?.codeImpactSessionID
                let sentTranscriptLength = self?.codeImpactSentTranscriptLength
                // 差分が使えるのは、継続中(resumeSessionID あり)かつ送信済み位置が
                // 分かっていて、かつ今回読んだ transcript がその位置より短くなっていない
                // (ファイルの巻き戻り等の異常が無い)場合だけ。それ以外は nil を渡し、
                // ストリーミング側で全量渡し直しにフォールバックさせる。
                // グループ対象は毎回セッション構成が変わり得る(要約の再生成・セッションの
                // 増減)ため、差分計算はせず常に全量を渡し直す(材料自体は
                // groupCodeImpactContext が既に予算内に収めている)。
                let incrementalTranscript: String? = {
                    guard !isGroupShapedMaterial, resumeSessionID != nil, let sentTranscriptLength,
                        context.transcript.count >= sentTranscriptLength
                    else { return nil }
                    return AgentCodeImpactAnalyzer.incrementalTranscript(
                        from: context.transcript, sentLength: sentTranscriptLength)
                }()
                let onStreamEvent: @Sendable (CodeImpactStreamEvent) -> Void = { event in
                    // readabilityHandler の背景キューから呼ばれるため、self を直接は
                    // 使わず(@Sendable クロージャに MainActor 型を捕まえないため)、
                    // MainActor 上で shared 経由で状態を更新する。
                    Task { @MainActor in
                        let model = AppModel.shared
                        guard model.codeImpactRequestID == requestID else { return }
                        switch event {
                        case .sessionID(let id):
                            model.codeImpactSessionID = id
                            model.codeImpactSessionEngine = cli
                        case .textDelta(let text):
                            model.codeImpactPartialText += text
                        case .activity(let text):
                            model.codeImpactActivity = text
                        case .model(let name):
                            model.codeImpactStreamedModel = name
                        case .reset:
                            model.codeImpactPartialText = ""
                            model.codeImpactStreamedModel = nil
                            model.codeImpactActivity = nil
                        }
                    }
                }
                let stream: (result: String, sessionID: String?)
                switch cli {
                case .claude:
                    stream = try await AgentCodeImpactStream.run(
                        model: model,
                        transcript: context.transcript,
                        incrementalTranscript: incrementalTranscript,
                        referenceFolder: context.referenceFolder,
                        question: question,
                        priorConversation: priorConversation,
                        decisionContext: context.decisionContext,
                        meetingDate: meetingDate,
                        includesPriorMeetings: includesPriorMeetings,
                        resumeSessionID: resumeSessionID,
                        transcriptCharacterLimit: transcriptCharacterLimit,
                        scope: scope,
                        onEvent: onStreamEvent)
                case .codex:
                    stream = try await AgentCodexImpactStream.run(
                        model: model,
                        transcript: context.transcript,
                        incrementalTranscript: incrementalTranscript,
                        referenceFolder: context.referenceFolder,
                        question: question,
                        priorConversation: priorConversation,
                        decisionContext: context.decisionContext,
                        meetingDate: meetingDate,
                        includesPriorMeetings: includesPriorMeetings,
                        resumeSessionID: resumeSessionID,
                        transcriptCharacterLimit: transcriptCharacterLimit,
                        scope: scope,
                        onEvent: onStreamEvent)
                }
                // 取り消し・対象切り替えで別の要求に替わった後は、この結果で何も書き換えない。
                // 以下の会話の記録は、切替先の対象の状態に当たるため。
                guard !Task.isCancelled, self?.codeImpactRequestID == requestID else { return }
                let result = stream.result
                if let sessionID = stream.sessionID {
                    self?.codeImpactSessionID = sessionID
                    self?.codeImpactSessionEngine = cli
                    // 継続が生きたまま成功したときだけ、今回読んだ transcript の文字数を
                    // 「送信済み位置」として前進させる。次回の追加質問はこの続きだけを送る。
                    // 前の会議を足した材料の長さは、次の(足さない)質問の差分位置として使えない。
                    self?.codeImpactSentTranscriptLength =
                        includesPriorMeetings ? nil : context.transcript.count
                } else {
                    // 継続が切れて非ストリーミングへ落ちた(次回は新規会話になる)ので、
                    // 送信済み位置は意味を持たない。
                    self?.codeImpactSentTranscriptLength = nil
                }
                // 失敗・キャンセルでは積まない。ここに来た時点で成功が確定している。
                self?.codeImpactTurns.append(
                    CodeImpactTurn(
                        question: question, result: result, cli: cli,
                        groupMeetings: context.groupMeetings))
                self?.codeImpactAnalysisState = .completed(cli)
            } catch {
                guard !Task.isCancelled, let self, self.codeImpactRequestID == requestID else { return }
                self.failCodeImpactAnalysis(error.localizedDescription, using: cli)
            }
            if self?.codeImpactRequestID == requestID {
                self?.codeImpactTask = nil
                self?.codeImpactRequestID = nil
            }
        }
    }

    private func sessionTranscript(directory: String) throws -> (session: SessionInfo, text: String) {
        guard let session = SessionStore.list().first(where: { $0.directory.path == directory }) else {
            throw CodeImpactContextError.sessionNotFound
        }
        guard let url = session.transcriptURL, let text = try? String(contentsOf: url, encoding: .utf8),
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw AgentSummarizeError.noTranscript }
        return (session, text)
    }

    /// question は、単一セッション対象のとき約束・宿題の質問かを見て材料を広げるかの判定にだけ使う
    /// (対象の存在確認だけをする呼び出しは nil でよい)。広げた場合は groupMeetings が空でなくなる。
    private func codeImpactContext(question: String? = nil) throws -> (
        transcript: String, referenceFolder: String?, decisionContext: String?,
        groupMeetings: [String: PromiseMeeting]
    ) {
        if let group = codeImpactTargetGroup {
            return try groupCodeImpactContext(folder: group)
        }
        let sessionDirectory: String
        if let targetDirectory = codeImpactTargetDirectory {
            // 過去対象は文字起こし中かどうかを問わない。セッションが引ければ調べられる。
            sessionDirectory = targetDirectory
        } else {
            guard status.active, status.transcribing, let liveDirectory = status.sessionDirectory else {
                throw CodeImpactContextError.inactive
            }
            sessionDirectory = liveDirectory
        }
        let (session, transcript) = try sessionTranscript(directory: sessionDirectory)
        let referenceFolder = resolveCodeImpactReferenceFolder(
            session: session, sessionDirectory: sessionDirectory)
        // グループに入っている会議への約束・宿題の質問だけ、同じグループの前の会議を材料に足す。
        // 識別子表は足した材料と同じ集合(対象 + 前の会議)から作る。後の会議は含めない:
        // 質問の対象は会議の時点の宿題で、後の会議を入れると回答が対象から離れる。
        if let folder = session.folder, !folder.isEmpty, PromiseQuestion.asksAboutPromises(question) {
            let earlier = SessionStore.list()
                .filter { $0.folder == folder && $0.startDate < session.startDate }
            // 前の会議が無ければ足す材料が無く、識別子と promises の案内だけが増える。
            let ordered = ([session] + earlier).sorted { $0.startDate > $1.startDate }
            let material = earlier.isEmpty ? "" : Self.groupQuestionMaterial(from: ordered)
            if !material.isEmpty {
                return (
                    material, referenceFolder, codeImpactDecisionContext(for: session),
                    Self.groupMeetingTable(for: ordered, folder: folder))
            }
        }
        return (transcript, referenceFolder, codeImpactDecisionContext(for: session), [:])
    }

    /// グループ対象の質問パネルが使う材料。所属セッションを新しい順に並べ、それぞれの
    /// summary.md 全文(無ければ文字起こし末尾の抜粋)を groupQuestionMaterial で連ねる。
    /// 資料フォルダはセッション個別の codeImpactReferenceFolderOverride の対象外
    /// (グループには settings.referenceFolders[folder] という一次紐付けが既にあるため)。
    private func groupCodeImpactContext(folder: String) throws -> (
        transcript: String, referenceFolder: String?, decisionContext: String?,
        groupMeetings: [String: PromiseMeeting]
    ) {
        let groupSessions = sessions
            .filter { $0.folder == folder }
            .sorted { $0.startDate > $1.startDate }

        let material = Self.groupQuestionMaterial(from: groupSessions)
        guard !material.isEmpty else { throw CodeImpactContextError.groupHasNoMaterial }

        let referenceFolder = settings.referenceFolders[folder].flatMap { path in
            FileManager.default.fileExists(atPath: path) ? path : nil
        }
        return (
            material, referenceFolder, codeImpactDecisionContext(forFolder: folder),
            Self.groupMeetingTable(for: groupSessions, folder: folder))
    }

    /// グループ材料 1 ブロックの種別。予算が尽きるたびに 1 段階ずつ格下げし、一度落ちたら
    /// 戻さない(transcript → summary → omit)。
    private enum GroupMaterialTier {
        case transcript
        case summary
        case omit
    }

    /// グループ質問の材料本体。所属セッションを新しい順に「## セッション名 (開始日)」+ 本文で
    /// 連ね、合計を AgentCodeImpactAnalyzer.maximumGroupTranscriptCharacters までに収める。
    ///
    /// 本文は文字起こしを優先する(要約は自動生成の二次資料で、誤変換や解釈の誤りを持ち込み
    /// うるため)。新しい順に、予算が許す限り各セッションへ文字起こしブロック
    /// (transcriptBlockBody)を割り当て、収まらなくなったセッション以降は要約ブロック
    /// (summaryBlockBody)に落とす。要約ブロックも収まらなくなったセッション以降は丸ごと
    /// 省略し、末尾に省略ノートとして一覧を添える。文字起こし・要約とも元から無いセッション
    /// (録音のみ等)は、容量の都合による省略ではないためノートに載せず、単に読み飛ばす
    /// (ただし省略ティアに落ちた後は、以降の全セッションを一律でノートへ回す。落ちた時点で
    /// 採否は変わらないため、個別の材料の有無を判定し直す意味が無い)。
    ///
    /// 省略ノート用の文字数はあらかじめ予算から差し引いておく(採用ブロックを積んだ後に
    /// ノート分を見て古いものを巻き戻す方式より単純なため)。1 件も採用できなかった場合は
    /// groupQuestionMaterialFallback に委ねる(予算超過が主因で材料が丸ごと消えるのを防ぐ)。
    private static func groupQuestionMaterial(from sessionsNewestFirst: [SessionInfo]) -> String {
        var remainingBudget = max(
            AgentCodeImpactAnalyzer.maximumGroupTranscriptCharacters - groupMaterialNoteReserve, 0)

        var tier: GroupMaterialTier = .transcript
        var includedBlocks: [String] = []
        var omitted: [(name: String, date: String)] = []
        let meetingIDs = groupMeetingIdentifiers(for: sessionsNewestFirst)

        for session in sessionsNewestFirst {
            let (name, date) = groupSessionLabel(for: session)
            let marker = meetingIDs[session.id].map { "[\($0)] " } ?? ""

            func tryInclude(_ body: String) -> Bool {
                let block = "## \(marker)\(name) (\(date))\n\(body)"
                let cost = includedBlocks.isEmpty ? block.count : block.count + 2
                guard cost <= remainingBudget else { return false }
                includedBlocks.append(block)
                remainingBudget -= cost
                return true
            }

            var didNotFit = false

            if tier == .transcript, let body = transcriptBlockBody(for: session) {
                if tryInclude(body) { continue }
                // 文字起こしブロックが予算に収まらない。このセッション以降は要約ブロックへ落とす。
                tier = .summary
                didNotFit = true
            }

            if tier != .omit, let body = summaryBlockBody(for: session) {
                if tryInclude(body) { continue }
                // 要約ブロックも収まらない。このセッション以降は丸ごと省略する。
                tier = .omit
                didNotFit = true
            }

            if didNotFit || tier == .omit {
                omitted.append((name, date))
            }
        }

        guard !includedBlocks.isEmpty else {
            return groupQuestionMaterialFallback(sessionsNewestFirst)
        }
        return includedBlocks.joined(separator: "\n\n") + noteText(for: omitted)
    }

    /// groupQuestionMaterial の 3 段ループが 1 件も採用できなかった場合のフォールバック。
    /// 予算超過が主因で材料が丸ごと消えるのを避けるため、新しい順で最初に材料(文字起こし
    /// 優先、無ければ要約)を持つセッションを 1 件選び、頭から切り詰めて採用する
    /// (最新の会議についてだけは何かしら答えられたほうがよいため)。残りのセッションは
    /// 全て省略ノートへ回す。材料を持つセッションが 1 件も無ければ空文字列。
    private static func groupQuestionMaterialFallback(_ sessionsNewestFirst: [SessionInfo]) -> String {
        // 各セッションの材料はここで 1 回だけ読む。採用候補の選定と省略ノートの一覧が同じ
        // 有無判定を使うため、別々に判定し直すとファイル読み込みが二重になる。
        let materials = sessionsNewestFirst.map { session in
            (session: session, body: transcriptBlockBody(for: session) ?? summaryBlockBody(for: session))
        }
        guard let chosenIndex = materials.firstIndex(where: { $0.body != nil }),
            let chosenBody = materials[chosenIndex].body
        else { return "" }

        let (name, date) = groupSessionLabel(for: materials[chosenIndex].session)
        let marker = groupMeetingIdentifiers(for: sessionsNewestFirst)[materials[chosenIndex].session.id]
            .map { "[\($0)] " } ?? ""
        // 省略ノートは容量の都合で弾いたものだけを載せる。材料が元から無いセッション
        // (録音のみ等)を含めない条件は 3 段ループ本体と同じ。
        let omitted = materials.enumerated().compactMap { offset, item -> (name: String, date: String)? in
            guard offset != chosenIndex, item.body != nil else { return nil }
            return groupSessionLabel(for: item.session)
        }

        let note = noteText(for: omitted)
        let headerLine = "## \(marker)\(name) (\(date)) (長いため冒頭のみ)"
        let limit = AgentCodeImpactAnalyzer.maximumGroupTranscriptCharacters
        let budgetForBody = max(limit - note.count - headerLine.count - 1, 0)
        return "\(headerLine)\n\(chosenBody.prefix(budgetForBody))" + note
    }

    /// グループ材料の見出しに付ける会議の識別子(セッション ID → "M3")。```promises フェンスの
    /// 識別子を会議へ引き戻す側(groupMeetingTable)と同じ振り方を使う。
    private static func groupMeetingIdentifiers(for sessions: [SessionInfo]) -> [String: String] {
        PromiseMeetingID.assign(sessions.map { ($0.id, $0.startDate) })
    }

    /// グループ材料の見出し(「## [M3] 名前 (日付)」)と省略ノートに使う、セッションの表示名と開始日。
    private static func groupSessionLabel(for session: SessionInfo) -> (name: String, date: String) {
        let name = session.name.isEmpty ? SessionRow.untitledPlaceholder : session.name
        return (name, groupSessionDateFormatter.string(from: session.startDate))
    }

    /// 省略ノート用にあらかじめ確保しておく予算。groupQuestionMaterial が採用ブロックの
    /// 予算から差し引く分。名前の列挙の上限に、定型文(「これより古い N 件(...)は容量の
    /// 都合で省略しました。」の枠と「他 N 件」の丸め文言)の分として 100 字を足して確保する
    /// (列挙の上限から導出しておき、上限を変えたときにここが黙って溢れないようにする)。
    private static let groupMaterialNoteReserve = groupMaterialNoteListCharacterLimit + 100

    /// noteText(for:) が名前の列挙に使ってよい文字数の上限。省略件数が多いとここで打ち切り、
    /// 「、他 N 件」に丸める(打ち切らないと省略件数に比例してノートが伸び、
    /// groupMaterialNoteReserve の確保分を突き破るため)。
    private static let groupMaterialNoteListCharacterLimit = 400

    /// 省略ノートの本文(先頭の区切り "\n\n" を含む)。omitted が空なら空文字列。名前の列挙は
    /// groupMaterialNoteListCharacterLimit で打ち切り、収まりきらない分は「他 N 件」に丸める
    /// (省略件数が多いとノート自体が groupMaterialNoteReserve を超え、全体予算を突き破るため)。
    private static func noteText(for omitted: [(name: String, date: String)]) -> String {
        guard !omitted.isEmpty else { return "" }

        var shownEntries: [String] = []
        var shownLength = 0
        for item in omitted {
            let entry = "\(item.name) (\(item.date))"
            let cost = shownEntries.isEmpty ? entry.count : entry.count + 1  // "、" 区切り分
            guard shownLength + cost <= groupMaterialNoteListCharacterLimit else { break }
            shownEntries.append(entry)
            shownLength += cost
        }
        let remainder = omitted.count - shownEntries.count
        if remainder > 0 {
            shownEntries.append("他 \(remainder) 件")
        }

        let list = shownEntries.joined(separator: "、")
        return "\n\nこれより古い \(omitted.count) 件(\(list))は容量の都合で省略しました。"
    }

    /// 文字起こしブロックの本文(先頭に種別の印を付ける)。recentTranscript で
    /// maximumTranscriptCharacters(24,000 字)に行単位で切る。文字起こしが読めない・空なら
    /// このセッションは文字起こしブロックにできない(nil)。
    private static func transcriptBlockBody(for session: SessionInfo) -> String? {
        guard let transcriptURL = session.transcriptURL,
            let transcript = try? String(contentsOf: transcriptURL, encoding: .utf8),
            !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        let clipped = AgentCodeImpactAnalyzer.recentTranscript(
            from: transcript, limit: AgentCodeImpactAnalyzer.maximumTranscriptCharacters)
        return "(文字起こし。長い会議は末尾の部分のみ)\n" + clipped
    }

    /// 要約ブロックの本文(先頭に種別の印を付ける)。summary.md があればその全文、無ければ
    /// 文字起こし末尾 2,000 字の抜粋。どちらも無ければこのセッションは材料に含めない(nil)。
    private static func summaryBlockBody(for session: SessionInfo) -> String? {
        if let summaryURL = session.summaryURL,
            let summary = try? String(contentsOf: summaryURL, encoding: .utf8),
            !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return "(自動生成の要約。二次資料)\n" + summary
        }
        if let transcriptURL = session.transcriptURL,
            let transcript = try? String(contentsOf: transcriptURL, encoding: .utf8),
            !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return "(要約が無いため文字起こし末尾の抜粋)\n" + transcript.suffix(2_000)
        }
        return nil
    }

    /// グループ質問材料の見出し用の日付書式(yyyy-MM-dd)。AI へ渡す材料の見出し用であり、
    /// UI 表示用の HCDate(DesignTokens.swift)とは目的が違うため分けている。
    private static let groupSessionDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    /// 資料フォルダの解決。優先順は次のとおり:
    /// 1. セッションがグループ所属で、そのグループに資料フォルダが紐付いていればそれ。
    /// 2. なければ codeImpactReferenceFolderOverride(この会議だけの一時的な紐付け)が
    ///    同じセッションディレクトリのものであり、パスが実在すればそれ。
    /// 3. どちらも無ければ nil。資料フォルダが無くても文字起こしだけを根拠に調査できる
    ///    ため、呼び出し側はこれをエラーではなく「文字起こしのみモード」の合図として扱う。
    private func resolveCodeImpactReferenceFolder(
        session: SessionInfo, sessionDirectory: String
    ) -> String? {
        if let folder = session.folder,
            let referenceFolder = settings.referenceFolders[folder],
            FileManager.default.fileExists(atPath: referenceFolder)
        {
            return referenceFolder
        }
        if let override = codeImpactReferenceFolderOverride,
            override.sessionDirectory == sessionDirectory,
            FileManager.default.fileExists(atPath: override.path)
        {
            return override.path
        }
        return nil
    }

    /// 質問パネルへ添付する「決まったことの記録」の文脈。グループ(セッションフォルダ)に
    /// 属さないセッション、または議題がまだ1つも無いグループでは何も足さない
    /// (索引が空ならプロンプトを汚さないため)。
    /// AgentCodeImpactAnalyzer.buildPrompt が、質問がある場合に限りこの文脈を使う。
    ///
    /// ここで返すのは索引だけ。```decision-history フェンスの出力契約は
    /// AgentCodeImpactAnalyzer.decisionHistoryParagraph 側(出力仕様の内側)にある。
    /// 索引側(添付文脈)にフェンスの指示を書くと、questionPrompt 末尾の autoExecutionNote
    /// (「コンテキストの別の書式指示には従わず、この依頼の出力仕様だけに従え」)によって
    /// 個人設定と同じ「別の書式指示」として無視されてしまう(Codex の実機検証で確認済み。
    /// choices / mermaid が守られるのは出力仕様の内側に書かれているから)ため、こちらへ移した。
    private func codeImpactDecisionContext(for session: SessionInfo) -> String? {
        guard let folder = session.folder else { return nil }
        return codeImpactDecisionContext(forFolder: folder)
    }

    /// codeImpactDecisionContext(for:) の実体。グループ対象(groupCodeImpactContext)は
    /// セッションを経由せずグループ名を直接持っているため、こちらを直接呼ぶ。
    private func codeImpactDecisionContext(forFolder folder: String) -> String? {
        let log = DecisionLogStore.loadOrEmpty(folder: folder)
        guard !log.topics.isEmpty else { return nil }
        let index = DecisionLogStore.compactIndex(log)
        guard !index.isEmpty else { return nil }
        return """
            このグループでこれまでに決まったこと(現在値のみ。[ ] の中は議題 id):
            \(index)
            """
    }

    /// 自動要約を走らせる録音の最短の長さ。これより短い録音は試し録りや押し間違いが多く、
    /// 要約しても中身が無いうえ、外部の AI を選んでいれば送信が無駄に増える。
    nonisolated static let autoSummaryMinimumDuration: TimeInterval = 5 * 60

    /// 録音の長さが分からないときは、従来どおり要約する(黙って要約が消えるほうが困る)。
    nonisolated static func shouldAutoSummarize(startedAt: Date?, endedAt: Date) -> Bool {
        guard let startedAt else { return true }
        return endedAt.timeIntervalSince(startedAt) >= autoSummaryMinimumDuration
    }

    /// 停止直後の自動要約。要約済みのセッションには手を出さない。
    /// 使うエンジンは settings.autoSummaryEngine で決める(nil なら何もしない)。
    /// 失敗した場合は理由を残す(autoSummaryFailure と lastError)。以前は例外を
    /// 握りつぶしていたため、CLI のログイン切れのような直せる失敗でも
    /// 「要約が生成されない」ことしか分からなかった。
    private func autoSummarize(sessionID: String) {
        guard let engine = settings.autoSummaryEngine else {
            scheduleDriveAutoExport(sessionID: sessionID, settle: true)
            return
        }
        pendingAutoSummarySessionIDs.insert(sessionID)
        Task {
            // 題名付けの rename で ID が変わるため、予約の実行はその後の ID で行う。
            var currentID = sessionID
            defer {
                pendingAutoSummarySessionIDs.remove(sessionID)
                // 要約・題名付けの改名・予約していた移動がすべて済んだ後の ID で書き出す。
                let finalID = flushPendingMove(sessionID: currentID)
                scheduleDriveAutoExport(sessionID: finalID, settle: false)
            }
            // 最後の発話の確定は、停止よりファイル書き込みがわずかに遅れることがある。
            try? await Task.sleep(for: .seconds(2))
            // 他セッションの要約が生成中なら空くまで待つ。ここで諦めると後発の自動要約が欠ける。
            while summarizingSessionID != nil {
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard let session = SessionStore.list().first(where: { $0.id == sessionID }),
                session.summaryURL == nil,
                let url = session.transcriptURL,
                let transcript = try? String(contentsOf: url, encoding: .utf8),
                !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return }
            do {
                let summaryText: String
                switch engine {
                case .appleIntelligence:
                    if let reason = OnDeviceModel.unavailableReason() {
                        throw AutoSummaryError.onDeviceUnavailable(reason)
                    }
                    summaryText = try await generateSummary(for: session, transcript: transcript)
                case .claude, .codex:
                    // エージェント要約は文字起こしを外部へ送るため、明示的に同意した人だけ動かす。
                    // 選択の同意が未取得(古い設定を持ち込んだケース)ならスキップ。
                    guard settings.agentSummaryConsented else { return }
                    guard let cli = AgentCLI(summaryEngine: engine) else { return }
                    // 検出済み一覧(起動時に1回だけ走る)で門番をしない。検出が失敗して
                    // いるだけで自動要約が黙って止まるより、実行して「見つからない」と
                    // 報告するほうが直せる。
                    summaryText = try await generateAgentSummary(for: session, using: cli)
                }
                autoSummaryFailure = nil
                // カレンダー予定にも紐づかず手動でも変えていない(=名称未設定)セッションだけ、
                // 要約から題名を付ける。既に名前が付いていれば触らないため、要約の再生成では
                // 前回付けた題名(手動改名も含む)がそのまま保持される。
                if session.name.isEmpty, let title = deriveSessionTitle(fromSummary: summaryText) {
                    if driveExports.isRunning(session) {
                        // 書き出し中は改名できない。終わってからやり直す。
                        pendingDriveRenames[session.id] = title
                    } else if let renamedID = rename(session, to: title) {
                        // rename は ID を変える。直前のセッションの追従は rename 側で済んでいる。
                        currentID = renamedID
                    }
                }
            } catch {
                autoSummaryFailure = AutoSummaryFailure(
                    sessionID: session.id, message: error.localizedDescription)
                lastError = "自動要約に失敗しました: \(error.localizedDescription)"
            }
        }
    }

    /// 要約本文から短い題名を作る。要約の先頭付近から短い一文を抜き出す
    /// (具体的な出力形式は summarizer 側に依存する)。見つからなければ
    /// 最初の非見出し・非箇条書き行にフォールバックする。全て見出しや空行なら nil。
    private func deriveSessionTitle(fromSummary summary: String, maxLength: Int = 30) -> String? {
        let lines = summary
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let overviewIndex = lines.firstIndex { $0.hasPrefix("## 概要") }
        let searchStart = overviewIndex.map { $0 + 1 } ?? 0
        guard searchStart < lines.count else { return nil }
        guard
            let candidate = lines[searchStart...].first(where: {
                !$0.hasPrefix("#") && !$0.hasPrefix("-") && !$0.hasPrefix(">")
            })
        else { return nil }
        guard candidate.count > maxLength else { return candidate }
        return String(candidate.prefix(maxLength)) + "…"
    }

    func setRecording(_ on: Bool) {
        try? engine.setRecording(on)
    }

    func setTranscribing(_ on: Bool) {
        try? engine.setTranscribing(on)
        if !on { liveTimeline.clearVolatiles() }
    }

    // MARK: - 画面録画

    /// 録画をオンにした結果。
    enum ScreenStartOutcome {
        /// 録画が始まった(または、すでに始まっている・始めている最中)。
        case started
        /// 対象を選ぶ画面を出した。選ばれるまで録画は始まらない。
        case choosing
        /// 始められなかった。理由はユーザー向けの文言。
        case failed(String)
    }

    /// 進行中のスイッチ・ホットキー・CLI からの、録画のオン。
    /// 開始や停止の処理中は受け付けない(二重に走って状態が食い違うため)。
    @discardableResult
    func requestScreenRecording() async -> ScreenStartOutcome {
        guard !busy else { return .failed(Self.busyMessage) }
        return await startScreenRecording()
    }

    /// 進行中のスイッチ・ホットキーからの、録画のオン/オフ。結果は画面の状態で伝わる。
    func setScreenRecording(_ on: Bool) {
        guard status.active else { return }
        Task {
            if on {
                await requestScreenRecording()
            } else {
                await stopScreenRecording()
            }
        }
    }

    /// 録画の行のメニューから、録画の対象を選び直す。選び直している間も、
    /// 録画は前の対象で続く(選ばれた時点で差し替わる)。
    func chooseScreenTarget() {
        guard status.active, !busy, screenPhase == .idle else { return }
        beginChoosingScreenTarget(replacing: true)
    }

    /// 録画をオフにする。選択画面を待っている最中なら、その選択を取り消す。
    func stopScreenRecording() async {
        // 最初の選択を待っている間のオフは、選択画面の取り消しと同じ意図(cancelScreenRequest が消す前に控える)。
        let discarding = firstScreenPick.flatMap { $0.requestID == screenRequestID ? $0 : nil }
        // 選び直しの選択画面が開いていても、オフにした以上は結果を受け取らない。
        cancelScreenRequest()
        try? await engine.stopScreenRecording()
        if let discarding { await discardSessionIfEmpty(sessionID: discarding.sessionID) }
    }

    /// 録画を始める。同じセッションで前に録画した対象が残っていれば、選択画面を出さずに
    /// その対象で再開する。再開できなければ(対象が閉じられた等)選択画面を出す。
    /// - Parameter discardSessionIfFirstPickFails: 録画だけで始めたセッションの最初の選択。
    ///   選択画面が取り消し・失敗で終わったら、何も記録していないセッションを破棄する。
    private func startScreenRecording(
        discardSessionIfFirstPickFails: Bool = false
    ) async -> ScreenStartOutcome {
        guard status.active else { return .failed(EngineError.notActive.localizedDescription) }
        if status.screenRecording || screenPhase == .starting { return .started }
        if screenPhase == .choosing { return .choosing }
        if engine.canResumeScreenRecording {
            let id = UUID()
            screenRequestID = id
            screenPhase = .starting
            do {
                try await engine.startScreenRecording()
                // 開始を待つ間にオフ操作が入っていたら、始まってしまった録画を止める。
                guard screenRequestID == id else {
                    if screenRequestID == nil { try? await engine.stopScreenRecording() }
                    return .failed(EngineError.screenRecordingCancelled.localizedDescription)
                }
                finishScreenRequest(id)
                refreshScreenTargetLabel()
                resolveScreenIssues()
                return .started
            } catch EngineError.screenRecordingFailed(.targetGone) {
                finishScreenRequest(id)
                // 前の対象はもう無い。選び直してもらう。
            } catch {
                finishScreenRequest(id)
                return reportScreenStartFailure(error)
            }
        }
        beginChoosingScreenTarget(
            replacing: false, discardSessionIfNotStarted: discardSessionIfFirstPickFails)
        return .choosing
    }

    /// 選択画面を出し、選ばれた対象で録画を始める。選択を待つ間はこの関数から戻る。
    /// - Parameter replacing: 録画中の対象の差し替え。取り消されても前の録画は続けるため、
    ///   スイッチの見た目も変えない。
    /// - Parameter discardSessionIfNotStarted: 選択が取り消し・失敗で終わったら、何も記録して
    ///   いないセッションを破棄する(最初の選択だけ。2回目以降のオンでは止めない)。
    private func beginChoosingScreenTarget(replacing: Bool, discardSessionIfNotStarted: Bool = false) {
        let id = UUID()
        screenRequestID = id
        if !replacing { screenPhase = .choosing }
        let sessionID = status.sessionID
        if discardSessionIfNotStarted { firstScreenPick = (id, sessionID) }
        Task { [weak self] in
            let outcome = await ScreenTargetPicker.shared.pick()
            // 取り消し・上書き・セッション終了のどれかで、この選択はもう要らない。
            guard let self, self.screenRequestID == id else { return }
            guard self.status.active, self.status.sessionID == sessionID else {
                self.finishScreenRequest(id)
                return
            }
            let filter: SCContentFilter
            switch outcome {
            case .picked(let picked):
                filter = picked
                self.firstScreenPick = nil
            case .cancelled:
                self.firstScreenPick = nil
                self.finishScreenRequest(id)
                // ユーザー自身の操作なので通知は出さない。
                if discardSessionIfNotStarted { await self.discardSessionIfEmpty(sessionID: sessionID) }
                return
            case .failed(let error):
                self.firstScreenPick = nil
                _ = self.reportScreenStartFailure(error)
                self.finishScreenRequest(id)
                if discardSessionIfNotStarted { await self.discardSessionIfEmpty(sessionID: sessionID) }
                return
            }
            // 差し替えの停止を待つ間もスイッチが一瞬オフに見えないよう、await の前に立てる。
            self.screenPhase = .starting
            if replacing {
                // 差し替えは一度止めてから新しい対象で始める(同じファイルに続く)。
                try? await self.engine.stopScreenRecording()
                // 停止を待つ間にユーザーがスイッチをオフにした場合は、新しい対象で始めない。
                guard self.screenRequestID == id else { return }
            }
            do {
                try await self.engine.startScreenRecording(filter: filter)
                if self.screenRequestID == id {
                    self.refreshScreenTargetLabel()
                    self.resolveScreenIssues()
                } else if self.screenRequestID == nil {
                    // 開始を待つ間にオフ操作が入っていた。始まってしまった録画を止める。
                    try? await self.engine.stopScreenRecording()
                }
            } catch {
                _ = self.reportScreenStartFailure(error)
            }
            self.finishScreenRequest(id)
        }
    }

    /// 録画開始の操作を終える。別の操作に置き換わっていたら触らない。
    private func finishScreenRequest(_ id: UUID) {
        guard screenRequestID == id else { return }
        screenRequestID = nil
        screenPhase = .idle
    }

    /// 録画開始の操作を取り消す。開いている選択画面の結果は、以後どこにも届かない。
    private func cancelScreenRequest() {
        screenRequestID = nil
        firstScreenPick = nil
        screenPhase = .idle
        ScreenTargetPicker.shared.cancel()
    }

    /// 録画の行に出す対象の名前を、エンジンが覚えている直近の対象から作る。
    /// 録画が実際に始まっている時だけ入れる(始められていなければ名前を出さない)。
    private func refreshScreenTargetLabel() {
        guard status.screenRecording, let filter = engine.lastScreenFilter else { return }
        screenTargetLabel = ScreenTargetPicker.label(for: filter)
    }

    private func resolveScreenIssues() {
        resolveHealthIssue(.screenPermissionDenied)
        resolveHealthIssue(.screenStopped)
    }

    /// 録画を始められなかった理由を、既存の異常の表示に載せる。
    private func reportScreenStartFailure(_ error: Error) -> ScreenStartOutcome {
        switch error {
        case EngineError.notActive, EngineError.screenRecordingCancelled:
            // 選んでいる間にセッションが終わった、または開始中にユーザーが止めた。見せる異常ではない。
            return .failed(error.localizedDescription)
        default:
            break
        }
        let reason: ScreenRecordingStopReason
        if case EngineError.screenRecordingFailed(let stopReason) = error {
            reason = stopReason
        } else {
            reason = .other(reason: error.localizedDescription)
        }
        let issue = Self.screenIssue(for: reason, whileStarting: true)
        // 選択画面にフォーカスが移ってパネルが閉じているため、通知でも知らせる。
        present(issue, notify: true)
        return .failed(issue.title)
    }

    /// 録画が止まった・始められなかった理由を、パネルに出す文言にする。
    private static func screenIssue(
        for reason: ScreenRecordingStopReason, whileStarting: Bool
    ) -> HealthIssue {
        switch reason {
        case .permissionDenied:
            return HealthIssue(
                kind: .screenPermissionDenied,
                title: "画面収録が許可されていません",
                detail: "システム設定の「画面収録」で HearCat を許可してください。",
                settingsPane: "Privacy_ScreenCapture")
        case .targetGone:
            return HealthIssue(
                kind: .screenStopped,
                title: "録画の対象が閉じられたため録画を止めました",
                detail: "録画のスイッチをオンにすると、対象を選び直せます。",
                settingsPane: nil)
        case .writeFailed:
            return HealthIssue(
                kind: .screenStopped,
                title: "動画を書き込めないため録画を止めました",
                detail: "ディスクの空き容量を確認してください。",
                settingsPane: nil)
        case .other(let detail):
            return HealthIssue(
                kind: .screenStopped,
                title: whileStarting ? "録画を始められませんでした" : "録画が止まりました",
                detail: detail,
                settingsPane: nil)
        }
    }

    private static let busyMessage = "別の操作を処理中です。少し待ってからもう一度実行してください"

    /// 確定はチャンネルごとに遅延が違い、発話順と届く順が入れ替わることがある。
    /// liveFinals はコピー用なので、ファイルと同じタイムスタンプ(発話開始時刻)順を保つ。
    /// 画面の並びは liveTimeline が持ち、こちらは席を固定する(LiveTimeline のコメント参照)。
    private func insertLiveFinal(_ segment: TranscriptSegment) {
        if let last = liveFinals.last, last.timestamp > segment.timestamp {
            let index = liveFinals.lastIndex(where: { $0.timestamp <= segment.timestamp }).map { $0 + 1 } ?? 0
            liveFinals.insert(segment, at: index)
        } else {
            liveFinals.append(segment)
        }
    }

    // MARK: - メニューバーアイコン

    /// 状態に合ったフレーム一式へ切り替える。複数フレームある(=セッション中)なら
    /// Timer で回してアニメーションさせ、待機中は止めて静止画にする。
    private func updateMenuIcon() {
        let frames: [NSImage] =
            // 録画中も「録音中」と同じ絵にする(録画だけの絵は作らない)。
            switch (status.active, status.recording || status.screenRecording, status.transcribing) {
            case (false, _, _): HCIcon.menuIdle
            case (true, true, true): HCIcon.menuRecordingAndTranscribing
            case (true, true, false): HCIcon.menuRecording
            case (true, false, true): HCIcon.menuTranscribing
            case (true, false, false): HCIcon.menuActive
            }
        menuIconTimer?.invalidate()
        menuIconTimer = nil
        menuIconFrame = 0
        menuIcon = frames[0]
        guard frames.count > 1 else { return }
        menuIconTimer = Timer.scheduledTimer(
            withTimeInterval: HCIcon.frameInterval, repeats: true
        ) { [weak self] _ in
            // Timer はメインの RunLoop に載せているため、メインスレッド上で発火する。
            MainActor.assumeIsolated {
                guard let self else { return }
                self.menuIconFrame = (self.menuIconFrame + 1) % frames.count
                self.menuIcon = frames[self.menuIconFrame]
            }
        }
    }

    // MARK: - ホットキー

    private func handleHotkey(_ action: HotkeyAction) {
        switch action {
        case .toggleSession:
            Task {
                if status.active {
                    await stopSession()
                } else {
                    await startSessionViaHotkey(selection: settings.lastStartSelection)
                }
            }
        // 録音/文字起こしのキーはセッション外では「その機能だけオンで開始」。
        // 押して何も起きないデッドゾーンを作らない。
        case .toggleRecording:
            if status.active {
                setRecording(!status.recording)
            } else {
                Task {
                    await startSessionViaHotkey(
                        selection: SessionStartSelection(record: true, transcribe: false, screen: false))
                }
            }
        case .toggleScreenRecording:
            if status.active {
                setScreenRecording(!screenSwitchOn)
            } else {
                Task {
                    await startSessionViaHotkey(
                        selection: SessionStartSelection(record: false, transcribe: false, screen: true))
                }
            }
        case .toggleTranscribing:
            if status.active {
                setTranscribing(!status.transcribing)
            } else {
                Task {
                    await startSessionViaHotkey(
                        selection: SessionStartSelection(record: false, transcribe: true, screen: false))
                }
            }
        case .analyzeCodeImpact:
            if status.active, status.transcribing, hasCodeImpactAgent {
                showLiveSession(.chat)
            } else {
                showHistory()
            }
        case .openHistory:
            showHistory()
        case .openSettings:
            showSettings()
        }
    }

    /// ホットキーからのセッション開始。hotkeyGroupPicker が有効なら開始前に
    /// グループ選択の小さい画面を出し、ESC・キャンセルなら開始自体を中止する。
    /// 選択画面は NSAlert(モーダル)のため、この呼び出し自体は同期的にブロックする。
    private func startSessionViaHotkey(selection: SessionStartSelection) async {
        guard settings.hotkeyGroupPicker else {
            await startSession(with: selection)
            return
        }
        // 選択画面の初期選択も、カレンダーの予定名+履歴からの推測に合わせる
        // (同じ会議名を初期表示する = ユーザーはそのまま「開始」を押すだけで済む)。
        // 推測できない予定は未分類が初期選択になる。
        let calendarTitle = await currentEventTitleForNewSession()
        let initialGroup = autoFolder(forCalendarTitle: calendarTitle)
        guard let result = HotkeyGroupPicker.choose(defaultGroup: initialGroup) else {
            return
        }
        if result.skipNextTime {
            settings.hotkeyGroupPicker = false
        }
        // 選択画面で確定した値は、ユーザーが手で選んだ既定として扱う。
        selectFolder(result.folder)
        await startSession(with: selection, folder: .explicit(result.folder))
    }

    // MARK: - ウィンドウ表示

    func showLiveSession(_ tab: DetailScreenTab) {
        guard status.active else { return }
        if tab == .chat {
            guard status.transcribing else { return }
            if transcriptRevealRequest?.sessionID == MainWindow.liveID { transcriptRevealRequest = nil }
            followCodeImpactTarget(.live)
            refreshCodeImpactIdleState()
        }
        // 同じライブ画面が既に前面にあると、一覧の選択だけではタブが切り替わらない。
        liveDetailTab = tab
        showHistory(selecting: MainWindow.liveID)
    }

    /// 履歴ウィンドウを開く。selecting を渡すと、そのセッションを選んだ状態で開く
    /// (停止直後にパネルから「要約を見る」で飛ぶ経路で使う)。
    func showHistory(selecting sessionID: String? = nil) {
        dismissPanel()
        if let sessionID {
            mainWindowSelectionRequest = sessionID
        } else if status.active {
            // セッション中に開く場合は、既に開いたことのあるウィンドウでも必ずライブへ
            // 戻す(前回選んでいたセッションのまま止まってしまわないように)。
            liveDetailTab = .main
            mainWindowSelectionRequest = MainWindow.liveID
        }
        guard let openWindowAction else {
            // 起動直後でまだ注入されていない。注入された時点でここへ戻ってくる。
            needsHistoryWindow = true
            decisionInspectionLogger.error("履歴ウィンドウの開き口が未注入のため保留")
            return
        }
        openWindowAction("main")
        bringToFrontLater { AppModel.shared.mainWindow }
    }

    /// 回答や決定事項の時刻から、同じウィンドウの文字起こしへ移動する。
    func revealTranscript(atTime time: String) {
        guard codeImpactTargetGroup == nil else { return }
        if let targetDirectory = codeImpactTargetDirectory {
            guard let session = sessions.first(where: { $0.directory.path == targetDirectory })
            else { return }
            showHistory(selecting: session.id)
            transcriptRevealRequest = TranscriptRevealRequest(sessionID: session.id, time: time)
        } else {
            // ライブは「今まさに進行中」であることが前提。停止済みなら status.sessionDirectory は
            // 残っていても status.active は false になるため、そちらで判定する
            // (codeImpactContext() が同じ対象の解決に active を使っているのと合わせる)。
            guard status.active, status.sessionDirectory != nil else { return }
            showHistory(selecting: MainWindow.liveID)
            transcriptRevealRequest = TranscriptRevealRequest(sessionID: MainWindow.liveID, time: time)
        }
    }

    /// グループ対象の回答(```promises フェンス)から、約束・完了の場面があった会議の文字起こしへ
    /// 飛ぶ入口。revealTranscript(atTime:) はグループ対象では飛ばない(根拠の時刻がどの会議のものか
    /// 決められない)が、こちらは会議が識別子で確定しているため会議そのものを受け取る。
    /// time が無い(AI が時刻を返さなかった)ときは、その会議の開始時刻 = 文字起こしの先頭へ飛ぶ。
    /// ID で引けないときの引き直し先は meeting の folder と start。
    @MainActor
    func revealTranscript(meeting: PromiseMeeting, atTime time: String?) {
        // 改名で ID が変わっていても、同じグループの同じ開始日時で引き直す。同時刻の会議が
        // 複数あるとどれか決められないので、1件に定まるときだけ開く。
        let sameMeeting = sessions.filter { $0.folder == meeting.folder && $0.startDate == meeting.start }
        guard
            let session = sessions.first(where: { $0.id == meeting.sessionID })
                ?? (sameMeeting.count == 1 ? sameMeeting.first : nil)
        else { return }
        let target = time ?? TranscriptWriter.timeString(from: session.startDate)
        showHistory(selecting: session.id)
        transcriptRevealRequest = TranscriptRevealRequest(sessionID: session.id, time: target)
    }

    /// 決定事項の変遷チップ(GroupDetailView.TopicRow / DecisionHistoryCardsView)から、由来
    /// セッションの文字起こしの該当位置へジャンプするための共通処理。folder と
    /// entry.sessionDirectoryName からセッションを解決し、entry.timeSeconds があれば
    /// entry.recordedAt(=セッション開始日時)に足して壁時計時刻へ変換してから
    /// transcriptRevealRequest(質問応答パネルからのジャンプと同じ一方向リクエスト)に積む
    /// (TranscriptWriter.timeString で文字起こしファイルの時刻表記と同じ書式にする)。
    ///
    /// セッションの選択そのもの(showHistory(selecting:) / GroupDetailView の
    /// onSelectSession(_:))は呼び出し側の役目のまま残す(パネル経由か履歴画面経由かで
    /// 選択の中身が違うため)。セッションを解決できなければ何もせず nil を返す。
    @discardableResult
    func postDecisionEntryReveal(_ entry: DecisionEntry, folder: String) -> SessionInfo? {
        guard
            let session = sessions.first(where: {
                $0.folder == folder && $0.directory.lastPathComponent == entry.sessionDirectoryName
            })
        else {
            decisionInspectionLogger.error(
                "決定エントリのジャンプ失敗: folder=\(folder) dir=\(entry.sessionDirectoryName, privacy: .public) sessions=\(self.sessions.count, privacy: .public)"
            )
            return nil
        }
        decisionInspectionLogger.info(
            "決定エントリのジャンプ: \(entry.sessionDirectoryName, privacy: .public) time=\(entry.timeSeconds ?? -1, privacy: .public)"
        )
        guard let timeSeconds = entry.timeSeconds else { return session }
        let wallClock = entry.recordedAt.addingTimeInterval(TimeInterval(timeSeconds))
        transcriptRevealRequest = TranscriptRevealRequest(
            sessionID: session.id, time: TranscriptWriter.timeString(from: wallClock))
        return session
    }

    /// 質問応答パネルの経緯回答(```decision-history フェンス)が描くタイムラインカードの
    /// 時刻チップから呼ばれる、履歴側へのジャンプの入口。revealTranscript(atTime:) と違い、
    /// entry の由来セッションは「いま質問パネルが対象にしているセッション」とは限らない
    /// (同じグループの別の会議で決まったことも history に含まれるため)、postDecisionEntryReveal で
    /// 由来セッションそのものを引き直す(GroupDetailView.jumpToEntry と同じ共通処理)。
    @MainActor
    func revealDecisionEntry(_ entry: DecisionEntry, folder: String) {
        decisionInspectionLogger.info(
            "経緯カードの時刻クリック: dir=\(entry.sessionDirectoryName, privacy: .public)")
        guard let session = postDecisionEntryReveal(entry, folder: folder) else { return }
        showHistory(selecting: session.id)
    }

    /// 指定したセッションディレクトリの開始時刻。sessions(refreshSessions() でキャッシュ済みの
    /// 一覧)から引く。ライブ画面の経過時間表示(LiveSessionView)と、質問応答パネルの根拠チップの
    /// 経過時間変換表示(CodeImpactOverlay)の両方が、ディレクトリ→開始時刻の解決をここに
    /// 一本化する。sessions にまだ載っていない(セッション開始直後のごく一瞬など)場合は nil
    /// (呼び出し側は「変換できない」として元の表記のまま出す)。
    func sessionStartDate(forDirectory path: String) -> Date? {
        sessions.first(where: { $0.directory.path == path })?.startDate
    }

    /// ライブ画面の経過時間表示の基準にする、いま進行中のセッションの開始時刻。
    var liveSessionStartDate: Date? {
        status.sessionDirectory.flatMap(sessionStartDate(forDirectory:))
    }

    /// 質問応答パネルの根拠チップの経過時間表示の基準にする、対象セッションの開始時刻。
    /// 対象の解決は revealTranscript(atTime:) と同じ考え方(過去 = codeImpactTargetDirectory、
    /// ライブ = status.sessionDirectory)。グループ対象には単一の開始時刻が無いため、
    /// effectiveCodeImpactSessionDirectory が常に nil を返し、自然に「変換できない」扱いになる。
    var codeImpactTargetSessionStartDate: Date? {
        effectiveCodeImpactSessionDirectory.flatMap(sessionStartDate(forDirectory:))
    }

    /// 材料の見出しの識別子("M3")から会議を引く表。材料を組んだ groupSessions と同じ集合から
    /// 同じ振り方(PromiseMeetingID)で作り、質問の送信時に1回だけ作ってターンへ持たせる。
    private static func groupMeetingTable(
        for groupSessions: [SessionInfo], folder: String
    ) -> [String: PromiseMeeting] {
        let ids = groupMeetingIdentifiers(for: groupSessions)
        var table: [String: PromiseMeeting] = [:]
        for session in groupSessions {
            guard let id = ids[session.id] else { continue }
            table[id] = PromiseMeeting(sessionID: session.id, folder: folder, start: session.startDate)
        }
        return table
    }

    /// 回答中(まだターンに確定していない)の識別子表。ストリーミング中の絵が使う。
    private(set) var codeImpactInFlightGroupMeetings: [String: PromiseMeeting] = [:]

    /// 経緯回答のタイムラインカード(DecisionHistoryCardsView)が decisions.json を読むための
    /// グループ(セッションフォルダ)。グループ対象はそのグループ名をそのまま返す。それ以外は
    /// codeImpactTargetSessionStartDate と同じ考え方(過去 = codeImpactTargetDirectory、
    /// ライブ = status.sessionDirectory)で対象セッションの所属を引く。対象セッションが
    /// グループに属さない場合は nil(呼び出し側はカードを描画しない)。
    var codeImpactTargetSessionFolder: String? {
        if let group = codeImpactTargetGroup { return group }
        guard let directory = effectiveCodeImpactSessionDirectory else { return nil }
        return sessions.first(where: { $0.directory.path == directory })?.folder
    }

    /// 設定ウィンドウを開く先のページ。SettingsView 側が消費したら nil に戻す。
    var pendingSettingsPage: SettingsPage?

    func showSettings(page: SettingsPage? = nil) {
        if let page {
            pendingSettingsPage = page
        }
        dismissPanel()
        openWindowAction?("settings")
        bringToFrontLater { AppModel.shared.settingsWindow }
    }

    /// パネルを開いたまま別ウィンドウを開くと、後からパネルが閉じる際の
    /// 「直前アプリの再アクティブ化」が前面化の後に走って負けてしまう。
    /// 先にパネルを閉じて、再アクティブ化を前面化より前に済ませる。
    private func dismissPanel() {
        panelWindow?.close()
    }

    /// LSUIElement アプリのため、ウィンドウを出すだけでは前面に来ないことがある。
    /// さらにパネルやメニューが閉じる際に macOS が直前のアプリを再アクティブ化するため、
    /// その処理が終わった後に前面化しないと一瞬だけ前面に出て背面に戻される。
    /// 再アクティブ化のタイミングは一定でないため、2回撃って確実に勝つ。
    private func bringToFrontLater(_ window: @escaping @MainActor () -> NSWindow?) {
        for delay in [0.15, 0.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                NSApp.activate()
                if let window = window() {
                    if window.isMiniaturized { window.deminiaturize(nil) }
                    // orderFrontRegardless はアプリのアクティブ化に失敗しても最前面に出せる。
                    window.makeKeyAndOrderFront(nil)
                    window.orderFrontRegardless()
                }
            }
        }
    }

    // MARK: - 履歴

    func refreshSessions() {
        sessions = SessionStore.list()
        folders = SessionStore.listFolders()
        SessionPreviewCache.shared.retain(ids: Set(sessions.map(\.id)))
        sessionsVersion += 1
    }

    /// Drive へ書き出し中のセッションは、元のファイルを読んでいる最中なので動かさない。
    private static let driveBusyMessage = "Google Drive に書き出している間は変更できません。書き出しが終わってからやり直してください"

    enum DeletionScope {
        case entireSession, recordingsOnly
    }

    func delete(
        _ targets: [SessionInfo], scope: DeletionScope
    ) -> (deleted: [SessionInfo], error: String?) {
        var failure: String?
        var deleted: [SessionInfo] = []
        var attempted = false
        for session in targets {
            guard session.id != status.sessionID else {
                failure = "進行中のセッションは変更できません"
                continue
            }
            switch scope {
            case .entireSession:
                guard !driveExports.isRunning(session) else {
                    failure = Self.driveBusyMessage
                    continue
                }
                attempted = true
                do {
                    try SessionStore.delete(session)
                    markDeleted(session)
                } catch {
                    failure = error.localizedDescription
                    continue
                }
            case .recordingsOnly:
                guard !driveBusySessionIDs.contains(session.id) else {
                    failure = Self.driveBusyMessage
                    continue
                }
                guard session.hasRecordings else { continue }
                attempted = true
                SessionStore.deleteRecordings(of: session)
                guard !session.hasRecordings else {
                    failure = "削除できなかった録音または録画があります"
                    continue
                }
            }
            deleted.append(session)
        }
        if attempted { refreshSessions() }
        if let failure { lastError = failure }
        return (deleted, failure)
    }

    /// 名前変更・移動でディレクトリのパスが変わったセッションの、質問の会話を新しいパスへ引き継ぐ。
    private func retargetCodeImpactSession(from old: SessionInfo, toID newID: String) {
        guard let newPath = sessions.first(where: { $0.id == newID })?.directory.path,
            newPath != old.directory.path
        else { return }
        let oldPath = old.directory.path
        retargetCodeImpactKeys { $0 == oldPath ? newPath : $0 }
    }

    /// セッション名を変更し、変更後の ID を返す(履歴の選択の維持に使う)。失敗時は nil。
    /// GUI の名前変更・自動題名付け(autoSummarize)の共通経路。
    func rename(_ session: SessionInfo, to name: String) -> String? {
        let newID = renameWithoutNotice(session, to: name)
        if let newID {
            retargetCodeImpactSession(from: session, toID: newID)
            noteSessionIDChange(from: session.id, to: newID)
        }
        return newID
    }

    private func renameWithoutNotice(_ session: SessionInfo, to name: String) -> String? {
        mutateSession(session) { original in
            let renamed = try SessionStore.rename(original, to: name)
            // ディレクトリ名(=決定記録の参照キー)が実際に変わった場合だけ追従させる。
            // 失敗してもリネーム自体は成功扱いにする(ログに残すだけ)。
            let oldDirectoryName = original.directory.lastPathComponent
            let newDirectoryName = renamed.directory.lastPathComponent
            if let folder = original.folder, oldDirectoryName != newDirectoryName {
                do {
                    try DecisionLogStore.retargetSessionDirectory(
                        folder: folder, from: oldDirectoryName, to: newDirectoryName,
                        newSessionName: renamed.name)
                } catch {
                    decisionLogRetargetLogger.error(
                        "決定記録の参照追従に失敗: \(error.localizedDescription, privacy: .public)")
                }
            }
            return renamed
        }
    }

    /// セッションをプロジェクトフォルダへ移動し、移動後の ID を返す。nil で未分類へ戻す。
    /// 要約の作成中は実際には動かさず、行き先を予約して nil を返す(要約は移動前のパスへ
    /// 書くため、動かすと要約が失われる)。予約は要約が終わった時に実行される。
    func move(_ session: SessionInfo, toFolder folder: String?) -> String? {
        if isAwaitingSummary(session) || driveExports.isRunning(session) {
            reserveMove(session, toFolder: folder)
            return nil
        }
        let newID = mutateSession(session) { try SessionStore.move($0, toFolder: folder) }
        if let newID {
            retargetCodeImpactSession(from: session, toID: newID)
            noteSessionIDChange(from: session.id, to: newID)
        }
        return newID
    }

    /// 要約が終わったら実行する移動の予約。キーはセッション ID、値は行き先(nil は未分類)。
    private(set) var pendingMoves: [String: PendingMove] = [:]

    func pendingMove(for session: SessionInfo) -> PendingMove? {
        pendingMoves[session.id]
    }

    private func reserveMove(_ session: SessionInfo, toFolder folder: String?) {
        pendingMoves[session.id] = PendingMoveLogic.reservation(
            requested: folder, actual: session.folder)
    }

    /// 要約が終わった(または途中で抜けた)セッションの予約を実行する。まだ要約中なら何もしない。
    /// 移動後の ID(動かさなかった・失敗した場合は引数のまま)を返す。
    @discardableResult
    private func flushPendingMove(sessionID: String) -> String {
        guard let pending = pendingMoves[sessionID] else { return sessionID }
        guard !(summarizingSessionID == sessionID || pendingAutoSummarySessionIDs.contains(sessionID)
            || driveExports.runningSessions[sessionID] != nil)
        else { return sessionID }
        pendingMoves[sessionID] = nil
        guard let session = SessionStore.list().first(where: { $0.id == sessionID }) else {
            return sessionID
        }
        return move(session, toFolder: pending.folder) ?? sessionID
    }

    // MARK: - Google Drive への書き出し

    /// 書き出し中で見送った題名付け。セッション ID が鍵、値は付けたい名前。
    @ObservationIgnored private var pendingDriveRenames: [String: String] = [:]
    /// 利用者が削除したセッションの ID とディレクトリ名。書き出し待ちが空振りしても知らせないために控える。
    @ObservationIgnored private var deletedSessionKeys: Set<String> = []

    private func markDeleted(_ session: SessionInfo) {
        // 質問の対象が消えるセッションなら、ライブへ移す。空にしてから切り替えるのは、
        // 切り替えが消えるセッションの会話を預け直してしまうのを避けるため。
        if codeImpactTargetDirectory == session.directory.path {
            codeImpactTurns = []
            codeImpactQuestion = nil
            switchCodeImpactTarget(to: .live)
        }
        codeImpactConversations[session.directory.path] = nil
        codeImpactChatDrafts[session.directory.path] = nil
        deletedSessionKeys.insert(session.id)
        deletedSessionKeys.insert(session.directory.lastPathComponent)
    }

    /// 書き出しの予定がある(順番待ち・停止後の待ちを含む)セッション ID。
    /// 古い録音の一括削除などが、書き出す前のファイルを消さないために使う。
    var driveBusySessionIDs: Set<String> {
        driveExports.activeSessionIDs.union(pendingDriveAutoExports.values)
    }

    /// 転送が終わったら、待たせていた題名付けと移動を実行する。
    /// 名前や場所が変わったなら、同じ中身でもう一度書き出して Drive 側も新しい場所へ移す。
    /// 自動で始まった転送で、移動先が自動書き出しの対象外グループなら、再書き出しはせず
    /// Drive 上のファイルをごみ箱へ移す(対象外のグループ名のフォルダを Drive に作らないため)。
    /// 再書き出しの対象は、記録に残る全種類と今回の種類の和。
    private func driveTransferFinished(
        sessionID: String, kinds: [DriveContentKind], completed: Bool, automatic: Bool
    ) {
        var currentID = sessionID
        var changed = false
        if let title = pendingDriveRenames.removeValue(forKey: currentID),
            let session = SessionStore.list().first(where: { $0.id == currentID }),
            session.name.isEmpty, let renamedID = rename(session, to: title)
        {
            currentID = renamedID
            changed = true
        }
        let flushedID = flushPendingMove(sessionID: currentID)
        if flushedID != currentID {
            currentID = flushedID
            changed = true
        }
        guard changed, completed, !kinds.isEmpty else { return }
        let finalID = currentID
        Task {
            guard let session = SessionStore.list().first(where: { $0.id == finalID }) else { return }
            let record = DriveRecordStore.load(in: session.directory)
            let recorded = record.recordedKinds
            var all = DriveContentKind.allCases.filter { kinds.contains($0) || recorded.contains($0) }
            if !settings.driveAutoTarget.includes(folder: session.folder) {
                // 自動で書いた種類だけを片付ける。手動で書いた種類は、移動先へ書き出し直す。
                let autoKinds = recorded.filter(record.isAutomatic)
                if !autoKinds.isEmpty,
                    let message = await driveExports.removeRecorded(session: session, kinds: autoKinds)
                {
                    lastError = "Google Drive のファイルをごみ箱へ移せませんでした: \(message)"
                }
                all = recorded.filter { !record.isAutomatic($0) }
                if all.isEmpty { return }
            }
            if let outcome = await driveExports.export(session: session, kinds: all),
                let message = outcome.failureMessage
            {
                lastError = "Google Drive への書き出しに失敗しました: \(message)"
            }
        }
    }

    /// 自動書き出し待ちのセッション。題名付けや移動で ID が変わっても追従できるよう、
    /// 待っている間の「今の ID」を noteSessionIDChange で更新する。
    @ObservationIgnored private var pendingDriveAutoExports: [UUID: String] = [:]

    /// 自動書き出し。設定がオフ・未ログイン・対象外のグループなら何もしない。
    /// settle は、録音の最後の書き込みが落ち着くまで少し待つかどうか
    /// (自動要約を通る経路は、その中で既に待っている)。
    private func scheduleDriveAutoExport(sessionID: String, settle: Bool) {
        guard settings.driveAutoExport, driveAccount.isSignedIn else { return }
        let token = UUID()
        pendingDriveAutoExports[token] = sessionID
        Task {
            if settle { try? await Task.sleep(for: .seconds(2)) }
            let currentID = pendingDriveAutoExports.removeValue(forKey: token) ?? sessionID
            guard let session = SessionStore.list().first(where: { $0.id == currentID }) else {
                // 利用者が消したセッションは、見つからなくて当然なので知らせない。
                if deletedSessionKeys.contains(currentID) { return }
                lastError = "Google Drive に書き出せませんでした: 会議が見つかりません"
                return
            }
            await runDriveAutoExport(session, kinds: settings.driveContent.kinds)
        }
    }

    /// 要約が後から手動で作られたとき、すでに Drive へ書き出したことのあるセッションなら要約だけ書き出す。
    /// 自動要約の経路は、停止後の後処理が済んだ時点でまとめて書き出すのでここでは扱わない。
    private func scheduleDriveSummaryExport(for session: SessionInfo) {
        guard settings.driveAutoExport, driveAccount.isSignedIn, settings.driveContent.summary,
            !pendingAutoSummarySessionIDs.contains(session.id),
            !DriveRecordStore.load(in: session.directory).files.isEmpty
        else { return }
        let directoryName = session.directory.lastPathComponent
        Task {
            // 要約の完了で実行される移動の予約を待ってから、その時点の所属で判定する。
            try? await Task.sleep(for: .seconds(1))
            guard let current = SessionStore.list().first(where: {
                $0.directory.lastPathComponent == directoryName
            }) else {
                if deletedSessionKeys.contains(directoryName) { return }
                lastError = "Google Drive に要約を書き出せませんでした: 会議が見つかりません"
                return
            }
            await runDriveAutoExport(current, kinds: [.summary])
        }
    }

    private func runDriveAutoExport(_ session: SessionInfo, kinds: [DriveContentKind]) async {
        guard !kinds.isEmpty, settings.driveAutoTarget.includes(folder: session.folder) else { return }
        guard let outcome = await driveExports.export(session: session, kinds: kinds, automatic: true) else {
            // 待っている間に改名・移動で ID が変わっていても、今の状態を引く。
            if case .failed(let message) = driveExports.state(forID: session.id) {
                lastError = "Google Drive への書き出しに失敗しました: \(message)"
            }
            return
        }
        if let message = outcome.failureMessage {
            lastError = "Google Drive への書き出しに失敗しました: \(message)"
        }
    }

    /// 詳細画面からの手動書き出し。グループに関係なく、設定で選んだ中身を書き出す。
    func exportToDrive(_ session: SessionInfo) async {
        // 録音中のセッションは書き込み途中のファイルを抱えているため、止めてから書き出す。
        guard session.id != status.sessionID else {
            lastError = "録音中の会議は Google Drive に書き出せません。録音を止めてからやり直してください"
            return
        }
        await driveExports.export(session: session, kinds: settings.driveContent.kinds)
    }

    /// セッション ID が変わったことを画面側へ流す。直前のセッションの追従と予約の付け替えもここで行う。
    private func noteSessionIDChange(from oldID: String, to newID: String) {
        guard oldID != newID else { return }
        if lastEndedSessionID == oldID { lastEndedSessionID = newID }
        for (token, id) in pendingDriveAutoExports where id == oldID {
            pendingDriveAutoExports[token] = newID
        }
        if let title = pendingDriveRenames.removeValue(forKey: oldID) { pendingDriveRenames[newID] = title }
        driveExports.retarget(from: oldID, to: newID)
        if let pending = pendingMoves.removeValue(forKey: oldID) { pendingMoves[newID] = pending }
        sessionIDChangeSerial += 1
        lastSessionIDChange = SessionIDChange.next(
            after: lastSessionIDChange, old: oldID, new: newID, serial: sessionIDChangeSerial)
    }

    /// 直近の ID 変化。MainWindow が選択を差し替えるために見る(serial で同じ変化の連続も検知する)。
    private(set) var lastSessionIDChange: SessionIDChange?
    @ObservationIgnored private var sessionIDChangeSerial = 0

    /// グループの並び順をユーザーの指定通りに固定する。サイドバーのドラッグ&ドロップ、
    /// 右クリックの「上へ移動」「下へ移動」から呼ぶ。
    func reorderFolders(_ newOrder: [String]) {
        SessionStore.setFolderOrder(newOrder)
        // 書いた直後に読み直さない。newOrder は現在の folders の並べ替えなので内容は同じ。
        folders = newOrder
    }

    /// 空のプロジェクトフォルダを作る。
    func createFolder(_ name: String) {
        defer { refreshSessions() }
        do {
            try SessionStore.createFolder(name)
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// グループ名を覚えている場所すべてを、新しい名前へ差し替える(削除なら nil)。
    /// 名前を覚える場所が増えたときに追従漏れが起きないよう、更新はここ1箇所に集める。
    private func retargetFolderReferences(from folder: String, to newName: String?) {
        if let path = settings.referenceFolders.removeValue(forKey: folder), let newName {
            settings.referenceFolders[newName] = path
        }
        settings.driveAutoTarget.retarget(from: folder, to: newName)
        if plannedFolder == folder {
            plannedFolder = newName
        }
        // グループの中のセッションはパスが変わる(改名: 新しいフォルダ配下、削除: 未分類へ)。
        let oldPrefix = SessionStore.sessionsDirectory.appendingPathComponent(folder, isDirectory: true).path + "/"
        let newPrefix =
            newName.map { SessionStore.sessionsDirectory.appendingPathComponent($0, isDirectory: true).path + "/" }
            ?? SessionStore.sessionsDirectory.path + "/"
        if newName == nil {
            codeImpactConversations["group:\(folder)"] = nil
            codeImpactChatDrafts["group:\(folder)"] = nil
        }
        retargetCodeImpactKeys { key in
            if key == "group:\(folder)", let newName { return "group:\(newName)" }
            if key.hasPrefix(oldPrefix) { return newPrefix + key.dropFirst(oldPrefix.count) }
            return key
        }
        // 質問パネルがこのグループを対象にしたまま開いていた場合の追従。
        if codeImpactTargetGroup == folder {
            if let newName {
                // 改名: 新しい名前へ追従させないと、次の質問で groupCodeImpactContext の
                // 絞り込み(sessions.folder == 旧名)が1件も当たらなくなり、「材料がありません」に
                // 失敗する(セッション自体は refreshSessions() で新しい名前へ移っているだけなので、
                // 実際には材料はある)。会話の継続(--resume)を保つため、
                // codeImpactSessionTargetKey も同じ名前で追従させる。
                codeImpactTargetGroup = newName
                if codeImpactSessionTargetKey == "group:\(folder)" {
                    codeImpactSessionTargetKey = "group:\(newName)"
                }
            } else {
                // 削除: 対象そのものが無くなるため、直接 nil を代入せず switchCodeImpactTarget と
                // 同じリセット(会話ターン・resume 用セッション ID・分析状態のクリア)を通す。
                // 直接代入すると、削除されたグループの Q&A 履歴がライブ対象の画面に残ってしまう。
                switchCodeImpactTarget(to: .live)
                // 切り替えが消えたグループの会話を預けてしまうので取り除く。
                codeImpactConversations["group:\(folder)"] = nil
                codeImpactChatDrafts["group:\(folder)"] = nil
            }
        }
    }

    /// フォルダ名を変更し、新しい名前を返す。失敗時は nil。
    /// 古い名前を覚えている設定も一緒に追従させる(残すと宙に浮くため)。
    func renameFolder(_ folder: String, to newName: String) -> String? {
        guard !driveExports.isRunning(inFolder: folder) else {
            lastError = Self.driveBusyMessage
            return nil
        }
        defer { refreshSessions() }
        do {
            let renamed = try SessionStore.renameFolder(folder, to: newName)
            retargetFolderReferences(from: folder, to: renamed)
            return renamed
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    /// フォルダを削除する。中のセッションは deletingSessions が false なら未分類へ戻り、
    /// true なら一緒に消える。ただし録音中のセッションは true でも消さず未分類へ戻す
    /// (記録している最中のものを消すと、書き込み先を失う)。
    /// そのフォルダを指していた設定は未分類(nil)へ戻す。
    @discardableResult
    func deleteFolder(_ folder: String, deletingSessions: Bool = false) -> Bool {
        guard !driveExports.isRunning(inFolder: folder) else {
            lastError = Self.driveBusyMessage
            return false
        }
        defer { refreshSessions() }
        let doomed: Set<String> = deletingSessions
            ? Set(
                sessions
                    .filter { $0.folder == folder && $0.id != status.sessionID }
                    .map { $0.directory.lastPathComponent })
            : []
        let doomedSessions = sessions.filter { doomed.contains($0.directory.lastPathComponent) && $0.folder == folder }
        do {
            try SessionStore.deleteFolder(folder, deletingSessionDirectories: doomed)
            doomedSessions.forEach(markDeleted)
            retargetFolderReferences(from: folder, to: nil)
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    // MARK: - セッションの取り込み(.hearcat)

    /// 確認待ちの取り込み。展開済みの一時ファイルを抱えているため、
    /// 取り込むか取りやめるかのどちらかを必ず通すこと(どちらも一時ファイルを片付ける)。
    private(set) var pendingImport: PendingImport?
    /// 取り込みキュー。複数ファイルをまとめて開かれた場合、1件ずつ確認してもらう。
    @ObservationIgnored private var importQueue: [URL] = []
    /// パッケージを開けなかった理由。履歴ウィンドウがアラートで出す。
    var importError: String?

    struct PendingImport: Identifiable {
        let id = UUID()
        /// 開いた元のファイル。表示用(どのファイルの話かを画面に出す)。
        let sourceName: String
        let opened: SessionPackage.Opened
    }

    /// ファイルを選んで取り込む。Finder でのダブルクリックだけだと、
    /// 「書き出しはアプリの中、取り込みはアプリの外」と入口が非対称になるため、
    /// 履歴ウィンドウからも同じことができるようにする。
    func requestImportFromPanel() {
        Task {
            requestImport(of: await SessionPackagePicker.chooseFiles(from: mainWindow))
        }
    }

    /// Finder から渡されたファイルを、確認画面まで持っていく。
    func requestImport(of urls: [URL]) {
        let packages = SessionPackagePicker.packages(in: urls)
        guard !packages.isEmpty else { return }
        importQueue.append(contentsOf: packages)
        // 確認画面は履歴ウィンドウの上に出すため、閉じていれば開く。
        showHistory()
        openNextImport()
    }

    /// キューの先頭を展開して確認画面に載せる。展開は I/O が重いので別スレッドで行う。
    /// 文字起こしの取り込み画面が出ている間は待たせる。同じウィンドウに2枚のシートは
    /// 載らず、Finder からファイルを渡されるのは画面を開いている最中でも起きるため、
    /// ここで揃えないと片方が出ないまま消える。
    private func openNextImport() {
        guard pendingImport == nil, !showingTranscriptImport, !importQueue.isEmpty else { return }
        let url = importQueue.removeFirst()
        Task {
            do {
                let opened = try await Task.detached(priority: .userInitiated) {
                    try SessionPackage.open(url)
                }.value
                pendingImport = PendingImport(
                    sourceName: url.lastPathComponent, opened: opened)
            } catch {
                importError = "\(url.lastPathComponent): \(error.localizedDescription)"
                // 1件失敗しても、まとめて開かれた残りは続けて確認できるようにする。
                openNextImport()
            }
        }
    }

    /// 確認画面で選ばれたグループへ取り込む。取り込んだセッションを選択状態にする。
    func confirmImport(_ pending: PendingImport, intoFolder folder: String?) {
        defer {
            pendingImport = nil
            openNextImport()
        }
        do {
            let session = try SessionPackage.install(pending.opened, intoFolder: folder)
            refreshSessions()
            mainWindowSelectionRequest = session.id
        } catch {
            importError = error.localizedDescription
        }
    }

    /// 取り込まずに閉じる。展開済みの一時ファイルはここで片付ける。
    func cancelImport(_ pending: PendingImport) {
        pending.opened.discard()
        pendingImport = nil
        openNextImport()
    }

    // MARK: - 会議アプリの文字起こしの取り込み

    /// Google Meet / Zoom の文字起こしを取り込む画面を出しているか。
    /// .hearcat の取り込みと違い、渡された時点では何も展開していないので、
    /// 閉じるときに片付けるものは無い。
    var showingTranscriptImport = false

    func requestTranscriptImport() {
        // 受け取ったセッションの確認画面が出ている間は開かない(同じウィンドウに
        // 2枚のシートは載らない)。
        guard pendingImport == nil else { return }
        // 取り込んだセッションを選択状態にして見せるため、履歴ウィンドウの上に出す。
        showHistory()
        showingTranscriptImport = true
    }

    /// 文字起こしの取り込み画面を閉じる。閉じている間に Finder から渡された .hearcat が
    /// 待っていれば、続けてその確認画面を出す。
    func dismissTranscriptImport() {
        guard showingTranscriptImport else { return }
        showingTranscriptImport = false
        openNextImport()
    }

    /// 読み取れた文字起こしをセッションとして保存する。
    func confirmTranscriptImport(
        _ parsed: MeetingTranscriptImport.Parsed, name: String, startDate: Date,
        me: String?, intoFolder folder: String?
    ) {
        // 画面が閉じるまでの間に2度押されても、同じ会議が2つ並ばないようにする
        // (取り込み先は毎回ぶつからない名前で作られるため、防がないと両方保存される)。
        guard showingTranscriptImport else { return }
        showingTranscriptImport = false
        defer { openNextImport() }
        do {
            let session = try MeetingTranscriptImport.install(
                parsed, name: name, startDate: startDate, me: me, intoFolder: folder)
            refreshSessions()
            mainWindowSelectionRequest = session.id
        } catch {
            importError = error.localizedDescription
        }
    }

    private func mutateSession(
        _ session: SessionInfo, _ operation: (SessionInfo) throws -> SessionInfo
    ) -> String? {
        // 進行中のセッションはファイルを開いたまま書いているため動かせない。
        // status.sessionID は SessionStore.relativeID を通した「グループ/ディレクトリ名」形式なので、
        // session.id(SessionStore.list() が同じ規則で作る)と比較する。
        // 以前は directory.lastPathComponent を比べていたが、グループ配下では両者が食い違い、
        // 「進行中」判定が素通りしてリネーム/移動が走ってしまう不具合があった。
        guard session.id != status.sessionID else {
            lastError = "進行中のセッションは変更できません"
            return nil
        }
        guard !driveExports.isRunning(session) else {
            lastError = Self.driveBusyMessage
            return nil
        }
        defer { refreshSessions() }
        do {
            return try operation(session).id
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    // MARK: - IPC (CLI / agent skill からの命令)

    private func startIPCServer() {
        let server = IPCServer(socketPath: SessionStore.socketPath) { [weak self] request in
            guard let self else { return IPCResponse(ok: false, error: "アプリが終了処理中です") }
            return await self.handleIPC(request)
        }
        do {
            try server.start()
            ipcServer = server
        } catch {
            lastError = "IPC サーバーを開始できません: \(error.localizedDescription)"
        }
    }

    private func handleIPC(_ request: IPCRequest) async -> IPCResponse {
        switch request.command {
        case .status:
            return IPCResponse(ok: true, status: status)

        case .start:
            guard !status.active else {
                return IPCResponse(ok: false, error: EngineError.alreadyActive.localizedDescription)
            }
            guard !busy else {
                return IPCResponse(ok: false, error: "別の操作を処理中です。少し待ってからもう一度実行してください")
            }
            await startSession(
                record: request.record ?? true, transcribe: request.transcribe ?? true,
                screen: request.screen ?? false)
            if let lastError {
                self.lastError = nil
                return IPCResponse(ok: false, error: lastError)
            }
            return IPCResponse(ok: true, status: status)

        case .stop:
            guard status.active else {
                return IPCResponse(ok: false, error: EngineError.notActive.localizedDescription)
            }
            guard !busy else {
                return IPCResponse(ok: false, error: "別の操作を処理中です。少し待ってからもう一度実行してください")
            }
            let transcriptPath = status.transcriptPath
            await stopSession()
            return IPCResponse(ok: true, status: status, latestTranscript: transcriptPath)

        case .latest:
            let path = status.transcriptPath ?? SessionStore.latest()?.transcriptURL?.path
            guard let path else {
                return IPCResponse(ok: false, error: "文字起こしファイルがまだありません")
            }
            return IPCResponse(ok: true, latestTranscript: path)

        case .set:
            do {
                if let record = request.record { try engine.setRecording(record) }
                if let transcribe = request.transcribe {
                    try engine.setTranscribing(transcribe)
                    if !transcribe { liveTimeline.clearVolatiles() }
                }
                if let screen = request.screen {
                    guard status.active else { throw EngineError.notActive }
                    if screen {
                        // 対象の選択を待たずに返す。選択画面は Mac の画面に出ている。
                        if case .failed(let message) = await requestScreenRecording() {
                            return IPCResponse(ok: false, error: message)
                        }
                    } else {
                        await stopScreenRecording()
                    }
                }
                if let autostart = request.autostart { try LoginItem.setEnabled(autostart) }
                return IPCResponse(ok: true, status: status)
            } catch {
                return IPCResponse(ok: false, error: error.localizedDescription)
            }
        }
    }

    /// 終了前の後始末。進行中ならセッションを保存し、ソケットファイルを消す。
    func shutdown() async {
        stopMicProbe()
        if status.active {
            await stopSession()
        }
        ipcServer?.stop()
        ipcServer = nil
    }
}
