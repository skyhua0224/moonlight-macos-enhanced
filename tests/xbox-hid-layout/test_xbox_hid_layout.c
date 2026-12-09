#include "../../Limelight/Input/XboxHIDLayout.h"

#include <stdio.h>
#include <string.h>

static int failures;

#define CHECK(condition) \
    do { \
        if (!(condition)) { \
            fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #condition); \
            failures++; \
        } \
    } while (0)

// The report descriptors of three real pads, as published in the xpadneo documentation (docs/descriptors). The layout
// code never sees these bytes in the app (it reads IOHIDElements); the test parses them to feed it what a real
// descriptor declares.
static const uint8_t k_xb1s_linux[] = {
    0x05, 0x01, 0x09, 0x05, 0xa1, 0x01, 0x85, 0x01, 0x09, 0x01, 0xa1, 0x00,
    0x09, 0x30, 0x09, 0x31, 0x15, 0x00, 0x27, 0xff, 0xff, 0x00, 0x00, 0x95,
    0x02, 0x75, 0x10, 0x81, 0x02, 0xc0, 0x09, 0x01, 0xa1, 0x00, 0x09, 0x32,
    0x09, 0x35, 0x15, 0x00, 0x27, 0xff, 0xff, 0x00, 0x00, 0x95, 0x02, 0x75,
    0x10, 0x81, 0x02, 0xc0, 0x05, 0x02, 0x09, 0xc5, 0x15, 0x00, 0x26, 0xff,
    0x03, 0x95, 0x01, 0x75, 0x0a, 0x81, 0x02, 0x15, 0x00, 0x25, 0x00, 0x75,
    0x06, 0x95, 0x01, 0x81, 0x03, 0x05, 0x02, 0x09, 0xc4, 0x15, 0x00, 0x26,
    0xff, 0x03, 0x95, 0x01, 0x75, 0x0a, 0x81, 0x02, 0x15, 0x00, 0x25, 0x00,
    0x75, 0x06, 0x95, 0x01, 0x81, 0x03, 0x05, 0x01, 0x09, 0x39, 0x15, 0x01,
    0x25, 0x08, 0x35, 0x00, 0x46, 0x3b, 0x01, 0x66, 0x14, 0x00, 0x75, 0x04,
    0x95, 0x01, 0x81, 0x42, 0x75, 0x04, 0x95, 0x01, 0x15, 0x00, 0x25, 0x00,
    0x35, 0x00, 0x45, 0x00, 0x65, 0x00, 0x81, 0x03, 0x05, 0x09, 0x19, 0x01,
    0x29, 0x0f, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x0f, 0x81, 0x02,
    0x15, 0x00, 0x25, 0x00, 0x75, 0x01, 0x95, 0x01, 0x81, 0x03, 0x05, 0x0c,
    0x0a, 0x24, 0x02, 0x15, 0x00, 0x25, 0x01, 0x95, 0x01, 0x75, 0x01, 0x81,
    0x02, 0x15, 0x00, 0x25, 0x00, 0x75, 0x07, 0x95, 0x01, 0x81, 0x03, 0x05,
    0x0c, 0x09, 0x01, 0x85, 0x02, 0xa1, 0x01, 0x05, 0x0c, 0x0a, 0x23, 0x02,
    0x15, 0x00, 0x25, 0x01, 0x95, 0x01, 0x75, 0x01, 0x81, 0x02, 0x15, 0x00,
    0x25, 0x00, 0x75, 0x07, 0x95, 0x01, 0x81, 0x03, 0xc0, 0x05, 0x0f, 0x09,
    0x21, 0x85, 0x03, 0xa1, 0x02, 0x09, 0x97, 0x15, 0x00, 0x25, 0x01, 0x75,
    0x04, 0x95, 0x01, 0x91, 0x02, 0x15, 0x00, 0x25, 0x00, 0x75, 0x04, 0x95,
    0x01, 0x91, 0x03, 0x09, 0x70, 0x15, 0x00, 0x25, 0x64, 0x75, 0x08, 0x95,
    0x04, 0x91, 0x02, 0x09, 0x50, 0x66, 0x01, 0x10, 0x55, 0x0e, 0x15, 0x00,
    0x26, 0xff, 0x00, 0x75, 0x08, 0x95, 0x01, 0x91, 0x02, 0x09, 0xa7, 0x15,
    0x00, 0x26, 0xff, 0x00, 0x75, 0x08, 0x95, 0x01, 0x91, 0x02, 0x65, 0x00,
    0x55, 0x00, 0x09, 0x7c, 0x15, 0x00, 0x26, 0xff, 0x00, 0x75, 0x08, 0x95,
    0x01, 0x91, 0x02, 0xc0, 0x05, 0x06, 0x09, 0x20, 0x85, 0x04, 0x15, 0x00,
    0x26, 0xff, 0x00, 0x75, 0x08, 0x95, 0x01, 0x81, 0x02, 0xc0, 0x00,
};
static const uint8_t k_xb1s_windows[] = {
    0x05, 0x01, 0x09, 0x05, 0xa1, 0x01, 0x85, 0x01, 0x09, 0x01, 0xa1, 0x00,
    0x09, 0x30, 0x09, 0x31, 0x15, 0x00, 0x27, 0xff, 0xff, 0x00, 0x00, 0x95,
    0x02, 0x75, 0x10, 0x81, 0x02, 0xc0, 0x09, 0x01, 0xa1, 0x00, 0x09, 0x33,
    0x09, 0x34, 0x15, 0x00, 0x27, 0xff, 0xff, 0x00, 0x00, 0x95, 0x02, 0x75,
    0x10, 0x81, 0x02, 0xc0, 0x05, 0x01, 0x09, 0x32, 0x15, 0x00, 0x26, 0xff,
    0x03, 0x95, 0x01, 0x75, 0x0a, 0x81, 0x02, 0x15, 0x00, 0x25, 0x00, 0x75,
    0x06, 0x95, 0x01, 0x81, 0x03, 0x05, 0x01, 0x09, 0x35, 0x15, 0x00, 0x26,
    0xff, 0x03, 0x95, 0x01, 0x75, 0x0a, 0x81, 0x02, 0x15, 0x00, 0x25, 0x00,
    0x75, 0x06, 0x95, 0x01, 0x81, 0x03, 0x05, 0x01, 0x09, 0x39, 0x15, 0x01,
    0x25, 0x08, 0x35, 0x00, 0x46, 0x3b, 0x01, 0x66, 0x14, 0x00, 0x75, 0x04,
    0x95, 0x01, 0x81, 0x42, 0x75, 0x04, 0x95, 0x01, 0x15, 0x00, 0x25, 0x00,
    0x35, 0x00, 0x45, 0x00, 0x65, 0x00, 0x81, 0x03, 0x05, 0x09, 0x19, 0x01,
    0x29, 0x0a, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x0a, 0x81, 0x02,
    0x15, 0x00, 0x25, 0x00, 0x75, 0x06, 0x95, 0x01, 0x81, 0x03, 0x05, 0x01,
    0x09, 0x80, 0x85, 0x02, 0xa1, 0x00, 0x09, 0x85, 0x15, 0x00, 0x25, 0x01,
    0x95, 0x01, 0x75, 0x01, 0x81, 0x02, 0x15, 0x00, 0x25, 0x00, 0x75, 0x07,
    0x95, 0x01, 0x81, 0x03, 0xc0, 0x05, 0x0f, 0x09, 0x21, 0x85, 0x03, 0xa1,
    0x02, 0x09, 0x97, 0x15, 0x00, 0x25, 0x01, 0x75, 0x04, 0x95, 0x01, 0x91,
    0x02, 0x15, 0x00, 0x25, 0x00, 0x75, 0x04, 0x95, 0x01, 0x91, 0x03, 0x09,
    0x70, 0x15, 0x00, 0x25, 0x64, 0x75, 0x08, 0x95, 0x04, 0x91, 0x02, 0x09,
    0x50, 0x66, 0x01, 0x10, 0x55, 0x0e, 0x15, 0x00, 0x26, 0xff, 0x00, 0x75,
    0x08, 0x95, 0x01, 0x91, 0x02, 0x09, 0xa7, 0x15, 0x00, 0x26, 0xff, 0x00,
    0x75, 0x08, 0x95, 0x01, 0x91, 0x02, 0x65, 0x00, 0x55, 0x00, 0x09, 0x7c,
    0x15, 0x00, 0x26, 0xff, 0x00, 0x75, 0x08, 0x95, 0x01, 0x91, 0x02, 0xc0,
    0x85, 0x04, 0x05, 0x06, 0x09, 0x20, 0x15, 0x00, 0x26, 0xff, 0x00, 0x75,
    0x08, 0x95, 0x01, 0x81, 0x02, 0xc0, 0x00,
};
static const uint8_t k_xbxs[] = {
    0x05, 0x01, 0x09, 0x05, 0xa1, 0x01, 0x85, 0x01, 0x09, 0x01, 0xa1, 0x00,
    0x09, 0x30, 0x09, 0x31, 0x15, 0x00, 0x27, 0xff, 0xff, 0x00, 0x00, 0x95,
    0x02, 0x75, 0x10, 0x81, 0x02, 0xc0, 0x09, 0x01, 0xa1, 0x00, 0x09, 0x32,
    0x09, 0x35, 0x15, 0x00, 0x27, 0xff, 0xff, 0x00, 0x00, 0x95, 0x02, 0x75,
    0x10, 0x81, 0x02, 0xc0, 0x05, 0x02, 0x09, 0xc5, 0x15, 0x00, 0x26, 0xff,
    0x03, 0x95, 0x01, 0x75, 0x0a, 0x81, 0x02, 0x15, 0x00, 0x25, 0x00, 0x75,
    0x06, 0x95, 0x01, 0x81, 0x03, 0x05, 0x02, 0x09, 0xc4, 0x15, 0x00, 0x26,
    0xff, 0x03, 0x95, 0x01, 0x75, 0x0a, 0x81, 0x02, 0x15, 0x00, 0x25, 0x00,
    0x75, 0x06, 0x95, 0x01, 0x81, 0x03, 0x05, 0x01, 0x09, 0x39, 0x15, 0x01,
    0x25, 0x08, 0x35, 0x00, 0x46, 0x3b, 0x01, 0x66, 0x14, 0x00, 0x75, 0x04,
    0x95, 0x01, 0x81, 0x42, 0x75, 0x04, 0x95, 0x01, 0x15, 0x00, 0x25, 0x00,
    0x35, 0x00, 0x45, 0x00, 0x65, 0x00, 0x81, 0x03, 0x05, 0x09, 0x19, 0x01,
    0x29, 0x0f, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x0f, 0x81, 0x02,
    0x15, 0x00, 0x25, 0x00, 0x75, 0x01, 0x95, 0x01, 0x81, 0x03, 0x05, 0x0c,
    0x0a, 0xb2, 0x00, 0x15, 0x00, 0x25, 0x01, 0x95, 0x01, 0x75, 0x01, 0x81,
    0x02, 0x15, 0x00, 0x25, 0x00, 0x75, 0x07, 0x95, 0x01, 0x81, 0x03, 0x05,
    0x0f, 0x09, 0x21, 0x85, 0x03, 0xa1, 0x02, 0x09, 0x97, 0x15, 0x00, 0x25,
    0x01, 0x75, 0x04, 0x95, 0x01, 0x91, 0x02, 0x15, 0x00, 0x25, 0x00, 0x75,
    0x04, 0x95, 0x01, 0x91, 0x03, 0x09, 0x70, 0x15, 0x00, 0x25, 0x64, 0x75,
    0x08, 0x95, 0x04, 0x91, 0x02, 0x09, 0x50, 0x66, 0x01, 0x10, 0x55, 0x0e,
    0x15, 0x00, 0x26, 0xff, 0x00, 0x75, 0x08, 0x95, 0x01, 0x91, 0x02, 0x09,
    0xa7, 0x15, 0x00, 0x26, 0xff, 0x00, 0x75, 0x08, 0x95, 0x01, 0x91, 0x02,
    0x65, 0x00, 0x55, 0x00, 0x09, 0x7c, 0x15, 0x00, 0x26, 0xff, 0x00, 0x75,
    0x08, 0x95, 0x01, 0x91, 0x02, 0xc0, 0xc0,
};

