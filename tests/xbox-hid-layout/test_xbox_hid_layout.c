#include "../../Limelight/Input/XboxHIDLayout.h"

#include <math.h>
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


// ---- Sticks ---------------------------------------------------------------------------------------------------------

// The logical range an input item of the descriptor declares for one usage. Global Logical Minimum / Maximum items are
// signed and stay in force until changed, as in the HID specification (6.2.2.7); an item's usages share them.
static bool descriptor_range(const uint8_t *d, size_t n, uint32_t want_page, uint32_t want_usage, int64_t *lo, int64_t *hi) {
    uint32_t page = 0;
    uint32_t local[64];
    int local_count = 0;
    int64_t cur_min = 0;
    int64_t cur_max = 0;
    size_t i = 0;
    while (i < n) {
        const uint8_t prefix = d[i];
        if (prefix == 0xFE) break;
        const unsigned size = (prefix & 3u) == 3u ? 4u : (prefix & 3u);
        const unsigned type = (prefix >> 2) & 3u;
        const unsigned tag = prefix >> 4;
        uint32_t value = 0;
        for (unsigned k = 0; k < size && i + 1 + k < n; k++) value |= (uint32_t)d[i + 1 + k] << (8 * k);
        i += 1 + size;
        int64_t signed_value = value;
        if (size == 1 && (value & 0x80u)) signed_value = (int64_t)value - 0x100;
        if (size == 2 && (value & 0x8000u)) signed_value = (int64_t)value - 0x10000;
        if (size == 4) signed_value = (int32_t)value;
        if (type == 1 && tag == 0) {
            page = value;
        } else if (type == 1 && tag == 1) {
            cur_min = signed_value;
        } else if (type == 1 && tag == 2) {
            cur_max = signed_value;
        } else if (type == 2 && tag == 0 && local_count < 64) {
            local[local_count++] = value;
        } else if (type == 0) {
            if (tag == 8 && !(value & 1u)) {
                for (int u = 0; u < local_count; u++) {
                    if (page == want_page && local[u] == want_usage) {
                        *lo = cur_min;
                        *hi = cur_max;
                        return true;
                    }
                }
            }
            if (tag == 8 || tag == 9 || tag == 0xA || tag == 0xB || tag == 0xC) local_count = 0;
        }
    }
    return false;
}

static int near(int a, int b, int tolerance) { return (a > b ? a - b : b - a) <= tolerance; }

// One stick position as the app computes it from raw reports: both axes scaled from their declared range, then shaped.
static xbox_stick_out stick_at(int64_t raw_x, int64_t raw_y, int64_t lo, int64_t hi, xbox_stick_shaping shaping) {
    return xbox_stick_shape(xbox_axis_unit(raw_x, lo, hi), xbox_axis_unit(raw_y, lo, hi), shaping);
}

