import AppKit
import Carbon.HIToolbox

/// What one key or paste of the user's does to the text in a prompt.
enum PromptEdit: Equatable {
    /// Typed or pasted.
    case put(String)
    case deleteBack, deleteForward, deleteWord
    /// The cursor may be anywhere now.
    case moved
    /// The text may be gone, or another may have taken its place: history, a kill, a key Tako doesn't know.
    case lost

    /// `texts`: what the key typed, by the keyboard's layout or an input method.
    static func of(keyCode: Int, characters: String, modifiers: NSEvent.ModifierFlags, texts: [String], isComposing: Bool) -> PromptEdit {
        let held = modifiers.intersection([.control, .option, .command])
        // The input method has the key until its text is ready.
        if isComposing { return .put(texts.joined()) }
        switch keyCode {
        case kVK_Return where !held.contains(.control): return .put("\n")
        case kVK_Delete: return held.isEmpty ? .deleteBack : held == .option ? .deleteWord : .lost
        case kVK_ForwardDelete: return held.isEmpty ? .deleteForward : .lost
        // Tab can take a suggestion of the CLI's into the prompt, which are no words of the user's.
        case kVK_LeftArrow, kVK_RightArrow, kVK_Home, kVK_End, kVK_Tab: return .moved
        default: break
        }
        if held == .control {
            switch characters.lowercased() {
            case "a", "b", "e", "f", "v": return .moved
            case "w": return .deleteWord
            default: return .lost
            }
        }
        // Without texts it is an arrow up into the history, or Option as Alt: "b" with it moves by a word.
        let isText = !texts.isEmpty && texts.joined().unicodeScalars.allSatisfy { $0.value >= 0x20 && !(0xF700...0xF8FF).contains($0.value) }
        return isText && held.isDisjoint(with: [.control, .command]) ? .put(texts.joined()) : .lost
    }
}

/// What the user has put in a prompt since it was last empty, by their own keys and pastes. The
/// screen can't say it: a dimmed suggestion, a menu of the CLI's or a message Tako typed all look
/// like words there. It forgets rather than claims too much, as it stands for a yes of the user's.
struct TypedWords: Equatable {
    private var text = ""
    private var isAtEnd = true

    var isEmpty: Bool { text.allSatisfy(\.isWhitespace) }

    mutating func note(_ edit: PromptEdit) {
        switch edit {
        case .put(let more): text += more
        case .deleteBack, .deleteForward:
            // Which one it was isn't known in the middle, so it is one that counts.
            if edit == .deleteBack, isAtEnd { _ = text.popLast() } else if let last = text.lastIndex(where: { !$0.isWhitespace }) { text.remove(at: last) }
        case .deleteWord:
            guard isAtEnd else { return self = TypedWords() }
            while text.last?.isWhitespace == true { text.removeLast() }
            while text.last?.isWhitespace == false { text.removeLast() }
        case .moved: isAtEnd = false
        case .lost: self = TypedWords()
        }
    }
}
