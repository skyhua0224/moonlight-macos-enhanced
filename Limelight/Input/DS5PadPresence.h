#pragma once

// Which virtual pad the host should have for the pads that exist on this Mac. Header-only C so
// tests/ds5-presence builds it without Apple frameworks.
//
// The host creates a pad when it hears of one (arrival packet, or a multi-controller packet whose
// active mask has the pad's bit) and frees it when a multi-controller packet clears the bit. So:
//   * the active mask is the set of player numbers that have a real pad now, never a constant;
//   * a pad that goes away sends one packet with its bit cleared;
//   * nothing is ever sent for a number without a real pad (a neutral event would create it).

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define DS5_PAD_MAX 4

// The active mask for the numbers in `assigned` (bit n set: player n has a pad).
static inline uint16_t ds5_pad_active_mask(unsigned assigned) { return (uint16_t)(assigned & ((1u << DS5_PAD_MAX) - 1u)); }

// The number for a pad that appears: its remembered number when that is still free (so a pad that
// comes back is the same player), otherwise the lowest free one. -1 when all four are taken.
static inline int ds5_pad_choose_number(unsigned assigned, int remembered) {
  if (remembered >= 0 && remembered < DS5_PAD_MAX && (assigned & (1u << remembered)) == 0u) return remembered;
  for (int number = 0; number < DS5_PAD_MAX; number++) {
    if ((assigned & (1u << number)) == 0u) return number;
  }
  return -1;
}

// Whether a neutral or any other packet may be sent for this pad: it must still exist and the host
// must have heard of it already.
static inline bool ds5_pad_may_send(bool padExists, bool announced) { return padExists && announced; }

// The HID driver (pads read straight from IOHIDManager) may send only after it parsed a report from a
// real pad. Without one, any controller packet would create a virtual pad on the host.
static inline bool ds5_hid_may_send(bool hidPadReportSeen) { return hidPadReportSeen; }

// The slot whose pad is this very object, or -1. GameController's player number cannot be the key: the
// host's LED requests rewrite it (down to "unset") and a Bluetooth reconnect resets it.
static inline int ds5_pad_slot_for_identity(const void *const *owners, int count, const void *identity) {
  if (identity == NULL) return -1;
  for (int slot = 0; slot < count; slot++) {
    if (owners[slot] == identity) return slot;
  }
  return -1;
}

// Which backend takes a GameController pad when the stream runs with the HID driver ("DualSense-only" mode).
//
// In that mode IOHIDManager (HIDSupport) is meant to carry every pad except a DualSense, but it only has parsers for a
// few report layouts. A pad it cannot parse (an Xbox pad over Bluetooth LE on macOS 27) was dropped by both paths and
// the host never heard of it (#139). The rule now: a DualSense always comes through GameController; any other pad is
// left to the HID driver as long as it delivers parsed reports, and is taken by GameController when it has not
// reported for DS5_GC_FALLBACK_SCANS scans of one second each (an idle pad gives the HID driver time to speak first).
typedef enum {
  DS5_GC_PAD_TAKE = 0,         // attach it to ControllerSupport
  DS5_GC_PAD_WAIT = 1,         // not yet: the HID driver may still claim it
  DS5_GC_PAD_LEAVE_TO_HID = 2  // the HID driver delivers; attaching would send the same pad twice
} ds5_gc_pad_route;

#define DS5_GC_FALLBACK_SCANS 3u

static inline ds5_gc_pad_route ds5_gc_pad_route_for(bool dualSenseOnly, bool isDualSense, bool hidReportSeen,
                                                    unsigned scansUnclaimed) {
  if (!dualSenseOnly || isDualSense) return DS5_GC_PAD_TAKE;
  if (hidReportSeen) return DS5_GC_PAD_LEAVE_TO_HID;
  return scansUnclaimed >= DS5_GC_FALLBACK_SCANS ? DS5_GC_PAD_TAKE : DS5_GC_PAD_WAIT;
}

static inline const char *ds5_gc_pad_route_name(ds5_gc_pad_route route) {
  return route == DS5_GC_PAD_TAKE ? "take" : route == DS5_GC_PAD_WAIT ? "wait" : "leave-to-hid";
}

// Issue #139 diagnostics. Whether the HID driver took a pad cannot be told from outside, so a pad GameController
// lists that IOHIDManager never produced a single input for in this long gets one warning with the HID side's state.
// A pad GameController owns (DualSense) or any pad with the system driver is never the HID driver's business.
#define DS5_HID_SILENCE_WARN_SECONDS 10.0

static inline bool ds5_hid_silence_warn_due(bool dualSenseOnly, bool isDualSense, bool alreadyWarned,
                                            double listedSeconds, unsigned long hidInputs) {
  if (!dualSenseOnly || isDualSense || alreadyWarned) return false;
  return hidInputs == 0 && listedSeconds >= DS5_HID_SILENCE_WARN_SECONDS;
}
