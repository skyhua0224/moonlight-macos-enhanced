#pragma once

// Input and output reports of the 2026 Steam Controller (28DE:1302 over USB, 28DE:1303 over Bluetooth LE, 28DE:1304 and
// 28DE:1305 through a wireless puck). Header-only C so tests/steam-hid-layout builds it without Apple frameworks.
//
// Source: SDL src/joystick/hidapi/SDL_hidapi_steam_triton.c and steam/controller_structs.h (TritonMTUNoQuat_t,
// MsgHapticRumble, FeatureReportMsg). The state reports share one layout up to the sticks; byte 0 is the report id:
//   1 sequence, 2..5 buttons, 6..7 LT, 8..9 RT (0..32767), 10..17 left X, left Y, right X, right Y (signed, up is high).
// Then the trackpads (left X, Y, pressure, right X, Y, pressure) and the motion sensors (accel X, Y, Z, gyro X, Y, Z). Report
// 0x47 has a 16-bit trackpad timestamp before the pads and a 16-bit one before the sensors, the others one 32-bit timestamp
// before the sensors: the pads start at 18 or 20, the sensors at 34 in both.

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define STEAM_VENDOR_ID 0x28DEu
#define STEAM_PRODUCT_USB 0x1302u
#define STEAM_PRODUCT_BLE 0x1303u
#define STEAM_PRODUCT_PUCK 0x1304u
#define STEAM_PRODUCT_PUCK_NEREID 0x1305u
// The collection that carries the reports; the others are the controller's own mouse and keyboard.
#define STEAM_USAGE_PAGE 0xFF00u

#define STEAM_REPORT_STATE 0x42u
#define STEAM_REPORT_STATE_BLE 0x45u
#define STEAM_REPORT_STATE_TIMESTAMP 0x47u
#define STEAM_REPORT_WIRELESS_X 0x46u
#define STEAM_REPORT_WIRELESS 0x79u
#define STEAM_STATE_MIN_LENGTH 18u
#define STEAM_STATE_FULL_LENGTH 46u

#define STEAM_BUTTON_A 0x00000001u
#define STEAM_BUTTON_B 0x00000002u
#define STEAM_BUTTON_X 0x00000004u
#define STEAM_BUTTON_Y 0x00000008u
#define STEAM_BUTTON_QAM 0x00000010u
#define STEAM_BUTTON_RS 0x00000020u
#define STEAM_BUTTON_START 0x00000040u
#define STEAM_BUTTON_R4 0x00000080u
#define STEAM_BUTTON_R5 0x00000100u
#define STEAM_BUTTON_RB 0x00000200u
#define STEAM_BUTTON_DOWN 0x00000400u
#define STEAM_BUTTON_RIGHT 0x00000800u
#define STEAM_BUTTON_LEFT 0x00001000u
#define STEAM_BUTTON_UP 0x00002000u
#define STEAM_BUTTON_BACK 0x00004000u
#define STEAM_BUTTON_LS 0x00008000u
#define STEAM_BUTTON_GUIDE 0x00010000u
#define STEAM_BUTTON_L4 0x00020000u
#define STEAM_BUTTON_L5 0x00040000u
#define STEAM_BUTTON_LB 0x00080000u
#define STEAM_RIGHT_PAD_TOUCH 0x00200000u
#define STEAM_RIGHT_PAD_CLICK 0x00400000u
#define STEAM_LEFT_PAD_TOUCH 0x02000000u
#define STEAM_LEFT_PAD_CLICK 0x04000000u

// The controller acts as a mouse and keyboard ("lizard mode") again a few seconds after the last setting that turned it off.
#define STEAM_SETTINGS_INTERVAL_SECONDS 3.0
#define STEAM_SETTINGS_REPORT_ID 1u
#define STEAM_SETTINGS_REPORT_LENGTH 64u

// The motors stop about 50 ms after the last rumble report.
#define STEAM_RUMBLE_RESEND_US 40000
#define STEAM_RUMBLE_REPORT_ID 0x80u
#define STEAM_RUMBLE_REPORT_LENGTH 10u

typedef struct {
  int16_t x;
  int16_t y;
  uint16_t pressure;
} steam_pad;

typedef struct {
  uint32_t buttons;
  uint8_t left_trigger;
  uint8_t right_trigger;
  int16_t left_x;
  int16_t left_y;
  int16_t right_x;
  int16_t right_y;
  bool full;  // the report carries the fields below
  steam_pad pads[2];  // left, right
  int16_t accel[3];
  int16_t gyro[3];
} steam_state;

static inline bool steam_is_controller(unsigned vendor, unsigned product) {
  return vendor == STEAM_VENDOR_ID && product >= STEAM_PRODUCT_USB && product <= STEAM_PRODUCT_PUCK_NEREID;
}

