#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <substrate.h>

/*
 * QSNNoAd - Qishui Music (com.soda.music) ad bypass
 * Ad stack: GroMore (ABUAdSDK) + Pangle/CSJ (BUAdSDK)
 * Target classes are used by both BU (domestic) and ABU (mediation) prefixes.
 */

static id QSNDelegate(id ad) {
    if (!ad) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(ad, @selector(delegate));
}

static void QSNCall1(id target, SEL sel, id a1) {
    if (target && [target respondsToSelector:sel])
        ((void (*)(id, SEL, id))objc_msgSend)(target, sel, a1);
}

static void QSNCall2(id target, SEL sel, id a1, id a2) {
    if (target && [target respondsToSelector:sel])
        ((void (*)(id, SEL, id, id))objc_msgSend)(target, sel, a1, a2);
}

static void QSNCall2B(id target, SEL sel, id a1, BOOL b) {
    if (target && [target respondsToSelector:sel])
        ((void (*)(id, SEL, id, BOOL))objc_msgSend)(target, sel, a1, b);
}

// ------------------------------------------------------------------
// 1) Rewarded video - template render (WKWebView): most common in Qishui
// ------------------------------------------------------------------
%hook BUNativeExpressRewardedVideoAd
- (void)loadAdData {
    id d = QSNDelegate(self);
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdDidLoad:), self);
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdDidDownLoadVideo:), self);
}
- (BOOL)adValid { return YES; }
- (BOOL)isAdValid { return YES; }
- (BOOL)showAdFromRootViewController:(UIViewController *)vc {
    id d = QSNDelegate(self);
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdWillVisible:), self);
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdDidVisible:), self);
    QSNCall2(d, @selector(nativeExpressRewardedVideoAdDidPlayFinish:didFailWithError:), self, nil);
    QSNCall2B(d, @selector(nativeExpressRewardedVideoAdServerRewardDidSucceed:verify:), self, YES);
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdWillClose:), self);
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdDidClose:), self);
    return NO;
}
- (BOOL)showAdFromRootViewController:(UIViewController *)vc
                            ritScene:(NSInteger)scene
                    ritSceneDescribe:(NSString *)desc {
    // self 在 Logos 展开后是前向声明类型，直接 [self ...] 编译不过，走 objc_msgSend
    return ((BOOL (*)(id, SEL, UIViewController *))objc_msgSend)(
        (id)self, @selector(showAdFromRootViewController:), vc);
}
%end

%hook ABUNativeExpressRewardedVideoAd
- (void)loadAdData {
    id d = QSNDelegate(self);
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdDidLoad:), self);
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdDidDownLoadVideo:), self);
}
- (BOOL)showAdFromRootViewController:(UIViewController *)vc {
    id d = QSNDelegate(self);
    QSNCall2(d, @selector(nativeExpressRewardedVideoAdDidPlayFinish:didFailWithError:), self, nil);
    QSNCall2B(d, @selector(nativeExpressRewardedVideoAdServerRewardDidSucceed:verify:), self, YES);
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdDidClose:), self);
    return NO;
}
%end

// ------------------------------------------------------------------
// 2) Rewarded video - self-rendered
// ------------------------------------------------------------------
%hook BURewardedVideoAd
- (void)loadAdData {
    id d = QSNDelegate(self);
    QSNCall1(d, @selector(rewardedVideoAdDidLoad:), self);
    QSNCall1(d, @selector(rewardedVideoAdVideoDidLoad:), self);
}
- (BOOL)showAdFromRootViewController:(UIViewController *)vc {
    id d = QSNDelegate(self);
    QSNCall2(d, @selector(rewardedVideoAdDidPlayFinish:didFailWithError:), self, nil);
    QSNCall2B(d, @selector(rewardedVideoAdServerRewardDidSucceed:verify:), self, YES);
    QSNCall1(d, @selector(rewardedVideoAdDidClose:), self);
    return NO;
}
%end

