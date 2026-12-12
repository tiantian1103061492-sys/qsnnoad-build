#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

/*
 * AntiDetect v1.1 - 温和版
 *
 * 为什么砍到这么少：v1.0 里 hook 了 _dyld_image_count/_dyld_get_image_name/
 * _dyld_get_image_header/_dyld_get_image_vmaddr_slide/access/fopen/open/sysctl
 * 共 8 个底层符号。这些在注入瞬间就会崩：
 *   1) MSHookFunction 安装过程中 orig_image_name 等指针还没赋值，dyld 内部
 *      一次回调就是 NULL 调用 -> SIGSEGV；
 *   2) cleanIndex 只是加载时的快照，之后任何 dlopen 新镜像 index 越界，
 *      hook_image_header 返回 NULL，dyld 遍历直接崩；
 *   3) hook_sysctl 对任意 sysctl 返回值强转 kinfo_proc 写 p_flag，
 *      oldlenp 与缓冲不匹配时写越界。
 * 所以这一版只保留 ObjC 层、只读、有判空的探针。稳定性优先。
 */

static const char *QSNJBKeywords[] = {
    "/var/jb", "/private/var/jb",
    "/Applications/Cydia.app", "/Applications/Sileo.app", "/Applications/Zebra.app",
    "/usr/sbin/sshd", "/usr/bin/ssh",
    "/etc/apt", "/var/lib/dpkg",
    "/Library/MobileSubstrate", "/var/tmp/cydia.log",
    NULL
};

static BOOL QSNIsJBPath(const char *p) {
    if (!p || !*p) return NO;
    for (int i = 0; QSNJBKeywords[i]; i++)
        if (strstr(p, QSNJBKeywords[i])) return YES;
    return NO;
}

static BOOL QSNIsJBString(NSString *s) {
    if (!s || ![s isKindOfClass:[NSString class]] || s.length == 0) return NO;
    const char *p = [s UTF8String];
    return QSNIsJBPath(p);
}

%hook NSFileManager

- (BOOL)fileExistsAtPath:(NSString *)path {
    if (QSNIsJBString(path)) return NO;
    return %orig;
}

- (BOOL)fileExistsAtPath:(NSString *)path isDirectory:(BOOL *)isDir {
    if (QSNIsJBString(path)) {
        if (isDir) *isDir = NO;
        return NO;
    }
    return %orig;
}

%end

%hook UIApplication

- (BOOL)canOpenURL:(NSURL *)url {
    if (!url) return %orig;
    NSString *scheme = [[url scheme] lowercaseString];
    if (!scheme) return %orig;
    if ([scheme isEqualToString:@"cydia"] || [scheme isEqualToString:@"sileo"] ||
        [scheme isEqualToString:@"zebra"] || [scheme isEqualToString:@"filza"] ||
        [scheme isEqualToString:@"applist"] || [scheme isEqualToString:@"sileo"])
        return NO;
    return %orig;
}

%end

%hook NSProcessInfo

- (NSDictionary *)environment {
    NSDictionary *env = %orig;
    if (!env || ![env isKindOfClass:[NSDictionary class]]) return env;
    if (env[@"DYLD_INSERT_LIBRARIES"] || env[@"DYLD_LIBRARY_PATH"] ||
        env[@"DYLD_FORCE_FLAT_NAMESPACE"] || env[@"MSSafeMode"]) {
        NSMutableDictionary *m = [env mutableCopy];
        [m removeObjectForKey:@"DYLD_INSERT_LIBRARIES"];
        [m removeObjectForKey:@"DYLD_LIBRARY_PATH"];
        [m removeObjectForKey:@"DYLD_FORCE_FLAT_NAMESPACE"];
        [m removeObjectForKey:@"MSSafeMode"];
        return m;
    }
    return env;
}

%end
