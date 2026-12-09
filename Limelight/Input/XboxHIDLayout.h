#pragma once

// How an Xbox-family pad that IOHIDManager delivers as HID values is decoded (issue #139). Header-only C so
// tests/xbox-hid-layout builds it without Apple frameworks.
//
// A Microsoft pad does not have one HID layout. What differs between the layouts is declared in the pad's own
// report descriptor, so the layout is chosen per device from the elements it declares, never from the PID.
// Primary sources, as read on 2026-12-09:
//
//  * xpadneo docs/descriptors (xb1s_linux.md, xb1s_windows.md, xbxs.md): the descriptors as the pads send them.
//      - "Linux/Android mode" Xbox One S (045E:02FD) and Xbox Series X|S over Bluetooth LE
//        (045E:0B13): report 1 has X, Y (left stick), Z, Rz (right stick), Simulation Controls Brake and Accelerator
//        (triggers, 0..1023), a Hat switch (1..8, null state) and FIFTEEN buttons, usages 1..15. The Xbox One S adds
//        Consumer AC Back to report 1 and sends the Guide button as Consumer AC Home in report 2; the Series pad
//        adds Consumer Record (Share) to report 1 and has no report 2.
//      - "Windows mode" Xbox One S (045E:02E0 wireless): X, Y (left stick), Rx, Ry (right stick),
//        Z, Rz (triggers, 0..1023), Hat switch and TEN buttons, usages 1..10; the Guide button is Generic Desktop
//        Sys Main Menu (0x85) in report 2.
//  * SDL src/joystick/hidapi/SDL_hidapi_xboxone.c, Bluetooth state packet (report 1) for the same pads:
//      - 15-button layout (packets over 16 bytes: Xbox One S firmware 4.8 and later, Series X|S), bytes 14/15: A 0x01, B 0x02, X 0x08, Y 0x10, LB 0x40, RB 0x80; View 0x04, Menu 0x08,
//        Guide 0x10, LS 0x20, RS 0x40 (bit n-1 = usage n, so A=1 B=2 X=4 Y=5 LB=7 RB=8 View=11 Menu=12 Guide=13
//        LS=14 RS=15); Share in byte 16 bit 0 (Series X, firmware 5.5); Back may also arrive as AC Back.
//      - 16-byte packet of the original Xbox One S (firmware 3.1.1221, the compact descriptor): A 0x01, B 0x02, X 0x04, Y 0x08, LB 0x10,
//        RB 0x20, View 0x40, Menu 0x80 in byte 14, LS 0x01 and RS 0x02 in byte 15 (A=1 B=2 X=3 Y=4 LB=5 RB=6
//        View=7 Menu=8 LS=9 RS=10); the Guide button comes in its own report (id 2).
//  * Linux drivers/hid/hid-microsoft.c carries no button remap for these pads (only a force-feedback quirk), so
//    the kernel's generic mapping of the 15-button descriptor (usage n -> BTN_SOUTH, BTN_EAST, BTN_C, BTN_NORTH,
//    BTN_WEST, BTN_Z, BTN_TL, BTN_TR, BTN_TL2, BTN_TR2, BTN_SELECT, BTN_START, BTN_MODE, BTN_THUMBL, BTN_THUMBR)
//    agrees: usages 3, 6, 9 and 10 of that layout are not buttons of the pad.
//
// So there are two button layouts (wide: 15 usages; compact: 10 usages) and two axis layouts (the Windows-mode
// one with Rx/Ry sticks and Z/Rz triggers, the Linux-mode one with Z/Rz sticks and Simulation triggers). The
// declared button count tells the button layout, and Rx/Ry present tells the axis layout.

#include <math.h>
#include <stdbool.h>
#include <stdint.h>

#define XBOX_PAGE_GENERIC_DESKTOP 0x01u
#define XBOX_PAGE_SIMULATION 0x02u
#define XBOX_PAGE_BUTTON 0x09u
#define XBOX_PAGE_CONSUMER 0x0Cu

