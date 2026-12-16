import SuiteDesign
import SuiteTestSupport
import SwiftUI
import Testing

@MainActor
@Test("a search field is a capsule in the macOS 26 look and a rounded rectangle in the macOS 15 look")
func searchFieldShape() {
    let rect = CGRect(x: 0, y: 0, width: 160, height: 24)
    #expect(SearchField<EmptyView>.shape(for: .glass).path(in: rect) == Capsule().path(in: rect))
    #expect(
        SearchField<EmptyView>.shape(for: .material).path(in: rect)
            == RoundedRectangle(cornerRadius: Radius.field).path(in: rect))
}

@MainActor
@Test("a search field lays out its field with and without text, in both looks")
func searchFieldLayout() {
    for style in [ChromeStyle.glass, .material] {
        for text in ["", "orders"] {
            let field = SearchField(text: .constant(text), clearLabel: "Clear", style: style) {
                TextField("Search", text: .constant(text))
            }
            let host = snapshotHost(field, size: CGSize(width: 200, height: 40), appearance: .light)
            #expect(host.fittingSize.height > 0)
        }
    }
}
