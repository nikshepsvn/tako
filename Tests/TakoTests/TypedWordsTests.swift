import AppKit
import Carbon.HIToolbox
import XCTest
@testable import Tako

/// Which keys leave words of the user's in a prompt. A wrong yes here approves what Sumi asked.
final class TypedWordsTests: XCTestCase {
    private func words(_ edits: PromptEdit...) -> Bool {
        var typed = TypedWords()
        edits.forEach { typed.note($0) }
        return !typed.isEmpty
    }

    func testOnlyWhatIsStillThereCounts() {
        XCTAssertFalse(words())
        XCTAssertTrue(words(.put("yes")))
        XCTAssertFalse(words(.put(" \n")))
        XCTAssertFalse(words(.moved), "an arrow key")
        XCTAssertFalse(words(.put("y"), .deleteBack))
        XCTAssertFalse(words(.put("y"), .deleteBack, .deleteBack))
        XCTAssertTrue(words(.put("yes"), .deleteBack))
        XCTAssertFalse(words(.put("yes  "), .deleteWord))
        XCTAssertTrue(words(.put("yes do"), .deleteWord))
        XCTAssertFalse(words(.put("yes do"), .moved, .deleteWord), "it could be any word")
        XCTAssertFalse(words(.put("y "), .moved, .deleteForward), "the space is what is left")
        XCTAssertFalse(words(.put("yes"), .lost))
        XCTAssertTrue(words(.lost, .put("yes")))
    }

    private func edit(_ key: Int, _ characters: String = "", _ modifiers: NSEvent.ModifierFlags = [], _ texts: [String] = [], isComposing: Bool = false) -> PromptEdit {
        .of(keyCode: key, characters: characters, modifiers: modifiers, texts: texts, isComposing: isComposing)
    }

    func testWhatEachKeyDoes() {
        XCTAssertEqual(edit(kVK_ANSI_Y, "y", [], ["y"]), .put("y"))
        XCTAssertEqual(edit(kVK_ANSI_Y, "y", [.shift], ["Y"]), .put("Y"))
        XCTAssertEqual(edit(kVK_ANSI_L, "l", [.option], ["@"]), .put("@"), "how some keyboards type it")
        XCTAssertEqual(edit(kVK_ANSI_B, "b", [.option]), .lost, "Option as Alt")
        XCTAssertEqual(edit(kVK_Return, "\r", [.shift]), .put("\n"))
        XCTAssertEqual(edit(kVK_Return, "\r", [], ["\u{597d}"], isComposing: true), .put("\u{597d}"), "Return took the input method's word")
        XCTAssertEqual(edit(kVK_ANSI_N, "n", [], [], isComposing: true), .put(""))
        for key in [kVK_LeftArrow, kVK_RightArrow, kVK_Home, kVK_End, kVK_Tab] { XCTAssertEqual(edit(key), .moved) }
        for key in [kVK_UpArrow, kVK_DownArrow, kVK_F5, kVK_Escape, kVK_ANSI_KeypadEnter] { XCTAssertEqual(edit(key), .lost, "\(key)") }
        XCTAssertEqual(edit(kVK_F5, "\u{f708}", [], ["\u{f708}"]), .lost)
        for key in ["a", "e", "v"] { XCTAssertEqual(edit(0, key, [.control]), .moved) }
        for key in ["u", "k", "c", "r", "p", "m", "j", "y"] { XCTAssertEqual(edit(0, key, [.control]), .lost, key) }
        XCTAssertEqual(edit(kVK_Delete), .deleteBack)
        XCTAssertEqual(edit(kVK_Delete, "", [.option]), .deleteWord)
        XCTAssertEqual(edit(kVK_Delete, "", [.command]), .lost)
        XCTAssertEqual(edit(kVK_ForwardDelete), .deleteForward)
    }
}