// A puck shows one HID interface per controller it can carry, whether or not a controller is there.
static inline bool steam_is_puck(unsigned product) { return product == STEAM_PRODUCT_PUCK || product == STEAM_PRODUCT_PUCK_NEREID; }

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
  out->full = length >= STEAM_STATE_FULL_LENGTH;
  if (!out->full) return true;
  const uint8_t *pad = report + (report[0] == STEAM_REPORT_STATE_TIMESTAMP ? 20 : 18);
  for (int i = 0; i < 2; i++, pad += 6) {
    out->pads[i].x = (int16_t)steam_u16(pad);
    out->pads[i].y = (int16_t)steam_u16(pad + 2);
    out->pads[i].pressure = steam_u16(pad + 4);
  }
  for (int i = 0; i < 3; i++) {
    out->accel[i] = (int16_t)steam_u16(report + 34 + 2 * i);
    out->gyro[i] = (int16_t)steam_u16(report + 40 + 2 * i);
  }
  return true;
}

// Whether what the gamepad packet carries differs; the pads and sensors have packets of their own.
static inline bool steam_gamepad_changed(const steam_state *a, const steam_state *b) {
  return a->buttons != b->buttons || a->left_trigger != b->left_trigger || a->right_trigger != b->right_trigger || a->left_x != b->left_x ||
         a->left_y != b->left_y || a->right_x != b->right_x || a->right_y != b->right_y;
}

typedef enum { STEAM_WIRELESS_NONE = 0, STEAM_WIRELESS_DISCONNECT = 1, STEAM_WIRELESS_CONNECT = 2 } steam_wireless;

static inline steam_wireless steam_parse_wireless(const uint8_t *report, size_t length) {
  if (length < 2 || (report[0] != STEAM_REPORT_WIRELESS && report[0] != STEAM_REPORT_WIRELESS_X)) return STEAM_WIRELESS_NONE;
  return report[1] == 1 ? STEAM_WIRELESS_DISCONNECT : report[1] == 2 ? STEAM_WIRELESS_CONNECT : STEAM_WIRELESS_NONE;
}

typedef struct {
  float x;
  float y;
  float pressure;
} steam_touch;

// The virtual PlayStation pad has one touchpad: the left trackpad is its left half, the right one its right half. 0..1 from
// the top left.
static inline steam_touch steam_touch_from_pad(steam_pad pad, bool right) {
  steam_touch touch;
  touch.x = ((float)pad.x / 65536.0f + 0.5f) * 0.5f + (right ? 0.5f : 0.0f);
  touch.y = 0.5f - (float)pad.y / 65536.0f;
  touch.pressure = pad.pressure >= 32768u ? 1.0f : (float)pad.pressure / 32768.0f;
  return touch;
}

// Sensor axes to the protocol's (SDL's): x, z, -y. The gyro spans +-2000 deg/s, the accelerometer +-2 g.
static inline void steam_motion(const int16_t raw[3], float full_scale, float out[3]) {
  const float scale = full_scale / 32768.0f;
  out[0] = (float)raw[0] * scale;
  out[1] = (float)raw[2] * scale;
  out[2] = -(float)raw[1] * scale;
}
#define STEAM_GYRO_FULL_SCALE 2000.0f
#define STEAM_ACCEL_FULL_SCALE (2.0f * 9.80665f)

typedef enum { STEAM_IMU_KEEP = 0, STEAM_IMU_OFF, STEAM_IMU_ON } steam_imu;

// ID_SET_SETTINGS_VALUES (0x87), 3 bytes per setting: SETTING_LIZARD_MODE (9) = LIZARD_MODE_OFF (0), and SETTING_IMU_MODE
// (48) = raw accelerometer (0x08) and raw gyro (0x10), or off.
static inline void steam_build_settings(uint8_t report[STEAM_SETTINGS_REPORT_LENGTH], steam_imu imu) {
  memset(report, 0, STEAM_SETTINGS_REPORT_LENGTH);
  report[0] = STEAM_SETTINGS_REPORT_ID;
  report[1] = 0x87;
  report[2] = imu == STEAM_IMU_KEEP ? 3 : 6;
  report[3] = 9;
  if (imu != STEAM_IMU_KEEP) report[6] = 48;
  if (imu == STEAM_IMU_ON) report[7] = 0x18;
}

static inline void steam_build_rumble(uint8_t report[STEAM_RUMBLE_REPORT_LENGTH], uint16_t low, uint16_t high) {
  memset(report, 0, STEAM_RUMBLE_REPORT_LENGTH);
  report[0] = STEAM_RUMBLE_REPORT_ID;
  report[4] = (uint8_t)low;
  report[5] = (uint8_t)(low >> 8);
  report[7] = (uint8_t)high;
  report[8] = (uint8_t)(high >> 8);
}