typedef struct {
    uint32_t page;
    uint32_t usage;
} declared_usage;

typedef struct {
    declared_usage usages[256];
    int count;
} declared_set;

static void declare(declared_set *set, uint32_t page, uint32_t usage) {
    for (int i = 0; i < set->count; i++) {
        if (set->usages[i].page == page && set->usages[i].usage == usage) return;
    }
    if (set->count < 256) {
        set->usages[set->count].page = page;
        set->usages[set->count].usage = usage;
        set->count++;
    }
}

// Minimal HID report descriptor walk: the usages of every Input item (variable or array, constant padding has none).
static void walk_descriptor(const uint8_t *d, size_t n, declared_set *set) {
    uint32_t page = 0;
    uint32_t local[64];
    int local_count = 0;
    bool have_range = false;
    uint32_t range_min = 0;
    uint32_t range_max = 0;
    size_t i = 0;
    while (i < n) {
        const uint8_t prefix = d[i];
        if (prefix == 0xFE) break;  // long items do not occur in these descriptors
        const unsigned size = (prefix & 3u) == 3u ? 4u : (prefix & 3u);
        const unsigned type = (prefix >> 2) & 3u;
        const unsigned tag = prefix >> 4;
        uint32_t value = 0;
        for (unsigned k = 0; k < size && i + 1 + k < n; k++) value |= (uint32_t)d[i + 1 + k] << (8 * k);
        i += 1 + size;
        if (type == 1 && tag == 0) {
            page = value;
        } else if (type == 2) {
            if (tag == 0 && local_count < 64) local[local_count++] = size == 4 ? value : value;
            else if (tag == 1) { range_min = value; have_range = true; }
            else if (tag == 2) { range_max = value; have_range = true; }
        } else if (type == 0) {
            if (tag == 8 && !(value & 1u)) {  // Input, not constant
                for (int u = 0; u < local_count; u++) declare(set, page, local[u]);
                if (have_range) {
                    for (uint32_t u = range_min; u <= range_max && u < 256; u++) declare(set, page, u);
                }
            }
            if (tag == 8 || tag == 9 || tag == 0xA || tag == 0xB || tag == 0xC) {
                local_count = 0;
                have_range = false;
            }
        }
    }
}

