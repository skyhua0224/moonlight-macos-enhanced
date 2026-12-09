#include "../../Limelight/Input/PadIdentity.h"

#include <stdio.h>

static int failures;

#define CHECK(condition) \
    do { \
        if (!(condition)) { \
            fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #condition); \
            failures++; \
        } \
    } while (0)

int main(void) {
    // The maker from the USB vendor id.
    CHECK(pad_family_from_usb_vendor(0x045E) == PAD_FAMILY_XBOX);
    CHECK(pad_family_from_usb_vendor(0x054C) == PAD_FAMILY_PLAYSTATION);
    CHECK(pad_family_from_usb_vendor(0x057E) == PAD_FAMILY_NINTENDO);
    CHECK(pad_family_from_usb_vendor(0x2DC8) == PAD_FAMILY_UNKNOWN);   // a third-party maker says nothing

    // The maker from the names GameController gives (the product category strings of macOS).
    CHECK(pad_family_from_names("DualSense", "DualSense Wireless Controller") == PAD_FAMILY_PLAYSTATION);
    CHECK(pad_family_from_names("DualShock 4", "Wireless Controller") == PAD_FAMILY_PLAYSTATION);
    CHECK(pad_family_from_names("Xbox One", "Xbox Wireless Controller") == PAD_FAMILY_XBOX);
    CHECK(pad_family_from_names("Xbox 360", NULL) == PAD_FAMILY_XBOX);
    CHECK(pad_family_from_names("Switch Pro Controller", "Nintendo") == PAD_FAMILY_NINTENDO);
    CHECK(pad_family_from_names(NULL, "Microsoft Controller") == PAD_FAMILY_XBOX);
    CHECK(pad_family_from_names("Gamepad", "Generic") == PAD_FAMILY_UNKNOWN);
    CHECK(pad_family_from_names(NULL, NULL) == PAD_FAMILY_UNKNOWN);
    CHECK(pad_family_from_names("", "") == PAD_FAMILY_UNKNOWN);

    // The arrival type: a pad of known make is announced as what it is, whatever the session declared. The 2026-12-08 host log
    // had an Xbox pad announced with type 2 (PlayStation) and no capabilities.
    const unsigned declared[4] = {PAD_WIRE_UNKNOWN, PAD_WIRE_XBOX, PAD_WIRE_PLAYSTATION, PAD_WIRE_NINTENDO};
    for (int i = 0; i < 4; i++) {
        CHECK(pad_wire_type(PAD_FAMILY_XBOX, declared[i]) == PAD_WIRE_XBOX);
        CHECK(pad_wire_type(PAD_FAMILY_PLAYSTATION, declared[i]) == PAD_WIRE_PLAYSTATION);
        CHECK(pad_wire_type(PAD_FAMILY_NINTENDO, declared[i]) == PAD_WIRE_NINTENDO);
        CHECK(pad_wire_type(PAD_FAMILY_UNKNOWN, declared[i]) == declared[i]);   // only an unknown make follows the declared type
    }
    // PlayStation extensions (touchpad, motion, light) only for a PlayStation pad, or an unknown one the session calls one.
    CHECK(!pad_allows_playstation_extensions(PAD_FAMILY_XBOX, PAD_WIRE_PLAYSTATION));
    CHECK(pad_allows_playstation_extensions(PAD_FAMILY_PLAYSTATION, PAD_WIRE_XBOX));
    CHECK(pad_allows_playstation_extensions(PAD_FAMILY_UNKNOWN, PAD_WIRE_PLAYSTATION));
    CHECK(!pad_allows_playstation_extensions(PAD_FAMILY_UNKNOWN, PAD_WIRE_XBOX));
    CHECK(!pad_allows_playstation_extensions(PAD_FAMILY_NINTENDO, PAD_WIRE_PLAYSTATION));

    // The launch declares ds5 only when every pad is a DualSense: with an Xbox pad next to it the host would emulate a
    // DualSense for the Xbox pad too.
    CHECK(pad_declare_ds5_automatically(1, 0));
    CHECK(pad_declare_ds5_automatically(2, 0));
    CHECK(!pad_declare_ds5_automatically(1, 1));
    CHECK(!pad_declare_ds5_automatically(0, 1));
    CHECK(!pad_declare_ds5_automatically(0, 0));

    if (failures) {
        fprintf(stderr, "%d check(s) failed\n", failures);
        return 1;
    }
    printf("PASS: pad identity\n");
    return 0;
}
