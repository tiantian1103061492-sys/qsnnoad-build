#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <substrate.h>

/*
 * QSNNoAd v1.2 - 汽水音乐 (com.soda.music) 去广告 / 诊断双模
 *
 * v1.1 的教训：硬编码 BUNativeExpressRewardedVideoAd 等名字全部没命中，
 * 因为汽水用的是自己的包装类，类名随版本变化。
 * 参考 deb (LunaNoAd) 的做法也是运行时枚举 class + method 替换，不写死名字。
 *
 * v1.2 策略：
 *   1) 启动后 (UIWindow makeKeyAndVisible) 遍历所有类；
 *   2) 对每个类用 class_getInstanceMethod 探测
 *      - showAdFromRootViewController:
 *      - showAdFromRootViewController:ritScene:ritSceneDescribe:
 *   3) 类名命中广告关键词的 -> 按 method_getTypeEncoding 动态替换 IMP；
 *      类名不命中但实现了该方法的 -> 只记录到报告，不动它（防误伤）
 *   4) 弹一次报告窗，列出命中清单，供确认真实类名
 *
 * 所有替换都通过 imp_implementationWithBlock + type encoding 对齐，
 * 1 参版本签名高度统一，4 参版本只报告不替换，避免签名错配崩溃。
 */

static id QSNDelegate(id ad) {
    if (!ad) return nil;
    if (![ad respondsToSelector:@selector(delegate)]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(ad, @selector(delegate));
}

static void QSNCall1(id t, SEL s, id a1) {
    if (t && [t respondsToSelector:s])
        ((void (*)(id, SEL, id))objc_msgSend)(t, s, a1);
}

static void QSNCall2(id t, SEL s, id a1, id a2) {
    if (t && [t respondsToSelector:s])
        ((void (*)(id, SEL, id, id))objc_msgSend)(t, s, a1, a2);
}

static void QSNCall2B(id t, SEL s, id a1, BOOL b) {
    if (t && [t respondsToSelector:s])
        ((void (*)(id, SEL, id, BOOL))objc_msgSend)(t, s, a1, b);
}

/* 激励视频：把该走的回调全走完，然后关闭。 */
static void QSNBypassReward(id self) {
    id d = QSNDelegate(self);
    if (!d) return;
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdWillVisible:), self);
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdDidVisible:), self);
    QSNCall2(d, @selector(nativeExpressRewardedVideoAdDidPlayFinish:didFailWithError:), self, nil);
    QSNCall2B(d, @selector(nativeExpressRewardedVideoAdServerRewardDidSucceed:verify:), self, YES);
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdWillClose:), self);
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdDidClose:), self);
    QSNCall2(d, @selector(rewardedVideoAdDidPlayFinish:didFailWithError:), self, nil);
    QSNCall2B(d, @selector(rewardedVideoAdServerRewardDidSucceed:verify:), self, YES);
    QSNCall1(d, @selector(rewardedVideoAdDidClose:), self);
}

/* 开屏 / 插屏 / 全屏：只发关闭回调。 */
static void QSNBypassPlain(id self) {
    id d = QSNDelegate(self);
    if (!d) return;
    QSNCall1(d, @selector(splashAdDidClose:), self);
    QSNCall1(d, @selector(splashAdDidClosed:), self);
    QSNCall1(d, @selector(nativeExpInterstitialAdDidClose:), self);
    QSNCall1(d, @selector(nativeExpressInterstitialAdDidClose:), self);
    QSNCall1(d, @selector(nativeExpressFullscreenVideoAdDidClose:), self);
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdDidClose:), self);
    QSNCall1(d, @selector(rewardedVideoAdDidClose:), self);
    QSNCall1(d, @selector(adDidClose:), self);
    QSNCall1(d, @selector(dismiss:), self);
}

static BOOL QSNLooksLikeAdClass(const char *cn) {
    if (!cn || !*cn) return NO;
    static const char *kw[] = {
        "Reward", "Splash", "Interstitial", "Fullscreen", "FullScreen",
        "ExpressAd", "NativeAd", "AdSlot", "AdView", "AdLoader",
        "AdManager", "AdService", "Advert", "RewardAd",
        "Pangle", "CSJ", "BUAd", "BUNative", "TTAd", "BDAd", "ABU", "GMAd",
        NULL
    };
    for (int i = 0; kw[i]; i++)
        if (strstr(cn, kw[i])) return YES;
    return NO;
}

/* 静态 %hook 已处理的类，动态扫描必须跳过，否则重复替换同一 Method 会崩。 */
static BOOL QSNStaticHandled(const char *cn) {
    static const char *handled[] = {
        "BUNativeExpressRewardedVideoAd", "ABUNativeExpressRewardedVideoAd",
        "BURewardedVideoAd", "BUNativeExpressFullscreenVideoAd",
        "BUNativeExpressInterstitialAd", "BUSplashAd", "ABUSplashAd",
        NULL
    };
    for (int i = 0; handled[i]; i++)
        if (!strcmp(cn, handled[i])) return YES;
    return NO;
}

static NSMutableString *gReport = nil;
static int gHookedCount = 0;

static SEL gSelShow1 = NULL;
static SEL gSelShow4 = NULL;

/* 已替换过的 (类,方法) 记录，防重复 */
static NSMutableSet *gDone = nil;

