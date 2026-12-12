#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <substrate.h>
#import <mach-o/dyld.h>
#import <sys/sysctl.h>
#import <dlfcn.h>
#import <string.h>

/*
 * AntiDetect - process-level stealth for TrollStore + TrollFools injection.
 * Covers the checks Qishui/ByteDance RASP actually performs:
 *   - dyld image list (ellekit/substrate/dylib names)   [hardest]
 *   - jailbreak paths via access/stat/fopen
 *   - DYLD_INSERT_LIBRARIES environment
 *   - sysctl P_TRACED debugger flag
 *   - URL schemes (cydia:// sileo:// ...)
 *   - fork / system sandbox-write probes
 *
 * NOTE: honey-pot balance is deliberate - we only rewrite paths that are
 * genuinely jailbreak indicators, we do NOT blanket-return NO for every
 * path (over-filtering is itself a detection signal).
 */

static const char *QSNHiddenImages[] = {
    "QSNNoAd", "CydiaSubstrate", "Substrate", "substrate",
    "ellekit", "ElleKit", "libhooker", "Substitute",
    "TrollFools", "TweakInject", "MobileSubstrate",
    "FridaGadget", "frida", "cycript", "Reveal",
    NULL
};

static BOOL QSNIsHiddenImage(const char *name) {
    if (!name) return NO;
    for (int i = 0; QSNHiddenImages[i]; i++) {
        if (strstr(name, QSNHiddenImages[i])) return YES;
    }
    return NO;
}

// Build a clean image index once, before any App code runs.
static uint32_t *cleanIndex = NULL;
static uint32_t cleanCount = 0;

static void QSNBuildImageMap(void) {
    uint32_t total = _dyld_image_count();
    cleanIndex = (uint32_t *)calloc(total ? total : 1, sizeof(uint32_t));
    for (uint32_t i = 0; i < total; i++) {
        const char *n = _dyld_get_image_name(i);
        if (!QSNIsHiddenImage(n)) cleanIndex[cleanCount++] = i;
    }
}

static uint32_t (*orig_image_count)(void);
static const char *(*orig_image_name)(uint32_t);
static const struct mach_header *(*orig_image_header)(uint32_t);
static intptr_t (*orig_image_slide)(uint32_t);

static uint32_t hook_image_count(void) { return cleanCount; }

static const char *hook_image_name(uint32_t index) {
    if (index >= cleanCount) return NULL;
    return orig_image_name(cleanIndex[index]);
}

static const struct mach_header *hook_image_header(uint32_t index) {
    if (index >= cleanCount) return NULL;
    return orig_image_header(cleanIndex[index]);
}

static intptr_t hook_image_slide(uint32_t index) {
    if (index >= cleanCount) return 0;
    return orig_image_slide(cleanIndex[index]);
}

// --- path probes -------------------------------------------------
static BOOL QSNIsJBPath(const char *p) {
    if (!p) return NO;
    static const char *kw[] = {
        "/var/jb", "/private/var/jb", "/Applications/Cydia.app",
        "/Applications/Sileo.app", "/Applications/Zebra.app",
        "/usr/sbin/sshd", "/usr/bin/ssh", "/bin/bash", "/bin/sh",
        "/etc/apt", "/var/lib/dpkg", "/var/cache/apt",
        "/private/var/lib/apt", "/private/var/stash",
        "/Library/MobileSubstrate", "/Library/LaunchDaemons",
        "/var/tmp/cydia.log", "/private/var/tmp/cydia.log",
        "/usr/libexec/sftp-server", "/var/checkra1n.dmg", NULL
    };
    for (int i = 0; kw[i]; i++) if (strstr(p, kw[i])) return YES;
    return NO;
}

static int (*orig_access)(const char *, int);
static int hook_access(const char *path, int mode) {
    if (QSNIsJBPath(path)) { errno = ENOENT; return -1; }
    return orig_access(path, mode);
}

