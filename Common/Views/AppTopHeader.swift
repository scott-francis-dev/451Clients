//
//  AppTopHeader.swift
//  451Clients
//
//  Top-of-screen header for the shared standalone flows.
//
//  Was a twin, and a divergent one: thesis drew its wordmark, Signator drew "WALLET" over the
//  date and took trailing content. Because `Common/Views/WitnessFlowView.swift` calls
//  `AppTopHeader()` and compiles into both targets, each app silently bound that call to its own
//  copy — the shared layer depending on a type only the app targets defined.
//
//  Collapsing to either copy would have put one app's chrome in the other. The branding is a real
//  difference, so it is expressed rather than erased: `ClientApp` is already injected for exactly
//  this ("so shared UI can adapt"), and the header reads it. Signator's generic signature is kept
//  because it is the superset — `AppTopHeader()` still resolves via the defaulted trailing closure.
//

import SwiftUI

private let appTopHeaderDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateStyle = .long
    return formatter
}()

struct AppTopHeader<Trailing: View>: View {
    @Environment(\.clientApp) private var clientApp

    let trailing: () -> Trailing

    init(@ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }) {
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            switch clientApp {
            case .thesis:
                Text("thesis")
                    .font(.custom("Courier New", size: 24))
                    .fontWeight(.bold)
                    .tracking(8)
                    .foregroundColor(.primary)
                    .textCase(.lowercase)
            case .signator:
                VStack(alignment: .leading, spacing: 2) {
                    Text("WALLET")
                        .font(.system(.title3, design: .rounded))
                        .fontWeight(.bold)
                        .foregroundColor(.secondary)
                        .kerning(2)
                        .textCase(.uppercase)
                    Text(appTopHeaderDateFormatter.string(from: Date()))
                        .font(.subheadline)
                        .foregroundColor(.gray)
                }
            }
            Spacer()
            trailing()
                .font(.headline)
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 8)
    }
}

#Preview {
    VStack(spacing: 24) {
        AppTopHeader().environment(\.clientApp, .thesis)
        AppTopHeader().environment(\.clientApp, .signator)
        AppTopHeader {
            Image(systemName: "gearshape")
        }
        .environment(\.clientApp, .signator)
    }
}
