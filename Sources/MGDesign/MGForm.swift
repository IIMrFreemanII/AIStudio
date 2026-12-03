import SwiftUI

// Form, Section and FormRow: settings on the grouped background, sections as cards (radius 10) with 0.5 pt hairlines
// between rows, headers in callout and footers in subheadline.

/// A scrolling column of sections on the grouped background (at most `maxWidth` wide, centred).
package struct MGForm<Content: View>: View {
    package var maxWidth: CGFloat = 600
    package var padding: CGFloat = MGSpace.lg
    @ViewBuilder package var content: Content

    package init(maxWidth: CGFloat = 600, padding: CGFloat = MGSpace.lg, @ViewBuilder content: () -> Content) {
        self.maxWidth = maxWidth; self.padding = padding; self.content = content()
    }

    package var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MGSpace.xl) { content }
                .padding(padding)
                .frame(maxWidth: maxWidth)
                .frame(maxWidth: .infinity)
        }
        .mgScrollIndicators()
        .scrollContentBackground(.hidden)
        .background(MG.groupedBackground)
    }
}

/// A card of rows: each direct child is a row, separated by hairlines.
package struct MGSection<Content: View, Header: View, Footer: View>: View {
    @ViewBuilder package var content: Content
    @ViewBuilder package var header: Header
    @ViewBuilder package var footer: Footer

    package init(@ViewBuilder content: () -> Content, @ViewBuilder header: () -> Header, @ViewBuilder footer: () -> Footer) {
        self.content = content(); self.header = header(); self.footer = footer()
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
                .font(.mgCallout)
                .foregroundStyle(MG.secondaryLabel)
                .padding(.horizontal, 10)
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(rows) { row in
                        if row.id != rows.first?.id { MGDivider().padding(.leading, 12) }
                        row
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .frame(minHeight: 32)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous).fill(MG.card))
            .mgHairline(RoundedRectangle(cornerRadius: MGRadius.lg, style: .continuous))
            footer
                .font(.mgSubheadline)
                .foregroundStyle(MG.secondaryLabel)
                .padding(.horizontal, 10)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension MGSection where Header == EmptyView, Footer == EmptyView {
    package init(@ViewBuilder content: () -> Content) {
        self.content = content()
        self.header = EmptyView()
        self.footer = EmptyView()
    }
}

extension MGSection where Header == Text, Footer == EmptyView {
    package init(_ title: String, @ViewBuilder content: () -> Content) {
        self.content = content()
        self.header = Text(title)
        self.footer = EmptyView()
    }
}

extension MGSection where Footer == EmptyView {
    package init(@ViewBuilder content: () -> Content, @ViewBuilder header: () -> Header) {
        self.content = content()
        self.header = header()
        self.footer = EmptyView()
    }
}

extension MGSection where Header == EmptyView {
    package init(@ViewBuilder content: () -> Content, @ViewBuilder footer: () -> Footer) {
        self.content = content()
        self.header = EmptyView()
        self.footer = footer()
    }
}

extension MGSection where Header == Text {
    package init(_ title: String, @ViewBuilder content: () -> Content, @ViewBuilder footer: () -> Footer) {
        self.content = content()
        self.header = Text(title)
        self.footer = footer()
    }
}

/// A row with a label on the leading side and its control trailing.
package struct MGFormRow<Control: View>: View {
    package let label: String
    @ViewBuilder package var control: Control

    package init(_ label: String, @ViewBuilder control: () -> Control) {
        self.label = label
        self.control = control()
    }

    package var body: some View {
        HStack(spacing: 8) {
            Text(label).foregroundStyle(MG.label)
                .layoutPriority(1)  // a wide control shrinks, not the label ("GP Us" on two lines)
            Spacer(minLength: 8)
            control
        }
    }
}
