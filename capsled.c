// capsled: drive the Caps Lock LED on macOS keyboards via IOKit HID.
//
//   capsled set 0|1     one-shot on/off
//   capsled restore     match the LED to the real Caps Lock state
//   capsled bench       measure how fast the LED can be toggled (for PWM feasibility)
//   capsled pulse SECS  breathing pulse via software PWM
//   capsled blink SECS  hard on/off blink
//   capsled daemon DIR  animate while DIR holds at least one live session marker
//
// Build: clang -O2 -o capsled capsled.c -framework IOKit -framework CoreFoundation
#include <IOKit/hid/IOHIDManager.h>
#include <IOKit/hid/IOHIDLib.h>
#include <IOKit/hidsystem/IOHIDLib.h>
#include <IOKit/hidsystem/IOHIDParameter.h>
#include <dirent.h>
#include <math.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

#define MAX_LEDS 16
static IOHIDDeviceRef g_dev[MAX_LEDS];
static IOHIDElementRef g_elem[MAX_LEDS];
static int g_n = 0;

// Collect every Caps Lock LED element across all attached keyboards.
static void led_open(void) {
    IOHIDManagerRef mgr = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
    IOHIDManagerSetDeviceMatching(mgr, NULL);
    IOHIDManagerOpen(mgr, kIOHIDOptionsTypeNone);

    CFSetRef set = IOHIDManagerCopyDevices(mgr);
    if (!set) return;
    CFIndex n = CFSetGetCount(set);
    IOHIDDeviceRef *devs = calloc(n, sizeof(IOHIDDeviceRef));
    CFSetGetValues(set, (const void **)devs);

    for (CFIndex i = 0; i < n && g_n < MAX_LEDS; i++) {
        CFArrayRef elems = IOHIDDeviceCopyMatchingElements(devs[i], NULL, kIOHIDOptionsTypeNone);
        if (!elems) continue;
        for (CFIndex j = 0; j < CFArrayGetCount(elems) && g_n < MAX_LEDS; j++) {
            IOHIDElementRef e = (IOHIDElementRef)CFArrayGetValueAtIndex(elems, j);
            if (IOHIDElementGetUsagePage(e) == kHIDPage_LEDs &&
                IOHIDElementGetUsage(e) == kHIDUsage_LED_CapsLock) {
                g_dev[g_n] = devs[i];
                g_elem[g_n] = (IOHIDElementRef)CFRetain(e);
                g_n++;
            }
        }
        CFRelease(elems);
    }
    free(devs);
    CFRelease(set);
}

static void led_set(int on) {
    for (int i = 0; i < g_n; i++) {
        IOHIDValueRef v = IOHIDValueCreateWithIntegerValue(kCFAllocatorDefault, g_elem[i], 0, on);
        IOHIDDeviceSetValue(g_dev[i], g_elem[i], v);
        CFRelease(v);
    }
}

// True Caps Lock state, so we can hand the LED back correctly when we stop.
static int caps_state(void) {
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault,
                                                  IOServiceMatching(kIOHIDSystemClass));
    if (!svc) return 0;
    io_connect_t conn = 0;
    int state = 0;
    if (IOServiceOpen(svc, mach_task_self(), kIOHIDParamConnectType, &conn) == KERN_SUCCESS) {
        bool on = false;
        IOHIDGetModifierLockState(conn, kIOHIDCapsLockState, &on);
        state = on ? 1 : 0;
        IOServiceClose(conn);
    }
    IOObjectRelease(svc);
    return state;
}

static double now_s(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return tv.tv_sec + tv.tv_usec / 1e6;
}

static volatile sig_atomic_t g_stop = 0;
static void on_signal(int s) { (void)s; g_stop = 1; }

// A write to the LED blocks for ~4 ms: that is the transaction cost to the
// keyboard controller and no API on this machine beats it. So instead of PWM
// (two writes per period, halving the modulation rate) the LED is driven as a
// 1-bit delta-sigma stream: one slot per write, at most one write per slot,
// quantisation error carried into the next slot. That doubles the modulation
// rate to ~250 Hz and pushes the flicker well above where PWM could reach.
static double g_slot_s = 0.0042;
static double g_sd_err = 0.0;
static int g_led_state = -1;

