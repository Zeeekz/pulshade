import Foundation
import CryptoKit

/// Someone reporting another account. The subject's key lets the operator act on the account itself.
public struct ReportCard: Codable, Equatable, Sendable {
    public var subjectKey: Data
    public var subjectHandle: String?
    public var subjectName: String
    public var reason: String
    public var details: String
    public var reporterHandle: String?

    public init(subjectKey: Data, subjectHandle: String?, subjectName: String, reason: String, details: String,
                reporterHandle: String?) {
        self.subjectKey = subjectKey
        self.subjectHandle = subjectHandle
        self.subjectName = subjectName
        self.reason = reason
        self.details = details
        self.reporterHandle = reporterHandle
    }
}

/// Where reports go: the Pulshade Admin app's mailbox, published through the relay.
public struct ReportInbox: Codable, Equatable, Sendable {
    public var sendID: String
    public var agreementKey: String
    public var signingKey: String
    /// The admin key's signature over the three above, so a relay can't swap in a mailbox of its own. It leaves the
    /// ML-KEM key out: apps up to 1.1 check it as they know the mailbox, without that key.
    public var sig: String?
    /// The ML-KEM-768 key reports are sealed to as well as the X25519 one (base64). Admin apps from before leave it out.
    public var kemKey: String?
    /// When the admin app published this mailbox (seconds since 1970), later each time it publishes; it publishes
    /// again every few weeks. An app uses none older than the newest it has seen, and none older than `life`
    /// (`isCurrent`). So a relay that goes back to a mailbox the admin app has since replaced (one whose keys were
    /// given up, say) is refused by every phone that has seen the new one, and by every phone once the old one is
    /// `life` old.
    public var issued: Int?
    /// The admin key's signature over everything, the ML-KEM key and the date included, so a relay can't swap that key,
    /// take it off, or change the date.
    public var kemSig: String?

    public init(sendID: String, agreementKey: String, signingKey: String, sig: String? = nil, kemKey: String? = nil,
                issued: Int? = nil, kemSig: String? = nil) {
        self.sendID = sendID
        self.agreementKey = agreementKey
        self.signingKey = signingKey
        self.sig = sig
        self.kemKey = kemKey
        self.issued = issued
        self.kemSig = kemSig
    }

    public static func signedPart(_ inbox: ReportInbox) -> Data {
        Data("pulshade.inbox.v1".utf8) + Data(inbox.sendID.utf8) + Data([0]) + Data(inbox.agreementKey.utf8) + Data([0])
            + Data(inbox.signingKey.utf8)
    }

    /// What `kemSig` signs. (Every part is base64 or a label, so the zero bytes between them can't be mistaken.)
    public static func signedPartPQ(_ inbox: ReportInbox) -> Data {
        let parts = [inbox.sendID, inbox.agreementKey, inbox.signingKey, inbox.kemKey ?? "", inbox.issued.map(String.init) ?? ""]
        var signed = Data("pulshade.inbox.v2".utf8)
        for (n, part) in parts.enumerated() {
            if n > 0 { signed.append(0) }
            signed.append(Data(part.utf8))
        }
        return signed
    }

    /// Signs both parts with the admin key.
    public mutating func sign(with admin: Curve25519.Signing.PrivateKey) throws {
        sig = try admin.signature(for: Self.signedPart(self)).base64EncodedString()
        kemSig = kemKey == nil ? nil : try admin.signature(for: Self.signedPartPQ(self)).base64EncodedString()
    }

    /// Published by the admin app whose key this build carries.
    public func isGenuine(adminKey: Data?) -> Bool {
        guard let adminKey, Data(base64Encoded: signingKey) == adminKey,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: adminKey),
              let sig = sig.flatMap({ Data(base64Encoded: $0) }) else { return false }
        return key.isValidSignature(sig, for: Self.signedPart(self))
    }

    /// The two keys a report is sealed to and when the mailbox was published, if this mailbox is the admin app's
    /// (`isGenuine`) and carries an ML-KEM key and a date the admin key signed. Nil otherwise: a report is never sealed
    /// to the X25519 key alone, so a mailbox with its ML-KEM key taken off gets none.
    public func sealingKeys(adminKey: Data?) -> (agreement: Data, kem: Data, issued: Int)? {
        guard isGenuine(adminKey: adminKey), let adminKey, let key = try? Curve25519.Signing.PublicKey(rawRepresentation: adminKey),
              let agreement = Data(base64Encoded: agreementKey), agreement.count == 32,
              let kem = kemKey.flatMap({ Data(base64Encoded: $0) }), (try? MLKEM768.PublicKey(rawRepresentation: kem)) != nil,
              let issued, issued > 0,
              let sig = kemSig.flatMap({ Data(base64Encoded: $0) }), key.isValidSignature(sig, for: Self.signedPartPQ(self))
        else { return nil }
        return (agreement, kem, issued)
    }

    /// How far ahead of this device's clock a mailbox's date may be. One dated later is not used, and so not remembered:
    /// a date far in the future, once remembered, would shut out every mailbox published after it.
    public static let clockSkew = 86_400

    /// How long a published mailbox is used. The admin app publishes it again, with a new date, well before
    /// (`republishAfter`), so one this old is one the admin app has stopped vouching for, or one a relay kept back.
    public static let life = 90 * 86_400
    /// How old its last published mailbox may get before the admin app publishes it again.
    public static let republishAfter = 30 * 86_400

    /// Whether a mailbox published at `issued` may be used by a device that has seen one published at `newest`: not
    /// older than that one, not older than `life`, and not dated more than a day ahead.
    public static func isCurrent(_ issued: Int, newest: Int?, now: Date = Date()) -> Bool {
        let now = Int(now.timeIntervalSince1970)
        return issued >= (newest ?? 0) && issued > now - life && issued <= now + clockSkew
    }
}

