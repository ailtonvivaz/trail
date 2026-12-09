import SwiftUI

/// The sidebar footer offers: a `CardDeck` of `SidebarFooterCard`s.
struct SidebarFooterDeck: View {
    var items: [SidebarFooterItem]
    /// Forgets a dismissed offer (called when its flight ends).
    var dismiss: (String) -> Void

    var body: some View {
        CardDeck(items: items, dismiss: dismiss) { item, flyOut in
            SidebarFooterCard(item: item, dismiss: flyOut)
        }
    }
}
