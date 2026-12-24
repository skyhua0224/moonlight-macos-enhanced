// The 2026 Steam Controller's reports: what is a state, what each field decodes to, and the two reports sent back.
#include <stdio.h>
#include "../../Limelight/Input/SteamHIDLayout.h"

static int failures = 0;
#define CHECK(c) do { if (!(c)) { printf("FAIL line %d: %s\n", __LINE__, #c); failures++; } } while (0)

int main(void) {
  CHECK(steam_is_controller(0x28DE, 0x1303));
  CHECK(steam_is_controller(0x28DE, 0x1302));
  CHECK(!steam_is_controller(0x28DE, 0x1304));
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
  steam_build_lizard_off(settings);
  const uint8_t expected[8] = {1, 0x87, 3, 9, 0, 0, 0, 0};
  CHECK(memcmp(settings, expected, sizeof(expected)) == 0);
  uint8_t rumble[STEAM_RUMBLE_REPORT_LENGTH];
  steam_build_rumble(rumble, 0x1234, 0xABCD);
  const uint8_t motors[10] = {0x80, 0, 0, 0, 0x34, 0x12, 0, 0xCD, 0xAB, 0};
  CHECK(memcmp(rumble, motors, sizeof(motors)) == 0);

  if (failures == 0) printf("steam-hid-layout: ok\n");
  return failures != 0;
}
