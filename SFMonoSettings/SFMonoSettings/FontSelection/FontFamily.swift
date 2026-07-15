import Foundation

enum FontFamily: String, CaseIterable, Identifiable {
    case sfMono
    case sfPro
    case sfProRounded

    var id: Self { self }

    var title: String {
        switch self {
        case .sfMono:
            "SF Mono"
        case .sfPro:
            "SF Pro"
        case .sfProRounded:
            "SF Pro Rounded"
        }
    }
}
