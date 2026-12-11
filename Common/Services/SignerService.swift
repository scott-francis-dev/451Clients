//
//  SignerService.swift
//  451Wallet
//
//  Created by User451 on 4/25/25.
//


import Foundation
import CryptoKit

struct SignerService {
    
    /// Hashes the input data with SHA-256.
    static func hashDocument(data: Data) -> Data {
        let hash = SHA256.hash(data: data)
        return Data(hash)
    }
    
    /// Signs the given hash as a persona. The device must hold that persona's key.
    static func signHash(hash: Data, personaId: String) throws -> Data {
        try SecureEnclaveKeyStore.sign(hash, for: personaId)
    }
    
    /// Signs raw document data as a persona.
    static func signDocument(data: Data, personaId: String) throws -> (hash: Data, signature: Data) {
        let hash = hashDocument(data: data)
        let signature = try signHash(hash: hash, personaId: personaId)
        return (hash, signature)
    }
    
    /// Embeds signatures into a JSON document.
    static func embedSignaturesInJSON(jsonData: Data, documentSignature: Data, personaSignature: Data) throws -> Data {
        guard var jsonObject = try JSONSerialization.jsonObject(with: jsonData, options: []) as? [String: Any] else {
            throw NSError(domain: "SignerService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON structure"])
        }
        
        jsonObject["_signatures"] = [
            "documentSignature": documentSignature.base64EncodedString(),
            "personaSignature": personaSignature.base64EncodedString()
        ]
        
        return try JSONSerialization.data(withJSONObject: jsonObject, options: [.prettyPrinted])
    }
}
