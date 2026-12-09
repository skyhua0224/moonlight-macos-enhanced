import AppKit
import Carbon.HIToolbox
func check(_ name: String, _ ok: Bool) { print((ok ? "PASS" : "FAIL") + ": " + name); if !ok { exit(1) } }
let action = StreamShortcutProfile.releaseMouseCaptureAction
let shortcuts = StreamShortcutProfile.defaultShortcuts()
func err(_ s: StreamShortcut, _ a: String = action) -> String? {
  StreamShortcutProfile.validationErrorKey(for: s, action: a, shortcuts: shortcuts, keyboardTranslationRules: [])
}
let preset = StreamShortcutProfile.moonlightReleaseMouseCaptureShortcut()
check("default release shortcut is unchanged: Control+Option, modifiers only", shortcuts[action]!.modifierOnly && shortcuts[action]!.modifierFlags == [.control, .option])
check("modifier-only pair is still accepted", err(StreamShortcut(modifierFlags: [.control, .option], modifierOnly: true)) == nil)
check("one modifier alone is refused", err(StreamShortcut(modifierFlags: [.control], modifierOnly: true)) == "Shortcut requires two modifiers")
check("Moonlight preset is Ctrl+Option+Shift+Z", preset.keyCode == kVK_ANSI_Z && preset.modifierFlags == [.control, .option, .shift] && !preset.modifierOnly)
check("Moonlight preset passes validation", err(preset) == nil)
check("modifiers plus a key with two modifiers is accepted", err(StreamShortcut(keyCode: kVK_ANSI_X, modifierFlags: [.control, .command])) == nil)
check("a key with one modifier is refused", err(StreamShortcut(keyCode: kVK_ANSI_X, modifierFlags: [.control])) == "Shortcut requires two modifiers")
check("a bare key is refused", err(StreamShortcut(keyCode: kVK_ANSI_X, modifierFlags: [])) == "Shortcut requires two modifiers")
check("an unsupported key is refused", err(StreamShortcut(keyCode: 0x7F, modifierFlags: [.control, .option])) == "Shortcut key unsupported")
var taken = shortcuts; taken[StreamShortcutProfile.typeClipboardTextAction] = preset
check("the preset is refused when another action holds it", StreamShortcutProfile.validationErrorKey(for: preset, action: action, shortcuts: taken, keyboardTranslationRules: []) == "Shortcut already in use")
check("other actions still need a regular key", err(StreamShortcut(modifierFlags: [.control, .option], modifierOnly: true), StreamShortcutProfile.toggleMouseModeAction) == "Shortcut must include regular key")
check("only the release action may be modifiers alone", StreamShortcutProfile.allowsModifierOnlyShortcut(for: action) && !StreamShortcutProfile.allowsModifierOnlyShortcut(for: StreamShortcutProfile.toggleMouseModeAction))
check("a key-based release shortcut survives normalization", StreamShortcutProfile.normalizedShortcuts([action: preset])[action]!.isEqual(preset))
check("display tokens", StreamShortcutProfile.displayTokens(for: preset) == ["⌃", "⌥", "⇧", "Z"])