typedef enum { XBOX_BUTTONS_COMPACT = 0, XBOX_BUTTONS_WIDE = 1 } xbox_button_layout;
typedef enum { XBOX_AXES_SIM_TRIGGERS = 0, XBOX_AXES_RX_RY = 1 } xbox_axis_layout;

typedef struct {
  xbox_button_layout buttons;
  xbox_axis_layout axes;
} xbox_hid_layout;

// What the descriptor declares, as read from the device's input elements.
typedef struct {
  unsigned max_button_usage;  // the highest usage on the Button page, 0 when none
  bool has_rx;                // Generic Desktop Rx declared
  bool has_ry;                // Generic Desktop Ry declared
} xbox_descriptor_facts;

// The compact layout tops out at usage 10; anything that declares usage 11 or more is the wide one.
static inline xbox_hid_layout xbox_layout_from_descriptor(xbox_descriptor_facts facts) {
  xbox_hid_layout layout;
  layout.buttons = facts.max_button_usage >= 11u ? XBOX_BUTTONS_WIDE : XBOX_BUTTONS_COMPACT;
  layout.axes = (facts.has_rx || facts.has_ry) ? XBOX_AXES_RX_RY : XBOX_AXES_SIM_TRIGGERS;
  return layout;
}

// GuliKit KingKong (045E:02E0 as it appears to macOS) was always read as the compact, Rx/Ry layout.
static inline xbox_hid_layout xbox_layout_kingkong(void) {
  xbox_hid_layout layout = {XBOX_BUTTONS_COMPACT, XBOX_AXES_RX_RY};
  return layout;
}

static inline const char *xbox_button_layout_name(xbox_button_layout layout) {
  return layout == XBOX_BUTTONS_WIDE ? "wide(15)" : "compact(10)";
}
static inline const char *xbox_axis_layout_name(xbox_axis_layout layout) {
  return layout == XBOX_AXES_RX_RY ? "rx-ry+z-rz-triggers" : "z-rz+sim-triggers";
}

typedef enum {
  XBOX_CONTROL_NONE = 0,
  XBOX_CONTROL_A,
  XBOX_CONTROL_B,
  XBOX_CONTROL_X,
  XBOX_CONTROL_Y,
  XBOX_CONTROL_LB,
  XBOX_CONTROL_RB,
  XBOX_CONTROL_VIEW,
  XBOX_CONTROL_MENU,
  XBOX_CONTROL_GUIDE,
  XBOX_CONTROL_SHARE,
  XBOX_CONTROL_LS,
  XBOX_CONTROL_RS,
  XBOX_CONTROL_COUNT
} xbox_control;

typedef enum {
  XBOX_AXIS_NONE = 0,
  XBOX_AXIS_LEFT_X,
  XBOX_AXIS_LEFT_Y,
  XBOX_AXIS_RIGHT_X,
  XBOX_AXIS_RIGHT_Y,
  XBOX_AXIS_LEFT_TRIGGER,
  XBOX_AXIS_RIGHT_TRIGGER,
  XBOX_AXIS_HAT,
  XBOX_AXIS_COUNT
} xbox_axis;

static inline const char *xbox_control_name(xbox_control control) {
  switch (control) {
    case XBOX_CONTROL_A: return "A";
    case XBOX_CONTROL_B: return "B";
    case XBOX_CONTROL_X: return "X";
    case XBOX_CONTROL_Y: return "Y";
    case XBOX_CONTROL_LB: return "LB";
    case XBOX_CONTROL_RB: return "RB";
    case XBOX_CONTROL_VIEW: return "View";
    case XBOX_CONTROL_MENU: return "Menu";
    case XBOX_CONTROL_GUIDE: return "Guide";
    case XBOX_CONTROL_SHARE: return "Share";
    case XBOX_CONTROL_LS: return "LS";
    case XBOX_CONTROL_RS: return "RS";
    default: return "?";
  }
}

