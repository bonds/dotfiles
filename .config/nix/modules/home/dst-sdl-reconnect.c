/*
 * dst-sdl-reconnect: an SDL_DYNAPI shim for Don't Starve Together on macOS.
 *
 * DST's SDLInputManager calls SDL_JoystickOpen() once at startup and then
 * polls that handle forever. It disables joystick events and never rescans,
 * so if a controller powers off and comes back, SDL sees the new device but
 * DST keeps polling the dead handle until the game restarts.
 *
 * Loaded through SDL_DYNAMIC_API (DST's bundled SDL 2.0.10 is built with the
 * dynamic API), this shim fills DST's SDL jump table from DST's own static
 * SDL (locating its initialize_jumptable by pattern, with a real SDL2 dylib
 * as fallback) and replaces the joystick open/getters/update/close entries.
 * DST gets an opaque proxy handle; when the physical controller detaches,
 * the proxy polls SDL for a device with the same GUID and reopens it, so the
 * next poll from DST sees the reconnected controller with no game restart.
 * If no controller is connected at DST startup, the shim presents a synthetic
 * ghost joystick (using the last real controller's saved GUID/name/counts or
 * an Xbox fallback) and binds the real controller when it powers on.
 */
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/hid/IOHIDLib.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

typedef struct { unsigned char data[16]; } JoystickGUID;

typedef void *(*open_fn)(int);
typedef void (*close_fn)(void *);
typedef void (*update_fn)(void);
typedef int (*num_fn)(void);
typedef const char *(*name_for_index_fn)(int);
typedef JoystickGUID (*device_guid_fn)(int);
typedef void (*guid_string_fn)(JoystickGUID, char *, int);
typedef int (*attached_fn)(void *);
typedef int32_t (*instance_id_fn)(void *);
typedef int32_t (*device_instance_id_fn)(int);
typedef int (*num_axes_fn)(void *);
typedef int (*num_buttons_fn)(void *);
typedef int (*num_hats_fn)(void *);
typedef int16_t (*get_axis_fn)(void *, int);
typedef uint8_t (*get_button_fn)(void *, int);
typedef uint8_t (*get_hat_fn)(void *, int);
typedef const char *(*name_fn)(void *);
typedef JoystickGUID (*get_guid_fn)(void *);
typedef uint16_t (*get_u16_fn)(void *);
typedef int (*rumble_fn)(void *, uint16_t, uint16_t, uint32_t);
typedef int (*power_fn)(void *);
typedef void *(*from_instance_fn)(int32_t);

static open_fn real_open;
static close_fn real_close;
static update_fn real_update;
static num_fn real_num;
static name_for_index_fn real_name_for_index;
static device_guid_fn real_device_guid;
static guid_string_fn real_guid_string;
static attached_fn real_attached;
static instance_id_fn real_instance_id;
static device_instance_id_fn real_device_instance_id;
static num_axes_fn real_num_axes;
static num_buttons_fn real_num_buttons;
static num_hats_fn real_num_hats;
static get_axis_fn real_get_axis;
static get_button_fn real_get_button;
static get_hat_fn real_get_hat;
static name_fn real_name;
static get_guid_fn real_get_guid;
static get_u16_fn real_get_vendor;
static get_u16_fn real_get_product;
static get_u16_fn real_get_product_version;
static rumble_fn real_rumble;
static power_fn real_power;
static from_instance_fn real_from_instance;

#define MAX_PROXIES 32
typedef struct Proxy {
    int in_use;
    int ghost; /* synthetic proxy presented when no controller existed at startup */
    int32_t virtual_id;
    void *real;
    void *devref; /* retained IOHIDDeviceRef for DST's static SDL */
    JoystickGUID guid;
    char guid_str[33];
    char name[128];
    int num_axes;
    int num_buttons;
    int num_hats;
    int real_axes;
    int real_buttons;
    int real_hats;
} Proxy;
static Proxy proxies[MAX_PROXIES];

/* DST enumerates joysticks only at startup. If none is connected then, the
 * shim presents a synthetic "ghost" joystick so DST creates and polls an
 * input device; when a real controller appears later the ghost proxy binds
 * to it. Remember the last real controller's GUID/name/counts so the next
 * off-at-launch session uses a GUID that has a mapping in the database. */
#define FALLBACK_GUID "030000005e040000130b000017050000"
#define FALLBACK_NAME "Xbox Series Controller"
#define FALLBACK_AXES 6
#define FALLBACK_BUTTONS 15
#define FALLBACK_HATS 1

typedef struct {
    JoystickGUID guid;
    char guid_str[33];
    char name[128];
    int num_axes;
    int num_buttons;
    int num_hats;
} ControllerProfile;

static ControllerProfile ghost_profile;
static int ghost_profile_loaded;
static int ghost_decided;
static int ghost_active;

#define SDL_INIT_JOYSTICK 0x00000200u
#define SDL_INIT_GAMECONTROLLER 0x00002000u

static int joystick_initialized;
static int deferred_joystick_refs;
static int deferred_gamecontroller_refs;
static int backend_is_dst_static;
static void ensure_joystick_init(void);

/* SDL 2.0.10's IOKit joystick driver stores the IOHIDDeviceRef in its recDevice
 * (the joystick's hwdata) without retaining it. When the controller is removed,
 * IOKit can free the device object before SDL's removal callback runs on the
 * run loop, so the next DARWIN_JoystickUpdate calls IOHIDDeviceGetValue() on a
 * freed ref and crashes. Hold our own CFRetain on that ref until SDL's callback
 * has marked the joystick detached, so polling a just-removed device returns an
 * error instead of dereferencing freed memory. Only valid for the pinned
 * static SDL 2.0.10 layout (SDL_Joystick->hwdata at 0x80, recDevice->deviceRef
 * at 0x0). */
static void *retain_devref(void *jh) {
    if (!backend_is_dst_static || !jh) return NULL;
    unsigned char *b = jh;
    void *hw = *(void **)(b + 0x80);
    if (!hw) return NULL;
    void *devref = *(void **)hw;
    if (!devref) return NULL;
    CFRetain(devref);
    return devref;
}

static long now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long)ts.tv_sec * 1000L + ts.tv_nsec / 1000000L;
}

static void logmsg(const char *fmt, ...) {
    const char *path = getenv("DST_SDL_RECONNECT_LOG");
    if (!path || !*path) path = "/tmp/dst-sdl-reconnect.log";
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    char buf[512];
    int off = snprintf(buf, sizeof(buf), "[%ld] ", now_ms());
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf + off, sizeof(buf) - (size_t)off, fmt, ap);
    va_end(ap);
    if (n > 0) {
        size_t len = (size_t)off + (size_t)n;
        if (len >= sizeof(buf)) len = sizeof(buf) - 1;
        write(fd, buf, len);
    }
    close(fd);
}

