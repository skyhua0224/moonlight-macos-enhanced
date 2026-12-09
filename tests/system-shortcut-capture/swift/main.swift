import AppKit
import Carbon.HIToolbox
func check(_ name: String, _ ok: Bool) { print((ok ? "PASS" : "FAIL") + ": " + name); if !ok { exit(1) } }
func err(_ s: StreamShortcut, _ existing: [StreamShortcut] = []) -> String? {
  StreamShortcutProfile.passThroughErrorKey(for: s, existing: existing)
}
let optionK = StreamShortcut(keyCode: kVK_ANSI_K, modifierFlags: [.option])
check("a key with a modifier can be added", err(optionK) == nil)
check("a key without a modifier is refused", err(StreamShortcut(keyCode: kVK_ANSI_K, modifierFlags: [])) == "Shortcut requires modifier")
check("modifiers alone are refused", err(StreamShortcut(modifierFlags: [.option], modifierOnly: true)) == "Shortcut must include regular key")
check("a key the profile cannot name is refused", err(StreamShortcut(keyCode: 0x7F, modifierFlags: [.option])) == "Shortcut must include regular key")
check("Force Quit is refused", err(StreamShortcut(keyCode: kVK_Escape, modifierFlags: [.option, .command])) == "Shortcut never captured")
check("Lock Screen is refused", err(StreamShortcut(keyCode: kVK_ANSI_Q, modifierFlags: [.control, .command])) == "Shortcut never captured")
check("a duplicate is refused", err(optionK, [StreamShortcut(keyCode: kVK_ANSI_K, modifierFlags: [.option])]) == "Shortcut already in use")
check("the same key with other modifiers is not a duplicate", err(optionK, [StreamShortcut(keyCode: kVK_ANSI_K, modifierFlags: [.option, .shift])]) == nil)
let full = (0..<StreamShortcutProfile.passThroughLimit).map { StreamShortcut(keyCode: $0, modifierFlags: [.control, .shift]) }
check("the list is limited", err(optionK, full) == "Pass-through list full")
let stored = [optionK, StreamShortcut(keyCode: kVK_ANSI_K, modifierFlags: [.option]), StreamShortcut(keyCode: kVK_ANSI_K, modifierFlags: []),
              StreamShortcut(keyCode: kVK_Escape, modifierFlags: [.option, .command]), StreamShortcut(keyCode: kVK_ANSI_X, modifierFlags: [.control, .shift])]
let kept = StreamShortcutProfile.normalizedPassThrough(stored)
check("a stored list keeps only valid, distinct entries in order", kept.count == 2 && kept[0].isEqual(optionK) && kept[1].keyCode == kVK_ANSI_X)
check("nil and empty lists stay empty", StreamShortcutProfile.normalizedPassThrough(nil).isEmpty)
check("Option+Space is a system shortcut a translation rule needs capture for",
      KeyboardTranslationProfile.isMacSystemShortcut(StreamShortcut(keyCode: kVK_Space, modifierFlags: [.option])))
check("Option+Shift+Space is not",
      !KeyboardTranslationProfile.isMacSystemShortcut(StreamShortcut(keyCode: kVK_Space, modifierFlags: [.option, .shift])))
check("the list round-trips through a property list", {
  let data = try! PropertyListEncoder().encode(kept)
  let back = try! PropertyListDecoder().decode([StreamShortcut].self, from: data)
  return back.count == kept.count && zip(back, kept).allSatisfy { $0.isEqual($1) }
}())
