import Foundation
import HearCatKit
import HearCatSummarize
import Observation

/// セッションを始める時に何をオンにするか。開始前のスイッチ・録音の確認パネル・ホットキーが共有する。
struct SessionStartSelection: Equatable {
    var record: Bool
    var transcribe: Bool
    var screen: Bool

    /// 何もオンでなければ、始めても何も残らない。
    var isEmpty: Bool { !record && !transcribe && !screen }
}

/// パネルと履歴ウィンドウの見た目。
enum AppearanceStyle: String, CaseIterable {
    case standard
    case clay

    var title: String {
        switch self {
        case .standard: return "標準"
        case .clay: return "クレイ"
        }
    }
}

/// ユーザー設定。UserDefaults に永続化し、変更は即座に反映系の closure へ流す。
/// (エンジンやホットキー登録への反映は AppModel が closure を差し込んで行う。
///  設定がエンジンを直接知ると層が逆転するため。)
@MainActor
@Observable
final class AppSettings {
    static let shared = AppSettings()

    /// 録音音量。1.0 が原音、範囲は 0〜2(設定画面のスライダーと揃える)。
    var micGain: Double {
        didSet {
            UserDefaults.standard.set(micGain, forKey: Self.micGainKey)
            gainsChanged?()
        }
    }
    var systemGain: Double {
        didSet {
            UserDefaults.standard.set(systemGain, forKey: Self.systemGainKey)
            gainsChanged?()
        }
    }

    var hotkeys: [HotkeyAction: Hotkey] {
        didSet {
            if let data = try? JSONEncoder().encode(hotkeys) {
                UserDefaults.standard.set(data, forKey: Self.hotkeysKey)
            }
            hotkeysChanged?()
        }
    }

    /// メニューバーのパネルと履歴ウィンドウの見た目。
    var appearanceStyle: AppearanceStyle {
        didSet { UserDefaults.standard.set(appearanceStyle.rawValue, forKey: Self.appearanceStyleKey) }
    }
    var isClay: Bool { appearanceStyle == .clay }

    /// セッション開始時、カレンダーの今の予定名をセッション名に自動で付けるか。
    var calendarNaming: Bool {
        didSet { UserDefaults.standard.set(calendarNaming, forKey: Self.calendarNamingKey) }
    }

    /// スピーカーから出た相手の声がマイクに回り込み、自分の発言として文字起こしされるのを防ぐか。
    var echoRemoval: Bool {
        didSet {
            UserDefaults.standard.set(echoRemoval, forKey: Self.echoRemovalKey)
            micGateChanged?()
        }
    }
    /// 入力感度を自動(既定値)にするか。false なら micSensitivity を使う。
    var micSensitivityAuto: Bool {
        didSet {
            UserDefaults.standard.set(micSensitivityAuto, forKey: Self.micSensitivityAutoKey)
            micGateChanged?()
        }
    }
    /// 手動時のマイク入力感度しきい値(RMS)。
    var micSensitivity: Double {
        didSet {
            UserDefaults.standard.set(micSensitivity, forKey: Self.micSensitivityKey)
            micGateChanged?()
        }
    }

    /// 使う入力デバイスの UID。nil はシステム標準。AudioDeviceID でなく UID で保存する
    /// (AudioDeviceID は抜き差しや再起動でデバイスごとに変わり得るため)。
    var micDeviceUID: String? {
        didSet {
            if let micDeviceUID {
                UserDefaults.standard.set(micDeviceUID, forKey: Self.micDeviceUIDKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.micDeviceUIDKey)
            }
            micDeviceChanged?()
        }
    }

    /// グループ(セッション整理のプロジェクトフォルダ)ごとの関連フォルダの絶対パス。
    /// エージェント要約が用語・固有名詞の確認のために参照する。
    var referenceFolders: [String: String] {
        didSet {
            if let data = try? JSONEncoder().encode(referenceFolders) {
                UserDefaults.standard.set(data, forKey: Self.referenceFoldersKey)
            }
        }
    }

    /// 自動要約(Claude/Codex)へ文字起こしを送信することへの初回同意。
    /// 関連資料との照合(codeImpactConsented)とは別に持つ。片方への同意で
    /// もう片方が自動で許可されないようにする(プライバシー越境の防止)。
    var agentSummaryConsented: Bool {
        didSet { UserDefaults.standard.set(agentSummaryConsented, forKey: Self.agentSummaryConsentedKey) }
    }

    /// 進行中の会議を関連資料と照合する機能で、文字起こしと資料フォルダを
    /// エージェント CLI に読み取らせることへの初回同意。要約と別枠。
    var codeImpactConsented: Bool {
        didSet { UserDefaults.standard.set(codeImpactConsented, forKey: Self.codeImpactConsentedKey) }
    }

