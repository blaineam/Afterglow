// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Where a person may send a tracker recording. The ONLY place an address is configured.
///
/// TODO(owner): set `address` to the mailbox that should receive recordings. It is left unset on
/// purpose (nothing is invented here). While it is nil the app offers only the plain system
/// share sheet, and no "Send to developer" path exists. Nothing is ever sent automatically
/// either way: the address only prefills a mail the person still has to send themselves.
public enum DeveloperContact {
    public static let address: String? = nil

    /// The subject and the opening of the mail body that "Send to developer" prefills.
    public static let subject = "Afterglow tracker recording"
    public static let body = "This is a tracker recording I chose to send. The archive holds a manifest.json that lists exactly what is inside."

    /// The address when it is set and has the shape of one (one "@", text either side, no spaces).
    public static func resolved(_ candidate: String? = address) -> String? {
        guard let c = candidate?.trimmingCharacters(in: .whitespaces), !c.isEmpty, !c.contains(" "),
              c.split(separator: "@", omittingEmptySubsequences: false).count == 2,
              let at = c.firstIndex(of: "@"), c.index(after: at) < c.endIndex, c.startIndex < at,
              c[c.index(after: at)...].contains(".") else { return nil }
        return c
    }

    /// Mail attachments beyond this are not offered through the mail composer (mail servers
    /// refuse them); the share sheet is offered instead.
    public static let mailAttachmentLimitBytes: Int64 = 20 << 20

    public struct Offer: Equatable, Sendable {
        /// "Send to developer" is offered at all (an address is configured).
        public var sendToDeveloper: Bool
        /// ...and the mail composer can carry the archive as an attachment (it is small enough).
        public var composeWithAttachment: Bool
    }

    public static func offer(archiveBytes: Int64, address: String? = address) -> Offer {
        let have = resolved(address) != nil
        return Offer(sendToDeveloper: have, composeWithAttachment: have && archiveBytes <= mailAttachmentLimitBytes)
    }
}