static xbox_descriptor_facts facts_of(const declared_set *set) {
    xbox_descriptor_facts facts = {0, false, false};
    for (int i = 0; i < set->count; i++) {
        if (set->usages[i].page == XBOX_PAGE_BUTTON && set->usages[i].usage > facts.max_button_usage) facts.max_button_usage = set->usages[i].usage;
        if (set->usages[i].page == XBOX_PAGE_GENERIC_DESKTOP && set->usages[i].usage == 0x33) facts.has_rx = true;
        if (set->usages[i].page == XBOX_PAGE_GENERIC_DESKTOP && set->usages[i].usage == 0x34) facts.has_ry = true;
    }
    return facts;
}

// The set of controls and axes the layout decodes out of everything the descriptor declares.
static void decoded_sets(const declared_set *set, xbox_hid_layout layout, unsigned *controls, unsigned *axes) {
    *controls = 0;
    *axes = 0;
    for (int i = 0; i < set->count; i++) {
        const xbox_usage_meaning m = xbox_decode_usage(layout, set->usages[i].page, set->usages[i].usage);
        if (m.control != XBOX_CONTROL_NONE) *controls |= 1u << m.control;
        if (m.axis != XBOX_AXIS_NONE) *axes |= 1u << m.axis;
    }
}

#define CTL(name) (1u << XBOX_CONTROL_##name)
#define AXIS(name) (1u << XBOX_AXIS_##name)
#define ALL_AXES (AXIS(LEFT_X) | AXIS(LEFT_Y) | AXIS(RIGHT_X) | AXIS(RIGHT_Y) | AXIS(LEFT_TRIGGER) | AXIS(RIGHT_TRIGGER) | AXIS(HAT))
#define ALL_FACE (CTL(A) | CTL(B) | CTL(X) | CTL(Y) | CTL(LB) | CTL(RB) | CTL(VIEW) | CTL(MENU) | CTL(LS) | CTL(RS))

