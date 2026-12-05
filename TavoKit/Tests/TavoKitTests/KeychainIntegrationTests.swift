import Foundation
import Testing
import TavoKit

/// Uses the real login keychain, so it is opt-in: `TAVO_KEYCHAIN_TESTS=1 swift test --filter Keychain`.
/// It needs an unlocked login session; each test uses its own service name and removes its items.
@Suite("Keychain integration", .enabled(if: ProcessInfo.processInfo.environment["TAVO_KEYCHAIN_TESTS"] == "1"))
struct KeychainIntegrationTests {
    @Test func valuesAreStoredReplacedAndRemoved() throws {
        let store = SecretStore.keychain(service: "Tavo-Test-\(UUID().uuidString)")
        let account = SecretStore.account(collection: UUID(), binding: UUID())
        defer { try? store.delete(account) }

        #expect(try store.read(account) == nil)
        #expect(try !store.contains(account))
        try store.write(account, "first ✓", "Tavo test")
        try store.write(account, "second", "Tavo test")
        #expect(try store.read(account) == "second")
        #expect(try store.contains(account))
        #expect(store.lookup(account) == .value("second"))
        try store.delete(account)
        try store.delete(account)
        #expect(store.lookup(account) == .missing)
    }

    @Test func servicesDoNotSeeEachOther() throws {
        let account = SecretStore.account(globalBinding: UUID())
        let a = SecretStore.keychain(service: "Tavo-Test-\(UUID().uuidString)")
        let b = SecretStore.keychain(service: "Tavo-Test-\(UUID().uuidString)")
        defer { try? a.delete(account) }
        try a.write(account, "only in a", "Tavo test")
        #expect(try b.read(account) == nil)
    }
}
