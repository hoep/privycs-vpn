import Foundation

/// One place that holds secrets by key.
struct SecretVault {
    var read: (String) throws -> Data?
    /// Adds or replaces.
    var write: (String, Data) throws -> Void
    /// Adds only; throws if there is an entry already.
    var add: (String, Data) throws -> Void
    var delete: (String) throws -> Void
}

/// Secrets that move from an old place to a new one, each when it is first used.
///
/// macOS only: entries used to be in the login keychain, where each belongs to
/// the program that created it. So macOS asked for the password whenever the
/// tunnel extension read a profile. The data protection keychain is shared by
/// access group instead, as on iOS.
struct MovingSecrets {
    let new: SecretVault
    /// Nil in the extension: it must never touch the old place.
    let old: SecretVault?
    /// The new place does not exist for this program (unsigned build).
    let isUnavailable: (Error) -> Bool

    func read(_ key: String) throws -> Data? {
        do {
            if let data = try new.read(key) { return data }
        } catch where old != nil && isUnavailable(error) {
            return try old?.read(key)
        }
        guard let old, let data = try old.read(key) else { return nil }
        do {
            // Never replaces: another reader may have moved it, or a newer
            // value may have been saved in the meantime.
            try new.add(key, data)
        } catch {
            return (try? new.read(key)) ?? data
        }
        // The old entry goes only once the new one is proven readable.
        if (try? new.read(key)) == data { try? old.delete(key) }
        return data
    }

    func write(_ key: String, _ data: Data) throws {
        do {
            try new.write(key, data)
        } catch {
            guard let old, isUnavailable(error) else { throw error }
            try old.write(key, data)
            return
        }
        try? old?.delete(key)
    }

    /// From both places, or a deleted entry would come back from the old one.
    func delete(_ key: String) throws {
        do {
            try new.delete(key)
        } catch {
            guard old != nil, isUnavailable(error) else { throw error }
        }
        try old?.delete(key)
    }
}