    /// 進行中の会議を関連資料と照合する際に使うエージェント。
    var codeImpactAgent: AgentCLI {
        didSet { UserDefaults.standard.set(codeImpactAgent.rawValue, forKey: Self.codeImpactAgentKey) }
    }

    /// 要約(自動・手動どちらも)で使うモデル名。空欄なら各 CLI の設定に任せる。
    /// 関連資料との照合は用途が違うため別枠(codeImpactAgentModels)にする。
    var summaryAgentModels: [AgentCLI: String] {
        didSet {
            if let data = try? JSONEncoder().encode(summaryAgentModels) {
                UserDefaults.standard.set(data, forKey: Self.summaryAgentModelsKey)
            }
        }
    }

    /// 関連資料との照合で使うモデル名。要約とは独立(照合は別モデルで動かしたい人向け)。
    var codeImpactAgentModels: [AgentCLI: String] {
        didSet {
            if let data = try? JSONEncoder().encode(codeImpactAgentModels) {
                UserDefaults.standard.set(data, forKey: Self.codeImpactAgentModelsKey)
            }
        }
    }

    func summaryAgentModel(for cli: AgentCLI) -> String? {
        Self.trimmed(summaryAgentModels[cli])
    }

    func codeImpactAgentModel(for cli: AgentCLI) -> String? {
        Self.trimmed(codeImpactAgentModels[cli])
    }

    /// 旧キーの値を新しい3つの組み合わせへ読み替える。未設定・知らない値は
    /// 既定(録音と文字起こしがオン)に落とす。
    static func legacyStartSelection(_ raw: String?) -> SessionStartSelection {
        switch raw {
        case "transcribeOnly": SessionStartSelection(record: false, transcribe: true, screen: false)
        case "recordOnly": SessionStartSelection(record: true, transcribe: false, screen: false)
        default: SessionStartSelection(record: true, transcribe: true, screen: false)
        }
    }

    private static func trimmed(_ raw: String?) -> String? {
        let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? nil : value
    }

    /// 停止直後に自動で走る要約のエンジン。nil は自動要約を止める。
    /// Claude/Codex を選ぶ場合は agentSummaryConsented が併せて必要
    /// (未同意のまま入っていたら autoSummarize 側で走らせない)。
    var autoSummaryEngine: SummaryEngine? {
        didSet {
            if let autoSummaryEngine {
                UserDefaults.standard.set(autoSummaryEngine.rawValue, forKey: Self.autoSummaryEngineKey)
            } else {
                UserDefaults.standard.set("", forKey: Self.autoSummaryEngineKey)
            }
        }
    }

    /// ホットキーでセッションを開始する際、グループ選択画面を挟むか。
    var hotkeyGroupPicker: Bool {
        didSet { UserDefaults.standard.set(hotkeyGroupPicker, forKey: Self.hotkeyGroupPickerKey) }
    }

    /// 開始前のスイッチと録音の確認パネルの押しボタンで最後に選んだ、録音・文字起こし・録画の組み合わせ。
    /// 次に始めるセッションの既定になる。進行中のオン・オフはここへ書かない
    /// (会議中に一時的に切っただけで、次の会議の確認パネルの初期値が変わらないようにするため)。
    var lastStartRecord: Bool {
        didSet { UserDefaults.standard.set(lastStartRecord, forKey: Self.lastStartRecordKey) }
    }
    var lastStartTranscribe: Bool {
        didSet { UserDefaults.standard.set(lastStartTranscribe, forKey: Self.lastStartTranscribeKey) }
    }
    var lastStartScreen: Bool {
        didSet { UserDefaults.standard.set(lastStartScreen, forKey: Self.lastStartScreenKey) }
    }

    /// 3つとも保存済みの組み合わせとして読む。
    var lastStartSelection: SessionStartSelection {
        SessionStartSelection(
            record: lastStartRecord, transcribe: lastStartTranscribe, screen: lastStartScreen)
    }

    /// 無音(マイクとシステム音声の両方)が5分続いたら、セッションを止めるか確認するか。
    /// 保存キーは自動終了だった頃のまま(既存ユーザーのオン/オフを引き継ぐため)。
    var confirmStopOnSilence: Bool {
        didSet {
            UserDefaults.standard.set(confirmStopOnSilence, forKey: Self.confirmStopOnSilenceKey)
            silenceWatchChanged?()
        }
    }

