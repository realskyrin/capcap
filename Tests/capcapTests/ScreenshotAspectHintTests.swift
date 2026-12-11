import AppKit
import XCTest

/// The fixed-ratio screenshot cursor hint keeps the click-or-drag instruction,
/// names the locked ratio, and tells the user to press R until that locale's
/// existing free-selection term.
final class ScreenshotAspectHintTests: XCTestCase {
    private let locales = ["en", "fr", "ja", "ko", "ru", "vi", "zh-Hans", "zh-Hant"]

    /// Cursor chip text is drawn in 12pt medium and clipped at 560pt, with 28pt of horizontal padding.
    private let cursorChipFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    private let cursorChipMaxTextWidth: CGFloat = 560 - 28

    func testFixedRatioHintExplainsLockAndHowToReachFree() throws {
        for locale in locales {
            let table = try strings(for: locale)
            let hint = try XCTUnwrap(table["dragToScreenshotAspect"], locale)
            let clickOrDrag = try XCTUnwrap(table["dragToScreenshot"], locale)
            let freeTerm = try XCTUnwrap(table["magnifierLensPanelAspectFree"], locale)
            let freeHint = try XCTUnwrap(table["dragToScreenshotAspectFree"], locale)

            let parts = hint.components(separatedBy: " · ")
            XCTAssertEqual(parts.count, 3, locale)
            XCTAssertEqual(parts[0], clickOrDrag, locale)
            XCTAssertEqual(parts[1].components(separatedBy: "%@").count, 2, locale)
            XCTAssertFalse(parts[1].contains("(R)") || parts[1].contains("（R）"), locale)
            XCTAssertTrue(parts[2].contains("R"), locale)
            XCTAssertTrue(parts[2].contains(freeTerm), "\(locale) recovery should name \(freeTerm)")
            XCTAssertFalse(parts[2].contains("%@"), locale)
            XCTAssertEqual(hint.components(separatedBy: "%@").count, 2, locale)
            XCTAssertFalse(hint.contains("(R)") || hint.contains("（R）"), locale)
            XCTAssertFalse(
                hint.unicodeScalars.last.map(CharacterSet.punctuationCharacters.contains) ?? true,
                locale
            )
            XCTAssertTrue(
                freeHint.localizedCaseInsensitiveContains(freeTerm),
                "\(locale) free hint should display \(freeTerm)"
            )

            let shown = String(format: hint, "3:2")
            XCTAssertTrue(shown.contains("3:2"), locale)
            XCTAssertTrue(shown.contains(freeTerm), locale)
            XCTAssertFalse(shown.contains("%@"), locale)
            assertFitsInCursorChip(shown, locale: locale, ratio: "3:2")
            assertFitsInCursorChip(
                String(format: hint, "2.35:1"),
                locale: locale,
                ratio: "2.35:1"
            )
        }
    }

    private func assertFitsInCursorChip(_ text: String, locale: String, ratio: String) {
        let textWidth = ceil((text as NSString).size(withAttributes: [.font: cursorChipFont]).width)
        XCTAssertLessThanOrEqual(
            textWidth,
            cursorChipMaxTextWidth,
            "\(locale) \(ratio) hint is clipped before the recovery instruction"
        )
    }

    private func strings(for locale: String) throws -> [String: String] {
        let url = repositoryRoot()
            .appendingPathComponent("Resources")
            .appendingPathComponent("\(locale).lproj")
        let bundle = try XCTUnwrap(Bundle(url: url), locale)
        let missing = "\u{0}missing\u{0}"
        func value(_ key: String) -> String {
            bundle.localizedString(forKey: key, value: missing, table: nil)
        }
        let keys = [
            "dragToScreenshot",
            "dragToScreenshotAspect",
            "dragToScreenshotAspectFree",
            "magnifierLensPanelAspectFree",
        ]
        var table: [String: String] = [:]
        for key in keys {
            let resolved = value(key)
            XCTAssertNotEqual(resolved, missing, "\(locale) \(key)")
            XCTAssertNotEqual(resolved, key, "\(locale) \(key)")
            table[key] = resolved
        }
        return table
    }

    private func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
