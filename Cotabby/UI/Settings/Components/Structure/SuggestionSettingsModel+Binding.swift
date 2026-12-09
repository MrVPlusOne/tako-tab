import SwiftUI

extension SuggestionSettingsModel {
    /// A two-way binding for a control that edits one preference. Reads come straight from `data`
    /// and writes go through `set`, so a control can never bypass the normalization and persistence
    /// it owns. Lives in the UI layer so the model itself stays free of SwiftUI.
    func binding<Value: Equatable>(_ path: WritableKeyPath<SuggestionSettingsData, Value>) -> Binding<Value> {
        Binding(
            get: { self.data[keyPath: path] },
            set: { self.set(path, $0) }
        )
    }
}
