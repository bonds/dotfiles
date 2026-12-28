// dst-display-match: exit 0 only when exactly the three physical displays
// polyptych spans are connected, otherwise exit 1.
//
// The monitors are matched by EDID identity (vendor, model, serial) rather
// than CGDirectDisplayID: DisplayLink displays can re-enumerate with new IDs
// after a USB reset. The current set is the main DELL S2725QS plus the two
// DELL U2718Q portrait monitors. Polyptych's temporary virtual display
// (vendor 0x1234, product "PLYT") is ignored.
//
//   dst-display-match --list   print the current displays and exit 0

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    uint32_t vendor;
    uint32_t model;
    uint32_t serial;
} ExpectedDisplay;

static const ExpectedDisplay kExpected[] = {
    {0x10ac, 0xa275, 809848140u}, // DELL S2725QS (main, 120 Hz)
    {0x10ac, 0xa0ec, 810372172u}, // DELL U2718Q (portrait, 60 Hz)
    {0x10ac, 0xa0ec, 810299980u}, // DELL U2718Q (portrait, 60 Hz)
};

int main(int argc, char **argv) {
    @autoreleasepool {
        const int list = argc > 1 && strcmp(argv[1], "--list") == 0;
        const size_t expectedCount = sizeof(kExpected) / sizeof(kExpected[0]);
        int used[sizeof(kExpected) / sizeof(kExpected[0])];
        memset(used, 0, sizeof(used));
        size_t physical = 0;

        for (NSScreen *screen in [NSScreen screens]) {
            NSNumber *number = [screen deviceDescription][@"NSScreenNumber"];
            CGDirectDisplayID did = number.unsignedIntValue;
            uint32_t vendor = CGDisplayVendorNumber(did);
            uint32_t model = CGDisplayModelNumber(did);
            uint32_t serial = CGDisplaySerialNumber(did);

            if (list) {
                printf("id=%u name=\"%s\" vendor=0x%x model=0x%x serial=%u\n",
                       did, [[screen localizedName] UTF8String], vendor, model, serial);
            }

            // Polyptych's CGVirtualDisplay descriptor: vendor 0x1234,
            // product 0x504C5954 ("PLYT").
            if (vendor == 0x1234 && model == 0x504c5954) {
                continue;
            }

            physical++;
            if (list) {
                continue;
            }

            int matched = 0;
            for (size_t i = 0; i < expectedCount; i++) {
                if (!used[i] && kExpected[i].vendor == vendor &&
                    kExpected[i].model == model && kExpected[i].serial == serial) {
                    used[i] = 1;
                    matched = 1;
                    break;
                }
            }
            if (!matched) {
                return 1;
            }
        }

        if (list) {
            return 0;
        }
        if (physical != expectedCount) {
            return 1;
        }
        for (size_t i = 0; i < expectedCount; i++) {
            if (!used[i]) {
                return 1;
            }
        }
        return 0;
    }
}
