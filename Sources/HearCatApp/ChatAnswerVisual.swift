import SwiftUI

enum ChatAnswerVisual: Equatable {
    case points
    case timeline
    case bars([Double])

    private static let units: [String: Set<Substring>] = [
        "人数": ["人"], "件数": ["件"], "得票数": ["票"], "票数": ["票"],
        "時間": ["時間", "分", "秒"], "所要時間": ["時間", "分", "秒"], "日数": ["日"],
        "回数": ["回"], "費用": ["円"], "金額": ["円"], "価格": ["円"],
        "割合": ["%", "％"], "個数": ["個"], "台数": ["台"], "社数": ["社"], "枚数": ["枚"],
    ]

    init?(table: ChatAnswerTable) {
        guard table.headers.count == 2, (1...12).contains(table.rows.count),
            table.rows.allSatisfy({ $0.count == 2 && !$0[0].isEmpty && !$0[1].isEmpty })
        else { return nil }

        switch table.headers {
        case ["話題", "要点"]:
            self = .points
        case ["時期", "出来事"] where table.rows.count >= 2:
            self = .timeline
        default:
            guard table.headers.first == "項目", table.rows.count >= 2,
                let allowed = Self.units[table.headers[1]]
            else { return nil }
            let percent = table.headers[1] == "割合"
            var unit: Substring?
            var numbers: [Double] = []
            for row in table.rows {
                guard let match = row[1].wholeMatch(of: /([0-9]{1,15}(?:\.[0-9]{1,8})?)(件|人|票|回|分|秒|時間|円|%|％|個|台|社|日|枚)/),
                    allowed.contains(match.2), let number = Double(match.1), percent || unit == nil || match.2 == unit
                else { return nil }
                unit = match.2
                numbers.append(number)
            }
            guard let peak = numbers.max(), percent ? peak <= 100 : peak > 0 else { return nil }
            self = .bars(numbers.map { $0 / (percent ? 100 : peak) })
        }
    }
}

struct ChatAnswerVisualView: View {
    let table: ChatAnswerTable
    let visual: ChatAnswerVisual
    let markdown: (String) -> AttributedString

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch visual {
            case .points:
                ForEach(table.rows.indices, id: \.self) { index in
                    let row = table.rows[index]
                    VStack(alignment: .leading, spacing: 5) {
                        Text(markdown(row[0]))
                            .font(HCFont.style(.callout, weight: .semibold))
                            .foregroundStyle(HCSkinColor.accentText)
                        detail(row[1])
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .skinSurface(standardRadius: HCRadius.control)
                    .padding(.top, index == 0 ? 0 : 8)
                }
            case .timeline:
                ForEach(table.rows.indices, id: \.self) { index in
                    timelineRow(table.rows[index], last: index == table.rows.count - 1)
                }
            case .bars(let fractions):
                VStack(alignment: .leading, spacing: 15) {
                    HStack {
                        Text(markdown(table.headers[0]))
                        Spacer()
                        Text(markdown(table.headers[1]))
                    }
                    .font(HCFont.style(.caption1, weight: .semibold))
                    .foregroundStyle(HCSkinColor.textDim)
                    ForEach(table.rows.indices, id: \.self) { index in
                        bar(table.rows[index], fraction: fractions[index])
                    }
                }
                .padding(16)
                .skinSurface(standardRadius: HCRadius.control)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func detail(_ text: String) -> some View {
        Text(markdown(text))
            .font(HCFont.body)
            .foregroundStyle(HCSkinColor.textBody)
            .lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func timelineRow(_ row: [String], last: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(markdown(row[0]))
                .font(HCFont.style(.callout, weight: .semibold))
                .foregroundStyle(HCSkinColor.accentText)
            detail(row[1])
        }
        .padding(.bottom, last ? 0 : 18)
        .padding(.leading, 26)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .topLeading) {
            ZStack(alignment: .top) {
                if !last {
                    Rectangle().fill(HCSkinColor.accentStroke.opacity(0.45))
                        .frame(width: 1.5)
                        .offset(y: 8)
                }
                Circle().fill(HCSkinColor.accentText)
                    .frame(width: 9, height: 9)
                    .padding(.top, 4)
            }
            .padding(.leading, 3)
        }
    }

    private func bar(_ row: [String], fraction: Double) -> some View {
        VStack(spacing: 6) {
            let number = Text(row[1]).monospacedDigit()
                .font(HCFont.style(.callout, weight: .semibold))
                .foregroundStyle(HCSkinColor.textPrimary)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    detail(row[0]).fixedSize()
                    Spacer(minLength: 0)
                    number.fixedSize()
                }
                VStack(alignment: .leading, spacing: 3) {
                    detail(row[0])
                    number.fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            GeometryReader { geometry in
                Capsule().fill(HCSkinColor.accentStroke.opacity(0.12))
                    .overlay(alignment: .leading) {
                        Capsule().fill(HCSkinColor.accentText)
                            .frame(width: geometry.size.width * fraction)
                    }
            }
            .frame(height: 7)
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }
}