static void calibrate_slot(void) {
    double t = now_s();
    for (int i = 0; i < 20; i++) led_set(i & 1);
    double cost = (now_s() - t) / 20;
    g_slot_s = cost * 1.02 + 0.0001;  // a hair of headroom so we never run late
    g_led_state = 0;
}

// Steady states write only on a transition: a redundant write costs the same
// 4 ms as a real one, and there is no reason to spend it every frame.
static void led_set_cached(int on) {
    if (on != g_led_state) { led_set(on); g_led_state = on; }
}

// Emit one slot for the requested brightness and hold the slot's worth of time.
static void sd_slot(double b) {
    if (b < 0) b = 0;
    if (b > 1) b = 1;
    double want = b + g_sd_err;
    int on = want >= 0.5;
    g_sd_err = want - (on ? 1.0 : 0.0);
    if (g_sd_err > 0.9) g_sd_err = 0.9;
    if (g_sd_err < -0.9) g_sd_err = -0.9;

    double t = now_s();
    if (on != g_led_state) { led_set(on); g_led_state = on; }
    double rem = g_slot_s - (now_s() - t);
    if (rem > 0) usleep((useconds_t)(rem * 1e6));
}

static double g_min = 0.35;   // brightness at the trough
static double g_max = 0.75;   // brightness at the peak
static double g_gamma = 2.2;  // perceptual correction for the duty ramp
static double g_period = 1.5; // seconds per breath
static double g_on_s = 0.15;  // blink style: seconds lit
static double g_off_s = 0.85; // blink style: seconds dark
static bool g_pulse = true;   // pulse vs hard blink for the working state

static void apply_setting(const char *k, const char *v) {
    if (!strcmp(k, "CAPSBLINK_MIN")) g_min = atof(v);
    else if (!strcmp(k, "CAPSBLINK_MAX")) g_max = atof(v);
    else if (!strcmp(k, "CAPSBLINK_GAMMA")) g_gamma = atof(v);
    else if (!strcmp(k, "CAPSBLINK_PERIOD")) g_period = atof(v);
    else if (!strcmp(k, "CAPSBLINK_ON")) g_on_s = atof(v);
    else if (!strcmp(k, "CAPSBLINK_OFF")) g_off_s = atof(v);
    else if (!strcmp(k, "CAPSBLINK_STYLE")) g_pulse = !strcmp(v, "pulse");
}

static const char *k_keys[] = {
    "CAPSBLINK_MIN", "CAPSBLINK_MAX", "CAPSBLINK_GAMMA", "CAPSBLINK_PERIOD",
    "CAPSBLINK_ON", "CAPSBLINK_OFF", "CAPSBLINK_STYLE", NULL
};

static void load_env(void) {
    for (int i = 0; k_keys[i]; i++) {
        const char *v = getenv(k_keys[i]);
        if (v && *v) apply_setting(k_keys[i], v);
    }
}

// Re-read the config file so the UI can move a slider and have the LED follow
// without restarting anything. Returns 1 when the file changed since last call.
static int load_config_file(const char *path) {
    static time_t last = 0;
    struct stat st;
    if (stat(path, &st) != 0) return 0;
    if (st.st_mtime == last) return 0;
    last = st.st_mtime;

    FILE *f = fopen(path, "r");
    if (!f) return 0;
    char line[512];
    while (fgets(line, sizeof line, f)) {
        char *p = line;
        while (*p == ' ' || *p == '\t') p++;
        if (*p == '#' || *p == '\n' || !*p) continue;
        char *eq = strchr(p, '=');
        if (!eq) continue;
        *eq = 0;
        char *key = p, *val = eq + 1;
        char *nl = strpbrk(val, "\r\n");
        if (nl) *nl = 0;
        apply_setting(key, val);
    }
    fclose(f);
    return 1;
}

