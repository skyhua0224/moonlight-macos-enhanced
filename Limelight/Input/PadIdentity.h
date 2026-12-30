#pragma once

// What kind of pad a physical controller is, and what the host is told about it (issue #139). Header-only C so
// tests/pad-identity builds it without Apple frameworks.
//
// The host builds one virtual pad per player number from the controller-arrival packet. Three things went wrong with
// two different pads connected (an Xbox pad and a DualSense):
//   * the arrival type came from the session's declared host gamepad (x360, ds4, ds5), which the client chose once at
//     launch for the whole session: with a DualSense connected it declared ds5, so the Xbox pad was announced as a
//     PlayStation pad too (type 2, no capabilities, as in the host log of 2026-12-08);
//   * the launch declared ds5 whenever any DualSense existed, and a declared ds5 makes the host emulate a DualSense for
//     every pad of the session, whatever each pad announces;
//   * the HID driver spoke as player 0 with the active mask 1 and never announced its pad, so a second pad (or the
//     DualSense GameController carries as player 0) shared one host pad with it.
// The rules here are the part of the fix that needs no Apple frameworks.

#include <ctype.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

// The controller types of the wire protocol (LI_CTYPE_*).
#define PAD_WIRE_UNKNOWN 0u
#define PAD_WIRE_XBOX 1u
#define PAD_WIRE_PLAYSTATION 2u
#define PAD_WIRE_NINTENDO 3u

typedef enum {
  PAD_FAMILY_UNKNOWN = 0,
  PAD_FAMILY_XBOX,
  PAD_FAMILY_PLAYSTATION,
  PAD_FAMILY_NINTENDO,
  PAD_FAMILY_STEAM
} pad_family;

// USB vendor ids of the three console makers.
static inline pad_family pad_family_from_usb_vendor(unsigned vendor) {
  switch (vendor) {
    case 0x045Eu: return PAD_FAMILY_XBOX;
    case 0x054Cu: return PAD_FAMILY_PLAYSTATION;
    case 0x057Eu: return PAD_FAMILY_NINTENDO;
    default: return PAD_FAMILY_UNKNOWN;
  }
}

static inline bool pad_text_has(const char *haystack, const char *needle) {
  if (haystack == NULL || needle == NULL || *needle == 0) return false;
  const size_t length = strlen(needle);
  for (const char *p = haystack; *p != 0; p++) {
    size_t k = 0;
    while (k < length && p[k] != 0 && tolower((unsigned char)p[k]) == tolower((unsigned char)needle[k])) k++;
    if (k == length) return true;
  }
  return false;
}

// The family from the names GameController gives a pad (GCController.productCategory, vendorName), for a pad whose
// gamepad profile class does not say. The product category strings are "DualSense", "DualShock 4", "Xbox One",
// "Xbox 360", "Switch Pro Controller"; third-party pads that present as one of these report the same category.
static inline pad_family pad_family_from_names(const char *category, const char *vendor) {
  const char *texts[2] = {category, vendor};
  for (int i = 0; i < 2; i++) {
    if (pad_text_has(texts[i], "dualsense") || pad_text_has(texts[i], "dualshock") || pad_text_has(texts[i], "playstation") ||
        pad_text_has(texts[i], "sony"))
      return PAD_FAMILY_PLAYSTATION;
    if (pad_text_has(texts[i], "xbox") || pad_text_has(texts[i], "microsoft")) return PAD_FAMILY_XBOX;
    if (pad_text_has(texts[i], "switch") || pad_text_has(texts[i], "joy-con") || pad_text_has(texts[i], "nintendo"))
      return PAD_FAMILY_NINTENDO;
  }
  return PAD_FAMILY_UNKNOWN;
}

// The type in the arrival packet. A pad whose maker is known is announced as what it is: an Xbox pad never as a
// PlayStation pad and the other way round, whatever the session declared. A pad of unknown make (a generic pad)
// follows the session's declared type, which is the only thing known about it.
static inline unsigned pad_wire_type(pad_family family, unsigned declared_fallback) {
  switch (family) {
    case PAD_FAMILY_XBOX: return PAD_WIRE_XBOX;
    case PAD_FAMILY_PLAYSTATION: return PAD_WIRE_PLAYSTATION;
    case PAD_FAMILY_NINTENDO: return PAD_WIRE_NINTENDO;
    default: return declared_fallback;
  }
}

// Whether a pad may be told it has touchpad, motion, light and the like. Only PlayStation pads have them; for a pad of
// unknown make the session's declared type decides, as before.
static inline bool pad_allows_playstation_extensions(pad_family family, unsigned declared_fallback) {
  return pad_wire_type(family, declared_fallback) == PAD_WIRE_PLAYSTATION;
}

// The host gamepad a launch with the Automatic setting declares. A declared ds5 makes the host emulate a DualSense for
// every pad of the session, so it is declared only when every pad present is a DualSense. With any other pad connected
// nothing is declared and each pad is emulated from what its own arrival says.
static inline bool pad_declare_ds5_automatically(unsigned dualsense_pads, unsigned other_pads) {
  return dualsense_pads > 0u && other_pads == 0u;
}