/// A report sealed to the admin app's reports keys from a throwaway key, so only the admin app can open it and
/// nothing in it says who sent it.
///
/// `"pulshade.report.v3" | throwaway X25519 key | ML-KEM-768 ciphertext | ChaChaPoly box`. The box's key comes from the
/// X25519 secret and the ML-KEM secret together, so it takes breaking both to open one: a report recorded today
/// stays shut to someone who later breaks elliptic curves alone. The box holds the length and the report padded to
/// whole KiB, so its size says little about what it says.
///
/// Apps up to 1.1 seal to the X25519 key alone (`"pulshade.report.v2" | throwaway X25519 key | ChaChaPoly box`). Those
/// are still opened; nothing here sends one.
public enum ReportSeal {
    static let label = Data("pulshade.report.v2".utf8)
    static let labelPQ = Data("pulshade.report.v3".utf8)
    static let kemCiphertextSize = 1_088

    public enum Failure: Error { case notAReport, unreadable }

    public static func seal(_ card: ReportCard, to recipient: Data, kem: Data) throws -> Data {
        let them = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: recipient)
        let encapsulation = try MLKEM768.PublicKey(rawRepresentation: kem).encapsulate()
        let mine = Curve25519.KeyAgreement.PrivateKey()
        let key = keyPQ(try mine.sharedSecretFromKeyAgreement(with: them), encapsulation.sharedSecret,
                        ephemeral: mine.publicKey.rawRepresentation, recipient: recipient, ciphertext: encapsulation.encapsulated)
        return labelPQ + mine.publicKey.rawRepresentation + encapsulation.encapsulated
            + (try ChaChaPoly.seal(try framed(card), using: key)).combined
    }

    /// As apps up to 1.1 seal: to the X25519 key alone. Nothing in the app sends one; it is here so tests can check
    /// that their reports still open.
    public static func sealClassical(_ card: ReportCard, to recipient: Data) throws -> Data {
        let them = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: recipient)
        let mine = Curve25519.KeyAgreement.PrivateKey()
        let key = try mine.sharedSecretFromKeyAgreement(with: them)
            .hkdfDerivedSymmetricKey(using: SHA256.self, salt: mine.publicKey.rawRepresentation + recipient, sharedInfo: label, outputByteCount: 32)
        return label + mine.publicKey.rawRepresentation + (try ChaChaPoly.seal(try framed(card), using: key)).combined
    }

    /// Whether a sealed report was sealed to both keys (`seal`) and not to the X25519 key alone.
    public static func isHybrid(_ blob: Data) -> Bool { Data(blob.prefix(labelPQ.count)) == labelPQ }

    /// Opens a report. `kem` is the ML-KEM key the mailbox publishes; without it only reports from apps up to 1.1 open.
    public static func open(_ blob: Data, with mine: Curve25519.KeyAgreement.PrivateKey, kem: MLKEM768.PrivateKey? = nil) throws -> ReportCard {
        let blob = Data(blob)
        guard blob.count > label.count + 32 else { throw Failure.notAReport }
        let framed: Data
        if blob.prefix(labelPQ.count) == labelPQ {
            guard let kem else { throw Failure.unreadable }
            let head = labelPQ.count + 32 + kemCiphertextSize
            guard blob.count > head else { throw Failure.notAReport }
            let theirs = Data(blob[labelPQ.count..<(labelPQ.count + 32)])
            let ciphertext = Data(blob[(labelPQ.count + 32)..<head])
            let key = keyPQ(try mine.sharedSecretFromKeyAgreement(with: try Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirs)),
                            try kem.decapsulate(ciphertext), ephemeral: theirs, recipient: mine.publicKey.rawRepresentation,
                            ciphertext: ciphertext)
            framed = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: blob.dropFirst(head)), using: key)
        } else if blob.prefix(label.count) == label {
            let theirs = blob.dropFirst(label.count).prefix(32)
            let them = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirs)
            let key = try mine.sharedSecretFromKeyAgreement(with: them)
                .hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(theirs) + mine.publicKey.rawRepresentation, sharedInfo: label, outputByteCount: 32)
            framed = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: blob.dropFirst(label.count + 32)), using: key)
        } else {
            throw Failure.notAReport
        }
        guard framed.count >= 4 else { throw Failure.unreadable }
        let length = Int(framed.prefix(4).reduce(0) { $0 << 8 | UInt32($1) })
        guard framed.count >= 4 + length else { throw Failure.unreadable }
        return try JSONDecoder().decode(ReportCard.self, from: framed.dropFirst(4).prefix(length))
    }

    /// The length, the report, and zeros up to the next whole KiB.
    private static func framed(_ card: ReportCard) throws -> Data {
        let plain = try JSONEncoder().encode(card)
        var framed = withUnsafeBytes(of: UInt32(plain.count).bigEndian) { Data($0) } + plain
        framed += Data(count: (framed.count + 1023) / 1024 * 1024 - framed.count)
        return framed
    }

    /// Both secrets go in, with everything that went over the wire as the salt.
    private static func keyPQ(_ classical: SharedSecret, _ postQuantum: SymmetricKey, ephemeral: Data, recipient: Data,
                              ciphertext: Data) -> SymmetricKey {
        let secret = classical.withUnsafeBytes { Data($0) } + postQuantum.withUnsafeBytes { Data($0) }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: ephemeral + recipient + ciphertext,
                                      info: labelPQ, outputByteCount: 32)
    }
}
