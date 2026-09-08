//
//  OneTimePersonaData.swift
//  451Clients
//
//  The payload a deep link or scanned QR code can carry to prefill persona creation, when
//  somebody has been asked to sign one document and does not have a persona yet.
//
//  Moved out of Signator's RootView.swift when PersonaCreationView became shared: the view
//  takes this as a `prefilledData` argument, so it has to live where both app targets can
//  see it. Nothing about the type was Signator-specific.
//

import Foundation

struct OneTimePersonaData: Codable {
    let name: String?
    let givenName: String?
    let address: Address?
    let email: String?
    let ssn: String?
    let documentID: String?
    let requestID: String?

    struct Address: Codable {
        let street: String?
        let city: String?
        let state: String?
        let zip: String?
        let country: String?
    }
}
