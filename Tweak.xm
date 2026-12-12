#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <substrate.h>

/*
 * QSNNoAd v1.1 - 汽水音乐 (com.soda.music) 去广告
 * 广告栈：GroMore(ABUAdSDK) + 穿山甲(BUAdSDK)
 *
 * v1.0 -> v1.1 改动（都是为了不闪退）：
 *   1) 删掉所有 loadAdData 伪造回调。load 阶段同步回调 delegate 时，
 *      delegate 可能是 weak/assign 已释放，调用野指针必崩。
 *   2) 删掉 %ctor 里的 objc_getClassList 全量扫描。%ctor 执行时 App 的
 *      很多类还没 +load 完成，此时对广告类做 block IMP 替换会踩坏初始化。
 *      改为 UIWindow makeKeyAndVisible 之后（启动完成）扫一次。
 *   3) 动态 hook 加 complete type encoding 校验 + 已处理类记录表，
 *      防止同一 Method 被重复 MSHookMessageEx（重复替换必崩）。
 *   4) 所有 delegate 调用统一走 respondsToSelector 判空封装。
 */

static id QSNDelegate(id ad) {
    if (!ad) return nil;
    if (![ad respondsToSelector:@selector(delegate)]) return nil;
    id d = ((id (*)(id, SEL))objc_msgSend)(ad, @selector(delegate));
    return d;
}

static void QSNCall0(id t, SEL s) {
    if (t && [t respondsToSelector:s])
        ((void (*)(id, SEL))objc_msgSend)(t, s);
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

/* 一次广告被"秒过"时，按类族把该发的回调全发出去，然后关闭。
 * 这里不返回奖励回调之外的东西，避免业务侧状态机卡住。 */
static void QSNBypassReward(id self) {
    id d = QSNDelegate(self);
    if (!d) return;
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdWillVisible:), self);
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdDidVisible:), self);
    QSNCall2(d, @selector(nativeExpressRewardedVideoAdDidPlayFinish:didFailWithError:), self, nil);
    QSNCall2B(d, @selector(nativeExpressRewardedVideoAdServerRewardDidSucceed:verify:), self, YES);
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdWillClose:), self);
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdDidClose:), self);
}

static void QSNBypassPlain(id self) {
    id d = QSNDelegate(self);
    if (!d) return;
    QSNCall1(d, @selector(splashAdDidClose:), self);
    QSNCall1(d, @selector(nativeExpInterstitialAdDidClose:), self);
    QSNCall1(d, @selector(nativeExpressFullscreenVideoAdDidClose:), self);
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdDidClose:), self);
}

// ------------------------------------------------------------------
// 1) 激励视频 - 模板渲染（WKWebView），汽水主力
// ------------------------------------------------------------------
%hook BUNativeExpressRewardedVideoAd

- (BOOL)adValid { return YES; }
- (BOOL)isAdValid { return YES; }

- (BOOL)showAdFromRootViewController:(UIViewController *)vc {
    QSNBypassReward(self);
    return NO;
}

// 带 ritScene 的重载：转发到 2 参版本，命中上面的 hook
- (BOOL)showAdFromRootViewController:(UIViewController *)vc
                            ritScene:(NSInteger)scene
                    ritSceneDescribe:(NSString *)desc {
    return ((BOOL (*)(id, SEL, UIViewController *))objc_msgSend)(
        (id)self, @selector(showAdFromRootViewController:), vc);
}

%end

%hook ABUNativeExpressRewardedVideoAd

- (BOOL)showAdFromRootViewController:(UIViewController *)vc {
    QSNBypassReward(self);
    return NO;
}

%end

// ------------------------------------------------------------------
// 2) 激励视频 - 自渲染
// ------------------------------------------------------------------
%hook BURewardedVideoAd

- (BOOL)showAdFromRootViewController:(UIViewController *)vc {
    id d = QSNDelegate(self);
    QSNCall2(d, @selector(rewardedVideoAdDidPlayFinish:didFailWithError:), self, nil);
    QSNCall2B(d, @selector(rewardedVideoAdServerRewardDidSucceed:verify:), self, YES);
    QSNCall1(d, @selector(rewardedVideoAdDidClose:), self);
    return NO;
}

