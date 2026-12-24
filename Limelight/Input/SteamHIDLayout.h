#pragma once

// Input and output reports of the 2026 Steam Controller (28DE:1302 over USB, 28DE:1303 over Bluetooth LE). Header-only C
// so tests/steam-hid-layout builds it without Apple frameworks.
//
// Source: SDL src/joystick/hidapi/SDL_hidapi_steam_triton.c and steam/controller_structs.h (TritonMTUNoQuat_t,
// MsgHapticRumble, FeatureReportMsg). The state reports share one layout up to the sticks; byte 0 is the report id:
//   1 sequence, 2..5 buttons, 6..7 LT, 8..9 RT (0..32767), 10..17 left X, left Y, right X, right Y (signed, up is high).

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define STEAM_VENDOR_ID 0x28DEu
#define STEAM_PRODUCT_USB 0x1302u
#define STEAM_PRODUCT_BLE 0x1303u

#define STEAM_REPORT_STATE 0x42u
#define STEAM_REPORT_STATE_BLE 0x45u
#define STEAM_REPORT_STATE_TIMESTAMP 0x47u
#define STEAM_STATE_MIN_LENGTH 18u

#define STEAM_BUTTON_A 0x00000001u
#define STEAM_BUTTON_B 0x00000002u
#define STEAM_BUTTON_X 0x00000004u
#define STEAM_BUTTON_Y 0x00000008u
#define STEAM_BUTTON_QAM 0x00000010u
#define STEAM_BUTTON_RS 0x00000020u
#define STEAM_BUTTON_START 0x00000040u
#define STEAM_BUTTON_RB 0x00000200u
#define STEAM_BUTTON_DOWN 0x00000400u
#define STEAM_BUTTON_RIGHT 0x00000800u
#define STEAM_BUTTON_LEFT 0x00001000u
#define STEAM_BUTTON_UP 0x00002000u
#define STEAM_BUTTON_BACK 0x00004000u
#define STEAM_BUTTON_LS 0x00008000u
#define STEAM_BUTTON_GUIDE 0x00010000u
#define STEAM_BUTTON_LB 0x00080000u

// The controller acts as a mouse and keyboard ("lizard mode") again a few seconds after the last setting that turned it off.
#define STEAM_SETTINGS_INTERVAL_SECONDS 3.0
#define STEAM_SETTINGS_REPORT_ID 1u
#define STEAM_SETTINGS_REPORT_LENGTH 64u

// The motors stop about 50 ms after the last rumble report.
#define STEAM_RUMBLE_RESEND_US 40000
#define STEAM_RUMBLE_REPORT_ID 0x80u
#define STEAM_RUMBLE_REPORT_LENGTH 10u

typedef struct {
  uint32_t buttons;
  uint8_t left_trigger;
  uint8_t right_trigger;
  int16_t left_x;
  int16_t left_y;
  int16_t right_x;
  int16_t right_y;
} steam_state;

static inline bool steam_is_controller(unsigned vendor, unsigned product) {
  return vendor == STEAM_VENDOR_ID && (product == STEAM_PRODUCT_USB || product == STEAM_PRODUCT_BLE);
}

static inline uint16_t steam_u16(const uint8_t *bytes) { return (uint16_t)(bytes[0] | ((uint16_t)bytes[1] << 8)); }

static inline uint8_t steam_trigger(const uint8_t *bytes) {
  const int16_t raw = (int16_t)steam_u16(bytes);
  return raw <= 0 ? 0 : (uint8_t)(((int32_t)raw * 255 + 16383) / 32767);
}

// False for a report that is not a state (battery, mouse, keyboard) or is too short; `out` is then untouched.
static inline bool steam_parse_state(const uint8_t *report, size_t length, steam_state *out) {
  if (length < STEAM_STATE_MIN_LENGTH) return false;
  if (report[0] != STEAM_REPORT_STATE && report[0] != STEAM_REPORT_STATE_BLE && report[0] != STEAM_REPORT_STATE_TIMESTAMP) return false;
  out->buttons = (uint32_t)steam_u16(report + 2) | ((uint32_t)steam_u16(report + 4) << 16);
  out->left_trigger = steam_trigger(report + 6);
  out->right_trigger = steam_trigger(report + 8);
  out->left_x = (int16_t)steam_u16(report + 10);
  out->left_y = (int16_t)steam_u16(report + 12);
  out->right_x = (int16_t)steam_u16(report + 14);
  out->right_y = (int16_t)steam_u16(report + 16);
  return true;
}

// ID_SET_SETTINGS_VALUES (0x87) with one setting of 3 bytes: SETTING_LIZARD_MODE (9) = LIZARD_MODE_OFF (0).
static inline void steam_build_lizard_off(uint8_t report[STEAM_SETTINGS_REPORT_LENGTH]) {
  memset(report, 0, STEAM_SETTINGS_REPORT_LENGTH);
  report[0] = STEAM_SETTINGS_REPORT_ID;
  report[1] = 0x87;
  report[2] = 3;
  report[3] = 9;
}

static inline void steam_build_rumble(uint8_t report[STEAM_RUMBLE_REPORT_LENGTH], uint16_t low, uint16_t high) {
  memset(report, 0, STEAM_RUMBLE_REPORT_LENGTH);
  report[0] = STEAM_RUMBLE_REPORT_ID;
  report[4] = (uint8_t)low;
  report[5] = (uint8_t)(low >> 8);
  report[7] = (uint8_t)high;
  report[8] = (uint8_t)(high >> 8);
}