// Solve a CSS cubic-bezier(x1,y1,x2,y2) for y at a given x, Newton-Raphson.
static double bez_axis(double t, double a1, double a2) {
    double u = 1 - t;
    return 3 * u * u * t * a1 + 3 * u * t * t * a2 + t * t * t;
}
static double css_ease(double x, double x1, double y1, double x2, double y2) {
    double t = x;
    for (int i = 0; i < 8; i++) {
        double err = bez_axis(t, x1, x2) - x;
        double d = 3 * (1 - t) * (1 - t) * x1 + 6 * (1 - t) * t * (x2 - x1) + 3 * t * t * (1 - x2);
        if (fabs(d) < 1e-6) break;
        t -= err / d;
        if (t < 0) t = 0;
        if (t > 1) t = 1;
    }
    return bez_axis(t, y1, y2);
}

// Claude Code's PulsingDot: `animation: 1.5s ease-in-out infinite pulse-dot`,
// keyframes 0%/100% scale .75 -> 50% scale 1. Each half is a linear ramp with
// ease-in-out applied across it, so easing the triangle wave reproduces it
// exactly. The dot animates size; an LED only has brightness, so the .75 floor
// becomes CAPSBLINK_MIN (0 by default: a 75% floor is invisible on hardware).
static double brightness_at(double t, double period_s) {
    if (period_s <= 0) period_s = 1.5;
    double phase = fmod(t, period_s) / period_s;
    double ramp = phase < 0.5 ? phase * 2 : (1 - phase) * 2;
    double e = css_ease(ramp, 0.42, 0.0, 0.58, 1.0);
    return g_min + (g_max - g_min) * pow(e, g_gamma);
}

static void pulse(double seconds, double period_s) {
    calibrate_slot();
    double t0 = now_s();
    while (!g_stop) {
        double t = now_s() - t0;
        if (seconds > 0 && t >= seconds) break;
        sd_slot(brightness_at(t, period_s));
    }
}

static void blink(double seconds, double on_s, double off_s) {
    double t0 = now_s();
    while (!g_stop) {
        if (seconds > 0 && now_s() - t0 >= seconds) break;
        led_set(1);
        usleep((useconds_t)(on_s * 1e6));
        led_set(0);
        usleep((useconds_t)(off_s * 1e6));
    }
}

// What the LED is being asked to show. Ordered by priority: with several
// sessions open the most actionable one wins, so a session waiting on you is
// never masked by another that is still churning.
enum { ST_IDLE = 0, ST_WORK = 1, ST_ASK = 2 };

static int state_from_name(const char *s) {
    if (!strcmp(s, "work")) return ST_WORK;
    if (!strcmp(s, "ask")) return ST_ASK;
    return ST_IDLE;  // anything else, including a session that has finished
}

// Prune markers whose owner died, and return the highest-priority state still
// claimed by a live session. Each marker holds "<owner pid> <state>".
static int scan_markers(const char *dir) {
    DIR *d = opendir(dir);
    if (!d) return ST_IDLE;
    struct dirent *e;
    int best = ST_IDLE;
    char path[1024], name[32];
    while ((e = readdir(d))) {
        if (e->d_name[0] == '.') continue;
        snprintf(path, sizeof path, "%s/%s", dir, e->d_name);
        FILE *f = fopen(path, "r");
        if (!f) continue;
        int pid = 0;
        name[0] = 0;
        int got = fscanf(f, "%d %31s", &pid, name);
        if (got >= 1 && pid > 0 && kill(pid, 0) == 0) {
            // A marker written before states existed still means "working".
            int st = got == 2 ? state_from_name(name) : ST_WORK;
            if (st > best) best = st;
        } else {
            unlink(path);  // owner is gone: prune the stale marker
        }
        fclose(f);
    }
    closedir(d);
    return best;
}

