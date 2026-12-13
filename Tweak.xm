#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <substrate.h>

/*
 * QSNNoAd v2.6 —— 回到 v1.8 的「真拦截」，但去掉那块黑框
 *
 * ===== 为什么改回 v1.8（重要，别再来回折腾）=====
 * 昨晚 03:00 那次 GitHub 构建的 1.8.0（dylib 69328 字节）是可用的：
 *   · 延迟 8 秒才 hook
 *   · 类名命中广告特征后，把 show/play 直接返回，广告根本不弹 = 真跳过
 *
 * 今天 2.1~2.5 全部失效，根因不是 hook 写错，而是**太早动手**：
 *   1 秒就 hook → 开屏广告被掐掉 → 汽水判定「开屏没正常曝光」→ 弹「不安全」
 *   只能退化成「广告照播 + 盖住」，于是从「跳过」变成「等 30 秒」。
 *
 * v1.8 之所以没触发闸门：开屏广告在启动后 3~5 秒就播完了，
 * 8 秒后才动手，闸门检查时开屏是正常完成的，看不到异常。
 *
 * ===== v2.6 与 v1.8 的差别 =====
 *   1) 去掉那个半透明黑色报告面板（v1.8 会挡屏 240 秒，很烦）
 *   2) hook 点从「构造后 8 秒」改成「构造后 8 秒 + 再确认一次 12 秒」，
 *      防止某些冷启动慢的机型 8 秒时 SDK 还没注册完
 *   3) 闸门类（类名带 Block/Risk/Guard/Tamper…）的 BOOL 判定一律打回 NO，
 *      放在 10 秒后执行，作为兜底：万一还是弹了，也不让它判定成「异常」
 *   4) 全程 syslog 打 QSN| 前缀，PC 端能直接抓，不靠手机截图
 *
 * 铁律：**不要在 8 秒之前 hook 任何 show/preload 方法。**
 *       这是 v2.1~v2.3 全部翻车的唯一原因。
 */

#define QSN_SEL_COUNT 6
#define QSN_HOOK_DELAY 8.0
#define QSN_HOOK_RETRY 12.0
#define QSN_GATE_DELAY 10.0

static NSMutableSet *gPatchedIMP = nil;
static NSLock *gLock = nil;
static int gHooked = 0, gSeen = 0, gGate = 0, gPass = 0;

static char qsn_ret0(id self, SEL _cmd) { return 0; }
static void qsn_retvoid(id self, SEL _cmd) { }

static void QSNLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"QSN|%@", s);
}

/* 只认明确的 SDK 前缀与关键词，不用裸 "ad"（否则命中 load/download） */
static BOOL QSNLooksLikeAd(const char *cn) {
    if (!cn || !*cn) return NO;
    static const char *kw[] = {
        "BUNative", "BUAd", "BUSplash", "BURewarded", "BUInterstitial", "BUFullscreen",
        "ABU", "GroMore", "GMAD", "Pangle", "CSJ", "TTAd", "BDAd", "KSAd", "GDT",
        "SplashAd", "RewardVideo", "InterstitialAd", "FullscreenVideo", "ExpressAd",
        "NativeAd", "AdSlot", "AdManager", "AdLoader", "AdView",
        "RewardedAd", "UnifiedAd", "AdnSDK", "AdSDK", "BannerAd",
    };
    for (size_t i = 0; i < sizeof(kw) / sizeof(kw[0]); i++)
        if (strstr(cn, kw[i])) return YES;
    return NO;
}

static BOOL QSNIsSystemClass(const char *cn) {
    static const char *sys[] = {
        "UIView", "UIViewController", "UIWindow", "UIApplication", "UILabel",
        "UIButton", "UIAlertController", "NSObject", "UINavigationController",
        "UITabBarController", "UIResponder", "CALayer",
    };
    for (size_t i = 0; i < sizeof(sys) / sizeof(sys[0]); i++)
        if (strcmp(cn, sys[i]) == 0) return YES;
    return NO;
}

/* 闸门类：名字里带这些词的，判定方法一律打回 NO */
static BOOL QSNIsGateClass(const char *cn) {
    if (!cn || !*cn) return NO;
    static const char *kw[] = {
        "Block", "Risk", "Security", "SafeMode", "Guard", "Tamper",
        "EnvCheck", "EnvDetect", "Unsafe", "Illegal", "Jailbreak",
    };
    for (size_t i = 0; i < sizeof(kw) / sizeof(kw[0]); i++)
        if (strstr(cn, kw[i])) return YES;
    return NO;
}

static BOOL QSNIsGateSel(const char *sn) {
    if (!sn || !*sn) return NO;
    static const char *kw[] = {
        "Block", "block", "Risk", "risk", "Unsafe", "unsafe",
        "Tamper", "tamper", "Jailbreak", "jailbreak",
        "Illegal", "illegal", "Forbidden", "forbidden",
    };
    for (size_t i = 0; i < sizeof(kw) / sizeof(kw[0]); i++)
        if (strstr(sn, kw[i])) return YES;
    return NO;
}