    /// 会議の終わりの挨拶が聞こえたら、セッションを止めるか確認するか。
    /// 無音の確認と揃えて既定はオン。止めるかどうかは必ず確かめるので、
    /// 判定を外しても記録が途中で切れることはない。
    var confirmStopOnClosing: Bool {
        didSet {
            UserDefaults.standard.set(confirmStopOnClosing, forKey: Self.confirmStopOnClosingKey)
        }
    }

    /// カレンダーの会議が始まる前に、録音するかを確認するか。録音は確認で押されたときだけ始まる。
    /// 既定はオフ。画面に確認が出る機能は、ユーザーが自分で入れる形にする。
    /// 保存キー(meetingAutoStart)は、以前の「自動で開始」の設定を引き継ぐために変えない。
    var meetingAutoStart: Bool {
        didSet {
            UserDefaults.standard.set(meetingAutoStart, forKey: Self.meetingAutoStartKey)
            meetingAutoStartChanged?()
        }
    }

    /// 録音の確認を出さない予定。予定の ID をキー、表示用の予定名を値にする。
    /// 繰り返しの予定は全回で同じ ID になるため、一度外せば以後ずっと効く。
    /// 名前を持つのは設定画面で「何を外したか」を読めるようにするためで、
    /// 判定には使わない。
    var excludedMeetings: [String: String] {
        didSet {
            if let data = try? JSONEncoder().encode(excludedMeetings) {
                UserDefaults.standard.set(data, forKey: Self.excludedMeetingsKey)
            }
        }
    }

    /// 予定名にこの言葉を含むものは録音の確認を出さない。
    var excludedMeetingKeywords: [String] {
        didSet {
            UserDefaults.standard.set(excludedMeetingKeywords, forKey: Self.excludedMeetingKeywordsKey)
        }
    }

    /// 1日1回、新しいバージョンが出ていないかを確認するか。
    /// 既定はオン。確認するのは公開されているバージョン番号だけで、こちらからは何も送らない。
    var autoUpdateCheck: Bool {
        didSet {
            UserDefaults.standard.set(autoUpdateCheck, forKey: Self.autoUpdateCheckKey)
            autoUpdateCheckChanged?()
        }
    }

    /// Google Drive へ書き出す中身(手動・自動の両方)。
    var driveContent: DriveContentSelection {
        didSet {
            if let data = try? JSONEncoder().encode(driveContent) {
                UserDefaults.standard.set(data, forKey: Self.driveContentKey)
            }
        }
    }

    /// 録音停止後の後処理が終わったら、自動で Drive へ書き出すか。既定はオフ
    /// (録音と文字起こしが外部へ出るため、ユーザーが自分で入れる形にする)。
    var driveAutoExport: Bool {
        didSet { UserDefaults.standard.set(driveAutoExport, forKey: Self.driveAutoExportKey) }
    }

    /// 自動書き出しの対象グループ。
    var driveAutoTarget: DriveAutoExportTarget {
        didSet {
            if let data = try? JSONEncoder().encode(driveAutoTarget) {
                UserDefaults.standard.set(data, forKey: Self.driveAutoTargetKey)
            }
        }
    }

    @ObservationIgnored var gainsChanged: (() -> Void)?
    @ObservationIgnored var hotkeysChanged: (() -> Void)?
    @ObservationIgnored var micGateChanged: (() -> Void)?
    @ObservationIgnored var micDeviceChanged: (() -> Void)?
    @ObservationIgnored var silenceWatchChanged: (() -> Void)?
    @ObservationIgnored var meetingAutoStartChanged: (() -> Void)?
    @ObservationIgnored var autoUpdateCheckChanged: (() -> Void)?

