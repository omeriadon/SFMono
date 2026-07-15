import Foundation

enum FontFamily: String, CaseIterable, Identifiable {
    case sfMono
    case sfPro
    case sfCompactRounded

    var id: Self { self }

    var title: String {
        switch self {
        case .sfMono:
            "SF Mono"
        case .sfPro:
            "SF Pro"
        case .sfCompactRounded:
            "SF Compact Rounded"
        }
    }
}