static inline const char *xbox_axis_name(xbox_axis axis) {
  switch (axis) {
    case XBOX_AXIS_LEFT_X: return "left-stick-x";
    case XBOX_AXIS_LEFT_Y: return "left-stick-y";
    case XBOX_AXIS_RIGHT_X: return "right-stick-x";
    case XBOX_AXIS_RIGHT_Y: return "right-stick-y";
    case XBOX_AXIS_LEFT_TRIGGER: return "LT";
    case XBOX_AXIS_RIGHT_TRIGGER: return "RT";
    case XBOX_AXIS_HAT: return "dpad";
    default: return "?";
  }
}

// What one HID usage means for a pad of this layout. At most one of control and axis is set.
typedef struct {
  xbox_control control;
  xbox_axis axis;
} xbox_usage_meaning;

static inline xbox_control xbox_button_page_control(xbox_button_layout layout, uint32_t usage) {
  if (layout == XBOX_BUTTONS_WIDE) {
    switch (usage) {
      case 1: return XBOX_CONTROL_A;
      case 2: return XBOX_CONTROL_B;
      case 4: return XBOX_CONTROL_X;
      case 5: return XBOX_CONTROL_Y;
      case 7: return XBOX_CONTROL_LB;
      case 8: return XBOX_CONTROL_RB;
      case 11: return XBOX_CONTROL_VIEW;
      case 12: return XBOX_CONTROL_MENU;
      case 13: return XBOX_CONTROL_GUIDE;
      case 14: return XBOX_CONTROL_LS;
      case 15: return XBOX_CONTROL_RS;
      default: return XBOX_CONTROL_NONE;
    }
  }
  switch (usage) {
    case 1: return XBOX_CONTROL_A;
    case 2: return XBOX_CONTROL_B;
    case 3: return XBOX_CONTROL_X;
    case 4: return XBOX_CONTROL_Y;
    case 5: return XBOX_CONTROL_LB;
    case 6: return XBOX_CONTROL_RB;
    case 7: return XBOX_CONTROL_VIEW;
    case 8: return XBOX_CONTROL_MENU;
    case 9: return XBOX_CONTROL_LS;
    case 10: return XBOX_CONTROL_RS;
    default: return XBOX_CONTROL_NONE;
  }
}

static inline xbox_usage_meaning xbox_decode_usage(xbox_hid_layout layout, uint32_t page, uint32_t usage) {
  xbox_usage_meaning meaning = {XBOX_CONTROL_NONE, XBOX_AXIS_NONE};
  switch (page) {
    case XBOX_PAGE_BUTTON:
      meaning.control = xbox_button_page_control(layout.buttons, usage);
      break;
    case XBOX_PAGE_CONSUMER:
      if (usage == 0x224u) meaning.control = XBOX_CONTROL_VIEW;        // AC Back
      else if (usage == 0x223u) meaning.control = XBOX_CONTROL_GUIDE;  // AC Home
      else if (usage == 0xB2u) meaning.control = XBOX_CONTROL_SHARE;   // Record
      break;
    case XBOX_PAGE_GENERIC_DESKTOP:
      switch (usage) {
        case 0x30u: meaning.axis = XBOX_AXIS_LEFT_X; break;
        case 0x31u: meaning.axis = XBOX_AXIS_LEFT_Y; break;
        case 0x39u: meaning.axis = XBOX_AXIS_HAT; break;
        case 0x85u: meaning.control = XBOX_CONTROL_GUIDE; break;  // Sys Main Menu
        case 0x32u:  // Z
          meaning.axis = layout.axes == XBOX_AXES_RX_RY ? XBOX_AXIS_LEFT_TRIGGER : XBOX_AXIS_RIGHT_X;
          break;
        case 0x35u:  // Rz
          meaning.axis = layout.axes == XBOX_AXES_RX_RY ? XBOX_AXIS_RIGHT_TRIGGER : XBOX_AXIS_RIGHT_Y;
          break;
        case 0x33u:  // Rx
          if (layout.axes == XBOX_AXES_RX_RY) meaning.axis = XBOX_AXIS_RIGHT_X;
          break;
        case 0x34u:  // Ry
          if (layout.axes == XBOX_AXES_RX_RY) meaning.axis = XBOX_AXIS_RIGHT_Y;
          break;
        default: break;
      }
      break;
    case XBOX_PAGE_SIMULATION:
      if (layout.axes == XBOX_AXES_SIM_TRIGGERS) {
        if (usage == 0xC5u) meaning.axis = XBOX_AXIS_LEFT_TRIGGER;        // Brake
        else if (usage == 0xC4u) meaning.axis = XBOX_AXIS_RIGHT_TRIGGER;  // Accelerator
      }
      break;
    default:
      break;
  }
  return meaning;
}

