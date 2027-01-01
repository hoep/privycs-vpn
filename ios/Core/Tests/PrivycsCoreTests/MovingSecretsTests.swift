import XCTest
@testable import PrivycsCore

/// In memory only; never touches the keychain of the host.
final class MovingSecretsTests: XCTestCase {
    private enum Fail: Error { case unavailable, locked, duplicate }

    private final class Box {
        var items: [String: Data] = [:]
        var fail: Fail?
        var dropsWrites = false
        var reads = 0
        var vault: SecretVault {
            SecretVault(
                read: { self.reads += 1; try self.check(); return self.items[$0] },
                write: { try self.check(); if !self.dropsWrites { self.items[$0] = $1 } },
                add: {
                    try self.check()
                    if self.items[$0] != nil { throw Fail.duplicate }
                    if !self.dropsWrites { self.items[$0] = $1 }
                },
                delete: { try self.check(); self.items[$0] = nil })
        }
        private func check() throws { if let fail { throw fail } }
    }

    private let new = Box(), old = Box()
    private let a = Data("a".utf8), b = Data("b".utf8)
    private func secrets(inExtension: Bool = false) -> MovingSecrets {
        MovingSecrets(new: new.vault, old: inExtension ? nil : old.vault,
                      isUnavailable: { ($0 as? Fail) == .unavailable })
    }

    func testReadMovesAnEntryOnce() throws {
        old.items["k"] = a
        XCTAssertEqual(try secrets().read("k"), a)
        XCTAssertEqual(new.items["k"], a)
        XCTAssertNil(old.items["k"])
        old.reads = 0
        XCTAssertEqual(try secrets().read("k"), a)
        XCTAssertEqual(old.reads, 0)
    }

    func testNewValueWinsOverOld() throws {
        new.items["k"] = b; old.items["k"] = a
        XCTAssertEqual(try secrets().read("k"), b)
        XCTAssertEqual(new.items["k"], b)
    }

    func testOldEntryStaysIfTheNewOneCannotBeRead() throws {
        old.items["k"] = a; new.dropsWrites = true
        XCTAssertEqual(try secrets().read("k"), a)
        XCTAssertEqual(old.items["k"], a)
    }

    func testLockedKeychainThrowsAndKeepsEverything() {
        old.items["k"] = a; new.fail = .locked
        XCTAssertThrowsError(try secrets().read("k"))
        XCTAssertThrowsError(try secrets().write("k", b))
        XCTAssertThrowsError(try secrets().delete("k"))
        XCTAssertEqual(old.items["k"], a)
    }

    func testUnavailableUsesTheOldPlace() throws {
        new.fail = .unavailable; old.items["k"] = a
        XCTAssertEqual(try secrets().read("k"), a)
        try secrets().write("k", b)
        XCTAssertEqual(old.items["k"], b)
        try secrets().delete("k")
        XCTAssertNil(old.items["k"])
    }

    func testWriteAndDeleteLeaveNothingInTheOldPlace() throws {
        old.items = ["k": a, "d": a]
        try secrets().write("k", b)
        XCTAssertEqual(new.items["k"], b)
        XCTAssertNil(old.items["k"])
        try secrets().delete("d")
        XCTAssertNil(try secrets().read("d"))
    }

    func testExtensionNeverTouchesTheOldPlace() throws {
        old.items["k"] = a
        XCTAssertNil(try secrets(inExtension: true).read("k"))
        try secrets(inExtension: true).write("k", b)
        XCTAssertEqual(old.items["k"], a)
        XCTAssertEqual(old.reads, 0)
        new.fail = .unavailable
        XCTAssertThrowsError(try secrets(inExtension: true).read("k"))
    }

    func testMissingEntry() throws { XCTAssertNil(try secrets().read("k")) }
}
