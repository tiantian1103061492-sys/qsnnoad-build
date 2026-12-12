#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <substrate.h>

/*
 * QSNNoAd v1.8 —— 扫描 + 精确 hook 一体版
 *
 * 建立在前两版已验证的事实上：
 *   v1.6 零 hook 不闪退   → 注入链路 OK
 *   v1.7 弹窗正常          → UI 通道 OK，且没触发风控
 *
 * 闪退根因（已排除的写法）：
 *   v1.5 崩溃于 MSHookMessageEx(UIViewController, presentViewController:...)，
 *   那是 UIKit 全局高频方法，改它等于改整个 App 的页面弹出链路。
 *
 * v1.8 三条原则：
 *   1) 不碰任何系统基类，只打广告类自己的 IMP。
 *   2) 用 MSHookFunction 直接 patch 原 IMP 的机器码，Method 结构里的 IMP 指针
 *      保持原值 —— dladdr() 查出来仍落在原镜像内，绕开 IMP 归属校验。
 *   3) 同一 IMP 地址只 patch 一次（父子类共享实现的情况很常见，重复 patch 必崩）。
 *
 * 本版只在类名带广告特征时才真正 hook，其余只记录不修改，避免误伤。
 */

#define QSN_SEL_COUNT 6
#define QSN_MAX_LINE  60

static NSMutableString *gReport = nil;
static NSMutableSet *gPatchedIMP = nil;
static int gHooked = 0;
static int gSeen = 0;

static char qsn_ret0(id self, SEL _cmd) { return 0; }
static void qsn_retvoid(id self, SEL _cmd) { }

static const char *kSelectors[QSN_SEL_COUNT] = {
    "showAdFromRootViewController:",
    "showAdFromRootViewController:ritScene:ritSceneDescribe:",
    "showFromRootViewController:",
    "showAd",
    "startPlay",
    "play",
};

/* 类名是否带广告特征。只认明确的 SDK 前缀与关键词，不用裸 "ad" 以免命中 load/download。 */
static BOOL QSNLooksLikeAd(const char *cn) {
    if (!cn || !*cn) return NO;
    static const char *kw[] = {
        "BUNative", "BUAd", "BUSplash", "BURewarded", "BUInterstitial", "BUFullscreen",
        "ABU", "GroMore", "GMAD", "Pangle", "CSJ", "TTAd", "BDAd", "KSAd", "GDT",
        "SplashAd", "RewardVideo", "InterstitialAd", "FullscreenVideo", "ExpressAd",
        "NativeAd", "AdSlot", "AdManager", "AdLoader", "AdView", "AdManager",
        "RewardedAd", "UnifiedAd", "AdnSDK", "AdSDK", "BannerAd",
    };
    for (size_t i = 0; i < sizeof(kw) / sizeof(kw[0]); i++) {
        if (strstr(cn, kw[i])) return YES;
    }
    return NO;
}

/* 系统基类清单，绝不 hook */
static BOOL QSNIsSystemClass(const char *cn) {
    static const char *sys[] = {
        "UIView", "UIViewController", "UIWindow", "UIApplication", "UILabel",
        "UIButton", "UIAlertController", "NSObject", "UINavigationController",
        "UITabBarController", "UIResponder", "CALayer",
    };
    for (size_t i = 0; i < sizeof(sys) / sizeof(sys[0]); i++) {
        if (strcmp(cn, sys[i]) == 0) return YES;
    }
    return NO;
}

static void QSNScanAndHook(void) {
    if (!gReport) gReport = [NSMutableString new];
    if (!gPatchedIMP) gPatchedIMP = [NSMutableSet new];

    int total = objc_getClassList(NULL, 0);
    if (total <= 0) {
        [gReport appendString:@"no class list\n"];
        return;
    }
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)total);
    if (!list) return;
    int got = objc_getClassList(list, total);

    int lines = 0;
    int recorded = 0;

    for (int i = 0; i < got; i++) {
        Class c = list[i];
        const char *cn = class_getName(c);
        if (!cn || !*cn) continue;
        if (QSNIsSystemClass(cn)) continue;

        for (int k = 0; k < QSN_SEL_COUNT; k++) {
            SEL sel = sel_registerName(kSelectors[k]);
            Method m = class_getInstanceMethod(c, sel);
            if (!m) continue;

            const char *enc = method_getTypeEncoding(m);
            if (!enc || !*enc) continue;
            char ret = enc[0];

            gSeen++;
            BOOL ad = QSNLooksLikeAd(cn);

            if (!ad) {
                if (recorded < QSN_MAX_LINE) {
                    [gReport appendFormat:@"· %s -%s %s\n", cn, kSelectors[k], enc];
                    recorded++;
                }
                continue;
            }

            if (ret != 'v' && ret != 'B' && ret != 'c') {
                if (lines < QSN_MAX_LINE) {
                    [gReport appendFormat:@"! %s -%s ret=%c skip\n", cn, kSelectors[k], ret];
                    lines++;
                }
                continue;
            }

            IMP orig = method_getImplementation(m);
            if (!orig) continue;

            NSNumber *key = @((uintptr_t)orig);
            if ([gPatchedIMP containsObject:key]) {
                if (lines < QSN_MAX_LINE) {
                    [gReport appendFormat:@"= %s -%s (IMP shared)\n", cn, kSelectors[k]];
                    lines++;
                }
                continue;
            }

            void *old = NULL;
            if (ret == 'v') MSHookFunction((void *)orig, (void *)qsn_retvoid, &old);
            else            MSHookFunction((void *)orig, (void *)qsn_ret0, &old);
            [gPatchedIMP addObject:key];
            gHooked++;

            if (lines < QSN_MAX_LINE) {
                [gReport appendFormat:@"★ %s -%s %s\n", cn, kSelectors[k], enc];
                lines++;
            }
        }
    }
    free(list);
}

#pragma mark - 窗口与报告

static UIWindow *QSNKeyWindow(void) {
    UIWindow *fallback = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in [(UIWindowScene *)scene windows]) {
                if (!fallback) fallback = w;
                if (w.isKeyWindow) return w;
            }
        }
    }
    if (!fallback) fallback = [UIApplication sharedApplication].keyWindow;
    return fallback;
}

static void QSNShowReport(void) {
    UIWindow *w = QSNKeyWindow();
    if (!w) return;

    NSString *head = [NSString stringWithFormat:
        @"QSN v1.8  hooked=%d  seen=%d\n※ ★=已拦截 ·=仅记录 =共享IMP !跳过\n",
        gHooked, gSeen];
    NSString *body = [head stringByAppendingString:(gReport.length ? gReport : @"(nothing)\n")];

    UITextView *tv = [[UITextView alloc] initWithFrame:CGRectInset(w.bounds, 8, 60)];
    tv.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.88];
    tv.textColor = [UIColor whiteColor];
    tv.font = [UIFont monospacedSystemFontOfSize:9.5 weight:UIFontWeightRegular];
    tv.text = body;
    tv.editable = NO;
    tv.layer.cornerRadius = 10;
    tv.clipsToBounds = YES;
    [w addSubview:tv];

    UITapGestureRecognizer *tap =
        [[UITapGestureRecognizer alloc] initWithTarget:tv action:@selector(removeFromSuperview)];
    [tv addGestureRecognizer:tap];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(240 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [tv removeFromSuperview]; });
}

__attribute__((constructor)) static void QSNInit(void) {
    /* 8 秒后再动：等 App 完全启动、SDK 类全部注册完，避免在启动链上 patch */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool {
            QSNScanAndHook();
            QSNShowReport();
        }
    });
}
