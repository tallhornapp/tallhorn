import BisonAXID
import BisonFeatures
import SuiteDesign
import SwiftUI

/// How long a request has been running, from 2 s on (QA F-M5-10: the status kept the previous result's numbers):
/// "0:05", read out as "5 seconds".
struct ElapsedLabel: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { context in
            let seconds = max(0, Int(context.date.timeIntervalSince(since)))
            Text(seconds >= 2 ? Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond)) : "")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .accessibilityLabel(
                    Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds], width: .wide))
                )
                // Nothing shows for the first 2 s, so nothing is read either ("0 seconds").
                .accessibilityHidden(seconds < 2)
        }
    }
}

/// Go to Page (DOC-04, QA F-M5-3): a page number, checked against the page count when it's known.
struct GoToPageView: View {
    let model: DocumentsModel
    @State private var text = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: Spacing.s) {
            Text(String(localized: "documents.page", defaultValue: "Page"))
            TextField(
                String(localized: "documents.pageNumber", defaultValue: "Page number"), text: $text,
                prompt: Text(verbatim: "\(model.pageNumber)")
            )
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .frame(width: 64)
            .focused($isFocused)
            .onSubmit(go)
            .accessibilityIdentifier(AXID.Documents.goToPageField)
            if let count = model.pageCount {
                Text(String(localized: "documents.ofPages", defaultValue: "of \(count)")).foregroundStyle(.secondary)
            }
            Button(String(localized: "documents.go", defaultValue: "Go"), action: go)
                .keyboardShortcut(.defaultAction)
                .disabled(Self.page(text, of: model.lastPossiblePage) == nil)
                .accessibilityIdentifier(AXID.Documents.goToPage)
        }
        .padding(Spacing.m)
        .onAppear { isFocused = true }
    }

    /// The page typed, when it's a page there is.
    static func page(_ text: String, of count: Int?) -> Int? {
        guard let number = Int(text.trimmingCharacters(in: .whitespaces)), number >= 1 else { return nil }
        if let count, number > count { return nil }
        return number
    }

    private func go() {
        guard let number = Self.page(text, of: model.lastPossiblePage) else { return }
        Task { await model.goToPage(number) }
    }
}