static inline bool xbox_usage_recognised(xbox_usage_meaning meaning) {
  return meaning.control != XBOX_CONTROL_NONE || meaning.axis != XBOX_AXIS_NONE;
}

// ---- Sticks -------------------------------------------------------------------------------------------------------
//
// A stick is two HID axes (X/Y, or Z/Rz, or Rx/Ry, see above). Both pads declare each axis as 0..65535 and rest near the
// middle of it, but never exactly on it: a Hall-effect stick idles a few hundred counts either side. What reaches the
// host must be what GameController gives the same pad (the owner's tester shows a still stick and a round range there):
//   1. each axis is scaled about the true centre of its own declared range, (min + max) / 2, with each half scaled by the
//      same half range, so neither side is skewed by the odd count of an even-sized range;
//   2. X and Y of one stick are then taken together: a radial dead zone (a circle, never a square gate), the remaining
//      travel remapped to the full range, and the vector clamped to the unit circle, so a corner position of a square
//      raw range comes out on the circle and the range is round;
//   3. the settings the GameController path already applies to its sticks (user dead zone, centre calibration, gain)
//      are applied the same way, so one pad behaves the same on both paths.
// Vertical axes are inverted (xbox_stick_shape): HID has up as the low value, the controller protocol has it high.

// Floor of the radial dead zone, as a fraction of full travel. A stick at rest reads within about +-0.03 of its centre
// (xpadneo and SDL traces of the Series pad); this keeps that jitter out without costing aim travel. The user's own
// dead zone setting still applies when it is larger.
#define XBOX_STICK_REST_FLOOR 0.06f

typedef struct {
  float deadzone;  // the user's radial dead zone, 0..0.3
  float centre_x;  // calibrated centre offset, as a fraction of full travel
  float centre_y;
  float gain;      // calibrated gain; 0 or less means 1
} xbox_stick_shaping;

static inline xbox_stick_shaping xbox_stick_shaping_default(void) {
  xbox_stick_shaping shaping = {0.0f, 0.0f, 0.0f, 1.0f};
  return shaping;
}

// One axis position as -1..1 about the true centre of the declared range. Each half is scaled by the half range, so the
// declared minimum is -1 and the declared maximum +1 whatever the parity of the range. 0 for a range with no extent.
static inline float xbox_axis_unit(int64_t value, int64_t logical_min, int64_t logical_max) {
  const int64_t span = logical_max - logical_min;
  if (span <= 0) return 0.0f;
  if (value < logical_min) value = logical_min;
  if (value > logical_max) value = logical_max;
  const double half = (double)span / 2.0;
  const double centre = (double)logical_min + half;
  double unit = ((double)value - centre) / half;
  if (unit > 1.0) unit = 1.0;
  if (unit < -1.0) unit = -1.0;
  return (float)unit;
}

typedef struct {
  int16_t x;
  int16_t y;
} xbox_stick_out;

