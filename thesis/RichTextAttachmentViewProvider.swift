import Foundation

// Helper keys for attachment userInfo so the codec and editor agree.
enum AttachmentUserInfoKeys {
    static let objectId = "objectId"
    static let objectKind = "objectKind"
    /// Marks an attachment standing in for an `Inline.unknown` — an inline form written by a
    /// newer client. Holds its payload as a JSON string so the editor can put it back exactly as
    /// it found it instead of deleting what it cannot draw.
    static let unknownInlinePayload = "unknownInlinePayload"
}

// In future iteration, we can add platform-specific NSTextAttachmentViewProvider subclasses
// that host SwiftUI views inline based on objectKind/objectId.
