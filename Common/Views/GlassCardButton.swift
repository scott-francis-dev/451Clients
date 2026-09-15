//
//  GlassCardButton.swift
//  451Clients
//
//  A card-shaped button used by the witness and validate flows.
//
//  Was declared inside each app's `ValidateRequestFlowView.swift`, byte-identical in both, while
//  `Common/Views/WitnessFlowView.swift` already called it — so the shared layer depended on a type
//  only the app targets defined. Lifted here so Common resolves it on its own.
//

import SwiftUI

struct GlassCardButton: View {
    let title: String
    let subtitle: String
    let color: Color
    let action: () -> Void
    
    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 20) {
                ZStack {
                    Circle().fill(color.opacity(0.16)).frame(width: 44, height: 44)
                    Image(systemName: iconName).foregroundColor(color).font(.system(size: 24, weight: .bold))
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline).foregroundColor(.primary)
                    Text(subtitle).font(.footnote).foregroundColor(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundColor(.gray)
            }
            .padding(18)
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(color: color.opacity(0.10), radius: 8, x: 0, y: 6)
        }
    }
    
    // Choose icon based on title (simple heuristic)
    private var iconName: String {
        if title.contains("Integrity") { return "checkmark.shield" }
        if title.contains("Author") { return "person.crop.circle.badge.checkmark" }
        if title.contains("Human-to-Persona") { return "person.text.rectangle" }
        if title.contains("Witness") { return "quote.bubble" }
        return "doc"
    }
}