static void check_descriptor(const char *name, const uint8_t *d, size_t n, xbox_button_layout buttons, xbox_axis_layout axes,
                             unsigned max_button, unsigned expected_controls) {
    declared_set set;
    memset(&set, 0, sizeof set);
    walk_descriptor(d, n, &set);
    const xbox_descriptor_facts facts = facts_of(&set);
    const xbox_hid_layout layout = xbox_layout_from_descriptor(facts);
    unsigned controls = 0;
    unsigned decoded_axes = 0;
    decoded_sets(&set, layout, &controls, &decoded_axes);
    if (facts.max_button_usage != max_button || layout.buttons != buttons || layout.axes != axes || controls != expected_controls ||
        decoded_axes != ALL_AXES) {
        fprintf(stderr, "%s: max button %u (want %u), layout %s/%s, controls 0x%x (want 0x%x), axes 0x%x (want 0x%x)\n", name,
                facts.max_button_usage, max_button, xbox_button_layout_name(layout.buttons), xbox_axis_layout_name(layout.axes),
                controls, expected_controls, decoded_axes, ALL_AXES);
        failures++;
    } else {
        printf("  %s: %d usages declared, max button %u -> buttons %s, axes %s\n", name, set.count, facts.max_button_usage,
               xbox_button_layout_name(layout.buttons), xbox_axis_layout_name(layout.axes));
    }
}

