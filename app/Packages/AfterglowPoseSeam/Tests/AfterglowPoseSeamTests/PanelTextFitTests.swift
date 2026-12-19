// SPDX-License-Identifier: AGPL-3.0-or-later
import XCTest
@testable import AfterglowPoseSeam

/// The same golden cases as Tools/check_settings_text_fit.py: the two wrap estimators must agree.
final class PanelTextFitTests: XCTestCase {
    func testGoldenCasesMatchThePythonCheck() {
        let cases: [(String, Int)] = [("", 1), ("Hello", 1), ("a b c", 1), (String(repeating: "word ", count: 12), 2),
                                      (String(repeating: "x", count: 100), 3), ("line\nbreak", 2), (String(repeating: "日本語", count: 10), 2)]
        for (text, want) in cases {
            XCTAssertEqual(PanelTextFit.lines(for: text, fontPixels: 60, widthPixels: 1240), want, "\(text.prefix(20))")
        }
    }

    func testLongerTextNeedsAtLeastAsManyLinesAndTaller() {
        let short = PanelTextFit.lines(for: "one two three", fontPixels: 60, widthPixels: 1240)
        let long = PanelTextFit.lines(for: String(repeating: "one two three ", count: 20), fontPixels: 60, widthPixels: 1240)
        XCTAssertGreaterThan(long, short)
        XCTAssertGreaterThan(PanelTextFit.height(lines: long, fontPixels: 60), PanelTextFit.height(lines: short, fontPixels: 60))
    }
}
