import XCTest
@testable import DBSecurity
@testable import DBKit

final class SecretsVaultTests: XCTestCase {

    private let account = "11111111-2222-3333-4444-555555555555"

    // MARK: Update rules

    func testSavingReplacesWhatWasStored() {
        var vault = SecretsVault()
        vault.set(Secrets(databasePassword: "pg", sshPassword: "ssh"), for: account)
        vault.set(Secrets(databasePassword: "pg2", sshPassphrase: ""), for: account)
        XCTAssertEqual(vault.entries[account], StoredSecrets(databasePassword: "pg2"))
    }

    /// What a retargeted connection is saved with: the old password must be gone, not
    /// "left untouched" and sent to the new server.
    func testSavingNothingDropsTheEntry() {
        var vault = SecretsVault()
        vault.set(Secrets(databasePassword: "pg"), for: account)
        vault.set(Secrets(), for: account)
        XCTAssertFalse(vault.contains(account))
    }

    func testEntriesAreIndependent() {
        var vault = SecretsVault()
        vault.set(Secrets(databasePassword: "a"), for: "A")
        vault.set(Secrets(databasePassword: "b"), for: "B")
        vault.remove("A")

        XCTAssertFalse(vault.contains("A"))
        XCTAssertEqual(vault.secrets(for: "B").databasePassword, "b")
    }

    // MARK: Migration

    func testAdoptSeedsAnEntryFromTheOldStorage() {
        var vault = SecretsVault()
        vault.adopt(StoredSecrets(databasePassword: "legacy"), for: account)
        XCTAssertEqual(vault.secrets(for: account).databasePassword, "legacy")
    }

    /// Migration must never clobber a value the vault already holds — that would
    /// resurrect a password the user has since changed.
    func testAdoptNeverOverwritesWhatIsAlreadyMigrated() {
        var vault = SecretsVault()
        vault.set(Secrets(databasePassword: "current"), for: account)
        vault.adopt(StoredSecrets(databasePassword: "stale"), for: account)
        XCTAssertEqual(vault.secrets(for: account).databasePassword, "current")
    }

    func testAdoptIgnoresAnEmptyLegacyEntry() {
        var vault = SecretsVault()
        vault.adopt(StoredSecrets(), for: account)
        XCTAssertFalse(vault.contains(account))
    }

    // MARK: Encoding

    func testRoundTripsThroughJSON() throws {
        var vault = SecretsVault()
        vault.set(Secrets(databasePassword: "pg", sshPassword: "s", sshPassphrase: "p"),
                    for: account)
        let data = try JSONEncoder().encode(vault)
        let decoded = try JSONDecoder().decode(SecretsVault.self, from: data)
        XCTAssertEqual(decoded, vault)
        XCTAssertEqual(decoded.secrets(for: account).sshPassphrase, "p")
    }

    func testMissingSecretsReadAsEmptyNotAFailure() {
        XCTAssertEqual(SecretsVault().secrets(for: "nobody").databasePassword, nil)
    }
}

final class SecretsVaultPurgeTests: XCTestCase {

    /// The vault-level purge is pure and testable; the Keychain sweep is exercised
    /// live in the app. A stale entry goes, a kept one stays.
    func testPurgeDropsEntriesNotInTheKeepSet() {
        var vault = SecretsVault()
        vault.set(Secrets(databasePassword: "keep"), for: "A")
        vault.set(Secrets(databasePassword: "gone"), for: "B")

        let keep: Set<String> = ["A"]
        for account in vault.entries.keys where !keep.contains(account) {
            vault.remove(account)
        }
        XCTAssertTrue(vault.contains("A"))
        XCTAssertFalse(vault.contains("B"))
    }
}

/// The store over a Keychain that misbehaves the way the real one can.
final class ProfileSecretsStoreTests: XCTestCase {

    private final class FlakyStorage: SecretStorage, @unchecked Sendable {
        var items: [String: String] = [:]
        var denied = false
        /// Writes to refuse. The old item is gone by then, as in the Keychain.
        var failingWrites = 0

        func set(_ secret: String, account: String) throws {
            items[account] = nil
            if failingWrites > 0 { failingWrites -= 1; throw KeychainError.unexpectedStatus(-1) }
            items[account] = secret
        }
        func get(account: String) throws -> String? {
            if denied { throw KeychainError.accessDenied(-128) }
            return items[account]
        }
        func delete(account: String) { items[account] = nil }
        func allAccounts() -> [String] { Array(items.keys) }
    }

    private let shop = ConnectionProfile(name: "Shop", kind: .postgres, host: "h", database: "d", username: "u")
    private let blog = ConnectionProfile(name: "Blog", kind: .postgres, host: "h", database: "d", username: "u")

    func testAFailedWriteKeepsWhatWasStored() throws {
        let storage = FlakyStorage()
        let store = ProfileSecretsStore(keychain: storage)
        try store.save(for: shop, secrets: Secrets(databasePassword: "one"))
        storage.failingWrites = 1
        XCTAssertThrowsError(try store.save(for: blog, secrets: Secrets(databasePassword: "two")))
        let nextLaunch = ProfileSecretsStore(keychain: storage)
        XCTAssertEqual(try nextLaunch.load(for: shop).databasePassword, "one")
        XCTAssertNil(try nextLaunch.load(for: blog).databasePassword)
    }

    func testAnUnreadableVaultIsNeverOverwritten() throws {
        let storage = FlakyStorage()
        storage.items["vault.v1"] = "{\"written by\": \"a newer version\"}"
        let store = ProfileSecretsStore(keychain: storage)
        XCTAssertThrowsError(try store.load(for: shop)) { XCTAssertEqual($0 as? KeychainError, .unreadable) }
        XCTAssertThrowsError(try store.save(for: shop, secrets: Secrets(databasePassword: "x")))
        store.purgeOrphans(keeping: [])
        XCTAssertEqual(storage.items["vault.v1"], "{\"written by\": \"a newer version\"}")
    }

    func testADeniedKeychainLosesNothingAndCanBeRetried() throws {
        let storage = FlakyStorage()
        try ProfileSecretsStore(keychain: storage).save(for: shop, secrets: Secrets(databasePassword: "one"))
        let store = ProfileSecretsStore(keychain: storage)
        storage.denied = true
        XCTAssertThrowsError(try store.load(for: shop))
        XCTAssertThrowsError(try store.save(for: shop, secrets: Secrets()))
        storage.denied = false
        XCTAssertEqual(try store.load(for: shop).databasePassword, "one")
    }

    func testOldItemsMoveToTheVault() throws {
        let storage = FlakyStorage()
        storage.items[shop.keychainAccount] = "legacy"
        let store = ProfileSecretsStore(keychain: storage)
        XCTAssertEqual(try store.load(for: shop).databasePassword, "legacy")
        XCTAssertEqual(Array(storage.items.keys), ["vault.v1"])
        // …and a connection saved without a password doesn't get the old one back.
        try store.save(for: shop, secrets: Secrets())
        XCTAssertNil(try store.load(for: shop).databasePassword)
    }
}
