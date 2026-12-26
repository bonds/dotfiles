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
 */
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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
    void *real;
    void *devref; /* retained IOHIDDeviceRef for DST's static SDL */
    JoystickGUID guid;
    char guid_str[33];
    char name[128];
    int num_axes;
    int num_buttons;
    int num_hats;
} Proxy;
static Proxy proxies[MAX_PROXIES];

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
    for (int i = 0; i < n; ++i) {
        JoystickGUID g = real_device_guid(i);
        char s[33];
        real_guid_string(g, s, (int)sizeof(s));
        if (strcmp(s, p->guid_str) != 0) continue;
        int32_t id = real_device_instance_id(i);
        if (id != -1 && instance_in_use(id, p)) continue;
        void *h = real_open(i);
        if (!h) continue;
        p->real = h;
        p->devref = retain_devref(h);
        p->num_axes = real_num_axes(h);
        p->num_buttons = real_num_buttons(h);
        p->num_hats = real_num_hats(h);
        logmsg("reconnected %s (%s) at index %d\n", p->name, p->guid_str, i);
        return;
    }
}

static void *my_open(int index) {
    if (!joystick_initialized && !pthread_main_np()) ensure_joystick_init();
    void *h = real_open(index);
    if (!h) return NULL;
    Proxy *p = NULL;
    for (int i = 0; i < MAX_PROXIES; ++i) {
        if (!proxies[i].in_use) { p = &proxies[i]; break; }
    }
    if (!p) { real_close(h); return NULL; }
    memset(p, 0, sizeof(*p));
    p->in_use = 1;
    p->real = h;
    p->devref = retain_devref(h);
    p->guid = real_device_guid(index);
    real_guid_string(p->guid, p->guid_str, (int)sizeof(p->guid_str));
    const char *name = real_name_for_index(index);
    if (name) snprintf(p->name, sizeof(p->name), "%s", name);
    p->num_axes = real_num_axes(h);
    p->num_buttons = real_num_buttons(h);
    p->num_hats = real_num_hats(h);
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
    void *r = real_of(h);
    return r ? real_get_axis(r, axis) : 0;
}
static uint8_t my_get_button(void *h, int button) {
    void *r = real_of(h);
    return r ? real_get_button(r, button) : 0;
}
static uint8_t my_get_hat(void *h, int hat) {
    void *r = real_of(h);
    return r ? real_get_hat(r, hat) : 0;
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
    int r = p ? (p->real ? real_attached(p->real) : 0) : real_attached(h);
    if (r != last) {
        logmsg("attached=%d (proxy=%p real=%p)\n", r, (void *)p, p ? p->real : NULL);
        last = r;
    }
    return r;
}
static int32_t my_instance_id(void *h) {
    void *r = real_of(h);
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
    return r ? real_rumble(r, lo, hi, ms) : -1;
}
static int my_power(void *h) {
    void *r = real_of(h);
    return r ? real_power(r) : 0;
}
static void *my_from_instance(int32_t id) {
    for (int i = 0; i < MAX_PROXIES; ++i) {
        if (proxies[i].in_use && proxies[i].real && real_instance_id(proxies[i].real) == id) return &proxies[i];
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

static void my_quit(void) {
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
    return real_num();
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
    t[156] = (void *)my_open;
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
    logmsg("shim loaded tablesize=%u\n", tablesize);
    return 0;
}
