import SwiftUI

enum DetailScreenTab: Hashable {
    case main
    case chat
    case decisions
}

/// 詳細画面のタブ切り替え。標準はボタン列、クレイは溝と浮いた面で組んだ切り替え。
/// グループ・セッション・ライブの3画面で同じ見た目にするため、1箇所に集めている。
struct DetailTabBar<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    let clay: Bool

    var body: some View {
        if clay {
            HCClaySegmentedControl(options: options, selection: $selection)
                .padding(.horizontal, 22)
                .padding(.bottom, 14)
        } else {
            HStack(spacing: 6) {
                ForEach(options.indices, id: \.self) { index in
                    let option = options[index]
                    if selection == option.value {
                        Button(option.title) { selection = option.value }
                            .buttonStyle(.hcPrimary)
                            .controlSize(.small)
                    } else {
                        Button(option.title) { selection = option.value }
                            .buttonStyle(.hcSecondary)
                            .controlSize(.small)
                    }
                }
                Spacer()
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
    }
}

@MainActor var hasCodeImpactAgent: Bool { !AgentCLIDetector.shared.availableCLIs.isEmpty }

extension View {
    /// 選ばれていないタブを隠す。組み立ては残すので、スクロール位置や、隠れている間に届く
    /// 時刻ジャンプの要求も処理できる。
    func detailTabVisibility(_ visible: Bool) -> some View {
        opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
    }
}

struct CodeImpactChatTab: View {
    let model: AppModel
    let target: AppModel.CodeImpactTargetKind
    var active = true
    @State private var openedTarget: AppModel.CodeImpactTargetKind?

    var body: some View {
        ZStack {
            // 決定事項を読んでいる間も、同じ会議で入力途中の選択肢を保持する。
            if openedTarget == target, model.isCodeImpactTarget(target) {
                CodeImpactAskPane(model: model, active: active)
                    .id(target)
                    .disabled(!active)
                    .detailTabVisibility(active)
            }
        }
        .onChange(of: active ? target : nil, initial: true) { _, selected in
            guard let selected else { return }
            model.followCodeImpactTarget(selected)
            openedTarget = selected
        }
    }
}
