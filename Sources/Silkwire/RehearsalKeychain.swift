import Foundation
import Security

/// Disposable updater rehearsal builds only: sign-ins live in a throwaway keychain file inside the
/// fixture's Home folder, reached by explicit reference (never the login keychain, never the
/// search list). Every other build leaves queries exactly as they were.
enum RehearsalKeychain {
    #if SILKWIRE_UPDATER_TEST
    static let password = "silkwire-rehearsal-only"
    static let keychain: SecKeychain? = {
        guard let fixture = StagingInstaller.testInstallContext else { return nil }
        let home = fixture.applications.deletingLastPathComponent().appendingPathComponent("Home", isDirectory: true)
        guard FileManager.default.fileExists(atPath: home.path) else { return nil }
        let folder = home.appendingPathComponent("Library/Keychains", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("silkwire-rehearsal.keychain-db").path
        var keychain: SecKeychain?
        if FileManager.default.fileExists(atPath: path) {
            guard SecKeychainOpen(path, &keychain) == errSecSuccess, let keychain else { return nil }
            guard SecKeychainUnlock(keychain, UInt32(password.utf8.count), password, true) == errSecSuccess else { return nil }
            return keychain
        }
        guard SecKeychainCreate(path, UInt32(password.utf8.count), password, false, nil, &keychain) == errSecSuccess else { return nil }
        return keychain
    }()
    /// Throwaway rehearsal keychain only: an item any rehearsal build may read without a prompt.
    /// Ad-hoc builds A and B have different code identities, so an item A wrote would otherwise make
    /// B ask about this throwaway keychain. Real builds are signed with one Developer ID, so the
    /// keychain trusts the next version by its designated requirement; this rehearsal can't show that.
    private static func anyBuildAccess() -> SecAccess? {
        var access: SecAccess?
        guard SecAccessCreate("Silkwire rehearsal" as CFString, [] as CFArray, &access) == errSecSuccess, let access else { return nil }
        for acl in (SecAccessCopyMatchingACLList(access, kSecACLAuthorizationDecrypt) as? [SecACL]) ?? [] {
            guard SecACLSetContents(acl, nil, "Silkwire rehearsal" as CFString, []) == errSecSuccess else { return nil }
        }
        return access
    }
    #endif
    /// True where keychain items may be used at all. A rehearsal build without its throwaway
    /// keychain refuses rather than reach any real keychain.
    static var available: Bool {
        #if SILKWIRE_UPDATER_TEST
        return keychain != nil
        #else
        return true
        #endif
    }
    /// Adds the throwaway keychain to a find, update or delete query (or to an add).
    static func scoped(_ query: [String: Any], adding: Bool = false) -> [String: Any] {
        #if SILKWIRE_UPDATER_TEST
        guard let keychain else { return query }
        var scoped = query
        if adding {
            scoped[kSecUseKeychain as String] = keychain; scoped[kSecAttrAccessible as String] = nil
            if let access = anyBuildAccess() { scoped[kSecAttrAccess as String] = access }
        }
        else { scoped[kSecMatchSearchList as String] = [keychain] }
        return scoped
        #else
        return query
        #endif
    }
}
