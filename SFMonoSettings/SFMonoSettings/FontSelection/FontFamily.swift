import Foundation

enum FontFamily: String, CaseIterable, Identifiable {
    case sfMono
    case sfPro
    case sfProRounded
    case sfCompactRounded

    var id: Self { self }

    var title: String {
        switch self {
        case .sfMono:
            "SF Mono"
        case .sfPro:
            "SF Pro"
        case .sfProRounded:
            "SF Pro Rounded"
        case .sfCompactRounded:
            "SF Compact Rounded"
        }
    }
}
