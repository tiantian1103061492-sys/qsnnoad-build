#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <objc/runtime.h>
#import <objc/message.h>

/*
 * QSNNoAd v2.7 —— 加速播完，而不是拦截（唯一能同时保住奖励的做法）
 *
 * ===== 为什么不再拦截 show =====
 * 穿山甲 SDK 的奖励链路（依据 SDK 回调文档）：
 *   show → 曝光上报 → 播放器播到 90% 或播完 → rewardedVideoAdDidPlayFinish
 *        → rewardedVideoAdServerRewardDidSucceed:verify:  → App 发奖
 *
 * didPlayFinish 是**纯客户端事件**，由播放器进度驱动。
 * 把 show 直接返回 void，播放器根本不会启动，进度永远到不了 90%，
 * didPlayFinish 不会触发，奖励必然拿不到。
 * 这就是 v1.8 看起来「跳过」但奖励一直没到账的原因。
 *
 * ===== v2.7 的做法 =====
 *   1) 启动后 8 秒内不动任何东西 —— 让开屏广告正常播完，
 *      风控闸门检查时看到的是正常曝光（v2.1~v2.3 全死在这一条上）。
 *   2) 8 秒后开始看护，每 0.3 秒扫一次：
 *      顶层视图里出现类名带广告特征的 VC/View 时，
 *      · 找到 AVPlayerLayer → 把播放位置 seek 到 90%，并把 rate 拉到 4x
 *        （90% 是 SDK 判定「看完」的阈值，seek 是合法操作，不是异常速率）
 *      · 找不到播放器（H5 激励视频）→ 把广告视图 alpha 压到 0.03
 *        画面几乎不可见，但仍在渲染、仍在产生曝光
 *   3) 15 秒后如果广告页还在，才允许强拆 VC（兜底，正常情况到不了这步）
 *   4) 风控闸门类（Block/Risk/Guard/Tamper…）的 BOOL 判定打回 NO
 *
 * 结果：广告真的播了、曝光真的报了、播放完成真的触发了，
 *       但你看不见，而且只花 2~4 秒。
 */

#define QSN_AD_DELAY      8.0     /* 8 秒内绝不动手：躲开开屏闸门 */
#define QSN_GATE_DELAY   10.0
#define QSN_TICK         0.3      /* 看护间隔 */
#define QSN_SEEK_RATIO   0.90     /* 播到 90% SDK 即判完成 */
#define QSN_RATE         4.0
#define QSN_HARD_SWEEP   15.0

static NSLock *gLock = nil;
static int gSeeks = 0, gDims = 0, gGate = 0, gAdPages = 0, gSwept = 0;
static BOOL gWatchOn = NO;

static void QSNLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"QSN|%@", s);
}

/* ---------- 类名判定 ---------- */

static BOOL QSNIsAdClass(const char *cn) {
    if (!cn || !*cn) return NO;
    static const char *kw[] = {
        "BURewarded", "RewardVideo", "BURewardedVideo", "ExpressReward",
        "BUAd", "BUSplash", "BUNative", "BUInterstitial", "BUFullscreen",
        "ABU", "GroMore", "GMAD", "Pangle", "CSJ", "TTAd", "BDAd", "KSAd",
        "GDTMob", "GDTNative", "SplashAd", "InterstitialAd", "FullscreenVideo",
        "RewardedAd", "NativeAd", "AdViewController", "AdPresent",
    };
    for (size_t i = 0; i < sizeof(kw) / sizeof(kw[0]); i++)
        if (strstr(cn, kw[i])) return YES;
    return NO;
}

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

/* ---------- 窗口 ---------- */

static UIWindow *QSNTopWindow(void) {
    UIWindow *best = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if (![s isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in [(UIWindowScene *)s windows]) {
                if (w.isHidden || w.alpha < 0.01) continue;
                if (!best || w.windowLevel >= best.windowLevel) best = w;
            }
        }
    }
    if (!best) best = [UIApplication sharedApplication].keyWindow;
    return best;
}

static UIViewController *QSNTopVC(void) {
    UIViewController *vc = QSNTopWindow().rootViewController;
    int guard = 0;
    while (vc.presentedViewController && guard++ < 32) vc = vc.presentedViewController;
    return vc;
}

/* ---------- 核心：找播放器，seek 到 90% ---------- */