    private static let micGainKey = "micGain"
    private static let systemGainKey = "systemGain"
    private static let hotkeysKey = "hotkeys"
    private static let calendarNamingKey = "calendarNaming"
    private static let appearanceStyleKey = "appearanceStyle"
    private static let echoRemovalKey = "echoRemoval"
    private static let micSensitivityAutoKey = "micSensitivityAuto"
    private static let micSensitivityKey = "micSensitivity"
    private static let micDeviceUIDKey = "micDeviceUID"
    private static let referenceFoldersKey = "referenceFolders"
    private static let agentSummaryConsentedKey = "agentSummaryConsented"
    private static let codeImpactConsentedKey = "codeImpactConsented"
    private static let codeImpactAgentKey = "codeImpactAgent"
    private static let summaryAgentModelsKey = "summaryAgentModels"
    private static let codeImpactAgentModelsKey = "codeImpactAgentModels"
    /// 要約と照合で同じモデル辞書を共有していた旧版からの移行用(agentModels)、
    /// さらに古い「照合だけにモデル設定があった旧版」の移行用(codeImpactModels)。
    private static let legacyAgentModelsKey = "agentModels"
    private static let legacyCodeImpactModelsKey = "codeImpactModels"
    private static let autoSummaryEngineKey = "autoSummaryEngine"
    private static let hotkeyGroupPickerKey = "hotkeyGroupPicker"
    private static let lastStartRecordKey = "lastStartRecord"
    private static let lastStartTranscribeKey = "lastStartTranscribe"
    private static let lastStartScreenKey = "lastStartScreen"
    /// 録画が加わる前の、録音/文字起こしの3通りを1つの文字列で持っていたキー。
    /// 初回の移行でだけ読む。
    private static let legacyStartModeKey = "lastSessionStartMode"
    /// 「無音が5分続いたら自動で終了」だった頃からのキー。挙動は確認ダイアログに
    /// 変わったが、ユーザーが選んだオン/オフは引き継ぐためキー名は変えない。
    private static let confirmStopOnSilenceKey = "autoStopOnSilence"
    private static let confirmStopOnClosingKey = "confirmStopOnClosing"
    private static let meetingAutoStartKey = "meetingAutoStart"
    private static let excludedMeetingsKey = "excludedMeetings"
    private static let excludedMeetingKeywordsKey = "excludedMeetingKeywords"
    private static let autoUpdateCheckKey = "autoUpdateCheck"
    private static let driveContentKey = "driveContent"
    private static let driveAutoExportKey = "driveAutoExport"
    private static let driveAutoTargetKey = "driveAutoTarget"

