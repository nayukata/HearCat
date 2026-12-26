import SwiftUI

struct ChatAnswerTable: Equatable {
    let headers: [String]
    let rows: [[String]]
    let markdown: String

    static func parse(_ lines: [Substring], at start: Int) -> ChatAnswerTable? {
        guard lines.indices.contains(start), lines.count - start >= 3,
            let headers = cells(lines[start]), (2...6).contains(headers.count),
            headers.allSatisfy({ !$0.isEmpty }),
            let divider = cells(lines[start + 1]), divider.count == headers.count,
            divider.allSatisfy({ $0.wholeMatch(of: /^:?-{3,}:?$/) != nil })
        else { return nil }

        var end = start + 2
        var rows: [[String]] = []
        while end < lines.count, let row = cells(lines[end]), row.count == headers.count {
            rows.append(row)
            end += 1
        }
        guard !rows.isEmpty else { return nil }
        return ChatAnswerTable(
            headers: headers, rows: rows, markdown: lines[start..<end].joined(separator: "\n"))
    }

    private static func cells(_ line: Substring) -> [String]? {
        let text = line.trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("|"), text.hasSuffix("|"), text.count > 2 else { return nil }
        var result: [String] = []
        var value = ""
        var escaped = false
        for character in text.dropFirst() {
            if escaped {
                if character != "|" { value.append("\\") }
                value.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "|" {
                result.append(value.trimmingCharacters(in: .whitespaces))
                value = ""
            } else {
                value.append(character)
            }
        }
        return value.isEmpty ? result : nil
    }
}

extension EnvironmentValues {
    @Entry var revealChatTableRows = false
}

struct ChatAnswerTableView: View {
    @Environment(\.revealChatTableRows) private var revealAll
    let table: ChatAnswerTable
    let markdown: (String) -> AttributedString
    @State private var expanded = false
    @State private var compact = false
    private let previewCount = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !compact {
                line(table.headers, header: true)
                    .background(HCSkinColor.accentStroke.opacity(0.12))
            }
            ForEach(0..<(expanded || revealAll ? table.rows.count : min(previewCount, table.rows.count)), id: \.self) { index in
                if !compact || index > 0 { Rectangle().fill(HCSkinColor.divider).frame(height: 1) }
                if compact {
                    card(table.rows[index])
                } else {
                    line(table.rows[index], header: false)
                }
            }
            if table.rows.count > previewCount && !revealAll {
                Rectangle().fill(HCSkinColor.divider).frame(height: 1)
                Button {
                    expanded.toggle()
                } label: {
                    Label(expanded ? "折りたたむ" : "残りの\(table.rows.count - previewCount)件を表示",
                          systemImage: expanded ? "chevron.up" : "chevron.down")
                        .font(HCFont.callout)
                        .foregroundStyle(HCSkinColor.accentText)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Bool.self) { geometry in
            geometry.size.width < CGFloat(table.headers.count) * 119
        } action: { compact = $0 }
        .clipShape(HCRadius.shape(HCRadius.control))
        .skinSurface(standardRadius: HCRadius.control)
    }

    private func line(_ cells: [String], header: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ForEach(cells.indices, id: \.self) { index in
                Group {
                    if header {
                        heading(cells[index])
                    } else {
                        value(cells[index], column: index)
                            .accessibilityLabel(Text("\(markdown(table.headers[index]))、\(markdown(cells[index]))"))
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func card(_ cells: [String]) -> some View {
        Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 6) {
            ForEach(cells.indices, id: \.self) { index in
                GridRow {
                    heading(table.headers[index])
                        .frame(maxWidth: 104, alignment: .leading)
                    value(cells[index], column: index)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(12)
    }

    private func heading(_ title: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            switch title {
            case "担当", "担当者": Image(systemName: "person")
            case "期限", "締切", "期日": Image(systemName: "calendar")
            case "作業", "タスク", "対応内容": Image(systemName: "checklist")
            case "状態", "進捗": Image(systemName: "circle.dotted")
            default: EmptyView()
            }
            Text(markdown(title)).fixedSize(horizontal: false, vertical: true)
        }
        .font(HCFont.style(.caption1, weight: .semibold))
        .foregroundStyle(HCSkinColor.accentText)
    }

    private func statusSymbol(_ value: String) -> (icon: String, color: Color) {
        switch value {
        case "完了", "対応済み", "決定", "決定済み": ("checkmark.circle.fill", .green)
        case "対応中", "進行中", "作業中": ("circle.lefthalf.filled", .blue)
        case "未決", "確認待ち", "保留", "検討中": ("clock", .orange)
        default: ("circle", .secondary)
        }
    }

    @ViewBuilder
    private func value(_ text: String, column: Int) -> some View {
        if ["状態", "進捗"].contains(table.headers[column]), !text.isEmpty {
            let symbol = statusSymbol(text)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: symbol.icon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(symbol.color)
                    .accessibilityHidden(true)
                Text(markdown(text))
                    .font(HCFont.style(.callout, weight: .medium))
                    .foregroundStyle(HCSkinColor.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(symbol.color.opacity(0.13), in: RoundedRectangle(cornerRadius: 8))
        } else {
            Text(markdown(text))
                .font(HCFont.body)
                .foregroundStyle(column == 0 ? HCSkinColor.textPrimary : HCSkinColor.textBody)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
