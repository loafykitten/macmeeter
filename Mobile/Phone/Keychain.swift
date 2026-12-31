import Foundation
import MixerRemote
import Security

/// The Macs this device may control, with their keys. They stay on this device, and out of its backups.
enum Keychain {
    private static var query: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "MacMeeter",
            kSecAttrAccount: account
        ]
    }

    /// Tests keep their own, so they can't reach anyone's real Mac.
    private static var account: String {
        #if DEBUG
            if let pairings = UserDefaults.standard.string(forKey: "pairings") { return "macs." + pairings }
        #endif
        return "macs"
    }

    /// Nil if they can't be read now, as before the phone has been unlocked for the first time. That is no reason to
    /// think there are none.
    static func load() -> [PairedMac]? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData: true]) { $1 } as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        // Nothing can be done with one that is damaged, except pair again.
        return (try? JSONDecoder().decode([PairedMac].self, from: data)) ?? []
    }

    /// Whether they were saved.
    static func save(_ macs: [PairedMac]) -> Bool {
        guard let data = try? JSONEncoder().encode(macs) else { return false }
        // A watch can wake the app while the phone is locked.
        let values: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        return SecItemAdd(query.merging(values) { $1 } as CFDictionary, nil) == errSecSuccess
    }
}