static void QSNReplace(Class cls, SEL sel, const char *t) {
    if (!cls || !sel) return;
    NSString *key = [NSString stringWithFormat:@"%s|%s", class_getName(cls), sel_getName(sel)];
    if ([gDone containsObject:key]) return;
    [gDone addObject:key];

    if (t && t[0] == 'B') {
        MSHookMessageEx(cls, sel, imp_implementationWithBlock(^BOOL(id s, id vc) {
            QSNBypassReward(s);
            QSNBypassPlain(s);
            return NO;
        }), NULL);
    } else if (t && t[0] == 'v') {
        MSHookMessageEx(cls, sel, imp_implementationWithBlock(^(id s, id vc) {
            QSNBypassReward(s);
            QSNBypassPlain(s);
        }), NULL);
    } else {
        return;
    }
    gHookedCount++;
}

static void QSNScanAndHook(void) {
    if (!gReport) gReport = [NSMutableString new];
    if (!gDone) gDone = [NSMutableSet new];
    gSelShow1 = NSSelectorFromString(@"showAdFromRootViewController:");
    gSelShow4 = NSSelectorFromString(@"showAdFromRootViewController:ritScene:ritSceneDescribe:");

    int total = objc_getClassList(NULL, 0);
    if (total <= 0) return;
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)total);
    if (!list) return;
    int got = objc_getClassList(list, total);

    NSMutableArray *victims = [NSMutableArray array];
    NSMutableArray *others = [NSMutableArray array];

    for (int i = 0; i < got; i++) {
        Class c = list[i];
        const char *cn = class_getName(c);
        if (!cn || !*cn) continue;

        Method m1 = class_getInstanceMethod(c, gSelShow1);
        Method m4 = class_getInstanceMethod(c, gSelShow4);
        if (!m1 && !m4) continue;

        if (QSNStaticHandled(cn)) continue;   // 静态 %hook 已覆盖，跳过

        const char *t1 = m1 ? method_getTypeEncoding(m1) : NULL;
        NSString *enc1 = t1 ? [NSString stringWithUTF8String:t1] : @"-";
        NSString *name = [NSString stringWithUTF8String:cn];
        NSString *line = [NSString stringWithFormat:@"%@  show1=%s show4=%s  %@",
                          name, m1 ? "Y" : "n", m4 ? "Y" : "n", enc1];

        if (QSNLooksLikeAdClass(cn)) {
            if (m1) QSNReplace(c, gSelShow1, t1);
            [victims addObject:line];
        } else {
            [others addObject:line];
        }
    }
    free(list);

    [gReport appendFormat:@"HIT=%lu  HOOKED=%d\n", (unsigned long)victims.count, gHookedCount];
    for (NSString *s in victims) [gReport appendFormat:@"★ %@\n", s];
    if (others.count) {
        [gReport appendFormat:@"\n-- 未匹配关键词但实现了 show (仅记录) %lu --\n", (unsigned long)others.count];
        int cap = 0;
        for (NSString *s in others) {
            if (cap++ >= 12) { [gReport appendString:@"...(more)\n"]; break; }
            [gReport appendFormat:@"· %@\n", s];
        }
    }
}

static void QSNShowReport(void) {
    if (!gReport || gReport.length == 0) return;
    UIWindow *keyWin = nil;
    for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)sc).windows) {
            if (w.isKeyWindow) { keyWin = w; break; }
        }
        if (keyWin) break;
    }
    UIViewController *vc = keyWin.rootViewController;
    if (!vc) {
        for (UIWindow *w in [UIApplication sharedApplication].windows)
            if (w.rootViewController) { vc = w.rootViewController; break; }
    }
    if (!vc) return;
    while (vc.presentedViewController) vc = vc.presentedViewController;

    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"QSNNoAd v1.2"
                                                               message:gReport
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [vc presentViewController:ac animated:YES completion:nil];
}

static void QSNRunOnce(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    @autoreleasepool {
        // 穿山甲/GroMore 的类可能懒加载，启动时扫一次不够，
        // 4 个时间点各扫一次；gDone 保证同一 Method 不会被重复替换。
        QSNScanAndHook();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ QSNScanAndHook(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(7.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ QSNScanAndHook(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            QSNScanAndHook();
            QSNShowReport();
        });
    }
}

// ==================================================================
// 静态 hook（v1.1 保留，命中就赚，不命中不亏）
// ==================================================================

%hook BUNativeExpressRewardedVideoAd
- (BOOL)adValid { return YES; }
- (BOOL)isAdValid { return YES; }
- (BOOL)showAdFromRootViewController:(UIViewController *)vc {
    QSNBypassReward(self);
    return NO;
}
%end

%hook BURewardedVideoAd
- (BOOL)showAdFromRootViewController:(UIViewController *)vc {
    QSNBypassReward(self);
    return NO;
}
%end

%hook BUNativeExpressFullscreenVideoAd
- (BOOL)adValid { return YES; }
- (BOOL)isAdValid { return YES; }
- (BOOL)showAdFromRootViewController:(UIViewController *)vc {
    QSNBypassPlain(self);
    return NO;
}
%end

%hook BUNativeExpressInterstitialAd
- (BOOL)adValid { return YES; }
- (BOOL)isAdValid { return YES; }
- (BOOL)showAdFromRootViewController:(UIViewController *)vc {
    QSNBypassPlain(self);
    return NO;
}
%end

%hook BUSplashAd
- (BOOL)showAdFromRootViewController:(UIViewController *)vc {
    QSNBypassPlain(self);
    return NO;
}
%end

%hook ABUSplashAd
- (BOOL)showAdFromRootViewController:(UIViewController *)vc {
    QSNBypassPlain(self);
    return NO;
}
%end

%hook UIWindow
- (void)makeKeyAndVisible {
    %orig;
    QSNRunOnce();
}
%end

%hook UIApplication
- (void)sendEvent:(UIEvent *)event {
    %orig;
    QSNRunOnce();
}
%end