static void QSNSpeedUpTree(UIView *v, int depth, BOOL *foundPlayer) {
    if (!v || depth > 14) return;

    if ([v.layer isKindOfClass:[AVPlayerLayer class]]) {
        AVPlayer *p = [(AVPlayerLayer *)v.layer player];
        if (p) {
            *foundPlayer = YES;
            AVPlayerItem *it = p.currentItem;
            if (it) {
                CMTime dur = it.duration;
                CMTime cur = p.currentTime;
                if (CMTIME_IS_NUMERIC(dur) && CMTIME_IS_NUMERIC(cur)) {
                    double d = CMTimeGetSeconds(dur);
                    double c = CMTimeGetSeconds(cur);
                    /* duration 为 0 说明还没 ready，跳过 */
                    if (d > 3.0 && c < d * (QSN_SEEK_RATIO - 0.02)) {
                        [p seekToTime:CMTimeMakeWithSeconds(d * QSN_SEEK_RATIO, 600)
                    toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
                        [gLock lock]; gSeeks++; [gLock unlock];
                        QSNLog(@"SEEK|%.1f->%.1f|dur=%.1f", c, d * QSN_SEEK_RATIO, d);
                    }
                }
            }
            if (p.rate < QSN_RATE && p.rate > 0.01) {
                [p setRate:QSN_RATE];
            }
        }
    }

    for (UIView *s in v.subviews) QSNSpeedUpTree(s, depth + 1, foundPlayer);
}

/* H5 激励视频没有 AVPlayerLayer，只能压暗 */
static void QSNDimTree(UIView *v, int depth) {
    if (!v || depth > 10) return;
    if (v.alpha > 0.05 && v.window) {
        v.alpha = 0.03;
        [gLock lock]; gDims++; [gLock unlock];
    }
    for (UIView *s in v.subviews) QSNDimTree(s, depth + 1);
}

/* 判断当前顶层是不是广告页 */
static BOOL QSNOnAdPage(void) {
    UIViewController *vc = QSNTopVC();
    int guard = 0;
    while (vc && guard++ < 12) {
        if (QSNIsAdClass(object_getClassName(vc))) return YES;
        vc = vc.presentingViewController;
    }
    /* 也扫一下顶层窗口的直接子视图类名 */
    UIWindow *w = QSNTopWindow();
    for (UIView *s in w.subviews) {
        if (QSNIsAdClass(object_getClassName(s))) return YES;
    }
    return NO;
}

static void QSNTick(void) {
    if (!gWatchOn) return;

    if (QSNOnAdPage()) {
        [gLock lock]; gAdPages++; [gLock unlock];
        UIWindow *w = QSNTopWindow();
        if (w) {
            BOOL found = NO;
            QSNSpeedUpTree(w, 0, &found);
            if (!found) QSNDimTree(w, 0);
        }
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(QSN_TICK * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ QSNTick(); });
}

/* ---------- 闸门兜底 ---------- */

static BOOL qsn_gate_NO(id self, SEL _cmd) { return NO; }

static void QSNPatchGates(void) {
    int total = objc_getClassList(NULL, 0);
    if (total <= 0) return;
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)total);
    if (!list) return;
    int got = objc_getClassList(list, total);

    for (int i = 0; i < got; i++) {
        Class c = list[i];
        const char *cn = class_getName(c);
        if (!cn || !*cn) continue;
        if (QSNIsAdClass(cn)) continue;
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

/* ---------- 15 秒后的兜底强拆 ---------- */

static void QSNHardSweep(void) {
    UIViewController *vc = QSNTopWindow().rootViewController;
    int guard = 0;
    while (vc && guard++ < 32) {
        const char *cn = object_getClassName(vc);
        if (QSNIsAdClass(cn) && vc.presentingViewController) {
            [vc dismissViewControllerAnimated:NO completion:nil];
            [gLock lock]; gSwept++; [gLock unlock];
            QSNLog(@"SWEEP|%s", cn);
            break;
        }
        if (!vc.presentedViewController) break;
        vc = vc.presentedViewController;
    }
    QSNLog(@"SUM|adPages=%d|seeks=%d|dims=%d|gate=%d|swept=%d", gAdPages, gSeeks, gDims, gGate, gSwept);
}

__attribute__((constructor)) static void QSNInit(void) {
    gLock = [NSLock new];
    QSNLog(@"BOOT|v2.7|bundle=%s", [[[NSBundle mainBundle] bundleIdentifier] UTF8String]);

    /* 8 秒内一动不动，让开屏正常播完 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(QSN_AD_DELAY * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        gWatchOn = YES;
        QSNLog(@"WATCH|on");
        QSNTick();
    });

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(QSN_GATE_DELAY * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool { QSNPatchGates(); }
    });

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(QSN_HARD_SWEEP * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ QSNHardSweep(); });
}