// ------------------------------------------------------------------
// 3) Fullscreen video
// ------------------------------------------------------------------
%hook BUNativeExpressFullscreenVideoAd
- (void)loadAdData {
    id d = QSNDelegate(self);
    QSNCall1(d, @selector(nativeExpressFullscreenVideoAdDidLoad:), self);
    QSNCall1(d, @selector(nativeExpressFullscreenVideoAdDidDownLoadVideo:), self);
}
- (BOOL)adValid { return YES; }
- (BOOL)isAdValid { return YES; }
- (BOOL)showAdFromRootViewController:(UIViewController *)vc {
    id d = QSNDelegate(self);
    QSNCall2(d, @selector(nativeExpressFullscreenVideoAdDidPlayFinish:didFailWithError:), self, nil);
    QSNCall1(d, @selector(nativeExpressFullscreenVideoAdDidClose:), self);
    return NO;
}
%end

// ------------------------------------------------------------------
// 4) Interstitial
// ------------------------------------------------------------------
%hook BUNativeExpressInterstitialAd
- (void)loadAdData {
    id d = QSNDelegate(self);
    QSNCall1(d, @selector(nativeExpInterstitialAdDidLoad:), self);
}
- (BOOL)adValid { return YES; }
- (BOOL)isAdValid { return YES; }
- (BOOL)showAdFromRootViewController:(UIViewController *)vc {
    id d = QSNDelegate(self);
    QSNCall1(d, @selector(nativeExpInterstitialAdDidClose:), self);
    return NO;
}
%end

// ------------------------------------------------------------------
// 5) Splash ad - kill the whole splash VC chain
// ------------------------------------------------------------------
%hook BUSplashAd
- (BOOL)showAdFromRootViewController:(UIViewController *)vc {
    id d = QSNDelegate(self);
    QSNCall1(d, @selector(splashAdDidClose:), self);
    return NO;
}
%end

%hook BUSplashAdView
- (void)loadAdAndShow { return; }
- (void)showSplashAd { return; }
%end

%hook ABUSplashAd
- (BOOL)showAdFromRootViewController:(UIViewController *)vc {
    id d = QSNDelegate(self);
    QSNCall1(d, @selector(splashAdDidClose:), self);
    return NO;
}
%end

// ------------------------------------------------------------------
// 6) Dynamic fallback: hook any runtime class whose name matches the
//    Pangle/GroMore ad families and exposes a show method. Covers
//    ByteDance in-house wrapper classes (TTAd/BDA/ABU...) that differ
//    between Qishui versions.
// ------------------------------------------------------------------
static BOOL QSNIsAdClass(const char *name) {
    if (!name) return NO;
    return strstr(name, "RewardedVideo") ||
           strstr(name, "SplashAd") ||
           strstr(name, "InterstitialAd") ||
           strstr(name, "FullscreenVideoAd") ||
           strstr(name, "RewardAd") ||
           strstr(name, "NativeExpressAd");
}

static void QSNHookDynamicShow(Class cls) {
    SEL s1 = @selector(showAdFromRootViewController:);
    Method m1 = class_getInstanceMethod(cls, s1);
    if (m1) {
        const char *type = method_getTypeEncoding(m1);
        if (type && type[0] == 'B')
            MSHookMessageEx(cls, s1, imp_implementationWithBlock(^BOOL(id self, UIViewController *vc) {
                id d = QSNDelegate(self);
                QSNCall1(d, @selector(splashAdDidClose:), self);
                QSNCall1(d, @selector(nativeExpressRewardedVideoAdDidClose:), self);
                return NO;
            }), NULL);
    }
}

%ctor {
    @autoreleasepool {
        int n = objc_getClassList(NULL, 0);
        if (n > 0) {
            Class *list = (Class *)malloc(sizeof(Class) * n);
            objc_getClassList(list, n);
            for (int i = 0; i < n; i++) {
                const char *cname = class_getName(list[i]);
                if (QSNIsAdClass(cname)) QSNHookDynamicShow(list[i]);
            }
            free(list);
        }
    }
}
