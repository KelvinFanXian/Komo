import CryptoKit
import Foundation
import Security

/// Only the desktop app opens this keychain item. It is separate from all database credentials.
struct RegistryKeyStore: Sendable {
    let read: @Sendable () throws -> Data?
    let insert: @Sendable (Data) throws -> Void
    let finishMigration: @Sendable (Data) throws -> Void

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.kelvin.kmonitor.permit-vault",
            kSecAttrAccount as String: "registry-v1",
            kSecAttrSynchronizable as String: false
        ]
    }

    static let local = Self(read: {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw PermitStorageError.keychain(status) }
        return data
    }, insert: { data in
        var attributes = query
        attributes[kSecValueData as String] = data
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw PermitStorageError.keychain(status) }
    }, finishMigration: { key in
        let attributes = [kSecValueData as String: key]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        guard status == errSecSuccess else { throw PermitStorageError.keychain(status) }
    })

    // While converting, bind the pending key to exactly the original bytes. A crash can
    // resume either side of the atomic rename without reopening plaintext import later.
    func prepare(legacy: Data?) throws -> Data {
        let digest = legacy.map { Data(SHA256.hash(data: $0)) } ?? Data()
        let material: Data
        if let existing = try read() {
            material = existing
        } else {
            let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            material = key + digest
            try insert(material)
            guard try read() == material else { throw PermitStorageError.invalidData }
        }
        guard material.count == 32 + digest.count,
              material.dropFirst(32) == digest else { throw PermitStorageError.invalidData }
        return material.prefix(32)
    }

    func key() throws -> SymmetricKey {
        guard let data = try read(), data.count == 32 else { throw PermitStorageError.invalidData }
        return SymmetricKey(data: data)
    }
}