static int hexval(int c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static int guid_from_string(const char *s, JoystickGUID *g) {
    if (!s || strlen(s) != 32 || !g) return 0;
    for (int i = 0; i < 16; ++i) {
        int hi = hexval((unsigned char)s[i * 2]);
        int lo = hexval((unsigned char)s[i * 2 + 1]);
        if (hi < 0 || lo < 0) return 0;
        g->data[i] = (unsigned char)((hi << 4) | lo);
    }
    return 1;
}

static const char *state_path(void) {
    static char path[1024];
    const char *env = getenv("DST_SDL_RECONNECT_STATE");
    if (env && *env) return env;
    const char *home = getenv("HOME");
    if (home && *home) {
        snprintf(path, sizeof(path),
                 "%s/Library/Application Support/dst-sdl-reconnect/controller.state", home);
        return path;
    }
    return "/tmp/dst-sdl-reconnect.state";
}

static void ensure_state_dir(const char *path) {
    char dir[1024];
    snprintf(dir, sizeof(dir), "%s", path);
    char *slash = strrchr(dir, '/');
    if (!slash || slash == dir) return;
    *slash = 0;
    for (char *p = dir + 1; *p; ++p) {
        if (*p == '/') {
            *p = 0;
            mkdir(dir, 0700);
            *p = '/';
        }
    }
    mkdir(dir, 0700);
}

static int load_controller_profile(ControllerProfile *out) {
    FILE *f = fopen(state_path(), "r");
    if (!f) return 0;
    char guid[64] = {0}, name[128] = {0};
    int axes = 0, buttons = 0, hats = 0;
    int n = fscanf(f, "%63s %d %d %d %127[^\n]", guid, &axes, &buttons, &hats, name);
    fclose(f);
    if (n != 5) return 0;
    JoystickGUID g;
    if (!guid_from_string(guid, &g)) return 0;
    if (axes < 0 || axes > 64 || buttons < 0 || buttons > 128 || hats < 0 || hats > 16) return 0;
    if (axes == 0 && buttons == 0) return 0;
    memset(out, 0, sizeof(*out));
    out->guid = g;
    snprintf(out->guid_str, sizeof(out->guid_str), "%s", guid);
    char *nm = name;
    while (*nm == ' ' || *nm == '\t') nm++;
    if (*nm) snprintf(out->name, sizeof(out->name), "%s", nm);
    else snprintf(out->name, sizeof(out->name), "%s", FALLBACK_NAME);
    out->num_axes = axes;
    out->num_buttons = buttons;
    out->num_hats = hats;
    return 1;
}

static void save_controller_profile(const char *guid_str, const char *name, int axes, int buttons, int hats) {
    if (!guid_str || strlen(guid_str) != 32) return;
    JoystickGUID g;
    if (!guid_from_string(guid_str, &g)) return;
    if (axes < 0 || axes > 64 || buttons < 0 || buttons > 128 || hats < 0 || hats > 16) return;
    if (axes == 0 && buttons == 0) return;
    const char *path = state_path();
    ensure_state_dir(path);
    char tmp[1100];
    snprintf(tmp, sizeof(tmp), "%s.tmp", path);
    FILE *f = fopen(tmp, "w");
    if (!f) {
        logmsg("state: cannot write %s\n", tmp);
        return;
    }
    const char *nm = (name && *name) ? name : FALLBACK_NAME;
    fprintf(f, "%s %d %d %d %s\n", guid_str, axes, buttons, hats, nm);
    if (fclose(f) != 0) {
        logmsg("state: close failed %s\n", tmp);
        return;
    }
    if (rename(tmp, path) != 0) logmsg("state: rename failed %s\n", path);
}

static void ensure_ghost_profile(void) {
    if (ghost_profile_loaded) return;
    ghost_profile_loaded = 1;
    if (load_controller_profile(&ghost_profile)) {
        logmsg("ghost profile loaded guid=%s name=\"%s\" axes=%d buttons=%d hats=%d\n",
               ghost_profile.guid_str, ghost_profile.name, ghost_profile.num_axes,
               ghost_profile.num_buttons, ghost_profile.num_hats);
        return;
    }
    memset(&ghost_profile, 0, sizeof(ghost_profile));
    snprintf(ghost_profile.guid_str, sizeof(ghost_profile.guid_str), "%s", FALLBACK_GUID);
    guid_from_string(FALLBACK_GUID, &ghost_profile.guid);
    snprintf(ghost_profile.name, sizeof(ghost_profile.name), "%s", FALLBACK_NAME);
    ghost_profile.num_axes = FALLBACK_AXES;
    ghost_profile.num_buttons = FALLBACK_BUTTONS;
    ghost_profile.num_hats = FALLBACK_HATS;
    logmsg("ghost profile fallback guid=%s axes=%d buttons=%d hats=%d\n",
           ghost_profile.guid_str, ghost_profile.num_axes,
           ghost_profile.num_buttons, ghost_profile.num_hats);
}

static void remember_controller(int index, void *h) {
    JoystickGUID g = real_device_guid(index);
    char s[33];
    real_guid_string(g, s, (int)sizeof(s));
    const char *name = real_name_for_index(index);
    save_controller_profile(s, name ? name : "", real_num_axes(h),
                            real_num_buttons(h), real_num_hats(h));
}

static Proxy *as_proxy(void *h) {
    for (int i = 0; i < MAX_PROXIES; ++i) {
        if (proxies[i].in_use && (void *)&proxies[i] == h) return &proxies[i];
    }
    return NULL;
}

static int instance_in_use(int32_t id, Proxy *skip) {
    for (int i = 0; i < MAX_PROXIES; ++i) {
        if (!proxies[i].in_use || &proxies[i] == skip || !proxies[i].real) continue;
        if (real_instance_id(proxies[i].real) == id) return 1;
    }
    return 0;
}

static void try_reconnect(Proxy *p) {
    if (!p || p->real) return;
    int n = real_num();
    if (n <= 0) return;
    int passes = p->ghost ? 2 : 1;
    for (int pass = 0; pass < passes; ++pass) {
        for (int i = 0; i < n; ++i) {
            JoystickGUID g = real_device_guid(i);
            char s[33];
            real_guid_string(g, s, (int)sizeof(s));
            int match = (strcmp(s, p->guid_str) == 0);
            if (pass == 0 ? !match : match) continue;
            int32_t id = real_device_instance_id(i);
            if (id != -1 && instance_in_use(id, p)) continue;
            void *h = real_open(i);
            if (!h) continue;
            p->real = h;
            p->devref = retain_devref(h);
            p->real_axes = real_num_axes(h);
            p->real_buttons = real_num_buttons(h);
            p->real_hats = real_num_hats(h);
            if (match) {
                logmsg("reconnected %s (%s) at index %d\n", p->name, p->guid_str, i);
            } else {
                const char *rn = real_name_for_index(i);
                logmsg("bound %s (real guid %s) to ghost %s at index %d\n",
                       rn ? rn : "controller", s, p->guid_str, i);
            }
            remember_controller(i, h);
            return;
        }
    }
}

static void *my_open(int index) {
    if (!joystick_initialized && !pthread_main_np()) ensure_joystick_init();
    Proxy *p = NULL;
    for (int i = 0; i < MAX_PROXIES; ++i) {
        if (!proxies[i].in_use) { p = &proxies[i]; break; }
    }
    if (ghost_active && index == 0) {
        if (!p) return NULL;
        memset(p, 0, sizeof(*p));
        p->in_use = 1;
        p->ghost = 1;
        p->virtual_id = 0x40000000 + (int32_t)(p - proxies);
        p->guid = ghost_profile.guid;
        snprintf(p->guid_str, sizeof(p->guid_str), "%s", ghost_profile.guid_str);
        snprintf(p->name, sizeof(p->name), "%s", ghost_profile.name);
        p->num_axes = ghost_profile.num_axes;
        p->num_buttons = ghost_profile.num_buttons;
        p->num_hats = ghost_profile.num_hats;
        logmsg("open ghost index=0 %s (%s)\n", p->name, p->guid_str);
        try_reconnect(p);
        return p;
    }
    void *h = real_open(index);
    if (!h) return NULL;
    if (!p) { real_close(h); return NULL; }
    memset(p, 0, sizeof(*p));
    p->in_use = 1;
    p->ghost = 0;
    p->real = h;
    p->devref = retain_devref(h);
    p->guid = real_device_guid(index);
    real_guid_string(p->guid, p->guid_str, (int)sizeof(p->guid_str));
    const char *name = real_name_for_index(index);
    if (name) snprintf(p->name, sizeof(p->name), "%s", name);
    p->num_axes = p->real_axes = real_num_axes(h);
    p->num_buttons = p->real_buttons = real_num_buttons(h);
    p->num_hats = p->real_hats = real_num_hats(h);
    remember_controller(index, h);
    logmsg("open index=%d %s (%s)\n", index, p->name, p->guid_str);
    return p;
}

static void my_close(void *h) {
    Proxy *p = as_proxy(h);
    if (!p) { real_close(h); return; }
    if (p->real) real_close(p->real);
    if (p->devref) {
        CFRelease(p->devref);
        p->devref = NULL;
    }
    logmsg("close %s\n", p->name);
    p->in_use = 0;
    p->real = NULL;
}

/* SDL's IOKit joystick driver schedules its IOHIDManager callbacks on the
 * thread that initialized the joystick subsystem (now the input thread), but
 * SDL only pumps that run loop in DARWIN_JoystickDetect(), which runs at the
 * END of SDL_JoystickUpdate(). A controller removal that happens between
 * updates is therefore not seen until after the next update, and the update
 * calls IOHIDDeviceGetValue() on the already-invalidated deviceRef and
 * crashes. Pump pending hotplug callbacks before polling so removal sets
 * device->removed (and re-add fires the added callback) first. */
static void pump_sdl_joystick_events(void) {
    static CFStringRef mode;
    if (!mode) mode = CFSTR("SDLJoystick");
    while (CFRunLoopRunInMode(mode, 0, TRUE) == kCFRunLoopRunHandledSource) {
    }
}

static void my_update(void) {
    if (joystick_initialized) pump_sdl_joystick_events();
    real_update();
    for (int i = 0; i < MAX_PROXIES; ++i) {
        Proxy *p = &proxies[i];
        if (!p->in_use) continue;
        if (p->real && !real_attached(p->real)) {
            logmsg("disconnected %s (%s)\n", p->name, p->guid_str);
            real_close(p->real);
            p->real = NULL;
            p->real_axes = p->real_buttons = p->real_hats = 0;
            if (p->devref) {
                CFRelease(p->devref);
                p->devref = NULL;
            }
        }
        if (!p->real) try_reconnect(p);
    }
}

static void *real_of(void *h) {
    Proxy *p = as_proxy(h);
    if (!p) return h;
    return p->real;
}

static int16_t my_get_axis(void *h, int axis) {
    Proxy *p = as_proxy(h);
    if (!p) return real_get_axis(h, axis);
    if (!p->real || axis < 0 || axis >= p->real_axes) return 0;
    return real_get_axis(p->real, axis);
}
static uint8_t my_get_button(void *h, int button) {
    Proxy *p = as_proxy(h);
    if (!p) return real_get_button(h, button);
    if (!p->real || button < 0 || button >= p->real_buttons) return 0;
    return real_get_button(p->real, button);
}
static uint8_t my_get_hat(void *h, int hat) {
    Proxy *p = as_proxy(h);
    if (!p) return real_get_hat(h, hat);
    if (!p->real || hat < 0 || hat >= p->real_hats) return 0;
    return real_get_hat(p->real, hat);
}
static int my_num_axes(void *h) {
    Proxy *p = as_proxy(h);
    if (p) return p->num_axes;
    return real_num_axes(h);
}
static int my_num_buttons(void *h) {
    Proxy *p = as_proxy(h);
    if (p) return p->num_buttons;
    return real_num_buttons(h);
}
static int my_num_hats(void *h) {
    Proxy *p = as_proxy(h);
    if (p) return p->num_hats;
    return real_num_hats(h);
}
static int my_attached(void *h) {
    static int last = -1;
    Proxy *p = as_proxy(h);
    if (p && p->ghost) return 1;
    int r = p ? (p->real ? real_attached(p->real) : 0) : real_attached(h);
    if (r != last) {
        logmsg("attached=%d (proxy=%p real=%p)\n", r, (void *)p, p ? p->real : NULL);
        last = r;
    }
    return r;
}
static int32_t my_instance_id(void *h) {
    Proxy *p = as_proxy(h);
    if (p && p->ghost) return p->virtual_id;
    void *r = p ? p->real : h;
    return r ? real_instance_id(r) : -1;
}
static const char *my_name(void *h) {
    Proxy *p = as_proxy(h);
    if (p) return p->name;
    return real_name(h);
}
static JoystickGUID my_get_guid(void *h) {
    Proxy *p = as_proxy(h);
    if (p) return p->guid;
    return real_get_guid(h);
}
static const char *my_name_for_index(int index) {
    if (ghost_active && index == 0) return ghost_profile.name;
    return real_name_for_index(index);
}
static JoystickGUID my_device_guid(int index) {
    if (ghost_active && index == 0) return ghost_profile.guid;
    return real_device_guid(index);
}
static int32_t my_device_instance_id(int index) {
    if (ghost_active && index == 0) return 0x40000000;
    return real_device_instance_id(index);
}
static uint16_t my_get_vendor(void *h) {
    void *r = real_of(h);
    return r ? real_get_vendor(r) : 0;
}
static uint16_t my_get_product(void *h) {
    void *r = real_of(h);
    return r ? real_get_product(r) : 0;
}
static uint16_t my_get_product_version(void *h) {
    void *r = real_of(h);
    return r ? real_get_product_version(r) : 0;
}
static int my_rumble(void *h, uint16_t lo, uint16_t hi, uint32_t ms) {
    void *r = real_of(h);
    int rc = r ? real_rumble(r, lo, hi, ms) : -1;
    logmsg("rumble %s lo=%u hi=%u ms=%u rc=%d\n",
           as_proxy(h) ? "proxy" : "direct", lo, hi, ms, rc);
    return rc;
}

/* DST's macOS build never drives controller vibration: its InputDevice
 * subclasses inherit an empty SetVibration(magnitude) stub at vtable +0xd0,
 * so TheInputProxy's Vibrator calls a no-op, and they report no vibration
 * support at vtable +0x20 (inherited `xor eax,eax; ret`), so Haptics::Manager
 * wraps them in a null device instead of ever reaching +0xd0. Patch both
 * slots in the three vtables and send the Xbox Bluetooth LE rumble output
 * report directly to the controller SDL opened. */
static int vibration_transport_warned;

/* DST's Haptics::Update runs on the main thread every frame while a haptic is
 * active and calls SetVibration each time. IOHIDDeviceSetReport is synchronous
 * and blocks until the next Bluetooth LE connection interval (often 7.5-30ms),
 * so sending it inline stalls the frame. Hand the latest motor value to a
 * background thread that coalesces intermediate values and does the HID write. */
static pthread_mutex_t vib_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t vib_cv = PTHREAD_COND_INITIALIZER;
static pthread_t vib_thread;
static int vib_have_pending;
static void *vib_pending_dev; /* CFRetained IOHIDDeviceRef */
static uint8_t vib_pending_motor;
static void *vib_last_dev; /* CFRetained; last value queued or sent */
static uint8_t vib_last_motor;
static int vib_last_valid;

static void *vibration_worker(void *arg) {
    (void)arg;
    for (;;) {
        pthread_mutex_lock(&vib_mu);
        while (!vib_have_pending) pthread_cond_wait(&vib_cv, &vib_mu);
        void *dev = vib_pending_dev;
        uint8_t motor = vib_pending_motor;
        vib_pending_dev = NULL;
        vib_have_pending = 0;
        pthread_mutex_unlock(&vib_mu);

        uint8_t pkt[9] = {0x03, 0x0F, 0x00, 0x00, motor, motor, 0xFF, 0x00, 0xEB};
        long t0 = now_ms();
        IOReturn rc = IOHIDDeviceSetReport((IOHIDDeviceRef)dev, kIOHIDReportTypeOutput,
                                           0x03, pkt, sizeof(pkt));
        long dt = now_ms() - t0;
        logmsg("vibrate motor=%u devref=%p dt=%ldms rc=0x%x\n", motor, dev, dt, rc);
        if (rc != kIOReturnSuccess) {
            static long last_err;
            long now = now_ms();
            if (now - last_err > 1000) {
                logmsg("vibrate setreport rc=0x%x\n", rc);
                last_err = now;
            }
        }
        CFRelease(dev);
    }
    return NULL;
}

static int is_bluetooth_hid(IOHIDDeviceRef dev) {
    CFTypeRef t = IOHIDDeviceGetProperty(dev, CFSTR(kIOHIDTransportKey));
    if (!t || CFGetTypeID(t) != CFStringGetTypeID()) return 0;
    char buf[64];
    int ok = CFStringGetCString((CFStringRef)t, buf, sizeof(buf), kCFStringEncodingUTF8);
    return ok && strstr(buf, "Bluetooth") != NULL;
}

static int my_supports_vibration(void *self) {
    static int logged;
    if (logged < 4) {
        logged++;
        logmsg("vibrate capability queried self=%p\n", self);
    }
    return 1;
}

static void my_set_vibration(void *self, double magnitude) {
    (void)self;
    if (!(magnitude >= 0.0)) magnitude = 0.0;
    if (magnitude > 1.0) magnitude = 1.0;
    void *devref = NULL;
    for (int i = 0; i < MAX_PROXIES; ++i) {
        Proxy *p = &proxies[i];
        if (p->in_use && p->real && p->devref) {
            if (is_bluetooth_hid((IOHIDDeviceRef)p->devref)) {
                devref = p->devref;
            } else if (!vibration_transport_warned) {
                vibration_transport_warned = 1;
                logmsg("vibrate unsupported transport (only Bluetooth Xbox report implemented)\n");
            }
            break;
        }
    }
    if (!devref) return;
    uint8_t motor = (uint8_t)(magnitude * 100.0 + 0.5);
    if (motor > 100) motor = 100;

    pthread_mutex_lock(&vib_mu);
    static int vib_thread_started;
    if (!vib_thread_started) {
        if (pthread_create(&vib_thread, NULL, vibration_worker, NULL) != 0) {
            pthread_mutex_unlock(&vib_mu);
            logmsg("vibrate worker thread failed to start\n");
            return;
        }
        pthread_detach(vib_thread);
        vib_thread_started = 1;
    }
    if (vib_last_valid && vib_last_dev == devref && vib_last_motor == motor) {
        pthread_mutex_unlock(&vib_mu);
        return;
    }
    CFRetain(devref);
    if (vib_last_dev) CFRelease(vib_last_dev);
    vib_last_dev = devref;
    vib_last_motor = motor;
    vib_last_valid = 1;
    if (vib_have_pending && vib_pending_dev) CFRelease(vib_pending_dev);
    CFRetain(devref);
    vib_pending_dev = devref;
    vib_pending_motor = motor;
    vib_have_pending = 1;
    pthread_cond_signal(&vib_cv);
    pthread_mutex_unlock(&vib_mu);
}

/* Haptics::Device::Play builds the vibration wav path from a global
 * std::string that says "haptics/vibration", but DST's data ships the files
 * under data/haptics/vibration/vibration/<name>.wav. The loader therefore
 * fails and no haptic entry is ever queued. Patch that std::string in place
 * (short -> long libc++ layout) just before the first Play. */
typedef int (*haptic_play_fn)(void *, void *, void *);
static haptic_play_fn orig_haptic_play;
static int haptics_wav_prefix_patched;

static void ensure_haptics_wav_prefix(void) {
    if (haptics_wav_prefix_patched) return;
    const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(0);
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    if (!mh || mh->magic != MH_MAGIC_64) return;
    static const char short_prefix[] = "haptics/vibration";
    const struct load_command *cmd = (const struct load_command *)((const uint8_t *)mh + sizeof(*mh));
    for (uint32_t i = 0; i < mh->ncmds; ++i) {
        if (cmd->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmd;
            if (strncmp(seg->segname, "__DATA", 6) == 0) {
                uint8_t *p = (uint8_t *)(slide + (intptr_t)seg->vmaddr);
                size_t n = (size_t)seg->vmsize;
                for (size_t off = 0; off + 18 <= n; ++off) {
                    if (p[off] != 0x22 || p[off + 18] != 0) continue;
                    if (memcmp(p + off + 1, short_prefix, 17) != 0) continue;
                    const char *long_prefix = "haptics/vibration/vibration";
                    size_t nlen = strlen(long_prefix);
                    char *buf = (char *)malloc(nlen + 1);
                    if (!buf) return;
                    memcpy(buf, long_prefix, nlen + 1);
                    uint64_t *q = (uint64_t *)(p + off);
                    q[0] = (uint64_t)(nlen | 1); /* libc++ long-string capacity */
                    q[1] = nlen;
                    q[2] = (uint64_t)(uintptr_t)buf;
                    haptics_wav_prefix_patched = 1;
                    logmsg("haptics wav prefix patched at %p\n", (void *)(p + off));
                    return;
                }
            }
        }
        cmd = (const struct load_command *)((const uint8_t *)cmd + cmd->cmdsize);
    }
}

static int my_haptic_play(void *self, void *info, void *effect) {
    ensure_haptics_wav_prefix();
    return orig_haptic_play ? orig_haptic_play(self, info, effect) : 0;
}

static void install_vibration_hook(void) {
    if (!backend_is_dst_static) return;
    const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(0);
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    if (!mh || mh->magic != MH_MAGIC_64) return;
    static const uint8_t pat[] = {0x48, 0x81, 0xc7, 0x68, 0x09, 0x00, 0x00, 0xe9};
    uintptr_t stub = 0;
    uintptr_t text_lo = 0, text_hi = 0;
    const struct load_command *cmd = (const struct load_command *)((const uint8_t *)mh + sizeof(*mh));
    for (uint32_t i = 0; i < mh->ncmds; ++i) {
        if (cmd->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmd;
            if (strcmp(seg->segname, "__TEXT") == 0) {
                const uint8_t *p = (const uint8_t *)(slide + (intptr_t)seg->vmaddr);
                size_t n = (size_t)seg->vmsize;
                text_lo = (uintptr_t)p;
                text_hi = text_lo + n;
                for (size_t off = 0; off + sizeof(pat) + 5 <= n; ++off) {
                    if (memcmp(p + off, pat, sizeof(pat)) != 0) continue;
                    if (p[off + sizeof(pat) + 4] != 0xc3) continue;
                    stub = (uintptr_t)(p + off + sizeof(pat) + 4);
                    break;
                }
            }
        }
        cmd = (const struct load_command *)((const uint8_t *)cmd + cmd->cmdsize);
    }
    if (!stub) {
        logmsg("vibrate hook: stub pattern not found\n");
        return;
    }
    int patched = 0;
    int caps_patched = 0;
    cmd = (const struct load_command *)((const uint8_t *)mh + sizeof(*mh));
    for (uint32_t i = 0; i < mh->ncmds; ++i) {
        if (cmd->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmd;
            if (strncmp(seg->segname, "__DATA", 6) != 0) goto next;
            uintptr_t lo = (uintptr_t)(slide + (intptr_t)seg->vmaddr);
            uintptr_t hi = lo + (uintptr_t)seg->vmsize;
            for (uintptr_t a = (lo + 7) & ~(uintptr_t)7; a + 8 <= hi; a += 8) {
                if (*(uintptr_t *)a != stub) continue;
                vm_address_t page = (vm_address_t)a & ~(vm_address_t)(vm_page_size - 1);
                vm_size_t len = (vm_size_t)((a + 8 - page + vm_page_size - 1) &
                                            ~(vm_address_t)(vm_page_size - 1));
                if (vm_protect(mach_task_self(), page, len, FALSE,
                               VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS) {
                    logmsg("vibrate hook: vm_protect failed at %p\n", (void *)a);
                    continue;
                }
                *(uintptr_t *)a = (uintptr_t)&my_set_vibration;
                patched++;
                /* Haptics::Manager only wraps an InputDevice when its
                 * vtable +0x20 capability query returns true. In this build
                 * that slot is the inherited `xor eax,eax; ret` stub. */
                if (a >= lo + 0xb0) {
                    uintptr_t capslot = a - 0xb0;
                    uintptr_t capfn = *(uintptr_t *)capslot;
                    const uint8_t *code = (const uint8_t *)capfn;
                    if (capfn && code[0] == 0x31 && code[1] == 0xc0 && code[2] == 0xc3) {
                        vm_address_t cpage = (vm_address_t)capslot &
                                             ~(vm_address_t)(vm_page_size - 1);
                        vm_size_t clen = (vm_size_t)((capslot + 8 - cpage + vm_page_size - 1) &
                                                     ~(vm_address_t)(vm_page_size - 1));
                        if (vm_protect(mach_task_self(), cpage, clen, FALSE,
                                       VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) == KERN_SUCCESS) {
                            *(uintptr_t *)capslot = (uintptr_t)&my_supports_vibration;
                            caps_patched++;
                        }
                    }
                }
            }
        }
    next:
        cmd = (const struct load_command *)((const uint8_t *)cmd + cmd->cmdsize);
    }
    logmsg("vibrate hook: stub=%p patched=%d caps=%d\n", (void *)stub, patched, caps_patched);

    /* Hook Haptics::Device::Play (vtable +0x10) so the wav path prefix is
     * corrected just before the loader runs. Locate its vtable by the
     * Play/Update pair rather than fixed offsets from the SetVibration stub:
     * those offsets shift whenever DST updates, while Update stays the
     * function that calls SetVibration through vtable +0xd0. */
    static const uint8_t play_sig[] = {0x55, 0x41, 0x57, 0x41, 0x56,
                                       0x41, 0x55, 0x41, 0x54, 0x53};
    static const uint8_t upd_sig[] = {0x55, 0x41, 0x57, 0x41, 0x56,
                                      0x41, 0x55, 0x41, 0x54, 0x53,
                                      0x48, 0x83, 0xec};
    static const uint8_t vib_call[] = {0xff, 0x90, 0xd0, 0x00, 0x00, 0x00};
    uintptr_t play = 0;
    int play_patched = 0;
    if (text_lo && text_hi > text_lo) {
        cmd = (const struct load_command *)((const uint8_t *)mh + sizeof(*mh));
        for (uint32_t i = 0; i < mh->ncmds && !play_patched; ++i) {
            if (cmd->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *seg = (const struct segment_command_64 *)cmd;
                if (strncmp(seg->segname, "__DATA", 6) == 0) {
                    uintptr_t lo = (uintptr_t)(slide + (intptr_t)seg->vmaddr);
                    uintptr_t hi = lo + (uintptr_t)seg->vmsize;
                    for (uintptr_t a = (lo + 7) & ~(uintptr_t)7; a + 0x28 <= hi; a += 8) {
                        uintptr_t fn = *(uintptr_t *)a;
                        uintptr_t up = *(uintptr_t *)(a + 0x20);
                        if (fn < text_lo || fn > text_hi - sizeof(play_sig)) continue;
                        if (memcmp((const void *)fn, play_sig, sizeof(play_sig)) != 0) continue;
                        if (up < text_lo || up > text_hi - sizeof(upd_sig)) continue;
                        if (memcmp((const void *)up, upd_sig, sizeof(upd_sig)) != 0) continue;
                        size_t maxoff = (up + 0x400 <= text_hi) ? 0x400 : (size_t)(text_hi - up);
                        int has_vib_call = 0;
                        const uint8_t *code = (const uint8_t *)up;
                        for (size_t off = 0; off + sizeof(vib_call) <= maxoff; ++off) {
                            if (memcmp(code + off, vib_call, sizeof(vib_call)) == 0) {
                                has_vib_call = 1;
                                break;
                            }
                        }
                        if (!has_vib_call) continue;
                        vm_address_t page = (vm_address_t)a & ~(vm_address_t)(vm_page_size - 1);
                        vm_size_t len = (vm_size_t)((a + 8 - page + vm_page_size - 1) &
                                                    ~(vm_address_t)(vm_page_size - 1));
                        if (vm_protect(mach_task_self(), page, len, FALSE,
                                       VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS)
                            continue;
                        play = fn;
                        orig_haptic_play = (haptic_play_fn)*(uintptr_t *)a;
                        *(uintptr_t *)a = (uintptr_t)&my_haptic_play;
                        play_patched++;
                        break;
                    }
                }
            }
            cmd = (const struct load_command *)((const uint8_t *)cmd + cmd->cmdsize);
        }
    }
    logmsg("haptics play hook: play=%p patched=%d\n", (void *)play, play_patched);
}
static int my_power(void *h) {
    void *r = real_of(h);
    return r ? real_power(r) : 0;
}
static void *my_from_instance(int32_t id) {
    for (int i = 0; i < MAX_PROXIES; ++i) {
        if (!proxies[i].in_use) continue;
        if (proxies[i].ghost && proxies[i].virtual_id == id) return &proxies[i];
        if (proxies[i].real && real_instance_id(proxies[i].real) == id) return &proxies[i];
    }
    return NULL;
}

typedef int32_t (*dynapi_entry_fn)(uint32_t, void *, uint32_t);
typedef int (*init_fn)(uint32_t);
typedef void (*quit_sub_fn)(uint32_t);
typedef uint32_t (*was_init_fn)(uint32_t);

static init_fn real_init;
static init_fn real_init_sub;
static quit_sub_fn real_quit_sub;
static was_init_fn real_was_init;
static void (*real_quit)(void);

/* DST calls SDL_Init(SDL_INIT_JOYSTICK) on the main thread, which schedules
 * SDL 2.0.10's IOHIDManager hotplug callbacks on the main run loop in the
 * private "SDLJoystick" mode. DST then polls SDL_JoystickUpdate from its
 * SDLInputManager thread, whose run loop never services the main run loop,
 * so hotplug callbacks never fire. Defer the joystick subsystem init until
 * the first joystick call on the input thread; SDL then schedules its IOKit
 * callbacks on the thread that actually polls SDL_JoystickUpdate. */
static void ensure_joystick_init(void) {
    if (joystick_initialized) return;
    joystick_initialized = 1;
    int j = deferred_joystick_refs;
    int gc = deferred_gamecontroller_refs;
    if (j < 1) j = 1;
    if (gc > j) gc = j;
    logmsg("lazy joystick init thread=%lx main=%d refs j=%d gc=%d\n",
           (unsigned long)pthread_self(), pthread_main_np(), j, gc);
    for (int i = 0; i < gc; ++i) {
        real_init_sub(SDL_INIT_GAMECONTROLLER);
    }
    for (int i = gc; i < j; ++i) {
        real_init_sub(SDL_INIT_JOYSTICK);
    }
}

static int handle_init(const char *which, uint32_t flags) {
    (void)which;
    uint32_t jg = flags & (SDL_INIT_JOYSTICK | SDL_INIT_GAMECONTROLLER);
    if (!joystick_initialized && jg) {
        if (flags & SDL_INIT_GAMECONTROLLER) {
            deferred_gamecontroller_refs++;
            deferred_joystick_refs++;
        } else {
            deferred_joystick_refs++;
        }
        uint32_t pass = flags & ~(SDL_INIT_JOYSTICK | SDL_INIT_GAMECONTROLLER);
        int rc = real_init_sub(pass);
        if (!pthread_main_np()) ensure_joystick_init();
        return rc;
    }
    int rc = real_init_sub(flags);
    if (!joystick_initialized && jg && !pthread_main_np()) ensure_joystick_init();
    return rc;
}
static int my_init(uint32_t flags) {
    return handle_init("SDL_Init", flags);
}
static int my_init_sub(uint32_t flags) {
    return handle_init("SDL_InitSubSystem", flags);
}
static void my_quit_sub(uint32_t flags) {
    if (!joystick_initialized && (flags & (SDL_INIT_JOYSTICK | SDL_INIT_GAMECONTROLLER))) {
        if (flags & SDL_INIT_GAMECONTROLLER) {
            if (deferred_gamecontroller_refs > 0) deferred_gamecontroller_refs--;
            if (deferred_joystick_refs > 0) deferred_joystick_refs--;
        } else if (deferred_joystick_refs > 0) {
            deferred_joystick_refs--;
        }
        flags &= ~(SDL_INIT_JOYSTICK | SDL_INIT_GAMECONTROLLER);
    }
    real_quit_sub(flags);
}
/* DST joins its SDLInputManager thread before calling SDL_Quit on the main
 * thread. Because we initialized SDL's IOKit joystick driver on that input
 * thread, its IOHIDManager and devices are scheduled on the input thread's run
 * loop, but SDL 2.0.10's DARWIN_JoystickQuit/FreeDevice unschedule them from
 * CFRunLoopGetCurrent() (the main run loop), crashing inside
 * CFRunLoopRemoveSource. Before real SDL_Quit, close our proxies, clear the
 * recDevice deviceRefs so FreeDevice skips the wrong-run-loop unschedule, and
 * null the manager pointer so DARWIN_JoystickQuit skips unscheduling/closing it
 * (the process is exiting; the input thread's run loop is already gone). */
static void **dst_gp_device_list;
static void **dst_hidman;
static void **dst_hid_mgr;

static void neutralize_sdl_joystick_teardown(void) {
    if (!backend_is_dst_static) return;
    if (dst_gp_device_list) {
        void *dev = *dst_gp_device_list;
        for (int n = 0; dev && n < 64; ++n) {
            void *next = *(void **)((char *)dev + 0x178);
            *(void **)dev = NULL; /* recDevice->deviceRef */
            dev = next;
        }
    }
    if (dst_hidman) *dst_hidman = NULL;
    if (dst_hid_mgr) *dst_hid_mgr = NULL;
}

static void close_all_proxies(void) {
    for (int i = 0; i < MAX_PROXIES; ++i) {
        Proxy *p = &proxies[i];
        if (!p->in_use) continue;
        if (p->real) real_close(p->real);
        if (p->devref) {
            CFRelease(p->devref);
            p->devref = NULL;
        }
        p->real = NULL;
        p->in_use = 0;
    }
}

static void borderless_restore_on_exit(void);
static void idle_cursor_release(const char *why);

static void my_quit(void) {
    idle_cursor_release("SDL_Quit");
    borderless_restore_on_exit();
    if (joystick_initialized && backend_is_dst_static) {
        logmsg("SDL_Quit\n");
        close_all_proxies();
        neutralize_sdl_joystick_teardown();
    }
    real_quit();
}
static uint32_t my_was_init(uint32_t flags) {
    uint32_t r = real_was_init(flags);
    if (!joystick_initialized) {
        uint32_t pending = 0;
        if (deferred_joystick_refs > 0) pending |= SDL_INIT_JOYSTICK;
        if (deferred_gamecontroller_refs > 0) pending |= SDL_INIT_GAMECONTROLLER;
        r |= (flags == 0) ? pending : (flags & pending);
    }
    return r;
}
static int my_num_joysticks(void) {
    if (!joystick_initialized && !pthread_main_np()) ensure_joystick_init();
    int n = real_num();
    if (!ghost_decided) {
        ghost_decided = 1;
        ghost_active = (n == 0);
        if (ghost_active) {
            ensure_ghost_profile();
            logmsg("ghost active (no controllers at startup)\n");
        }
    }
    if (ghost_active) return 1;
    return n;
}

/* Find DST's own SDL_dynapi initialize_jumptable() in the main executable.
 * Its prologue checks SDL_DYNAPI_VERSION==1 and the 2.0.10 table size 0x14f8;
 * that byte sequence is unique in the current binary. Using it keeps DST's
 * bundled SDL 2.0.10 (same ObjC classes and mapping behaviour) instead of
 * loading a second SDL dylib. */
static dynapi_entry_fn find_dst_initialize_jumptable(void) {
    const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(0);
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    if (!mh || mh->magic != MH_MAGIC_64) return NULL;
    const struct load_command *cmd = (const struct load_command *)((const uint8_t *)mh + sizeof(*mh));
    for (uint32_t i = 0; i < mh->ncmds; ++i) {
        if (cmd->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmd;
            if (strcmp(seg->segname, "__TEXT") == 0) {
                const uint8_t *p = (const uint8_t *)(slide + (intptr_t)seg->vmaddr);
                size_t n = (size_t)seg->vmsize;
                static const uint8_t prefix[] = {
                    0x55, 0x48, 0x89, 0xe5, 0x53, 0x50, 0xbb, 0xff,
                    0xff, 0xff, 0xff, 0x83, 0xff, 0x01, 0x0f, 0x85,
                };
                static const uint8_t suffix[] = {
                    0x81, 0xfa, 0xf8, 0x14, 0x00, 0x00, 0x0f, 0x87,
                };
                if (n < sizeof(prefix) + 4 + sizeof(suffix)) return NULL;
                for (size_t off = 0; off + sizeof(prefix) + 4 + sizeof(suffix) <= n; ++off) {
                    if (memcmp(p + off, prefix, sizeof(prefix)) != 0) continue;
                    if (memcmp(p + off + sizeof(prefix) + 4, suffix, sizeof(suffix)) == 0) {
                        return (dynapi_entry_fn)(p + off);
                    }
                }
            }
        }
        cmd = (const struct load_command *)((const uint8_t *)cmd + cmd->cmdsize);
    }
    return NULL;
}

/* Locate SDL 2.0.10's static IOHID state in DST's main executable:
 *   DARWIN_JoystickQuit: mov rdi, [rip+gpDeviceList]; call FreeDevice; ...
 *                        mov rbx, [rip+hidman]; test rbx,rbx; je ...
 *   hidapi hid_exit:     mov rdi, [rip+hid_mgr]; test rdi,rdi; je ...
 *                        push rbp; mov rbp,rsp; xor esi,esi; call IOHIDManagerClose ...
 * Returns bitmask 1 (gpDeviceList+hidman) | 2 (hidapi hid_mgr). */
static int find_dst_sdl_state(void) {
    const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(0);
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    if (!mh || mh->magic != MH_MAGIC_64) return 0;
    uintptr_t data_lo = 0, data_hi = 0;
    const struct load_command *cmd = (const struct load_command *)((const uint8_t *)mh + sizeof(*mh));
    for (uint32_t i = 0; i < mh->ncmds; ++i) {
        if (cmd->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmd;
            if (strcmp(seg->segname, "__DATA") == 0 || strcmp(seg->segname, "__DATA_CONST") == 0) {
                uintptr_t lo = (uintptr_t)(slide + (intptr_t)seg->vmaddr);
                uintptr_t hi = lo + (uintptr_t)seg->vmsize;
                if (!data_lo || lo < data_lo) data_lo = lo;
                if (hi > data_hi) data_hi = hi;
            }
        }
        cmd = (const struct load_command *)((const uint8_t *)cmd + cmd->cmdsize);
    }
    if (!data_lo) return 0;
    cmd = (const struct load_command *)((const uint8_t *)mh + sizeof(*mh));
    for (uint32_t i = 0; i < mh->ncmds; ++i) {
        if (cmd->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmd;
            if (strcmp(seg->segname, "__TEXT") == 0) {
                const uint8_t *p = (const uint8_t *)(slide + (intptr_t)seg->vmaddr);
                size_t n = (size_t)seg->vmsize;
                for (size_t off = 0; off + 28 <= n; ++off) {
                    const uint8_t *q = p + off;
                    if (!dst_gp_device_list && q[0] == 0x48 && q[1] == 0x8b && q[2] == 0x3d &&
                        q[7] == 0xe8 && q[12] == 0x48 && q[13] == 0x85 && q[14] == 0xc0 &&
                        q[15] == 0x75 && q[17] == 0x48 && q[18] == 0x8b && q[19] == 0x1d &&
                        q[24] == 0x48 && q[25] == 0x85 && q[26] == 0xdb && q[27] == 0x74) {
                        int32_t d1, d2;
                        memcpy(&d1, q + 3, 4);
                        memcpy(&d2, q + 20, 4);
                        uintptr_t gp = (uintptr_t)(q + 7 + d1);
                        uintptr_t hm = (uintptr_t)(q + 24 + d2);
                        if (gp >= data_lo && gp + 8 <= data_hi && hm >= data_lo &&
                            hm + 8 <= data_hi) {
                            dst_gp_device_list = (void **)gp;
                            dst_hidman = (void **)hm;
                        }
                    }
                    if (!dst_hid_mgr && q[0] == 0x48 && q[1] == 0x8b && q[2] == 0x3d &&
                        q[7] == 0x48 && q[8] == 0x85 && q[9] == 0xff && q[10] == 0x74 &&
                        q[12] == 0x55 && q[13] == 0x48 && q[14] == 0x89 && q[15] == 0xe5 &&
                        q[16] == 0x31 && q[17] == 0xf6 && q[18] == 0xe8 && q[23] == 0x48 &&
                        q[24] == 0x8b && q[25] == 0x3d) {
                        int32_t d;
                        memcpy(&d, q + 3, 4);
                        uintptr_t hm = (uintptr_t)(q + 7 + d);
                        if (hm >= data_lo && hm + 8 <= data_hi) dst_hid_mgr = (void **)hm;
                    }
                }
            }
        }
        cmd = (const struct load_command *)((const uint8_t *)cmd + cmd->cmdsize);
    }
    return (dst_gp_device_list && dst_hidman ? 1 : 0) | (dst_hid_mgr ? 2 : 0);
}

static int32_t init_backend(uint32_t apiver, void *table, uint32_t tablesize) {
    dynapi_entry_fn own = find_dst_initialize_jumptable();
    if (own) {
        int32_t rc = own(apiver, table, tablesize);
        backend_is_dst_static = 1;
        int have_state = find_dst_sdl_state();
        logmsg("backend=dst-static rc=%d state=%d\n", rc, have_state);
        return rc;
    }
    const char *lib = getenv("DST_SDL_RECONNECT_REAL_SDL");
    if (!lib || !*lib) {
        logmsg("no DST initialize_jumptable and no real SDL2 library configured\n");
        return -1;
    }
    void *h = dlopen(lib, RTLD_NOW | RTLD_LOCAL);
    if (!h) { logmsg("dlopen %s failed: %s\n", lib, dlerror()); return -1; }
    dynapi_entry_fn entry = (dynapi_entry_fn)dlsym(h, "SDL_DYNAPI_entry");
    if (!entry) { logmsg("dlsym SDL_DYNAPI_entry failed: %s\n", dlerror()); return -1; }
    int32_t rc = entry(apiver, table, tablesize);
    logmsg("backend=dylib %s rc=%d\n", lib, rc);
    return rc;
}

/* ---- dst-span relay / borderless fullscreen hooks ----
 *
 * Opt-in via DST_SPAN_RELAY=1 (dst-span) or DST_BORDERLESS=1 (plain DST).
 * When dst-span launches DST through dst-controller-wrapper it sets
 * DST_SPAN_RELAY=1, DST_SPAN_DISPLAY=x,y,w,h (the virtual display's bounds)
 * and DST_SPAN_INPUT_FIFO=<path>. The hooks below turn DST's fullscreen window
 * into a borderless normal-level window covering the display, hide the
 * Dock/menu bar while DST is active (matching exclusive fullscreen), and post
 * synthetic mouse events from the FIFO into DST's window so the physical
 * overlays can forward clicks without Accessibility permission. The relay also
 * reports overlay visibility over the same FIFO for idle cursor hiding.
 *
 * DST_BORDERLESS=1 uses the same window hooks without the virtual-display
 * override or input FIFO. In fullscreen it switches the display to DST's
 * chosen resolution and keeps a borderless window covering the whole display;
 * SDL never enters a fullscreen Space or captures the display, so Cmd+Tab
 * keeps working. The desktop display mode is restored when DST loses focus,
 * switches to windowed, or exits. In windowed mode the window is borderless
 * and sized to DST's requested window size so its viewport matches.
 *
 * Without either variable these hooks are not installed and the shim behaves
 * exactly like the controller reconnect shim. */
#include <CoreGraphics/CoreGraphics.h>
#include <errno.h>
#include <objc/message.h>
#include <objc/runtime.h>

typedef struct { int x, y, w, h; } SDL_Rect_t;
typedef int (*set_fullscreen_fn)(void *, uint32_t);
typedef int (*set_display_mode_fn)(void *, const void *);
typedef int (*get_window_display_mode_fn)(void *, void *);
typedef int (*get_display_mode_fn)(int, void *);
typedef int (*set_bordered_fn)(void *, int);
typedef void (*set_resizable_fn)(void *, int);
typedef int (*set_position_fn)(void *, int, int);
typedef void (*set_size_fn)(void *, int, int);
typedef void (*show_window_fn)(void *);
typedef int (*raise_window_fn)(void *);
typedef uint32_t (*get_flags_fn)(void *);
typedef int (*get_display_bounds_fn)(int, SDL_Rect_t *);
typedef int (*get_window_display_index_fn)(void *);
typedef void *(*create_window_fn)(const char *, int, int, int, int, uint32_t);
typedef void (*destroy_window_fn)(void *);
typedef int (*set_grab_fn)(void *, int);
typedef void (*pump_events_fn)(void);
typedef int (*poll_event_fn)(void *);

static set_fullscreen_fn real_set_fullscreen;
static set_display_mode_fn real_set_display_mode;
static get_window_display_mode_fn real_get_window_display_mode;
static get_display_mode_fn real_get_current_display_mode;
static get_display_mode_fn real_get_desktop_display_mode;
static set_bordered_fn real_set_bordered;
static set_resizable_fn real_set_resizable;
static set_position_fn real_set_window_position;
static set_size_fn real_set_window_size;
static show_window_fn real_show_window;
static raise_window_fn real_raise_window;
static get_flags_fn real_get_window_flags;
static get_display_bounds_fn real_get_display_bounds;
static get_window_display_index_fn real_get_window_display_index;
static create_window_fn real_create_window;
static destroy_window_fn real_destroy_window;
static set_grab_fn real_set_window_grab;
static pump_events_fn real_pump_events;
static poll_event_fn real_poll_event;

/* DST spawns the Master/Caves dedicated server shards as child processes
 * (dontstarve_dedicated_server_nullrenderer), which inherit the wrapper's
 * environment and therefore also load this shim with DST_SPAN_RELAY=1. The
 * relay hooks are only for the game client window, so leave the server
 * processes completely untouched. */
static int is_dedicated_server(void) {
    static int cached = -1;
    if (cached < 0) {
        const char *name = getprogname();
        cached = (name && (strstr(name, "dedicated_server") || strstr(name, "nullrenderer"))) ? 1 : 0;
    }
    return cached;
}

static int borderless_requested(void) {
    static int cached = -1;
    if (cached < 0) {
        const char *v = getenv("DST_BORDERLESS");
        cached = (v && *v && strcmp(v, "0") != 0) ? 1 : 0;
    }
    return cached;
}

static int span_relay_requested(void) {
    static int cached = -1;
    if (cached < 0) {
        const char *v = getenv("DST_SPAN_RELAY");
        cached = (v && *v && strcmp(v, "0") != 0) ? 1 : 0;
    }
    return cached;
}

/* Plain borderless fullscreen (DST_BORDERLESS) rather than dst-span's
 * virtual-display relay. */
static int plain_borderless(void) {
    return borderless_requested() && !span_relay_requested();
}

static int relay_mode(void) {
    static int cached = -1;
    if (cached < 0) {
        int enabled = span_relay_requested() || borderless_requested();
        if (enabled && is_dedicated_server()) {
            logmsg("window hooks skipped: dedicated server process\n");
        }
        cached = (enabled && !is_dedicated_server()) ? 1 : 0;
    }
    return cached;
}

typedef struct { int valid, x, y, w, h; } RelayDisplay;

static RelayDisplay relay_display(void) {
    static int cached = -1;
    static RelayDisplay d;
    if (cached < 0) {
        cached = 0;
        const char *v = getenv("DST_SPAN_DISPLAY");
        if (v && *v) {
            int x, y, w, h;
            if (sscanf(v, "%d,%d,%d,%d", &x, &y, &w, &h) == 4 && w > 0 && h > 0) {
                d.valid = 1;
                d.x = x;
                d.y = y;
                d.w = w;
                d.h = h;
                cached = 1;
            }
        }
        if (cached) logmsg("relay display=%d,%d %dx%d\n", d.x, d.y, d.w, d.h);
        else logmsg("relay display: DST_SPAN_DISPLAY unset/invalid\n");
    }
    return d;
}

/* ---- plain borderless fullscreen display-mode handling ----
 *
 * DST sets SDL_VIDEO_HIGHDPI_DISABLED, so its window coordinates and render
 * pixels are 1:1. To let it render at the display's native resolution we have
 * to switch the CGDisplay to the mode DST requested (e.g. 2560x1664), then a
 * borderless window covering the display bounds matches DST's internal
 * fullscreen width/height. Without this the desktop stays at its HiDPI scaled
 * mode (1024x666 points) and DST renders at only that size.
 */
typedef struct {
    uint32_t format;
    int w, h, refresh_rate;
    void *driverdata;
} SDL_DisplayMode_t;

static void *borderless_window;
static int borderless_fullscreen;
static int borderless_windowed_x = 0;
static int borderless_windowed_y = 0;
static int fullscreen_w;
static int fullscreen_h;
static int pending_mode_valid;
static int pending_mode_w;
static int pending_mode_h;
static int pending_mode_hz;

static CGDirectDisplayID desktop_display_id;
static CGDisplayModeRef desktop_display_mode;
static int desktop_mode_captured;
static CGDisplayModeRef game_display_mode;
static int game_mode_applied;

static void apply_borderless_full(void *win);
static void borderless_update_focus(void);

static int same_cg_mode(CGDisplayModeRef a, CGDisplayModeRef b) {
    if (!a || !b) return 0;
    return CGDisplayModeGetWidth(a) == CGDisplayModeGetWidth(b) &&
           CGDisplayModeGetHeight(a) == CGDisplayModeGetHeight(b) &&
           CGDisplayModeGetPixelWidth(a) == CGDisplayModeGetPixelWidth(b) &&
           CGDisplayModeGetPixelHeight(a) == CGDisplayModeGetPixelHeight(b);
}

static CGDisplayModeRef copy_cg_mode_for_size(CGDirectDisplayID display, int w, int h) {
    CGDisplayModeRef current = CGDisplayCopyDisplayMode(display);
    if (current) {
        if ((int)CGDisplayModeGetWidth(current) == w && (int)CGDisplayModeGetHeight(current) == h)
            return current;
        CGDisplayModeRelease(current);
    }
    const void *keys[] = {kCGDisplayShowDuplicateLowResolutionModes};
    const void *values[] = {kCFBooleanTrue};
    CFDictionaryRef options = CFDictionaryCreate(NULL, keys, values, 1,
                                                 &kCFTypeDictionaryKeyCallBacks,
                                                 &kCFTypeDictionaryValueCallBacks);
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(display, options);
    if (options) CFRelease(options);
    if (!modes) return NULL;
    CGDisplayModeRef best = NULL;
    CFIndex count = CFArrayGetCount(modes);
    for (CFIndex i = 0; i < count; ++i) {
        CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
        if ((int)CGDisplayModeGetWidth(m) != w || (int)CGDisplayModeGetHeight(m) != h) continue;
        if (CGDisplayModeGetPixelWidth(m) == (size_t)w && CGDisplayModeGetPixelHeight(m) == (size_t)h) {
            best = m;
            break;
        }
        if (!best) best = m;
    }
    if (best) CFRetain(best);
    CFRelease(modes);
    return best;
}

static void ensure_desktop_mode(CGDirectDisplayID display) {
    if (desktop_mode_captured && desktop_display_id == display) return;
    if (desktop_display_mode) {
        CGDisplayModeRelease(desktop_display_mode);
        desktop_display_mode = NULL;
    }
    desktop_display_id = display;
    desktop_display_mode = CGDisplayCopyDisplayMode(display);
    desktop_mode_captured = desktop_display_mode ? 1 : 0;
    if (desktop_display_mode) {
        logmsg("borderless desktop mode display=%u %lux%lu pixels %lux%lu\n",
               (unsigned)display,
               (unsigned long)CGDisplayModeGetWidth(desktop_display_mode),
               (unsigned long)CGDisplayModeGetHeight(desktop_display_mode),
               (unsigned long)CGDisplayModeGetPixelWidth(desktop_display_mode),
               (unsigned long)CGDisplayModeGetPixelHeight(desktop_display_mode));
    } else {
        logmsg("borderless: no desktop mode for display=%u\n", (unsigned)display);
    }
}

static void restore_desktop_mode(void) {
    if (!game_mode_applied || !desktop_display_mode) return;
    CGError err = CGDisplaySetDisplayMode(desktop_display_id, desktop_display_mode, NULL);
    logmsg("borderless restore desktop mode display=%u err=%d\n",
           (unsigned)desktop_display_id, (int)err);
    if (err == kCGErrorSuccess) {
        game_mode_applied = 0;
        if (game_display_mode) {
            CGDisplayModeRelease(game_display_mode);
            game_display_mode = NULL;
        }
    }
}

static int apply_game_display_mode(CGDirectDisplayID display, int w, int h) {
    ensure_desktop_mode(display);
    CGDisplayModeRef target = copy_cg_mode_for_size(display, w, h);
    if (!target) {
        logmsg("borderless: no display mode %dx%d on display=%u\n", w, h, (unsigned)display);
        return -1;
    }
    if (same_cg_mode(target, desktop_display_mode)) {
        CGDisplayModeRelease(target);
        restore_desktop_mode();
        return 0;
    }
    CGDisplayModeRef current = CGDisplayCopyDisplayMode(display);
    int already = same_cg_mode(current, target);
    if (current) CGDisplayModeRelease(current);
    if (!already) {
        CGError err = CGDisplaySetDisplayMode(display, target, NULL);
        logmsg("borderless display mode %dx%d display=%u err=%d\n",
               w, h, (unsigned)display, (int)err);
        if (err != kCGErrorSuccess) {
            CGDisplayModeRelease(target);
            return -1;
        }
    } else {
        logmsg("borderless display mode %dx%d already active\n", w, h);
    }
    game_mode_applied = 1;
    if (game_display_mode) CGDisplayModeRelease(game_display_mode);
    game_display_mode = target;
    return 0;
}

static CGDirectDisplayID borderless_display_for_window(void *win) {
    if (win && real_get_window_display_index && real_get_display_bounds) {
        int idx = real_get_window_display_index(win);
        SDL_Rect_t sr = {0, 0, 0, 0};
        if (idx >= 0 && real_get_display_bounds(idx, &sr) == 0 && sr.w > 0 && sr.h > 0) {
            CGDirectDisplayID ids[16];
            uint32_t n = 0;
            if (CGGetOnlineDisplayList(16, ids, &n) == kCGErrorSuccess) {
                for (uint32_t i = 0; i < n; ++i) {
                    CGRect b = CGDisplayBounds(ids[i]);
                    if ((int)b.origin.x == sr.x && (int)b.origin.y == sr.y &&
                        (int)b.size.width == sr.w && (int)b.size.height == sr.h)
                        return ids[i];
                }
            }
        }
    }
    return CGMainDisplayID();
}

static void borderless_restore_on_exit(void) {
    if (plain_borderless()) restore_desktop_mode();
}

static id nsapp_shared(void) {
    Class cls = objc_getClass("NSApplication");
    if (!cls) return NULL;
    id (*sharedFn)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
    return sharedFn((id)cls, sel_registerName("sharedApplication"));
}

/* Hide the menu bar and Dock while DST is the active app, matching the old
 * exclusive-fullscreen presentation. Other apps' options take over on Cmd+Tab
 * away; DST's options reapply when it becomes active again. */
static void set_presentation_options(unsigned long opts, const char *why) {
    id app = nsapp_shared();
    if (!app) { logmsg("presentation: no shared app\n"); return; }
    SEL setSel = sel_registerName("setPresentationOptions:");
    void (*setFn)(id, SEL, unsigned long) = (void (*)(id, SEL, unsigned long))objc_msgSend;
    setFn(app, setSel, opts);
    SEL getSel = sel_registerName("presentationOptions");
    unsigned long (*getFn)(id, SEL) = (unsigned long (*)(id, SEL))objc_msgSend;
    logmsg("presentation options (%s) -> 0x%lx\n", why, getFn(app, getSel));
}

static void apply_fullscreen_presentation(void) {
    /* NSApplicationPresentationHideDock (1<<1) | HideMenuBar (1<<3) */
    set_presentation_options((1UL << 1) | (1UL << 3), "fullscreen");
}

static void clear_fullscreen_presentation(void) {
    set_presentation_options(0, "windowed");
}

static id current_dst_window(void);

/* DST is activated by dst-span before its window exists. If the window later
 * joins the virtual display's Space without becoming key, WindowServer keeps
 * the Space's front connection on the previous app and the menu bar stays
 * visible even though presentationOptions reads back as HideDock|HideMenuBar.
 * Explicitly activate DST and make its window key so the Space switches to it. */
static void force_key_window(const char *why) {
    id app = nsapp_shared();
    if (!app) return;
    id w = current_dst_window();
    if (!w) return;
    void (*activateFn)(id, SEL, signed char) = (void (*)(id, SEL, signed char))objc_msgSend;
    activateFn(app, sel_registerName("activateIgnoringOtherApps:"), 1);
    void (*makeKeyFn)(id, SEL, id) = (void (*)(id, SEL, id))objc_msgSend;
    makeKeyFn(w, sel_registerName("makeKeyAndOrderFront:"), NULL);
    logmsg("force_key_window (%s)\n", why);
}

static void borderless_update_focus(void) {
    static int last_active = -1;
    if (!plain_borderless() || !borderless_window) return;
    id app = nsapp_shared();
    if (!app) return;
    signed char (*isActiveFn)(id, SEL) = (signed char (*)(id, SEL))objc_msgSend;
    int active = isActiveFn(app, sel_registerName("isActive")) != 0;
    if (last_active < 0) {
        last_active = active;
        return;
    }
    if (active == last_active) return;
    last_active = active;
    logmsg("borderless focus active=%d fullscreen=%d\n", active, borderless_fullscreen);
    if (!active) {
        restore_desktop_mode();
    } else if (borderless_fullscreen) {
        CGDirectDisplayID display = borderless_display_for_window(borderless_window);
        apply_game_display_mode(display, fullscreen_w, fullscreen_h);
        apply_borderless_full(borderless_window);
    }
}

/* AppKit/SDL can reset the app's presentation options (e.g. around focus or
 * world transitions), which brings the menu bar and Dock back. Check
 * periodically and reapply, logging every observed value. */
static void ensure_fullscreen_presentation(void) {
    static unsigned long calls;
    static unsigned long last;
    static int have_last;
    static int last_had_key = -1;
    borderless_update_focus();
    if (plain_borderless() && !borderless_fullscreen) return;
    if ((++calls % 15) != 0) return;
    id app = nsapp_shared();
    if (!app) return;
    unsigned long (*getFn)(id, SEL) = (unsigned long (*)(id, SEL))objc_msgSend;
    unsigned long cur = getFn(app, sel_registerName("presentationOptions"));
    if (!have_last || cur != last) {
        logmsg("presentation check options=0x%lx\n", cur);
        last = cur;
        have_last = 1;
    }
    if (cur != ((1UL << 1) | (1UL << 3))) {
        logmsg("presentation reset detected options=0x%lx, reapplying\n", cur);
        apply_fullscreen_presentation();
    }
    signed char (*isActiveFn)(id, SEL) = (signed char (*)(id, SEL))objc_msgSend;
    int active = isActiveFn(app, sel_registerName("isActive")) != 0;
    id key = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("keyWindow"));
    int has_key = key != NULL;
    if (active && !has_key && last_had_key != 0) {
        force_key_window("active without key window");
    }
    last_had_key = has_key;
}

/* ---- synthetic input from dst-span via FIFO ---- */
extern void *objc_autoreleasePoolPush(void);
extern void objc_autoreleasePoolPop(void *);

typedef struct {
    uint32_t kind;
    uint32_t button;
    uint32_t clicks;
    uint32_t reserved;
    double x;
    double y;
} SpanInputMsg;

typedef struct { double x, y; } NSPoint_t;

static int input_fifo_fd = -2;
static int input_fifo_logged_fail;
static int input_window_h;
static int input_logged_move;
static int input_logged_nil_window;
static unsigned char input_buf[4096];
static size_t input_buf_len;

static id current_dst_window(void) {
    id app = nsapp_shared();
    if (!app) return NULL;
    id (*getFn)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
    id w = getFn(app, sel_registerName("keyWindow"));
    if (!w) w = getFn(app, sel_registerName("mainWindow"));
    if (w) return w;
    id arr = getFn(app, sel_registerName("windows"));
    if (!arr) return NULL;
    unsigned long (*countFn)(id, SEL) = (unsigned long (*)(id, SEL))objc_msgSend;
    id (*objFn)(id, SEL, unsigned long) = (id (*)(id, SEL, unsigned long))objc_msgSend;
    unsigned long n = countFn(arr, sel_registerName("count"));
    if (n == 0) return NULL;
    return objFn(arr, sel_registerName("objectAtIndex:"), 0);
}

static double nsprocess_uptime(void) {
    Class cls = objc_getClass("NSProcessInfo");
    if (!cls) return 0.0;
    id (*processInfoFn)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
    id pi = processInfoFn((id)cls, sel_registerName("processInfo"));
    if (!pi) return 0.0;
    double (*uptimeFn)(id, SEL) = (double (*)(id, SEL))objc_msgSend;
    return uptimeFn(pi, sel_registerName("systemUptime"));
}

static void post_mouse_event(id app, id window, long type, double x, double y,
                             unsigned long flags, long clicks, float pressure) {
    if (!app || !window || input_window_h <= 0) return;
    long windowNumber = ((long (*)(id, SEL))objc_msgSend)(window, sel_registerName("windowNumber"));
    NSPoint_t loc;
    /* SDL computes (int)(window->h - point.y); offset by half a point so the
     * integer result is exactly y and the point stays inside the window. */
    loc.x = x + 0.5;
    loc.y = (double)input_window_h - y - 0.5;
    SEL sel = sel_registerName("mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:clickCount:pressure:");
    id (*eventFn)(id, SEL, long, NSPoint_t, unsigned long, double, long, id, long, long, float) =
        (id (*)(id, SEL, long, NSPoint_t, unsigned long, double, long, id, long, long, float))objc_msgSend;
    id event = eventFn((id)objc_getClass("NSEvent"), sel, type, loc, flags,
                       nsprocess_uptime(), windowNumber, NULL, 0, clicks, pressure);
    if (!event) return;
    void (*postFn)(id, SEL, id, signed char) = (void (*)(id, SEL, id, signed char))objc_msgSend;
    postFn(app, sel_registerName("postEvent:atStart:"), event, 0);
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static int cursor_is_visible(void) {
    return CGCursorIsVisible() ? 1 : 0;
}
#pragma clang diagnostic pop

/* ---- idle cursor hiding (plain borderless DST and relay) ----
 *
 * DST shows the macOS pointer all the time even while playing with a
 * controller. Hide it with CGDisplayHideCursor once the mouse has been idle
 * for DST_CURSOR_IDLE_MS (default 3000 ms, 0 disables), and show it again as
 * soon as the mouse moves or a button is pressed. Only hide while DST is the
 * active application; show immediately on focus loss, window destruction, and
 * quit so the desktop pointer is never left hidden.
 *
 * In plain borderless mode DST's own window is enough. In relay mode the
 * relay hides its overlays when another app, Space, Mission Control, or a
 * system consent dialog is in front, and reports that gate over the input
 * FIFO (kind 4 = overlays shown, kind 5 = overlays hidden). While the gate is
 * hidden the cursor stays visible.
 *
 * Cursor visibility must be changed from DST's process: macOS only honours
 * CGDisplayHideCursor from the foreground application. CGDisplayHideCursor and
 * CGDisplayShowCursor also share one process-global hide count, so both modes
 * use a single hidden flag and hide/show stay paired. */
#define IDLE_CURSOR_DEFAULT_MS 3000L

static int idle_cursor_hidden;
static int idle_cursor_active_prev = -1;
static long idle_cursor_focus_ms;
static long idle_cursor_last_tick_ms;
static int idle_cursor_timeout_loaded;
static long idle_cursor_timeout_cached;
static int relay_overlays_shown;
static int relay_overlays_known;

static long idle_cursor_timeout_ms(void) {
    if (!idle_cursor_timeout_loaded) {
        idle_cursor_timeout_loaded = 1;
        idle_cursor_timeout_cached = IDLE_CURSOR_DEFAULT_MS;
        const char *v = getenv("DST_CURSOR_IDLE_MS");
        if (v && *v) {
            char *end = NULL;
            long ms = strtol(v, &end, 10);
            if (end != v && *end == '\0' && ms >= 0) idle_cursor_timeout_cached = ms;
        }
        logmsg("cursor idle: timeout=%ldms\n", idle_cursor_timeout_cached);
    }
    return idle_cursor_timeout_cached;
}

static int idle_cursor_window_active(void) {
    id app = nsapp_shared();
    if (!app) return 0;
    signed char (*isActiveFn)(id, SEL) = (signed char (*)(id, SEL))objc_msgSend;
    return isActiveFn(app, sel_registerName("isActive")) != 0;
}

static double idle_cursor_seconds_since_activity(void) {
    static const CGEventType types[] = {
        kCGEventMouseMoved,
        kCGEventLeftMouseDragged,
        kCGEventRightMouseDragged,
        kCGEventOtherMouseDragged,
        kCGEventLeftMouseDown,
        kCGEventLeftMouseUp,
        kCGEventRightMouseDown,
        kCGEventRightMouseUp,
        kCGEventOtherMouseDown,
        kCGEventOtherMouseUp,
        kCGEventScrollWheel,
    };
    CFTimeInterval best = 1.0e9;
    for (size_t i = 0; i < sizeof(types) / sizeof(types[0]); ++i) {
        CFTimeInterval s = CGEventSourceSecondsSinceLastEventType(
            kCGEventSourceStateCombinedSessionState, types[i]);
        if (s >= 0 && s < best) best = s;
    }
    return best;
}

static void idle_cursor_show(const char *why) {
    if (!idle_cursor_hidden) return;
    int before = cursor_is_visible();
    CGError err = CGDisplayShowCursor(CGMainDisplayID());
    if (err == kCGErrorSuccess) idle_cursor_hidden = 0;
    logmsg("cursor idle: show (%s) err=%d hidden=%d visible=%d->%d\n",
           why, (int)err, idle_cursor_hidden, before, cursor_is_visible());
}

static void idle_cursor_release(const char *why) {
    if (!idle_cursor_hidden) return;
    idle_cursor_show(why);
}

static void idle_cursor_hide(void) {
    if (idle_cursor_hidden) return;
    if (!cursor_is_visible()) return; /* already hidden by someone else */
    int before = cursor_is_visible();
    CGError err = CGDisplayHideCursor(CGMainDisplayID());
    if (err == kCGErrorSuccess) idle_cursor_hidden = 1;
    logmsg("cursor idle: hide err=%d hidden=%d visible=%d->%d\n",
           (int)err, idle_cursor_hidden, before, cursor_is_visible());
}

static void relay_set_overlays_shown(int shown) {
    if (relay_overlays_known && relay_overlays_shown == shown) return;
    relay_overlays_known = 1;
    relay_overlays_shown = shown;
    logmsg("cursor idle: relay overlays %s\n", shown ? "shown" : "hidden");
    /* Reset the active edge so the idle timer restarts from now. */
    idle_cursor_active_prev = 0;
    if (!shown && idle_cursor_hidden) idle_cursor_show("overlays hidden");
}

static void idle_cursor_tick(void) {
    if (!plain_borderless() && !span_relay_requested()) return;
    long timeout = idle_cursor_timeout_ms();
    if (timeout <= 0 || !borderless_window) {
        if (idle_cursor_hidden)
            idle_cursor_show(!borderless_window ? "no window" : "timeout disabled");
        idle_cursor_active_prev = 0;
        return;
    }
    long now = now_ms();
    if (now - idle_cursor_last_tick_ms < 16) return;
    idle_cursor_last_tick_ms = now;
    int active = idle_cursor_window_active();
    int allowed = active && (plain_borderless() || relay_overlays_shown);
    if (!allowed) {
        if (idle_cursor_hidden) idle_cursor_show(active ? "overlays hidden" : "focus lost");
        idle_cursor_active_prev = 0;
        return;
    }
    if (idle_cursor_active_prev != 1) {
        idle_cursor_active_prev = 1;
        idle_cursor_focus_ms = now;
        if (idle_cursor_hidden) idle_cursor_show("focus regained");
    }
    if (idle_cursor_hidden && cursor_is_visible()) {
        /* SDL/DST or the window server showed it behind our back. Balance our
         * own hide count before deciding whether to hide it again. */
        idle_cursor_show("externally shown");
    }
    double since_sec = idle_cursor_seconds_since_activity();
    long since_ms = since_sec > 1.0e7 ? 10000000000L : (long)(since_sec * 1000.0);
    long focused_ms = now - idle_cursor_focus_ms;
    long idle_ms = since_ms < focused_ms ? since_ms : focused_ms;
    if (idle_ms < timeout) {
        if (idle_cursor_hidden) idle_cursor_show("mouse activity");
        return;
    }
    if (!idle_cursor_hidden) idle_cursor_hide();
}

static void process_span_input(const SpanInputMsg *msg) {
    if (msg->kind == 4) {
        relay_set_overlays_shown(1);
        return;
    }
    if (msg->kind == 5) {
        relay_set_overlays_shown(0);
        return;
    }
    id app = nsapp_shared();
    id window = current_dst_window();
    if (!app || !window || input_window_h <= 0) {
        if (!input_logged_nil_window) {
            logmsg("input: no NSApp/NSWindow (app=%p win=%p h=%d)\n", app, window, input_window_h);
            input_logged_nil_window = 1;
        }
        return;
    }
    if (msg->kind == 0) {
        post_mouse_event(app, window, 5, msg->x, msg->y, 0, 0, 0.0f); /* mouseMoved */
        if (!input_logged_move) {
            logmsg("input: first move at=%.1f,%.1f\n", msg->x, msg->y);
            input_logged_move = 1;
        }
        return;
    }
    if (msg->kind == 3) {
        long type = 6; /* leftMouseDragged */
        if (msg->button == 1) type = 7;      /* rightMouseDragged */
        else if (msg->button == 2) type = 27; /* otherMouseDragged */
        post_mouse_event(app, window, type, msg->x, msg->y, 0, 0, 1.0f);
        return;
    }
    /* Button down/up: send a motion first so SDL's mouse->x/y is at the click
     * position before SDL_SendMouseButtonClicks runs. */
    post_mouse_event(app, window, 5, msg->x, msg->y, 0, 0, 0.0f);
    long type;
    unsigned long flags = 0;
    if (msg->button == 1) {
        /* NSEvent factory events report buttonNumber 0 for rightMouseDown, so
         * use leftMouseDown/Up with Control; SDL's Ctrl-click emulation (hint
         * SDL_MAC_CTRL_CLICK_EMULATE_RIGHT_CLICK=1) maps it to SDL_BUTTON_RIGHT. */
        flags = (1UL << 18); /* NSEventModifierFlagControl */
        type = (msg->kind == 1) ? 1 : 2;
    } else if (msg->button == 0) {
        type = (msg->kind == 1) ? 1 : 2;
    } else {
        return; /* other button: factory NSEvent would report buttonNumber 0 */
    }
    long clicks = (long)(msg->clicks ? msg->clicks : 1);
    post_mouse_event(app, window, type, msg->x, msg->y, flags, clicks,
                     (msg->kind == 1) ? 1.0f : 0.0f);
    logmsg("input: button=%u %s x=%.1f y=%.1f clicks=%ld\n", msg->button,
           (msg->kind == 1 ? "down" : "up"), msg->x, msg->y, clicks);
}

static void drain_input_fifo(void) {
    if (!pthread_main_np()) return;
    if (input_fifo_fd == -2) {
        const char *path = getenv("DST_SPAN_INPUT_FIFO");
        if (!path || !*path) { input_fifo_fd = -1; return; }
        input_fifo_fd = open(path, O_RDONLY | O_NONBLOCK);
        if (input_fifo_fd < 0) {
            if (!input_fifo_logged_fail) {
                logmsg("input: open %s failed errno=%d\n", path, errno);
                input_fifo_logged_fail = 1;
            }
            input_fifo_fd = -2;
            return;
        }
        logmsg("input: fifo opened path=%s fd=%d\n", path, input_fifo_fd);
    }
    if (input_fifo_fd < 0) return;
    void *pool = objc_autoreleasePoolPush();
    for (;;) {
        ssize_t n = read(input_fifo_fd, input_buf + input_buf_len, sizeof(input_buf) - input_buf_len);
        if (n > 0) input_buf_len += (size_t)n;
        if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
            logmsg("input: read errno=%d\n", errno);
        }
        size_t off = 0;
        int have_pending = 0;
        SpanInputMsg pending;
        memset(&pending, 0, sizeof(pending));
        while (input_buf_len - off >= sizeof(SpanInputMsg)) {
            SpanInputMsg msg;
            memcpy(&msg, input_buf + off, sizeof(msg));
            off += sizeof(msg);
            if (msg.kind == 0 || msg.kind == 3) {
                pending = msg;
                have_pending = 1;
                continue;
            }
            have_pending = 0;
            process_span_input(&msg);
        }
        if (off > 0) {
            memmove(input_buf, input_buf + off, input_buf_len - off);
            input_buf_len -= off;
        }
        if (have_pending) process_span_input(&pending);
        if (n <= 0) break;
        if (input_buf_len >= sizeof(input_buf)) break;
    }
    objc_autoreleasePoolPop(pool);
}

static void my_pump_events(void) {
    ensure_fullscreen_presentation();
    idle_cursor_tick();
    drain_input_fifo();
    real_pump_events();
}

static int my_poll_event(void *event) {
    ensure_fullscreen_presentation();
    idle_cursor_tick();
    drain_input_fifo();
    return real_poll_event(event);
}

static void apply_borderless_full(void *win) {
    RelayDisplay rd = {0, 0, 0, 0, 0};
    if (!plain_borderless()) rd = relay_display();
    SDL_Rect_t r = {0, 0, 0, 0};
    if (rd.valid) {
        r.x = rd.x;
        r.y = rd.y;
        r.w = rd.w;
        r.h = rd.h;
    } else {
        int idx = real_get_window_display_index(win);
        int rc = real_get_display_bounds(idx, &r);
        logmsg("apply_borderless_full win=%p idx=%d rc=%d bounds=%d,%d %dx%d\n", win, idx, rc, r.x, r.y, r.w, r.h);
        if (idx < 0 || rc != 0 || r.w <= 0 || r.h <= 0) return;
        if (plain_borderless() && borderless_fullscreen &&
            (r.w != fullscreen_w || r.h != fullscreen_h)) {
            logmsg("borderless bounds %dx%d != requested %dx%d\n",
                   r.w, r.h, fullscreen_w, fullscreen_h);
        }
    }
    logmsg("apply_borderless_full win=%p bounds=%d,%d %dx%d\n", win, r.x, r.y, r.w, r.h);
    input_window_h = r.h;
    real_set_bordered(win, 0);
    real_set_resizable(win, 0);
    real_set_window_size(win, r.w, r.h);
    real_set_window_position(win, r.x, r.y);
    real_show_window(win);
    real_raise_window(win);
    /* Re-apply after ordering front: AppKit constrains new windows below the
     * menu bar on the virtual display, pushing a 1920-tall window down 30px. */
    real_set_window_size(win, r.w, r.h);
    real_set_window_position(win, r.x, r.y);
    if (!plain_borderless() || borderless_fullscreen) {
        apply_fullscreen_presentation();
        force_key_window("borderless");
    }
}

static int my_set_fullscreen(void *win, uint32_t flags) {
    logmsg("SDL_SetWindowFullscreen win=%p flags=0x%x\n", win, flags);
    if (plain_borderless()) {
        if (flags != 0) {
            borderless_fullscreen = 1;
            if (pending_mode_valid) {
                fullscreen_w = pending_mode_w;
                fullscreen_h = pending_mode_h;
                CGDirectDisplayID display = borderless_display_for_window(win);
                apply_game_display_mode(display, fullscreen_w, fullscreen_h);
            }
            apply_borderless_full(win);
        } else {
            borderless_fullscreen = 0;
            clear_fullscreen_presentation();
        }
        return 0;
    }
    if (flags == 0) return 0;
    apply_borderless_full(win);
    return 0;
}

static int my_set_display_mode(void *win, const void *mode) {
    logmsg("SDL_SetWindowDisplayMode win=%p mode=%p\n", win, mode);
    if (plain_borderless()) {
        if (!mode) {
            pending_mode_valid = 0;
            restore_desktop_mode();
            if (win) {
                real_set_bordered(win, 0);
                real_set_resizable(win, 0);
                real_set_window_position(win, borderless_windowed_x, borderless_windowed_y);
            }
        } else {
            const SDL_DisplayMode_t *m = (const SDL_DisplayMode_t *)mode;
            logmsg("borderless pending mode %dx%d @%d\n", m->w, m->h, m->refresh_rate);
            pending_mode_w = m->w;
            pending_mode_h = m->h;
            pending_mode_hz = m->refresh_rate;
            pending_mode_valid = (m->w > 0 && m->h > 0);
        }
    }
    return 0;
}

/* DST's options screen reads the current resolution from SDL. Real SDL still
 * thinks the window/display is at the desktop mode because we switch the
 * CGDisplay directly and bypass SDL_SetWindowDisplayMode; report the mode the
 * borderless window is actually rendering at. */
static void borderless_override_mode(void *mode) {
    SDL_DisplayMode_t *m = (SDL_DisplayMode_t *)mode;
    if (!plain_borderless() || !borderless_fullscreen || !m) return;
    if (fullscreen_w <= 0 || fullscreen_h <= 0) return;
    m->w = fullscreen_w;
    m->h = fullscreen_h;
    if (pending_mode_valid && pending_mode_hz > 0) {
        m->refresh_rate = pending_mode_hz;
    } else if (m->refresh_rate <= 0) {
        m->refresh_rate = 60;
    }
}

static int my_get_window_display_mode(void *win, void *mode) {
    int rc = real_get_window_display_mode(win, mode);
    if (!plain_borderless()) return rc;
    if (rc == 0) borderless_override_mode(mode);
    if (rc == 0 && mode) {
        SDL_DisplayMode_t *m = (SDL_DisplayMode_t *)mode;
        logmsg("SDL_GetWindowDisplayMode win=%p -> %dx%d@%d\n",
               win, m->w, m->h, m->refresh_rate);
    } else {
        logmsg("SDL_GetWindowDisplayMode win=%p rc=%d\n", win, rc);
    }
    return rc;
}

static int my_get_current_display_mode(int display_index, void *mode) {
    int rc = real_get_current_display_mode(display_index, mode);
    if (!plain_borderless()) return rc;
    if (rc == 0) borderless_override_mode(mode);
    if (rc == 0 && mode) {
        SDL_DisplayMode_t *m = (SDL_DisplayMode_t *)mode;
        logmsg("SDL_GetCurrentDisplayMode index=%d -> %dx%d@%d\n",
               display_index, m->w, m->h, m->refresh_rate);
    } else {
        logmsg("SDL_GetCurrentDisplayMode index=%d rc=%d\n", display_index, rc);
    }
    return rc;
}

static int my_get_desktop_display_mode(int display_index, void *mode) {
    int rc = real_get_desktop_display_mode(display_index, mode);
    if (!plain_borderless()) return rc;
    if (rc == 0) borderless_override_mode(mode);
    if (rc == 0 && mode) {
        SDL_DisplayMode_t *m = (SDL_DisplayMode_t *)mode;
        logmsg("SDL_GetDesktopDisplayMode index=%d -> %dx%d@%d\n",
               display_index, m->w, m->h, m->refresh_rate);
    } else {
        logmsg("SDL_GetDesktopDisplayMode index=%d rc=%d\n", display_index, rc);
    }
    return rc;
}

static int my_set_bordered(void *win, int bordered) {
    logmsg("SDL_SetWindowBordered win=%p bordered=%d\n", win, bordered);
    if (plain_borderless()) bordered = 0;
    return real_set_bordered(win, bordered);
}

static void my_set_resizable(void *win, int v) {
    logmsg("SDL_SetWindowResizable win=%p v=%d\n", win, v);
    if (plain_borderless()) v = 0;
    real_set_resizable(win, v);
}

static int my_set_window_position(void *win, int x, int y) {
    logmsg("SDL_SetWindowPosition win=%p %d,%d\n", win, x, y);
    if (plain_borderless() && borderless_fullscreen) return 0;
    return real_set_window_position(win, x, y);
}

static void my_set_window_size(void *win, int w, int h) {
    logmsg("SDL_SetWindowSize win=%p %dx%d\n", win, w, h);
    if (plain_borderless()) {
        if (borderless_fullscreen) {
            apply_borderless_full(win);
            return;
        }
        real_set_bordered(win, 0);
        real_set_resizable(win, 0);
        real_set_window_size(win, w, h);
        real_set_window_position(win, borderless_windowed_x, borderless_windowed_y);
        return;
    }
    real_set_window_size(win, w, h);
}

static void my_show_window(void *win) {
    logmsg("SDL_ShowWindow win=%p\n", win);
    real_show_window(win);
}

static int my_raise_window(void *win) {
    logmsg("SDL_RaiseWindow win=%p\n", win);
    return real_raise_window(win);
}

static uint32_t my_get_window_flags(void *win) {
    uint32_t f = real_get_window_flags(win);
    logmsg("SDL_GetWindowFlags win=%p -> 0x%x\n", win, f);
    return f;
}

static void *my_create_window(const char *title, int x, int y, int w, int h, uint32_t flags) {
    if (plain_borderless()) {
        int start_fullscreen = (flags & 0x1u) != 0;
        borderless_windowed_x = x;
        borderless_windowed_y = y;
        if (start_fullscreen) {
            borderless_fullscreen = 1;
            fullscreen_w = w;
            fullscreen_h = h;
            apply_game_display_mode(CGMainDisplayID(), w, h);
            x = 0;
            y = 0;
        } else {
            borderless_fullscreen = 0;
        }
        uint32_t bflags = (flags & ~(0x1001u | 0x20u)) | 0x10u;
        logmsg("SDL_CreateWindow borderless title=%s x=%d y=%d %dx%d flags=0x%x -> 0x%x fullscreen=%d\n",
               title ? title : "(null)", x, y, w, h, flags, bflags, start_fullscreen);
        void *win = real_create_window(title, x, y, w, h, bflags);
        logmsg("SDL_CreateWindow -> %p\n", win);
        if (win) {
            borderless_window = win;
            real_set_bordered(win, 0);
            real_set_resizable(win, 0);
            if (start_fullscreen) {
                apply_borderless_full(win);
            } else {
                real_set_window_size(win, w, h);
                real_set_window_position(win, borderless_windowed_x, borderless_windowed_y);
                real_show_window(win);
            }
        }
        return win;
    }
    RelayDisplay rd = relay_display();
    int cx = x, cy = y, cw = w, ch = h;
    if (rd.valid) {
        cx = rd.x;
        cy = rd.y;
        cw = rd.w;
        ch = rd.h;
    }
    logmsg("SDL_CreateWindow title=%s x=%d y=%d %dx%d flags=0x%x create=%d,%d %dx%d\n",
           title ? title : "(null)", x, y, w, h, flags, cx, cy, cw, ch);
    uint32_t stripped = flags & ~0x1001u;
    void *win = real_create_window(title, cx, cy, cw, ch, stripped);
    logmsg("SDL_CreateWindow -> %p\n", win);
    if (win) {
        borderless_window = win;
        apply_borderless_full(win);
    }
    return win;
}

static void my_destroy_window(void *win) {
    logmsg("SDL_DestroyWindow win=%p\n", win);
    if (win == borderless_window) {
        idle_cursor_release("window destroyed");
        if (plain_borderless()) {
            restore_desktop_mode();
            clear_fullscreen_presentation();
            borderless_fullscreen = 0;
        }
        borderless_window = NULL;
    }
    real_destroy_window(win);
}

static int my_set_window_grab(void *win, int grabbed) {
    logmsg("SDL_SetWindowGrab win=%p grabbed=%d\n", win, grabbed);
    if (grabbed && (!plain_borderless() || borderless_fullscreen))
        apply_fullscreen_presentation();
    return real_set_window_grab(win, grabbed);
}

static void install_relay_hooks(void **t) {
    real_set_fullscreen = (set_fullscreen_fn)t[495];
    real_set_display_mode = (set_display_mode_fn)t[467];
    real_get_window_display_mode = (get_window_display_mode_fn)t[468];
    real_get_desktop_display_mode = (get_display_mode_fn)t[463];
    real_get_current_display_mode = (get_display_mode_fn)t[464];
    real_set_bordered = (set_bordered_fn)t[488];
    real_set_resizable = (set_resizable_fn)t[556];
    real_set_window_position = (set_position_fn)t[480];
    real_set_window_size = (set_size_fn)t[482];
    real_show_window = (show_window_fn)t[489];
    real_raise_window = (raise_window_fn)t[491];
    real_get_window_flags = (get_flags_fn)t[474];
    real_get_display_bounds = (get_display_bounds_fn)t[460];
    real_get_window_display_index = (get_window_display_index_fn)t[466];
    real_create_window = (create_window_fn)t[470];
    real_destroy_window = (destroy_window_fn)t[505];
    real_set_window_grab = (set_grab_fn)t[499];
    real_pump_events = (pump_events_fn)t[75];
    real_poll_event = (poll_event_fn)t[81];
    t[75] = (void *)my_pump_events;
    t[81] = (void *)my_poll_event;
    t[495] = (void *)my_set_fullscreen;
    t[467] = (void *)my_set_display_mode;
    t[468] = (void *)my_get_window_display_mode;
    t[463] = (void *)my_get_desktop_display_mode;
    t[464] = (void *)my_get_current_display_mode;
    t[470] = (void *)my_create_window;
    t[488] = (void *)my_set_bordered;
    t[482] = (void *)my_set_window_size;
    t[480] = (void *)my_set_window_position;
    t[489] = (void *)my_show_window;
    t[491] = (void *)my_raise_window;
    t[505] = (void *)my_destroy_window;
    t[474] = (void *)my_get_window_flags;
    t[499] = (void *)my_set_window_grab;
    t[556] = (void *)my_set_resizable;
    logmsg("relay window/input hooks installed\n");
}

int32_t SDL_DYNAPI_entry(uint32_t apiver, void *table, uint32_t tablesize) {
    int32_t rc = init_backend(apiver, table, tablesize);
    if (rc != 0) return rc;
    void **t = (void **)table;
    if (tablesize < 175 * sizeof(void *)) {
        logmsg("SDL dynapi table too small: %u\n", tablesize);
        return -1;
    }
    real_init = (init_fn)t[13];
    real_init_sub = (init_fn)t[14];
    real_quit_sub = (quit_sub_fn)t[15];
    real_was_init = (was_init_fn)t[16];
    real_quit = (void (*)(void))t[17];
    real_num = (num_fn)t[154];
    real_name_for_index = (name_for_index_fn)t[155];
    real_open = (open_fn)t[156];
    real_name = (name_fn)t[157];
    real_device_guid = (device_guid_fn)t[158];
    real_get_guid = (get_guid_fn)t[159];
    real_guid_string = (guid_string_fn)t[160];
    real_attached = (attached_fn)t[162];
    real_instance_id = (instance_id_fn)t[163];
    real_num_axes = (num_axes_fn)t[164];
    real_num_hats = (num_hats_fn)t[166];
    real_num_buttons = (num_buttons_fn)t[167];
    real_update = (update_fn)t[168];
    real_get_axis = (get_axis_fn)t[170];
    real_get_hat = (get_hat_fn)t[171];
    real_get_button = (get_button_fn)t[173];
    real_close = (close_fn)t[174];
    real_from_instance = (from_instance_fn)t[546];
    real_get_vendor = (get_u16_fn)t[563];
    real_get_product = (get_u16_fn)t[564];
    real_get_product_version = (get_u16_fn)t[565];
    real_device_instance_id = (device_instance_id_fn)t[577];
    real_rumble = (rumble_fn)t[627];
    real_power = (power_fn)t[544];

    t[13] = (void *)my_init;
    t[14] = (void *)my_init_sub;
    t[15] = (void *)my_quit_sub;
    t[16] = (void *)my_was_init;
    t[17] = (void *)my_quit;
    t[154] = (void *)my_num_joysticks;
    t[155] = (void *)my_name_for_index;
    t[156] = (void *)my_open;
    t[158] = (void *)my_device_guid;
    t[174] = (void *)my_close;
    t[168] = (void *)my_update;
    t[170] = (void *)my_get_axis;
    t[173] = (void *)my_get_button;
    t[171] = (void *)my_get_hat;
    t[164] = (void *)my_num_axes;
    t[167] = (void *)my_num_buttons;
    t[166] = (void *)my_num_hats;
    t[162] = (void *)my_attached;
    t[163] = (void *)my_instance_id;
    t[157] = (void *)my_name;
    t[159] = (void *)my_get_guid;
    t[563] = (void *)my_get_vendor;
    t[564] = (void *)my_get_product;
    t[565] = (void *)my_get_product_version;
    t[627] = (void *)my_rumble;
    t[544] = (void *)my_power;
    t[546] = (void *)my_from_instance;
    t[577] = (void *)my_device_instance_id;
    if (relay_mode()) {
        if (tablesize >= 671 * sizeof(void *)) {
            install_relay_hooks(t);
        } else {
            logmsg("relay hooks: dynapi table too small %u\n", tablesize);
        }
    }
    install_vibration_hook();
    logmsg("shim loaded tablesize=%u\n", tablesize);
    return 0;
}