static void check_usage(xbox_hid_layout layout, uint32_t page, uint32_t usage, xbox_control control, xbox_axis axis) {
    const xbox_usage_meaning m = xbox_decode_usage(layout, page, usage);
    if (m.control != control || m.axis != axis) {
        fprintf(stderr, "page 0x%x usage 0x%x (%s/%s): control %s axis %s, want %s %s\n", page, usage, xbox_button_layout_name(layout.buttons),
                xbox_axis_layout_name(layout.axes), xbox_control_name(m.control), xbox_axis_name(m.axis), xbox_control_name(control),
                xbox_axis_name(axis));
        failures++;
    }
}

int main(void) {
    // The three descriptors the sources document, chosen from the descriptor alone.
    check_descriptor("Xbox Series X|S over Bluetooth LE (0B13)", k_xbxs, sizeof k_xbxs, XBOX_BUTTONS_WIDE, XBOX_AXES_SIM_TRIGGERS, 15,
                     ALL_FACE | CTL(GUIDE) | CTL(SHARE));
    check_descriptor("Xbox One S, Linux/Android mode (02FD)", k_xb1s_linux, sizeof k_xb1s_linux, XBOX_BUTTONS_WIDE, XBOX_AXES_SIM_TRIGGERS, 15,
                     ALL_FACE | CTL(GUIDE));
    check_descriptor("Xbox One S, Windows mode", k_xb1s_windows, sizeof k_xb1s_windows, XBOX_BUTTONS_COMPACT, XBOX_AXES_RX_RY, 10,
                     ALL_FACE | CTL(GUIDE));

    const xbox_hid_layout wide = {XBOX_BUTTONS_WIDE, XBOX_AXES_SIM_TRIGGERS};
    const xbox_hid_layout compact = {XBOX_BUTTONS_COMPACT, XBOX_AXES_RX_RY};

    // Wide: A=1 B=2 X=4 Y=5 LB=7 RB=8 View=11 Menu=12 Guide=13 LS=14 RS=15; 3, 6, 9, 10 are not buttons of the pad.
    check_usage(wide, XBOX_PAGE_BUTTON, 1, XBOX_CONTROL_A, XBOX_AXIS_NONE);
    check_usage(wide, XBOX_PAGE_BUTTON, 2, XBOX_CONTROL_B, XBOX_AXIS_NONE);
    check_usage(wide, XBOX_PAGE_BUTTON, 3, XBOX_CONTROL_NONE, XBOX_AXIS_NONE);
    check_usage(wide, XBOX_PAGE_BUTTON, 4, XBOX_CONTROL_X, XBOX_AXIS_NONE);
    check_usage(wide, XBOX_PAGE_BUTTON, 5, XBOX_CONTROL_Y, XBOX_AXIS_NONE);
    check_usage(wide, XBOX_PAGE_BUTTON, 6, XBOX_CONTROL_NONE, XBOX_AXIS_NONE);
    check_usage(wide, XBOX_PAGE_BUTTON, 7, XBOX_CONTROL_LB, XBOX_AXIS_NONE);
    check_usage(wide, XBOX_PAGE_BUTTON, 8, XBOX_CONTROL_RB, XBOX_AXIS_NONE);
    check_usage(wide, XBOX_PAGE_BUTTON, 9, XBOX_CONTROL_NONE, XBOX_AXIS_NONE);
    check_usage(wide, XBOX_PAGE_BUTTON, 10, XBOX_CONTROL_NONE, XBOX_AXIS_NONE);
    check_usage(wide, XBOX_PAGE_BUTTON, 11, XBOX_CONTROL_VIEW, XBOX_AXIS_NONE);
    check_usage(wide, XBOX_PAGE_BUTTON, 12, XBOX_CONTROL_MENU, XBOX_AXIS_NONE);
    check_usage(wide, XBOX_PAGE_BUTTON, 13, XBOX_CONTROL_GUIDE, XBOX_AXIS_NONE);
    check_usage(wide, XBOX_PAGE_BUTTON, 14, XBOX_CONTROL_LS, XBOX_AXIS_NONE);
    check_usage(wide, XBOX_PAGE_BUTTON, 15, XBOX_CONTROL_RS, XBOX_AXIS_NONE);
    check_usage(wide, XBOX_PAGE_BUTTON, 16, XBOX_CONTROL_NONE, XBOX_AXIS_NONE);
    // Consumer page: AC Back is View, AC Home is Guide, Record is Share. Sys Main Menu is Guide.
    check_usage(wide, XBOX_PAGE_CONSUMER, 0x224, XBOX_CONTROL_VIEW, XBOX_AXIS_NONE);
    check_usage(wide, XBOX_PAGE_CONSUMER, 0x223, XBOX_CONTROL_GUIDE, XBOX_AXIS_NONE);
    check_usage(wide, XBOX_PAGE_CONSUMER, 0xB2, XBOX_CONTROL_SHARE, XBOX_AXIS_NONE);
    check_usage(wide, XBOX_PAGE_CONSUMER, 14, XBOX_CONTROL_NONE, XBOX_AXIS_NONE);  // not a pad control (it was LS before)
    check_usage(wide, XBOX_PAGE_GENERIC_DESKTOP, 0x85, XBOX_CONTROL_GUIDE, XBOX_AXIS_NONE);
    // Wide axes: X, Y left stick; Z, Rz right stick; Brake, Accelerator triggers; Rx and Ry are nothing.
    check_usage(wide, XBOX_PAGE_GENERIC_DESKTOP, 0x30, XBOX_CONTROL_NONE, XBOX_AXIS_LEFT_X);
    check_usage(wide, XBOX_PAGE_GENERIC_DESKTOP, 0x31, XBOX_CONTROL_NONE, XBOX_AXIS_LEFT_Y);
    check_usage(wide, XBOX_PAGE_GENERIC_DESKTOP, 0x32, XBOX_CONTROL_NONE, XBOX_AXIS_RIGHT_X);
    check_usage(wide, XBOX_PAGE_GENERIC_DESKTOP, 0x35, XBOX_CONTROL_NONE, XBOX_AXIS_RIGHT_Y);
    check_usage(wide, XBOX_PAGE_GENERIC_DESKTOP, 0x33, XBOX_CONTROL_NONE, XBOX_AXIS_NONE);
    check_usage(wide, XBOX_PAGE_GENERIC_DESKTOP, 0x34, XBOX_CONTROL_NONE, XBOX_AXIS_NONE);
    check_usage(wide, XBOX_PAGE_SIMULATION, 0xC5, XBOX_CONTROL_NONE, XBOX_AXIS_LEFT_TRIGGER);
    check_usage(wide, XBOX_PAGE_SIMULATION, 0xC4, XBOX_CONTROL_NONE, XBOX_AXIS_RIGHT_TRIGGER);
    check_usage(wide, XBOX_PAGE_GENERIC_DESKTOP, 0x39, XBOX_CONTROL_NONE, XBOX_AXIS_HAT);

    // Compact: A=1 B=2 X=3 Y=4 LB=5 RB=6 View=7 Menu=8 LS=9 RS=10; nothing above 10.
    check_usage(compact, XBOX_PAGE_BUTTON, 1, XBOX_CONTROL_A, XBOX_AXIS_NONE);
    check_usage(compact, XBOX_PAGE_BUTTON, 2, XBOX_CONTROL_B, XBOX_AXIS_NONE);
    check_usage(compact, XBOX_PAGE_BUTTON, 3, XBOX_CONTROL_X, XBOX_AXIS_NONE);
    check_usage(compact, XBOX_PAGE_BUTTON, 4, XBOX_CONTROL_Y, XBOX_AXIS_NONE);
    check_usage(compact, XBOX_PAGE_BUTTON, 5, XBOX_CONTROL_LB, XBOX_AXIS_NONE);
    check_usage(compact, XBOX_PAGE_BUTTON, 6, XBOX_CONTROL_RB, XBOX_AXIS_NONE);
    check_usage(compact, XBOX_PAGE_BUTTON, 7, XBOX_CONTROL_VIEW, XBOX_AXIS_NONE);
    check_usage(compact, XBOX_PAGE_BUTTON, 8, XBOX_CONTROL_MENU, XBOX_AXIS_NONE);
    check_usage(compact, XBOX_PAGE_BUTTON, 9, XBOX_CONTROL_LS, XBOX_AXIS_NONE);
    check_usage(compact, XBOX_PAGE_BUTTON, 10, XBOX_CONTROL_RS, XBOX_AXIS_NONE);
    check_usage(compact, XBOX_PAGE_BUTTON, 11, XBOX_CONTROL_NONE, XBOX_AXIS_NONE);
    check_usage(compact, XBOX_PAGE_GENERIC_DESKTOP, 0x85, XBOX_CONTROL_GUIDE, XBOX_AXIS_NONE);
    // Compact axes (Windows mode): Rx, Ry right stick; Z, Rz triggers; Brake and Accelerator mean nothing here.
    check_usage(compact, XBOX_PAGE_GENERIC_DESKTOP, 0x33, XBOX_CONTROL_NONE, XBOX_AXIS_RIGHT_X);
    check_usage(compact, XBOX_PAGE_GENERIC_DESKTOP, 0x34, XBOX_CONTROL_NONE, XBOX_AXIS_RIGHT_Y);
    check_usage(compact, XBOX_PAGE_GENERIC_DESKTOP, 0x32, XBOX_CONTROL_NONE, XBOX_AXIS_LEFT_TRIGGER);
    check_usage(compact, XBOX_PAGE_GENERIC_DESKTOP, 0x35, XBOX_CONTROL_NONE, XBOX_AXIS_RIGHT_TRIGGER);
    check_usage(compact, XBOX_PAGE_SIMULATION, 0xC5, XBOX_CONTROL_NONE, XBOX_AXIS_NONE);

    // A mixed pad: the wide buttons with the Windows-mode axes, and the other way round, are each chosen on their own facts.
    xbox_descriptor_facts mixed = {15, true, true};
    CHECK(xbox_layout_from_descriptor(mixed).buttons == XBOX_BUTTONS_WIDE && xbox_layout_from_descriptor(mixed).axes == XBOX_AXES_RX_RY);
    mixed.max_button_usage = 10;
    mixed.has_rx = false;
    mixed.has_ry = false;
    CHECK(xbox_layout_from_descriptor(mixed).buttons == XBOX_BUTTONS_COMPACT && xbox_layout_from_descriptor(mixed).axes == XBOX_AXES_SIM_TRIGGERS);
    mixed.max_button_usage = 11;
    CHECK(xbox_layout_from_descriptor(mixed).buttons == XBOX_BUTTONS_WIDE);
    // KingKong keeps the layout it always had.
    CHECK(xbox_layout_kingkong().buttons == XBOX_BUTTONS_COMPACT && xbox_layout_kingkong().axes == XBOX_AXES_RX_RY);

    // Values. Triggers declare 0..1023: the low byte of the raw value (what the old code kept) is not the trigger.
    CHECK(xbox_trigger_value(0, 0, 1023) == 0);
    CHECK(xbox_trigger_value(1023, 0, 1023) == 255);
    CHECK(xbox_trigger_value(512, 0, 1023) == 128);
    CHECK((uint8_t)512 == 0);  // what a plain cast of 512 would have sent
    CHECK(xbox_trigger_value(2000, 0, 1023) == 255);
    CHECK(xbox_trigger_value(-5, 0, 1023) == 0);
    CHECK(xbox_trigger_value(100, 0, 0) == 0);
    // Sticks declare 0..65535 around 32768.
    CHECK(xbox_stick_value(32768, 0, 65535, false) == 0);
    CHECK(xbox_stick_value(0, 0, 65535, false) == -32768);
    CHECK(xbox_stick_value(65535, 0, 65535, false) == 32767);
    CHECK(xbox_stick_value(0, 0, 65535, true) == 32767);
    CHECK(xbox_stick_value(65535, 0, 65535, true) == -32767);
    CHECK(xbox_stick_value(32768, 0, 65535, true) == 0);
    CHECK(xbox_stick_value(70000, 0, 65535, false) == 32767);
    CHECK(xbox_stick_value(1, 5, 5, false) == 0);
    // Hat 1..8 with a null state, and one declared 0..7.
    CHECK(xbox_hat_mask(0, 1, 8) == 0);
    CHECK(xbox_hat_mask(1, 1, 8) == XBOX_DPAD_UP);
    CHECK(xbox_hat_mask(2, 1, 8) == (XBOX_DPAD_UP | XBOX_DPAD_RIGHT));
    CHECK(xbox_hat_mask(3, 1, 8) == XBOX_DPAD_RIGHT);
    CHECK(xbox_hat_mask(4, 1, 8) == (XBOX_DPAD_RIGHT | XBOX_DPAD_DOWN));
    CHECK(xbox_hat_mask(5, 1, 8) == XBOX_DPAD_DOWN);
    CHECK(xbox_hat_mask(6, 1, 8) == (XBOX_DPAD_DOWN | XBOX_DPAD_LEFT));
    CHECK(xbox_hat_mask(7, 1, 8) == XBOX_DPAD_LEFT);
    CHECK(xbox_hat_mask(8, 1, 8) == (XBOX_DPAD_LEFT | XBOX_DPAD_UP));
    CHECK(xbox_hat_mask(9, 1, 8) == 0);
    CHECK(xbox_hat_mask(0, 0, 7) == XBOX_DPAD_UP);
    CHECK(xbox_hat_mask(8, 0, 7) == 0);
    CHECK(xbox_hat_mask(1, 1, 1) == 0);  // not a hat range

    // Axis log lines: the first, then only steps, and the return to rest.
    CHECK(xbox_axis_should_log(0, 0, XBOX_STICK_LOG_STEP, false));
    CHECK(!xbox_axis_should_log(1000, 1500, XBOX_STICK_LOG_STEP, true));
    CHECK(xbox_axis_should_log(1000, 5200, XBOX_STICK_LOG_STEP, true));
    CHECK(xbox_axis_should_log(-9000, -2000, XBOX_STICK_LOG_STEP, true));
    CHECK(xbox_axis_should_log(30, 0, XBOX_TRIGGER_LOG_STEP, true));
    CHECK(!xbox_axis_should_log(0, 0, XBOX_TRIGGER_LOG_STEP, true));

    if (failures) {
        fprintf(stderr, "%d check(s) failed\n", failures);
        return 1;
    }
    printf("PASS: xbox hid layout\n");
    return 0;
}