int main(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: %s set|restore|bench|pulse|blink|daemon [args]\n", argv[0]); return 2; }
    signal(SIGTERM, on_signal);
    signal(SIGINT, on_signal);

    const char *cmd = argv[1];
    led_open();
    if (g_n == 0) { fprintf(stderr, "no Caps Lock LED element found\n"); return 1; }

    if (!strcmp(cmd, "set")) {
        led_set(argc > 2 ? atoi(argv[2]) : 0);
        return 0;
    }
    if (!strcmp(cmd, "restore")) {
        led_set(caps_state());
        return 0;
    }
    if (!strcmp(cmd, "bench")) {
        int iters = 400;
        double t0 = now_s();
        for (int i = 0; i < iters; i++) led_set(i & 1);
        double dt = now_s() - t0;
        printf("%d toggles in %.3fs -> %.3f ms/toggle, max ~%.0f Hz\n",
               iters, dt, dt / iters * 1000, iters / dt);
        led_set(caps_state());
        return 0;
    }

    load_env();
    double period = g_period, on_s = g_on_s, off_s = g_off_s;

    if (!strcmp(cmd, "curve")) {  // dump one period, for checking the easing
        for (int i = 0; i <= 20; i++) {
            double t = period * i / 20.0;
            printf("t=%.3fs  b=%.3f\n", t, brightness_at(t, period));
        }
        return 0;
    }
    if (!strcmp(cmd, "pulse")) {
        pulse(argc > 2 ? atof(argv[2]) : 0, period);
        led_set(caps_state());
        return 0;
    }
    if (!strcmp(cmd, "blink")) {
        blink(argc > 2 ? atof(argv[2]) : 0, on_s, off_s);
        led_set(caps_state());
        return 0;
    }
    if (!strcmp(cmd, "config")) {  // effective settings after env + config file
        if (argc > 2) load_config_file(argv[2]);
        printf("style=%s period=%.3f min=%.3f max=%.3f gamma=%.2f on=%.3f off=%.3f\n",
               g_pulse ? "pulse" : "blink", g_period, g_min, g_max, g_gamma, g_on_s, g_off_s);
        return 0;
    }
    if (!strcmp(cmd, "scan")) {  // report the winning state without touching the LED
        if (argc < 3) { fprintf(stderr, "scan needs a marker directory\n"); return 2; }
        int st = scan_markers(argv[2]);
        printf("%s\n", st == ST_ASK ? "ask" : st == ST_WORK ? "work" : "idle");
        return 0;
    }
    if (!strcmp(cmd, "daemon")) {
        if (argc < 3) { fprintf(stderr, "daemon needs a marker directory\n"); return 2; }
        const char *dir = argv[2];
        // The config lives beside the marker directory; re-read it on every
        // scan so a slider in the UI moves the live LED with no restart.
        char cfg[1024];
        snprintf(cfg, sizeof cfg, "%s", dir);
        char *slash = strrchr(cfg, '/');
        if (slash) *slash = 0;
        strncat(cfg, "/config", sizeof cfg - strlen(cfg) - 1);
        calibrate_slot();
        double t0 = now_s();
        int state = ST_IDLE;
        double next_scan = 0;

        // Rescan often enough that the LED reacts to a state change promptly,
        // but render in slices so no scan interval is ever waited out blind.
        while (!g_stop) {
            double t = now_s();
            if (t >= next_scan) {
                load_config_file(cfg);
                state = scan_markers(dir);
                next_scan = t + 0.2;
                if (state == ST_IDLE) break;  // nothing to show; let the daemon go
            }
            if (state == ST_ASK) {
                led_set_cached(1);  // a session is waiting on you: hold it steady
                usleep(40000);
            } else if (g_pulse) {
                sd_slot(brightness_at(t - t0, g_period));  // the PulsingDot breath
            } else {
                led_set_cached(fmod(t - t0, g_on_s + g_off_s) < g_on_s);
                usleep(15000);
            }
        }
        led_set(caps_state());
        return 0;
    }

    fprintf(stderr, "unknown command: %s\n", cmd);
    return 2;
}