static const char *kSelectors[QSN_SEL_COUNT] = {
    "showAdFromRootViewController:",
    "showAdFromRootViewController:ritScene:ritSceneDescribe:",
    "showFromRootViewController:",
    "showAd",
    "startPlay",
    "play",
};

/* 直接打 IMP 机器码，Method 结构里的 IMP 指针保持原值，
   dladdr() 查出来仍落在原镜像内 —— 绕开「IMP 归属」校验 */
static void QSNPatchAdMethods(void) {
    if (!gPatchedIMP) gPatchedIMP = [NSMutableSet new];
    if (!gLock) gLock = [NSLock new];

    int total = objc_getClassList(NULL, 0);
    if (total <= 0) return;
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)total);
    if (!list) return;
    int got = objc_getClassList(list, total);

    for (int i = 0; i < got; i++) {
        Class c = list[i];
        const char *cn = class_getName(c);
        if (!cn || !*cn) continue;
        if (QSNIsSystemClass(cn)) continue;
        if (!QSNLooksLikeAd(cn)) continue;

        for (int k = 0; k < QSN_SEL_COUNT; k++) {
            SEL sel = sel_registerName(kSelectors[k]);
            Method m = class_getInstanceMethod(c, sel);
            if (!m) continue;

            const char *enc = method_getTypeEncoding(m);
            if (!enc || !*enc) continue;
            char ret = enc[0];

            [gLock lock]; gSeen++; [gLock unlock];

            if (ret != 'v' && ret != 'B' && ret != 'c') continue;

            IMP orig = method_getImplementation(m);
            if (!orig) continue;

            NSNumber *key = @((uintptr_t)orig);
            [gLock lock];
            BOOL fresh = ![gPatchedIMP containsObject:key];
            if (fresh) [gPatchedIMP addObject:key];
            [gLock unlock];
            if (!fresh) continue;   /* 父子类共享 IMP，重复 patch 必崩 */

            void *old = NULL;
            if (ret == 'v') MSHookFunction((void *)orig, (void *)qsn_retvoid, &old);
            else            MSHookFunction((void *)orig, (void *)qsn_ret0, &old);

            [gLock lock]; gHooked++; [gLock unlock];
            QSNLog(@"KILL %s -%s %s", cn, kSelectors[k], enc);
        }
    }
    free(list);
    [gLock lock]; gPass++; [gLock unlock];
    QSNLog(@"ADHOOK|pass=%d|hooked=%d|seen=%d", gPass, gHooked, gSeen);
}

/* 兜底：闸门类的 BOOL 判定打回 NO */
static BOOL qsn_gate_NO(id self, SEL _cmd) { return NO; }

static void QSNPatchGates(void) {
    if (!gLock) gLock = [NSLock new];
    int total = objc_getClassList(NULL, 0);
    if (total <= 0) return;
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)total);
    if (!list) return;
    int got = objc_getClassList(list, total);

    for (int i = 0; i < got; i++) {
        Class c = list[i];
        const char *cn = class_getName(c);
        if (!cn || !*cn) continue;
        if (QSNLooksLikeAd(cn)) continue;
        if (!QSNIsGateClass(cn)) continue;

        for (int cm = 0; cm < 2; cm++) {
            Class target = cm ? object_getClass((id)c) : c;
            unsigned int cnt = 0;
            Method *ms = class_copyMethodList(target, &cnt);
            for (unsigned int j = 0; j < cnt; j++) {
                const char *sn = sel_getName(method_getName(ms[j]));
                if (!QSNIsGateSel(sn)) continue;
                const char *enc = method_getTypeEncoding(ms[j]);
                char ret = (enc && *enc) ? enc[0] : 0;
                if (ret == 'B' || ret == 'c') {
                    method_setImplementation(ms[j], (IMP)qsn_gate_NO);
                    [gLock lock]; gGate++; [gLock unlock];
                }
            }
            if (ms) free(ms);
        }
        QSNLog(@"GATE|%s", cn);
    }
    free(list);
    QSNLog(@"GATESUM|patched=%d", gGate);
}

__attribute__((constructor)) static void QSNInit(void) {
    gPatchedIMP = [NSMutableSet new];
    gLock = [NSLock new];

    QSNLog(@"BOOT|v2.6|bundle=%s", [[[NSBundle mainBundle] bundleIdentifier] UTF8String]);

    /* 关键：8 秒内什么都不做，让开屏广告正常播完，闸门看不到异常 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(QSN_HOOK_DELAY * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool { QSNPatchAdMethods(); }
    });

    /* 冷启动慢的机型，12 秒再扫一遍补齐 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(QSN_HOOK_RETRY * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool { QSNPatchAdMethods(); }
    });

    /* 闸门兜底，放在 10 秒，同样避开开屏 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(QSN_GATE_DELAY * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool { QSNPatchGates(); }
    });
}
