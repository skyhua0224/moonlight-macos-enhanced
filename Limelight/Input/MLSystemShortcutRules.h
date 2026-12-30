#pragma once

// Which key events the system shortcut tap (MLSystemShortcutCapture) takes from macOS and hands to the stream. A pure
// decision on the event's modifier bits and key code, kept free of AppKit and CoreGraphics so tests/system-shortcut-capture
// builds it with a plain C compiler; the tap calls this and nothing else decides it.
//
//  * Command or Control chords and function keys: macOS acts on them before an app sees them (Command-Tab,
//    Command-Space, Control-arrows, screenshots, F-keys).
//  * Option+Space (without Shift): the usual global hotkey of launchers, and Alt+Space on the host (#145).
//  * Custom pass-through keys the user listed (key plus exact modifiers), for a global hotkey of another app.
//  * Force Quit (Option-Command-Esc) and Lock Screen (Control-Command-Q) are never taken, so the Mac can always be
//    recovered, whatever the list holds.

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// CGEventFlags bit positions (the tap checks them against the CoreGraphics constants at build time).
enum {
  MLKeyFlagShift = 0x00020000,
  MLKeyFlagControl = 0x00040000,
  MLKeyFlagOption = 0x00080000,
  MLKeyFlagCommand = 0x00100000,
  MLKeyFlagFunction = 0x00800000,
  MLKeyFlagRelevant = MLKeyFlagShift | MLKeyFlagControl | MLKeyFlagOption | MLKeyFlagCommand | MLKeyFlagFunction,
};

// ANSI virtual key codes (Carbon HIToolbox Events.h).
enum {
  MLKeyCodeTab = 0x30,
  MLKeyCodeSpace = 0x31,
  MLKeyCodeEscape = 0x35,
  MLKeyCodeQ = 0x0C,
};

#define ML_PASS_THROUGH_KEY_CAPACITY 64

// One custom pass-through key: the key code and the modifiers that must be down (exactly these of MLKeyFlagRelevant).
typedef struct MLPassThroughKey {
  int64_t keyCode;
  uint64_t flags;
} MLPassThroughKey;

static inline bool MLShouldCaptureSystemShortcut(uint64_t flags, int64_t keyCode, bool isFunctionKey,
                                                 const MLPassThroughKey *custom, size_t customCount) {
  bool command = (flags & MLKeyFlagCommand) != 0;
  bool control = (flags & MLKeyFlagControl) != 0;
  bool option = (flags & MLKeyFlagOption) != 0;
  bool shift = (flags & MLKeyFlagShift) != 0;
  if (command && option && keyCode == MLKeyCodeEscape) {
    return false;
  }
  if (command && control && keyCode == MLKeyCodeQ) {
    return false;
  }
  if (command || control || isFunctionKey) {
    return true;
  }
  if (option && ((!shift && keyCode == MLKeyCodeSpace) || keyCode == MLKeyCodeTab)) {
    return true;
  }
  for (size_t i = 0; i < customCount && custom != NULL; i++) {
    if (custom[i].keyCode == keyCode && (flags & MLKeyFlagRelevant) == custom[i].flags) {
      return true;
    }
  }
  return false;
}