    private init() {
        let defaults = UserDefaults.standard
        micGain = defaults.object(forKey: Self.micGainKey) as? Double ?? 1.0
        systemGain = defaults.object(forKey: Self.systemGainKey) as? Double ?? 1.0
        calendarNaming = defaults.object(forKey: Self.calendarNamingKey) as? Bool ?? true
        appearanceStyle = defaults.string(forKey: Self.appearanceStyleKey)
            .flatMap(AppearanceStyle.init(rawValue:)) ?? .standard
        // かつての用語集(平文/構造化)の残骸を掃除する。
        defaults.removeObject(forKey: "glossary")
        defaults.removeObject(forKey: "glossaryEntries")
        echoRemoval = defaults.object(forKey: Self.echoRemovalKey) as? Bool ?? true
        micSensitivityAuto = defaults.object(forKey: Self.micSensitivityAutoKey) as? Bool ?? true
        micSensitivity = defaults.object(forKey: Self.micSensitivityKey) as? Double ?? 0.001
        micDeviceUID = defaults.string(forKey: Self.micDeviceUIDKey)
        agentSummaryConsented = defaults.object(forKey: Self.agentSummaryConsentedKey) as? Bool ?? false
        codeImpactConsented = defaults.object(forKey: Self.codeImpactConsentedKey) as? Bool ?? false
        codeImpactAgent = defaults.string(forKey: Self.codeImpactAgentKey)
            .flatMap(AgentCLI.init(rawValue:)) ?? .claude
        // 要約用と照合用のモデル辞書を別々に読む。両方とも未設定なら、旧共通辞書
        // (agentModels)からシード → それも無ければさらに旧「照合だけ」の辞書からシード。
        let savedSummaryModels = defaults.data(forKey: Self.summaryAgentModelsKey)
            .flatMap { try? JSONDecoder().decode([AgentCLI: String].self, from: $0) }
        let savedCodeImpactModels = defaults.data(forKey: Self.codeImpactAgentModelsKey)
            .flatMap { try? JSONDecoder().decode([AgentCLI: String].self, from: $0) }
        let legacyAgentModels = defaults.data(forKey: Self.legacyAgentModelsKey)
            .flatMap { try? JSONDecoder().decode([AgentCLI: String].self, from: $0) }
        let legacyCodeImpactOnlyModels = defaults.data(forKey: Self.legacyCodeImpactModelsKey)
            .flatMap { try? JSONDecoder().decode([AgentCLI: String].self, from: $0) }
        let seed = legacyAgentModels ?? legacyCodeImpactOnlyModels ?? [:]
        var initialSummaryModels = savedSummaryModels ?? seed
        var initialCodeImpactModels = savedCodeImpactModels ?? seed
        // 旧設定 → 新設定への初回移行時だけ、未設定の Claude を "sonnet" にする
        // (以前の既定を維持しつつ、Claude Code 側の既定モデル(Fable等)へ流されるのを防ぐ)。
        if savedSummaryModels == nil, Self.trimmed(initialSummaryModels[.claude]) == nil {
            initialSummaryModels[.claude] = "sonnet"
        }
        if savedCodeImpactModels == nil, Self.trimmed(initialCodeImpactModels[.claude]) == nil {
            initialCodeImpactModels[.claude] = "sonnet"
        }
        summaryAgentModels = initialSummaryModels
        codeImpactAgentModels = initialCodeImpactModels
        // 空文字("")は「明示的にオフ」の記録、キー未設定は「未設定=既定に落とす」と解釈する。
        // 既定は Apple Intelligence が使えるなら Apple Intelligence、そうでない機体(Intel Mac 等)は
        // 「オフ」にする(既定のまま黙って何も生成されない silent no-op を避ける)。
        // 未知の rawValue(将来のケース名変更などで来る想定)は「オフ」ではなく既定に落とす
        // (ユーザーが選んだエンジンを黙って消さない)。
        let defaultAutoSummaryEngine: SummaryEngine? =
            OnDeviceModel.unavailableReason() == nil ? .appleIntelligence : nil
        if let raw = defaults.object(forKey: Self.autoSummaryEngineKey) as? String {
            if raw.isEmpty {
                autoSummaryEngine = nil
            } else if let engine = SummaryEngine(rawValue: raw) {
                autoSummaryEngine = engine
            } else {
                autoSummaryEngine = defaultAutoSummaryEngine
            }
        } else {
            autoSummaryEngine = defaultAutoSummaryEngine
        }
        // 「既定グループ」は廃止した。残しておくと、ユーザーが選んでいないグループへ
        // セッションが溜まり続ける原因になるため、保存値ごと掃除する。
        defaults.removeObject(forKey: "defaultSessionGroup")
        hotkeyGroupPicker = defaults.object(forKey: Self.hotkeyGroupPickerKey) as? Bool ?? true
        let legacyStart = Self.legacyStartSelection(defaults.string(forKey: Self.legacyStartModeKey))
        let startRecord = defaults.object(forKey: Self.lastStartRecordKey) as? Bool ?? legacyStart.record
        let startTranscribe = defaults.object(forKey: Self.lastStartTranscribeKey) as? Bool
            ?? legacyStart.transcribe
        let startScreen = defaults.object(forKey: Self.lastStartScreenKey) as? Bool ?? false
        lastStartRecord = startRecord
        lastStartTranscribe = startTranscribe
        lastStartScreen = startScreen
        // 移行は一度きり。3つを新しいキーへ書き出して旧キーを消す
        // (init 内の代入では didSet が走らないため、ここで明示的に書く)。
        defaults.set(startRecord, forKey: Self.lastStartRecordKey)
        defaults.set(startTranscribe, forKey: Self.lastStartTranscribeKey)
        defaults.set(startScreen, forKey: Self.lastStartScreenKey)
        defaults.removeObject(forKey: Self.legacyStartModeKey)
        confirmStopOnSilence = defaults.object(forKey: Self.confirmStopOnSilenceKey) as? Bool ?? true
        confirmStopOnClosing = defaults.object(forKey: Self.confirmStopOnClosingKey) as? Bool ?? true
        meetingAutoStart = defaults.object(forKey: Self.meetingAutoStartKey) as? Bool ?? false
        autoUpdateCheck = defaults.object(forKey: Self.autoUpdateCheckKey) as? Bool ?? true
        driveContent = defaults.data(forKey: Self.driveContentKey)
            .flatMap { try? JSONDecoder().decode(DriveContentSelection.self, from: $0) }
            ?? DriveContentSelection()
        driveAutoExport = defaults.object(forKey: Self.driveAutoExportKey) as? Bool ?? false
        driveAutoTarget = defaults.data(forKey: Self.driveAutoTargetKey)
            .flatMap { try? JSONDecoder().decode(DriveAutoExportTarget.self, from: $0) }
            ?? DriveAutoExportTarget()
        excludedMeetingKeywords = defaults.stringArray(forKey: Self.excludedMeetingKeywordsKey) ?? []
        if let data = defaults.data(forKey: Self.excludedMeetingsKey),
            let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        {
            excludedMeetings = decoded
        } else {
            excludedMeetings = [:]
        }
        if let data = defaults.data(forKey: Self.referenceFoldersKey),
            let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        {
            referenceFolders = decoded
        } else {
            referenceFolders = [:]
        }
        if let data = defaults.data(forKey: Self.hotkeysKey),
            let decoded = try? JSONDecoder().decode([HotkeyAction: Hotkey].self, from: data)
        {
            hotkeys = decoded
        } else {
            hotkeys = [:]
        }
    }
}
