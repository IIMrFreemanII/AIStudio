import SwiftUI

/// A side panel's title row: the title, then its buttons (icon style) on the trailing side.
package struct PanelHeader<Trailing: View>: View {
    package let title: String
    @ViewBuilder package var trailing: Trailing

    package init(title: String, @ViewBuilder trailing: () -> Trailing) {
        self.title = title; self.trailing = trailing()
    }

    package var body: some View {
        HStack(spacing: 8) {
            Text(title).font(.mgHeadline)
            Spacer()
            trailing
        }
        .buttonStyle(.mg(.icon))
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .frame(height: 40)
    }
}
