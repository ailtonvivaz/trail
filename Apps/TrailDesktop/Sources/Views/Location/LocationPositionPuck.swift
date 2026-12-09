import SwiftUI

/// Like Maps: a white disc with the tint inside; an arrow along the travel while moving, a dot at rest.
struct LocationPositionPuck: View {
    let heading: Double?

    var body: some View {
        ZStack {
            Circle()
                .fill(.white)
                .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
            if let heading {
                Image(systemName: "location.north.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.tint)
                    .rotationEffect(.degrees(heading))
                    .accessibilityHidden(true)
            } else {
                Circle()
                    .fill(.tint)
                    .padding(4)
            }
        }
        .frame(width: 24, height: 24)
    }
}
