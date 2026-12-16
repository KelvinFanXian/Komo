import CryptoKit
import Foundation
import Security

/// Staged only by the explicit confirmation button, then consumed after the sheet closes.
struct ConfirmedCertificate {
    let pin: ServerCertificate
    let target: ConnectionTarget
    let saveImmediately: Bool

    func apply(to draft: inout PermitConnection) throws {
        guard target.kind == .sqlServer, target == draft.target, target.isComplete else {
            throw DatabaseReadError("target_changed")
        }
        try pin.validate()
        draft.serverCertificate = pin.der
    }
}

/// Only a single public leaf certificate can be selected. Never import a key or change system trust.
struct ServerCertificate {
    static let derLimit = 32_768
    static let fileLimit = 64 * 1024
    let der: Data
    let subject: String
    let starts: Date
    let expires: Date

    var fingerprint: String {
        SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    init(file: URL) throws {
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true, let size = info.fileSize, size <= Self.fileLimit else {
            throw DatabaseReadError("certificate_invalid")
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try self.init(data: handle.read(upToCount: Self.fileLimit + 1) ?? Data())
    }

    init(data: Data) throws {
        let invalid = DatabaseReadError("certificate_invalid")
        guard !data.isEmpty, data.count <= Self.fileLimit else { throw invalid }
        let bytes: Data
        if data.first == 0x30 {
            bytes = data
        } else {
            let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace)
            guard lines.count > 4, lines.prefix(2).joined(separator: " ") == "-----BEGIN CERTIFICATE-----",
                  lines.suffix(2).joined(separator: " ") == "-----END CERTIFICATE-----",
                  let decoded = Data(base64Encoded: lines.dropFirst(2).dropLast(2).joined()) else { throw invalid }
            bytes = decoded
        }
        guard bytes.count <= Self.derLimit, let cert = SecCertificateCreateWithData(nil, bytes as CFData),
              SecCertificateCopyData(cert) as Data == bytes,
              let start = SecCertificateCopyNotValidBeforeDate(cert),
              let end = SecCertificateCopyNotValidAfterDate(cert) else { throw invalid }
        der = bytes
        subject = SecCertificateCopySubjectSummary(cert) as String? ?? "未提供主题"
        starts = start as Date
        expires = end as Date
    }

    func validate(at now: Date = .now) throws {
        guard now >= starts else { throw DatabaseReadError("certificate_not_yet_valid") }
        guard now < expires else { throw DatabaseReadError("certificate_expired") }
    }
}
