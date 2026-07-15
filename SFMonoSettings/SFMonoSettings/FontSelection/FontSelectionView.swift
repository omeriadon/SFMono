import SwiftUI

struct FontSelectionView: View {
    @State private var store = FontPreferenceStore()

    var body: some View {
        @Bindable var store = store

        Form {
            Picker("Font", selection: $store.selection) {
                ForEach(FontFamily.allCases) { family in
                    Text(family.title)
                        .tag(family)
                }
            }
            .pickerStyle(.radioGroup)
        }
        .formStyle(.grouped)
        .frame(width: 360)
    }
}
