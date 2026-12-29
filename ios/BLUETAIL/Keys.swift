import SwiftUI
import UIKit

// macOS key codes of a US keyboard, for shortcuts and hardware keyboards.
enum MacKey {
    static let of: [Character: UInt16] = ["a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
        "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, " ": 49, "`": 50]
    static let hid: [UIKeyboardHIDUsage: UInt16] = [.keyboardReturnOrEnter: 36, .keyboardTab: 48, .keyboardDeleteOrBackspace: 51, .keyboardEscape: 53, .keyboardDeleteForward: 117,
        .keyboardLeftArrow: 123, .keyboardRightArrow: 124, .keyboardDownArrow: 125, .keyboardUpArrow: 126, .keyboardHome: 115, .keyboardEnd: 119, .keyboardPageUp: 116, .keyboardPageDown: 121,
        .keyboardLeftShift: 56, .keyboardRightShift: 60, .keyboardLeftControl: 59, .keyboardRightControl: 62, .keyboardLeftAlt: 58, .keyboardRightAlt: 61, .keyboardLeftGUI: 55, .keyboardRightGUI: 54, .keyboardCapsLock: 57,
        .keyboardSpacebar: 49, .keyboardHyphen: 27, .keyboardEqualSign: 24, .keyboardOpenBracket: 33, .keyboardCloseBracket: 30, .keyboardBackslash: 42, .keyboardNonUSPound: 42, .keyboardSemicolon: 41, .keyboardQuote: 39,
        .keyboardGraveAccentAndTilde: 50, .keyboardComma: 43, .keyboardPeriod: 47, .keyboardSlash: 44, .keyboardNonUSBackslash: 10,
        .keyboardF1: 122, .keyboardF2: 120, .keyboardF3: 99, .keyboardF4: 118, .keyboardF5: 96, .keyboardF6: 97, .keyboardF7: 98, .keyboardF8: 100, .keyboardF9: 101, .keyboardF10: 109, .keyboardF11: 103, .keyboardF12: 111,
        .keypad0: 82, .keypad1: 83, .keypad2: 84, .keypad3: 85, .keypad4: 86, .keypad5: 87, .keypad6: 88, .keypad7: 89, .keypad8: 91, .keypad9: 92, .keypadPeriod: 65, .keypadEnter: 76, .keypadPlus: 69, .keypadHyphen: 78, .keypadAsterisk: 67, .keypadSlash: 75, .keypadEqualSign: 81]

    static func code(_ u: UIKeyboardHIDUsage) -> UInt16? {
        if let c = hid[u] { return c }
        let r = u.rawValue
        if r >= 4, r <= 29 { return of[Character(UnicodeScalar(UInt8(97 + r - 4)))] }
        if r >= 30, r <= 39 { return of[Character(String((r - 29) % 10))] }
        return nil
    }
}

enum Tap { case text(String), key(UInt16) } // key = macOS code

// An invisible field that takes what the iPhone keyboard, or a real one, types.
final class KeyCatcher: UIView, UIKeyInput {
    var onTap: ((Tap, UInt32) -> Void)?
    var bar: UIView?
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardAppearance: UIKeyboardAppearance = .dark
    override var canBecomeFirstResponder: Bool { true }
    override var inputAccessoryView: UIView? { bar }
    func insertText(_ t: String) { onTap?(t == "\n" ? .key(36) : t == "\t" ? .key(48) : .text(t), 0) }
    func deleteBackward() { onTap?(.key(51), 0) }
    // A real keyboard controlling the Mac sends keys as they go down and up, like one plugged into it:
    // the Mac's own layout, held keys and shortcuts all work. The terminal takes text instead.
    var onKey: ((UInt16, Bool, UInt32) -> Void)?
    private var held: Set<UInt16> = []
    override func canPerformAction(_ a: Selector, withSender s: Any?) -> Bool { false } // Command-C and friends belong to the computer
    private static func flags(_ m: UIKeyModifierFlags) -> UInt32 {
        (m.contains(.shift) ? 1 : 0) | (m.contains(.control) ? 2 : 0) | (m.contains(.alternate) ? 4 : 0) | (m.contains(.command) ? 8 : 0) | (m.contains(.alphaShift) ? 16 : 0)
    }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var rest = Set<UIPress>()
        for p in presses {
            guard let k = p.key else { rest.insert(p); continue }
            let f = Self.flags(k.modifierFlags)
            if let onKey { if let c = MacKey.code(k.keyCode) { held.insert(c); onKey(c, true, f) } else { rest.insert(p) }; continue }
            if let c = MacKey.hid[k.keyCode], c >= 115 || c == 53 || c == 48 { onTap?(.key(c), f) }
            else if f & 2 != 0, let ch = k.charactersIgnoringModifiers.lowercased().first, let c = MacKey.of[ch] { onTap?(.key(c), 2) }
            else if f & 8 != 0, k.charactersIgnoringModifiers.lowercased() == "v" { onTap?(.text(UIPasteboard.general.string ?? ""), 0) }
            else { rest.insert(p) }
        }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var rest = Set<UIPress>()
        for p in presses {
            if let onKey, let k = p.key, let c = MacKey.code(k.keyCode), held.remove(c) != nil { onKey(c, false, Self.flags(k.modifierFlags)) } else { rest.insert(p) }
        }
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) { letGo(); super.pressesCancelled(presses, with: event) }
    func letGo() { for c in held { onKey?(c, false, 0) }; held = [] }
    override func resignFirstResponder() -> Bool { letGo(); return super.resignFirstResponder() }
}

// The keys an iPhone keyboard does not have. Modifiers stay on for the next key only.
@MainActor @Observable final class Mods { var on: UInt32 = 0; func take() -> UInt32 { defer { on = 0 }; return on } }

struct KeyBar: View {
    @Bindable var mods: Mods
    var mac: Bool
    @Binding var writing: Bool
    var tap: (Tap, UInt32) -> Void
    var hide: () -> Void
    func mod(_ s: String, _ b: UInt32, _ name: LocalizedStringKey) -> some View {
        Button { mods.on ^= b } label: { cap(Text(s), mods.on & b != 0) }.accessibilityLabel(name)
    }
    func key(_ t: Text, _ c: UInt16, _ name: LocalizedStringKey) -> some View { Button { tap(.key(c), mods.take()) } label: { cap(t, false) }.buttonRepeatBehavior(.enabled).accessibilityLabel(name) }
    func chord(_ t: String, _ c: UInt16, _ f: UInt32, _ n: LocalizedStringKey) -> some View { Button { tap(.key(c), f) } label: { cap(Text(t), false) }.accessibilityLabel(n) }
    func cap(_ t: Text, _ on: Bool) -> some View {
        t.font(.system(size: 17)).frame(minWidth: 44, minHeight: 40).foregroundStyle(on ? Color(red: 0.07, green: 0.09, blue: 0.11) : .white)
            .background(on ? Color(red: 0.73, green: 0.84, blue: 0.89) : Color.white.opacity(0.12), in: .rect(cornerRadius: 8))
    }
    var body: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    Button { writing.toggle() } label: { cap(Text(Image(systemName: "text.bubble")), writing) }.accessibilityLabel("Write a text and send it")
                    key(Text("esc"), 53, "Escape"); key(Text(Image(systemName: "arrow.right.to.line")), 48, "Tab")
                    mod("⌃", 2, "Control")
                    if mac { mod("⌥", 4, "Option"); mod("⌘", 8, "Command"); mod("⇧", 1, "Shift") }
                    key(Text(Image(systemName: "arrow.left")), 123, "Left"); key(Text(Image(systemName: "arrow.down")), 125, "Down")
                    key(Text(Image(systemName: "arrow.up")), 126, "Up"); key(Text(Image(systemName: "arrow.right")), 124, "Right")
                    if mac {
                        chord("⌘C", 8, 8, "Copy"); chord("⌘V", 9, 8, "Paste"); chord("⌘Z", 6, 8, "Undo"); chord("⌘⇥", 48, 8, "Next app"); chord("⌘S", 1, 8, "Save")
                    }
                    if !mac { ForEach(["|", "/", "-", "~"], id: \.self) { c in Button { tap(.text(c), mods.take()) } label: { cap(Text(c), false) } } }
                }.padding(.leading, 8)
            }
            Button(action: hide) { cap(Text(Image(systemName: "keyboard.chevron.compact.down")), false) }.accessibilityLabel("Hide keyboard").padding(.trailing, 8)
        }.frame(height: 52).background(Color(red: 0.07, green: 0.09, blue: 0.11))
    }
}

// For longer texts: a normal field, with autocorrection and dictation, sent when it reads well.
struct Composer: View {
    var send: (String, Bool) -> Void
    @State private var text = ""
    @FocusState private var on: Bool
    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Write or dictate here", text: $text, axis: .vertical).lineLimit(1...4).focused($on).font(.ui(17)).foregroundStyle(.white).tint(.white)
                .padding(.horizontal, 12).padding(.vertical, 10).background(.white.opacity(0.12), in: .rect(cornerRadius: 10))
            Button("Send") { go(false) }.font(.ui(16, .semibold)).frame(minWidth: 56, minHeight: 44)
            Button { go(true) } label: { Image(systemName: "return").font(.system(size: 17, weight: .semibold)).frame(width: 44, height: 44) }.accessibilityLabel("Send and press Return")
        }
        .foregroundStyle(Color(red: 0.73, green: 0.84, blue: 0.89)).padding(.horizontal, 8).padding(.top, 8).background(Color(red: 0.07, green: 0.09, blue: 0.11))
        .environment(\.colorScheme, .dark).onAppear { on = true }
    }
    func go(_ enter: Bool) { if !text.isEmpty || enter { send(text, enter); text = "" } }
}