%end

// ------------------------------------------------------------------
// 3) 全屏视频
// ------------------------------------------------------------------
%hook BUNativeExpressFullscreenVideoAd

- (BOOL)adValid { return YES; }
- (BOOL)isAdValid { return YES; }

- (BOOL)showAdFromRootViewController:(UIViewController *)vc {
    QSNBypassPlain(self);
    return NO;
}

%end

// ------------------------------------------------------------------
// 4) 插屏
// ------------------------------------------------------------------
%hook BUNativeExpressInterstitialAd

- (BOOL)adValid { return YES; }
- (BOOL)isAdValid { return YES; }

- (BOOL)showAdFromRootViewController:(UIViewController *)vc {
    QSNBypassPlain(self);
    return NO;
}

%end

// ------------------------------------------------------------------
// 5) 开屏
// ------------------------------------------------------------------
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

// ------------------------------------------------------------------
// 6) 动态兜底：启动完成后扫一次，覆盖版本差异大的包装类
// ------------------------------------------------------------------

static BOOL QSNIsAdClass(const char *name) {
    if (!name || !*name) return NO;
    return strstr(name, "SplashAd") ||
           strstr(name, "RewardedVideo") ||
           strstr(name, "RewardAd") ||
           strstr(name, "InterstitialAd") ||
           strstr(name, "FullscreenVideoAd") ||
           strstr(name, "NativeExpressAd");
}

/* 已在上面 %hook 里静态处理过的类，动态扫描必须跳过，
 * 否则同一 Method 被替换两次 -> 崩溃。 */
static const char *QSNStaticHandled[] = {
    "BUNativeExpressRewardedVideoAd", "ABUNativeExpressRewardedVideoAd",
    "BURewardedVideoAd", "BUNativeExpressFullscreenVideoAd",
    "BUNativeExpressInterstitialAd", "BUSplashAd", "ABUSplashAd",
    NULL
};

static BOOL QSNIsStaticHandled(const char *name) {
    for (int i = 0; QSNStaticHandled[i]; i++)
        if (!strcmp(name, QSNStaticHandled[i])) return YES;
    return NO;
}

static void QSNHookOne(Class cls) {
    if (!cls) return;
    SEL sel = @selector(showAdFromRootViewController:);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;

    // "B16@0:8" / "v24@0:8@16" 之类，首字符才是返回类型
    const char *t = method_getTypeEncoding(m);
    if (!t || !*t) return;
    if (!strchr(t, '@') || !strchr(t, ':')) return;

    IMP orig = NULL;
    if (t[0] == 'B') {
        MSHookMessageEx(cls, sel, imp_implementationWithBlock(^BOOL(id s, id vc) {
            QSNBypassPlain(s);
            return NO;
        }), &orig);
    } else if (t[0] == 'v') {
        MSHookMessageEx(cls, sel, imp_implementationWithBlock(^(id s, id vc) {
            QSNBypassPlain(s);
        }), &orig);
    }
}

static void QSNScanOnce(void);

%hook UIWindow

- (void)makeKeyAndVisible {
    %orig;
    QSNScanOnce();
}

%end

%hook UIApplication

- (void)sendEvent:(UIEvent *)event {
    %orig;
    QSNScanOnce();
}

%end

/* 不用 dispatch_once：block 内 objc_getClassList 可能触发类初始化，
 * 若某个 +load 恰好也调用 makeKeyAndVisible，同线程重入 dispatch_once
 * 会死锁。makeKeyAndVisible / sendEvent 都在主线程，用裸 BOOL 置位
 * 天然防重入，且没有锁的开销。 */
static void QSNScanOnce(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    @autoreleasepool {
        int n = objc_getClassList(NULL, 0);
        if (n <= 0) return;
        Class *list = (Class *)malloc(sizeof(Class) * (size_t)n);
        if (!list) return;
        int got = objc_getClassList(list, n);
        for (int i = 0; i < got; i++) {
            const char *cn = class_getName(list[i]);
            if (!cn || !*cn) continue;
            if (!QSNIsAdClass(cn)) continue;
            if (QSNIsStaticHandled(cn)) continue;
            QSNHookOne(list[i]);
        }
        free(list);
    }
}
