import XCTest
@testable import PrivycsCore

final class OpenSourceComponentsTests: XCTestCase {
    func test_everyComponentHasItsText() {
        let all = [OpenSourceComponent.privycs] + OpenSourceComponent.all
        for c in all {
            XCTAssertFalse(c.paragraphs.isEmpty, c.name)
            XCTAssertNotNil(c.sourceURL, c.name)
        }
        XCTAssertEqual(Set(all.map(\.id)).count, all.count)
    }
}