// One stick, from its two HID axis positions in -1..1 (unit_y as HID has it, up low) to the protocol's signed 16-bit
// pair (up high). Symmetric: full deflection is +-32767.
static inline xbox_stick_out xbox_stick_shape(float unit_x, float unit_y_hid, xbox_stick_shaping shaping) {
  xbox_stick_out out = {0, 0};
  float x = unit_x - shaping.centre_x;
  float y = -unit_y_hid - shaping.centre_y;
  const float magnitude = sqrtf(x * x + y * y);
  float threshold = shaping.deadzone;
  if (threshold > 0.30f) threshold = 0.30f;
  if (threshold < XBOX_STICK_REST_FLOOR) threshold = XBOX_STICK_REST_FLOOR;
  if (magnitude <= threshold) return out;
  float remapped = (magnitude - threshold) / (1.0f - threshold);
  if (remapped > 1.0f) remapped = 1.0f;
  x = (x / magnitude) * remapped;
  y = (y / magnitude) * remapped;
  float gain = shaping.gain > 0.0f ? shaping.gain : 1.0f;
  if (gain < 0.25f) gain = 0.25f;
  if (gain > 2.0f) gain = 2.0f;
  x *= gain;
  y *= gain;
  if (x > 1.0f) x = 1.0f;
  if (x < -1.0f) x = -1.0f;
  if (y > 1.0f) y = 1.0f;
  if (y < -1.0f) y = -1.0f;
  out.x = (int16_t)lrintf(x * 32767.0f);
  out.y = (int16_t)lrintf(y * 32767.0f);
  return out;
}

// A trigger as 0..255 from the element's logical range (the pads declare 0..1023; the low byte of the raw value is
// not the trigger).
static inline uint8_t xbox_trigger_value(int64_t value, int64_t logical_min, int64_t logical_max) {
  const int64_t range = logical_max - logical_min;
  if (range <= 0) return 0;
  if (value < logical_min) value = logical_min;
  if (value > logical_max) value = logical_max;
  return (uint8_t)(((value - logical_min) * 255 + range / 2) / range);
}

#define XBOX_DPAD_UP 0x1u
#define XBOX_DPAD_RIGHT 0x2u
#define XBOX_DPAD_DOWN 0x4u
#define XBOX_DPAD_LEFT 0x8u

// The hat switch as a mask of directions. The pads declare 1..8 clockwise from up with a null state: a value outside
// the range (0 here) is neutral. A hat declared 0..7 works the same way.
static inline unsigned xbox_hat_mask(int64_t value, int64_t logical_min, int64_t logical_max) {
  static const unsigned masks[8] = {XBOX_DPAD_UP,
                                    XBOX_DPAD_UP | XBOX_DPAD_RIGHT,
                                    XBOX_DPAD_RIGHT,
                                    XBOX_DPAD_RIGHT | XBOX_DPAD_DOWN,
                                    XBOX_DPAD_DOWN,
                                    XBOX_DPAD_DOWN | XBOX_DPAD_LEFT,
                                    XBOX_DPAD_LEFT,
                                    XBOX_DPAD_LEFT | XBOX_DPAD_UP};
  if (logical_max - logical_min < 7) return 0;
  const int64_t index = value - logical_min;
  if (index < 0 || index > 7) return 0;
  return masks[index];
}

// Axis lines in the diagnostic log: a new line only when the value moved this far from the last logged one, so a stick
// sweep writes a handful of lines, not one per report.
#define XBOX_STICK_LOG_STEP 4096
#define XBOX_TRIGGER_LOG_STEP 16

static inline bool xbox_axis_should_log(int last_logged, int now, int step, bool have_last) {
  if (!have_last) return true;
  const int delta = now > last_logged ? now - last_logged : last_logged - now;
  if (delta >= step) return true;
  // The return to rest is always worth a line.
  return now == 0 && last_logged != 0;
}
