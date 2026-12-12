import Foundation
import Observation

@MainActor
@Observable
final class FontPreferenceStore {
    private static let preferenceKey = "FontFamily"
    private static let notificationName = Notification.Name(
        "com.omeriadon.SFMonoSettings.fontFamilyChanged"
    )

    var selection: FontFamily {
        didSet {
            saveSelection()
        }
    }

    init() {
        let storedValue = UserDefaults.standard.string(forKey: Self.preferenceKey)
        selection = FontFamily(rawValue: storedValue ?? "") ?? .sfMono
    }

    private func saveSelection() {
        UserDefaults.standard.set(selection.rawValue, forKey: Self.preferenceKey)
        UserDefaults.standard.synchronize()
        // Sandboxed apps read the choice from here, since they can't read these defaults.
        try? selection.rawValue.write(
            toFile: "/private/var/ammonia/core/tweaks/.sfmono-font",
            atomically: true,
            encoding: .utf8
        )
        DistributedNotificationCenter.default().post(
            name: Self.notificationName,
            object: nil
        )
    }
}
