import Foundation
import Synchronization
import TavoKit

/// A secret store kept in memory, for deterministic tests. Failures can be switched on to exercise
/// what the real Keychain does when it is locked or denies access.
public final class InMemorySecrets: Sendable {
    public struct Failures: Sendable {
        public var read = false
        public var write = false
        public var delete = false
        public init() {}
    }

    private let state = Mutex<(values: [String: String], failures: Failures)>(([:], Failures()))

    public init() {}

    public var values: [String: String] { state.withLock { $0.values } }

    public func fail(_ change: @Sendable (inout Failures) -> Void) {
        state.withLock { change(&$0.failures) }
    }

    public var store: SecretStore {
        let error = SecretStoreError(status: -25308, message: "The Keychain is locked or can't ask for permission right now.")
        return SecretStore(
            read: { [self] account throws(SecretStoreError) in
                let (value, fails) = self.state.withLock { ($0.values[account], $0.failures.read) }
                if fails { throw error }
                return value
            },
            write: { [self] account, value, _ throws(SecretStoreError) in
                let fails = self.state.withLock { s -> Bool in
                    if s.failures.write { return true }
                    s.values[account] = value
                    return false
                }
                if fails { throw error }
            },
            delete: { [self] account throws(SecretStoreError) in
                let fails = self.state.withLock { s -> Bool in
                    if s.failures.delete { return true }
                    s.values[account] = nil
                    return false
                }
                if fails { throw error }
            },
            contains: { [self] account throws(SecretStoreError) in
                let (exists, fails) = self.state.withLock { ($0.values[account] != nil, $0.failures.read) }
                if fails { throw error }
                return exists
            }
        )
    }
}