static void check_sticks(void) {
    // The stick axes the three recorded descriptors declare: 0..65535 for X, Y and for Z, Rz (wide) or Rx, Ry (compact).
    int64_t lo = -1;
    int64_t hi = -1;
    const uint32_t wide_axes[4] = {0x30, 0x31, 0x32, 0x35};
    const uint32_t compact_axes[4] = {0x30, 0x31, 0x33, 0x34};
    for (int k = 0; k < 4; k++) {
        CHECK(descriptor_range(k_xbxs, sizeof k_xbxs, XBOX_PAGE_GENERIC_DESKTOP, wide_axes[k], &lo, &hi) && lo == 0 && hi == 65535);
        CHECK(descriptor_range(k_xb1s_linux, sizeof k_xb1s_linux, XBOX_PAGE_GENERIC_DESKTOP, wide_axes[k], &lo, &hi) && lo == 0 && hi == 65535);
        CHECK(descriptor_range(k_xb1s_windows, sizeof k_xb1s_windows, XBOX_PAGE_GENERIC_DESKTOP, compact_axes[k], &lo, &hi) &&
              lo == 0 && hi == 65535);
    }
    CHECK(descriptor_range(k_xbxs, sizeof k_xbxs, XBOX_PAGE_SIMULATION, 0xC5, &lo, &hi) && lo == 0 && hi == 1023);
    // Wide layout: the right stick is Z/Rz, so Rx/Ry declare nothing there; compact: the right stick is Rx/Ry.
    CHECK(!descriptor_range(k_xbxs, sizeof k_xbxs, XBOX_PAGE_GENERIC_DESKTOP, 0x33, &lo, &hi));
    CHECK(!descriptor_range(k_xbxs, sizeof k_xbxs, XBOX_PAGE_GENERIC_DESKTOP, 0x34, &lo, &hi));

    const int64_t min = 0;
    const int64_t max = 65535;
    const xbox_stick_shaping plain = xbox_stick_shaping_default();

    // The unit position is about the true centre of the range, 32767.5, and symmetric.
    CHECK(xbox_axis_unit(0, min, max) == -1.0f);
    CHECK(xbox_axis_unit(65535, min, max) == 1.0f);
    for (int64_t v = 0; v <= 32767; v += 97) CHECK(xbox_axis_unit(v, min, max) == -xbox_axis_unit(65535 - v, min, max));
    CHECK(fabsf(xbox_axis_unit(32768, min, max)) < 2e-5f && fabsf(xbox_axis_unit(32767, min, max)) < 2e-5f);
    CHECK(xbox_axis_unit(-40, min, max) == -1.0f && xbox_axis_unit(70000, min, max) == 1.0f);
    CHECK(xbox_axis_unit(5, 5, 5) == 0.0f);
    // A byte-sized stick (0..255, centre 127.5) is just as symmetric.
    CHECK(xbox_axis_unit(0, 0, 255) == -1.0f && xbox_axis_unit(255, 0, 255) == 1.0f);
    CHECK(xbox_axis_unit(127, 0, 255) == -xbox_axis_unit(128, 0, 255));
    // A signed range (-32768..32767) has the same centre.
    CHECK(xbox_axis_unit(-32768, -32768, 32767) == -1.0f && xbox_axis_unit(32767, -32768, 32767) == 1.0f);

    // No drift at rest: the centre and every position within the rest floor (0.06 of travel, 1966 counts) is exactly 0.
    for (int dx = -1900; dx <= 1900; dx += 19) {
        for (int dy = -1900; dy <= 1900; dy += 19) {
            if (dx * dx + dy * dy > 1900 * 1900) continue;
            const xbox_stick_out rest = stick_at(32768 + dx, 32768 + dy, min, max, plain);
            if (rest.x != 0 || rest.y != 0) {
                fprintf(stderr, "rest drift at %d,%d -> %d,%d\n", dx, dy, rest.x, rest.y);
                failures++;
            }
        }
    }

    // Extremes: the four axis directions reach full deflection exactly, and up is positive (HID up is the low value).
    xbox_stick_out p = stick_at(65535, 32768, min, max, plain);
    CHECK(p.x == 32767 && p.y == 0);
    p = stick_at(0, 32768, min, max, plain);
    CHECK(p.x == -32767 && p.y == 0);
    p = stick_at(32768, 0, min, max, plain);
    CHECK(p.x == 0 && p.y == 32767);
    p = stick_at(32768, 65535, min, max, plain);
    CHECK(p.x == 0 && p.y == -32767);

    // Diagonals. A square raw range reaches its corners; the output lies on the circle: every corner comes out at 45
    // degrees with full magnitude, not at 32767 on both axes.
    const int corner_x[4] = {65535, 0, 0, 65535};
    const int corner_y[4] = {0, 0, 65535, 65535};  // HID y: 0 is up
    const int want_x[4] = {23170, -23170, -23170, 23170};
    const int want_y[4] = {23170, 23170, -23170, -23170};
    for (int k = 0; k < 4; k++) {
        p = stick_at(corner_x[k], corner_y[k], min, max, plain);
        CHECK(near(p.x, want_x[k], 1) && near(p.y, want_y[k], 1));
        CHECK(sqrt((double)p.x * p.x + (double)p.y * p.y) <= 32767.5);
    }

    // The range is round: all the way around, at the edge of a square range and of a circular one, the magnitude is the
    // same full deflection, and the direction is kept.
    double worst = 0.0;
    double worst_angle = 0.0;
    for (int degrees = 0; degrees < 360; degrees++) {
        const double a = degrees * 3.14159265358979323846 / 180.0;
        const double c = cos(a);
        const double s = sin(a);
        const double square = 1.0 / fmax(fabs(c), fabs(s));  // the square range's edge in this direction
        for (int shape = 0; shape < 2; shape++) {
            const double radius = shape == 0 ? square : 1.0;
            const double ux = c * radius;
            const double uy_up = s * radius;
            const xbox_stick_out o = xbox_stick_shape((float)fmax(-1.0, fmin(1.0, ux)), (float)fmax(-1.0, fmin(1.0, -uy_up)), plain);
            const double magnitude = sqrt((double)o.x * o.x + (double)o.y * o.y);
            const double miss = fabs(magnitude - 32767.0);
            if (miss > worst) { worst = miss; worst_angle = degrees; }
            const double got = atan2((double)o.y, (double)o.x);
            double da = fabs(got - a);
            if (da > 3.14159265358979323846) da = 2.0 * 3.14159265358979323846 - da;
            if (da > 0.002 && magnitude > 1000.0) { fprintf(stderr, "direction off at %d degrees: %f rad\n", degrees, da); failures++; }
        }
    }
    printf("  stick range: worst magnitude miss %.1f counts of 32767 (at %.0f degrees)\n", worst, worst_angle);
    CHECK(worst <= 2.0);

    // Half travel at 30 degrees: the dead zone is taken out of the radius, the direction is kept.
    p = xbox_stick_shape((float)(0.5 * cos(30.0 * 3.14159265358979323846 / 180.0)), (float)(-0.5 * sin(30.0 * 3.14159265358979323846 / 180.0)), plain);
    const double half_travel = (0.5 - XBOX_STICK_REST_FLOOR) / (1.0 - XBOX_STICK_REST_FLOOR) * 32767.0;
    CHECK(near((int)lrint(sqrt((double)p.x * p.x + (double)p.y * p.y)), (int)lrint(half_travel), 2));
    // X and Y are taken together, not gated one by one: with y at rest x alone moves, y stays 0.
    p = stick_at(32768 + 16384, 32768, min, max, plain);
    CHECK(p.y == 0 && p.x > 0);
    // Continuous at the edge of the dead zone: the first non-zero step is small, and the sweep is monotonic.
    int previous = 0;
    int first = 0;
    for (int v = 32768; v <= 65535; v++) {
        const int x = stick_at(v, 32768, min, max, plain).x;
        CHECK(x >= previous);
        if (first == 0 && x != 0) first = x;
        previous = x;
    }
    CHECK(first > 0 && first <= 40);
    CHECK(previous == 32767);

    // The user's own settings, as the GameController path applies them: a larger dead zone wins, the zone is clamped to
    // 0.3, centre and gain act as there.
    xbox_stick_shaping custom = {0.20f, 0.0f, 0.0f, 1.0f};
    CHECK(stick_at(32768 + 5000, 32768, min, max, custom).x == 0);   // 0.15 is inside 0.2
    CHECK(stick_at(32768 + 8000, 32768, min, max, custom).x > 0);
    custom.deadzone = 0.9f;
    CHECK(stick_at(32768 + 9000, 32768, min, max, custom).x == 0);   // 0.27 is inside the 0.3 cap
    CHECK(stick_at(32768 + 12000, 32768, min, max, custom).x > 0);
    xbox_stick_shaping centred = {0.0f, 0.10f, -0.05f, 1.0f};
    // The calibrated centre (x +0.1, up +0.05 = HID y +0.05 low) is the new rest.
    CHECK(stick_at(32768 + 3277, 32768 + 1638, min, max, centred).x == 0 && stick_at(32768 + 3277, 32768 + 1638, min, max, centred).y == 0);
    xbox_stick_shaping gained = {0.0f, 0.0f, 0.0f, 2.0f};
    const int base_x = stick_at(32768 + 16384, 32768, min, max, plain).x;
    CHECK(near(stick_at(32768 + 16384, 32768, min, max, gained).x, base_x * 2, 2));
    CHECK(stick_at(65535, 32768, min, max, gained).x == 32767);   // never past full deflection
    xbox_stick_shaping unset = {0.0f, 0.0f, 0.0f, 0.0f};   // a settings dictionary with no gain stored
    CHECK(stick_at(65535, 32768, min, max, unset).x == 32767);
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
    check_sticks();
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
