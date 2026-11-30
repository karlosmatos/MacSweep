import Foundation
import Testing
@testable import MacSweep

struct FormatTests {
    /// A wrapped network counter after wake produced ~1.8e19 B/s and crashed the Int64 conversion.
    @Test func rateSurvivesOutOfRangeValues() {
        #expect(Format.rate(1.8e19).hasSuffix("/s"))
        #expect(Format.rate(.infinity).hasSuffix("/s"))
        #expect(Format.rate(.nan).hasSuffix("/s"))
        #expect(Format.rate(-5).hasSuffix("/s"))
    }
}
