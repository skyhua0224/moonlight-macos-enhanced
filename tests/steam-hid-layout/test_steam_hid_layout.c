// The 2026 Steam Controller's reports: what is a state, what each field decodes to, and the two reports sent back.
#include <stdio.h>
#include "../../Limelight/Input/SteamHIDLayout.h"

static int failures = 0;
#define CHECK(c) do { if (!(c)) { printf("FAIL line %d: %s\n", __LINE__, #c); failures++; } } while (0)

int main(void) {
  CHECK(steam_is_controller(0x28DE, 0x1303));
  CHECK(steam_is_controller(0x28DE, 0x1302));
  CHECK(steam_is_controller(0x28DE, 0x1304) && steam_is_controller(0x28DE, 0x1305));
  CHECK(!steam_is_controller(0x28DE, 0x1301) && !steam_is_controller(0x28DE, 0x1306));
  CHECK(steam_is_puck(0x1304) && steam_is_puck(0x1305) && !steam_is_puck(0x1302) && !steam_is_puck(0x1303));
  CHECK(!steam_is_controller(0x045E, 0x1303));

  uint8_t report[46] = {0x45, 7, 0x01, 0x20, 0x08, 0x00, 0xFF, 0x7F, 0x00, 0x40, 0xFF, 0x7F, 0x00, 0x80, 0x00, 0x00, 0xFF, 0xFF};
  steam_state state = {0};
  CHECK(steam_parse_state(report, sizeof(report), &state));
  CHECK(state.buttons == (STEAM_BUTTON_A | STEAM_BUTTON_UP | STEAM_BUTTON_LB));
  CHECK(state.left_trigger == 255 && state.right_trigger == 128);
  CHECK(state.left_x == 32767 && state.left_y == -32768 && state.right_x == 0 && state.right_y == -1);

  const steam_state before = state;
  CHECK(!steam_parse_state(report, STEAM_STATE_MIN_LENGTH - 1, &state));
  report[0] = 0x43;
  CHECK(!steam_parse_state(report, sizeof(report), &state));
  CHECK(memcmp(&before, &state, sizeof(state)) == 0);
  const uint8_t ids[2] = {0x42, 0x47};
  for (int i = 0; i < 2; i++) {
    steam_state decoded = {0};
    report[0] = ids[i];
    CHECK(steam_parse_state(report, sizeof(report), &decoded));
    CHECK(decoded.buttons == before.buttons && decoded.left_trigger == 255 && decoded.right_trigger == 128);
    CHECK(decoded.left_x == 32767 && decoded.left_y == -32768 && decoded.right_x == 0 && decoded.right_y == -1);
  }
  report[7] = 0xFF;
  CHECK(steam_parse_state(report, sizeof(report), &state) && state.left_trigger == 0);

  uint8_t settings[STEAM_SETTINGS_REPORT_LENGTH];
  steam_build_settings(settings, STEAM_IMU_KEEP);
  const uint8_t expected[8] = {1, 0x87, 3, 9, 0, 0, 0, 0};
  CHECK(memcmp(settings, expected, sizeof(expected)) == 0);
  steam_build_settings(settings, STEAM_IMU_ON);
  const uint8_t imu_on[10] = {1, 0x87, 6, 9, 0, 0, 48, 0x18, 0, 0};
  CHECK(memcmp(settings, imu_on, sizeof(imu_on)) == 0);
  steam_build_settings(settings, STEAM_IMU_OFF);
  CHECK(settings[2] == 6 && settings[6] == 48 && settings[7] == 0);
  uint8_t rumble[STEAM_RUMBLE_REPORT_LENGTH];
  steam_build_rumble(rumble, 0x1234, 0xABCD);
  const uint8_t motors[10] = {0x80, 0, 0, 0, 0x34, 0x12, 0, 0xCD, 0xAB, 0};
  CHECK(memcmp(rumble, motors, sizeof(motors)) == 0);

  // Pads and sensors: the timestamp report has the pads two bytes later, the sensors at the same place.
  uint8_t full[46] = {0x45};
  full[18] = 0x00; full[19] = 0x80; full[20] = 0xFF; full[21] = 0x7F; full[22] = 0x00; full[23] = 0x40;  // left -32768, 32767, 16384
  full[24] = 0xFF; full[25] = 0x7F;                                                                      // right x 32767
  full[34] = 1; full[36] = 2; full[38] = 3; full[40] = 4; full[42] = 5; full[45] = 0x40;                 // gyro z 16384
  CHECK(steam_parse_state(full, sizeof(full), &state) && state.full);
  CHECK(state.pads[0].x == -32768 && state.pads[0].y == 32767 && state.pads[0].pressure == 16384 && state.pads[1].x == 32767);
  CHECK(state.accel[0] == 1 && state.accel[1] == 2 && state.accel[2] == 3 && state.gyro[0] == 4 && state.gyro[1] == 5 && state.gyro[2] == 16384);
  CHECK(steam_parse_state(full, 45, &state) && !state.full);
  uint8_t stamped[46] = {0x47};
  memcpy(stamped + 20, full + 18, 12);
  memcpy(stamped + 34, full + 34, 12);
  CHECK(steam_parse_state(stamped, sizeof(stamped), &state) && state.pads[0].x == -32768 && state.pads[1].x == 32767 && state.gyro[2] == 16384);

  const steam_touch left = steam_touch_from_pad(state.pads[0], false), right = steam_touch_from_pad(state.pads[1], true);
  CHECK(left.x == 0.0f && left.y < 0.001f && left.pressure == 0.5f);
  CHECK(right.x > 0.999f && right.x <= 1.0f && right.y == 0.5f);
  float gyro[3];
  steam_motion(state.gyro, STEAM_GYRO_FULL_SCALE, gyro);
  CHECK(gyro[1] == 1000.0f && gyro[0] > 0.0f && gyro[2] < 0.0f);  // x, z, -y

  const uint8_t gone[2] = {0x79, 1}, back[2] = {0x46, 2}, other[2] = {0x43, 1};
  CHECK(steam_parse_wireless(gone, 2) == STEAM_WIRELESS_DISCONNECT && steam_parse_wireless(back, 2) == STEAM_WIRELESS_CONNECT);
  CHECK(steam_parse_wireless(other, 2) == STEAM_WIRELESS_NONE && steam_parse_wireless(gone, 1) == STEAM_WIRELESS_NONE);

  if (failures == 0) printf("steam-hid-layout: ok\n");
  return failures != 0;
}