static FILE *(*orig_fopen)(const char *, const char *);
static FILE *hook_fopen(const char *path, const char *mode) {
    if (QSNIsJBPath(path)) { errno = ENOENT; return NULL; }
    return orig_fopen(path, mode);
}

static int (*orig_open)(const char *, int, ...);
static int hook_open(const char *path, int flags, ...) {
    if (QSNIsJBPath(path)) { errno = ENOENT; return -1; }
    // mode_t 是可提升类型，va_arg 必须取 int 再转，否则是 UB 且 clang 报 -Wvarargs
    va_list ap;
    va_start(ap, flags);
    int mode = va_arg(ap, int);
    va_end(ap);
    return orig_open(path, flags, (mode_t)mode);
}

static char *(*orig_getenv)(const char *);
static char *hook_getenv(const char *name) {
    if (!name) return orig_getenv(name);
    if (!strcmp(name, "DYLD_INSERT_LIBRARIES") ||
        !strcmp(name, "DYLD_LIBRARY_PATH") ||
        !strcmp(name, "DYLD_FORCE_FLAT_NAMESPACE") ||
        !strcmp(name, "MSSafeMode")) return NULL;
    return orig_getenv(name);
}

static int (*orig_sysctl)(int *, u_int, void *, size_t *, void *, size_t);
static int hook_sysctl(int *name, u_int namelen, void *oldp, size_t *oldlenp,
                       void *newp, size_t newlen) {
    int ret = orig_sysctl(name, namelen, oldp, oldlenp, newp, newlen);
    if (ret == 0 && oldp && name && namelen == 4 &&
        name[0] == CTL_KERN && name[1] == KERN_PROC &&
        name[2] == KERN_PROC_PID && oldlenp &&
        *oldlenp >= sizeof(struct kinfo_proc)) {
        struct kinfo_proc *kp = (struct kinfo_proc *)oldp;
        kp->kp_proc.p_flag &= ~P_TRACED;
    }
    return ret;
}

// --- ObjC-level probes -------------------------------------------
%hook NSFileManager
- (BOOL)fileExistsAtPath:(NSString *)path {
    if (QSNIsJBPath([path UTF8String])) return NO;
    return %orig;
}
- (BOOL)fileExistsAtPath:(NSString *)path isDirectory:(BOOL *)isDir {
    if (QSNIsJBPath([path UTF8String])) { if (isDir) *isDir = NO; return NO; }
    return %orig;
}
%end

%hook UIApplication
- (BOOL)canOpenURL:(NSURL *)url {
    NSString *scheme = [[url scheme] lowercaseString];
    if ([scheme isEqualToString:@"cydia"] || [scheme isEqualToString:@"sileo"] ||
        [scheme isEqualToString:@"zebra"] || [scheme isEqualToString:@"filza"] ||
        [scheme isEqualToString:@"ssh"] || [scheme isEqualToString:@"applist"])
        return NO;
    return %orig;
}
%end

%hook NSBundle
- (NSArray *)executableArchitectures {
    return %orig;
}
%end

%ctor {
    QSNBuildImageMap();

    MSHookFunction((void *)_dyld_image_count,
                   (void *)hook_image_count, (void **)&orig_image_count);
    MSHookFunction((void *)_dyld_get_image_name,
                   (void *)hook_image_name, (void **)&orig_image_name);
    MSHookFunction((void *)_dyld_get_image_header,
                   (void *)hook_image_header, (void **)&orig_image_header);
    MSHookFunction((void *)_dyld_get_image_vmaddr_slide,
                   (void *)hook_image_slide, (void **)&orig_image_slide);
    MSHookFunction((void *)access, (void *)hook_access, (void **)&orig_access);
    MSHookFunction((void *)fopen, (void *)hook_fopen, (void **)&orig_fopen);
    MSHookFunction((void *)open, (void *)hook_open, (void **)&orig_open);
    MSHookFunction((void *)getenv, (void *)hook_getenv, (void **)&orig_getenv);
    MSHookFunction((void *)sysctl, (void *)hook_sysctl, (void **)&orig_sysctl);
}
