#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <objc/runtime.h>
#import <objc/message.h>

/*
 * QSNNoAd v2.8 —— 反射式 hook + 加速播完 + 配置层关开屏
 *
 * ===== 与 v2.7 的差别 =====
 * v2.7 只有「延迟 8 秒 + seek 到 90%」，开屏照播 3~5 秒。
 * v2.8 加入三条新路径，全部先探测后装，找不到就跳过，绝不硬猜签名：
 *
 *   路径 A  配置层关开屏（豆包洞见）
 *     BDASplashPreloadManager 的 parseConfig / setConfig 一类方法上，
 *     把配置对象的 isSplashAdEnabled / showProbability / enable 改成 false。
 *     效果等于「服务端没下发开屏」：不下载素材、不走 show、不缺曝光、不触发闸门。
 *
 *   路径 B  改写失败原因（豆包洞见）
 *     EVAAdManager 的 onAdShowFailed 一类方法上，把错误码改成
 *     AD_CANCEL_USER_SKIP（业务允许的正常取消），状态机走正常结束分支，
 *     而不是「曝光缺失 → 环境异常 → 拦截页」。
 *
 *   路径 C  激励视频加速播完（v2.7 保留，加静音）
 *     找到 AVPlayerLayer → seek 到 90% + rate 4x + setVolume:0。
 *     播放真的发生了、曝光真的报了、didPlayFinish 真的触发，奖励能拿到，
 *     但用户只花 2~4 秒且听不见。
 *
 * ===== 安全纪律（每一条都是前面几版崩出来的） =====
 *   1) 只用 class_copyMethodList（本类自己实现的）+ method_setImplementation
 *      —— 不用 MSHookFunction（改机器码，线程正在执行会 SIGSEGV）
 *      —— 不用 class_getInstanceMethod（会拿到父类 Method，废掉整条继承链）
 *   2) 每个方法先读 method_getTypeEncoding，只 hook 认识的那几种签名
 *      不认识的打 MISS 日志跳过。参数个数猜错就是秒退，这是硬线。
 *   3) 扫描全在后台队列，主线程只做 0.3 秒一次的视图树看护
 *   4) 8 秒内绝不动手：让开屏（如果没被路径 A 关掉）正常播完
 */

#define QSN_VER           @"v2.8"
#define QSN_WATCH_DELAY    8.0
#define QSN_HOOK_DELAY     1.5
#define QSN_GATE_DELAY    10.0
#define QSN_SWEEP_DELAY   15.0
#define QSN_TICK           0.3
#define QSN_SEEK_RATIO     0.90
#define QSN_RATE           4.0

static NSLock *gLock = nil;
static int gSeeks = 0, gDims = 0, gMute = 0, gGate = 0, gAdPages = 0, gSwept = 0;
static int gHookShow = 0, gHookCfg = 0, gHookFail = 0, gMiss = 0;
static BOOL gWatchOn = NO;

static void QSNLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"QSN|%@", s);
}

/* ================= encoding 解析 =================
 * v32@0:8@16@24  → 返回 v，self@，_cmd:，参数1@，参数2@ → 实际参数 2
 * 只用来数个数，不做类型推导。解析失败返回 -1，调用方一律跳过。
 */
static int QSNArgCount(const char *enc) {
    if (!enc || !*enc) return -1;
    const char *p = enc;
    int total = 0;

    /* 逐段扫描：每个「类型 + 数字偏移」算一段 */
    while (*p) {
        /* 跳过偏移数字 */
        while (*p && (*p >= '0' && *p <= '9')) p++;
        if (!*p) break;

        char c = *p;
        if (c == '"') {                     /* 对象类型 @"NSString" */
            p++;
            while (*p && *p != '"') p++;
            if (*p) p++;
        } else if (c == '{' || c == '(' || c == '[') {  /* 结构体/联合/数组 */
            int depth = 0;
            do {
                if (*p == '{' || *p == '(' || *p == '[') depth++;
                else if (*p == '}' || *p == ')' || *p == ']') depth--;
                p++;
            } while (*p && depth > 0);
        } else if (c == '^') {              /* 指针 */
            p++;
            continue;
        } else if (c == 'b') {              /* bitfield */
            p++;
            while (*p && *p != 'b') p++;
            if (*p) p++;
        } else {
            p++;
        }
        total++;
    }
    /* total = 返回类型 + self + _cmd + 实际参数 */
    int n = total - 3;
    return (n < 0 || n > 6) ? -1 : n;
}

/* ================= 类名判定 ================= */

static BOOL QSNContains(const char *s, const char *kw) {
    return (s && *s && kw && strstr(s, kw) != NULL);
}

static BOOL QSNIsAdClass(const char *cn) {
    if (!cn || !*cn) return NO;
    static const char *kw[] = {
        "BDASplash", "SplashAd", "SplashView", "SplashPreload",
        "ISLandAd", "EVAAd", "TSKPPOFAd", "TMAndiAd", "MannorAd",
        "BURewarded", "RewardVideo", "RewardedVideo", "RewardedAd", "ExpressReward",
        "BUAd", "BUSplash", "BUNative", "BUInterstitial", "BUFullscreen",
        "ABU", "GroMore", "GMAD", "Pangle", "CSJ", "TTAd", "BDAd",
        "InterstitialAd", "FullscreenVideo", "NativeAd", "AdViewController",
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

/* ================= 窗口 / 视图树 ================= */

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

/* ================= 路径 C：找播放器 → seek 90% + 静音 ================= */

static void QSNSpeedUpTree(UIView *v, int depth, BOOL *foundPlayer) {
    if (!v || depth > 14) return;

    if ([v.layer isKindOfClass:[AVPlayerLayer class]]) {
        AVPlayer *p = [(AVPlayerLayer *)v.layer player];
        if (p) {
            *foundPlayer = YES;

            /* 静音：只静音这个广告播放器，不碰全局 AVAudioSession */
            if (p.volume > 0.01f) {
                p.volume = 0.0f;
                [gLock lock]; gMute++; [gLock unlock];
                QSNLog(@"MUTE|%.2f->0", p.volume);
            }

            AVPlayerItem *it = p.currentItem;
            if (it) {
                CMTime dur = it.duration;
                CMTime cur = p.currentTime;
                if (CMTIME_IS_NUMERIC(dur) && CMTIME_IS_NUMERIC(cur)) {
                    double d = CMTimeGetSeconds(dur);
                    double c = CMTimeGetSeconds(cur);
                    if (d > 3.0 && c < d * (QSN_SEEK_RATIO - 0.02)) {
                        [p seekToTime:CMTimeMakeWithSeconds(d * QSN_SEEK_RATIO, 600)
                    toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
                        [gLock lock]; gSeeks++; [gLock unlock];
                        QSNLog(@"SEEK|%.1f->%.1f|dur=%.1f", c, d * QSN_SEEK_RATIO, d);
                    }
                }
            }
            if (p.rate < QSN_RATE && p.rate > 0.01) [p setRate:QSN_RATE];
        }
    }

    for (UIView *s in v.subviews) QSNSpeedUpTree(s, depth + 1, foundPlayer);
}

/* 没有 AVPlayerLayer（H5 / 图片类）只能压暗，但保留渲染与曝光 */
static void QSNDimTree(UIView *v, int depth) {
    if (!v || depth > 10) return;
    if (v.alpha > 0.05 && v.window) {
        v.alpha = 0.03;
        [gLock lock]; gDims++; [gLock unlock];
    }
    for (UIView *s in v.subviews) QSNDimTree(s, depth + 1);
}

static BOOL QSNOnAdPage(void) {
    UIViewController *vc = QSNTopVC();
    int guard = 0;
    while (vc && guard++ < 12) {
        if (QSNIsAdClass(object_getClassName(vc))) return YES;
        vc = vc.presentingViewController;
    }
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

/* ================= 路径 A/B：反射式 hook ================= */

/* 每个 hook 点的原 IMP 与参数个数 */
typedef struct {
    IMP  orig;
    int  argc;
} QSNHookSlot;

static QSNHookSlot gShowSlot;   /* 广告 show 类 */
static QSNHookSlot gCfgSlot;    /* 配置解析类 */
static QSNHookSlot gFailSlot;   /* 失败上报类 */

/* ---- 路径 B：改写失败原因 ---- */
static void qsn_fail_reason(id self, SEL _cmd, id ad, id err) {
    QSNLog(@"GATE|rewriteFailReason|%s", object_getClassName(self));
    @try {
        if ([err respondsToSelector:@selector(setValue:forKey:)]) {
            [err setValue:@"AD_CANCEL_USER_SKIP" forKey:@"code"];
            [err setValue:@"user cancel" forKey:@"msg"];
        }
    } @catch (NSException *e) { }
    if (gFailSlot.argc == 2)
        ((void (*)(id, SEL, id, id))gFailSlot.orig)(self, _cmd, ad, err);
    else if (gFailSlot.argc == 1)
        ((void (*)(id, SEL, id))gFailSlot.orig)(self, _cmd, ad);
    else
        ((void (*)(id, SEL))gFailSlot.orig)(self, _cmd);
}

/* ---- 路径 A：改配置对象，让开屏不下发 ---- */
static void qsn_cfg_patch(id self, SEL _cmd, id cfg) {
    QSNLog(@"SPLASH|cfgPatch|%s|%s", object_getClassName(self),
           cfg ? object_getClassName(cfg) : "-");
    @try {
        if (cfg && [cfg respondsToSelector:@selector(setValue:forKey:)]) {
            [cfg setValue:@(NO)  forKey:@"isSplashAdEnabled"];
            [cfg setValue:@(0.0) forKey:@"showProbability"];
            [cfg setValue:@(NO)  forKey:@"enable"];
            [cfg setValue:@(NO)  forKey:@"splashEnable"];
            [cfg setValue:@(0)   forKey:@"showTimes"];
        }
    } @catch (NSException *e) { }
    if (gCfgSlot.argc == 1)
        ((void (*)(id, SEL, id))gCfgSlot.orig)(self, _cmd, cfg);
    else
        ((void (*)(id, SEL))gCfgSlot.orig)(self, _cmd);
}

/* ---- 路径 C 补充：show 之后压暗 + 找播放器 ---- */
static void qsn_show_proxy(id self, SEL _cmd, id a1) {
    QSNLog(@"SHOW|%s", object_getClassName(self));
    if (gShowSlot.argc == 1)
        ((void (*)(id, SEL, id))gShowSlot.orig)(self, _cmd, a1);
    else
        ((void (*)(id, SEL))gShowSlot.orig)(self, _cmd);

    /* 播完再动，不打断状态机 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIWindow *w = QSNTopWindow();
        if (w) {
            BOOL f = NO;
            QSNSpeedUpTree(w, 0, &f);
        }
    });
}

/* ---- 统一装 hook：encoding 认识才装 ---- */
static BOOL QSNHookOne(Class target, const char *nameMatch[], int nmatch,
                       QSNHookSlot *slot, IMP replacement,
                       const char *tag) {
    unsigned int cnt = 0;
    Method *ms = class_copyMethodList(target, &cnt);
    if (!ms) return NO;

    BOOL done = NO;
    for (unsigned int i = 0; i < cnt && !done; i++) {
        const char *sn = sel_getName(method_getName(ms[i]));
        BOOL hit = NO;
        for (int k = 0; k < nmatch; k++)
            if (strstr(sn, nameMatch[k])) { hit = YES; break; }
        if (!hit) continue;

        const char *enc = method_getTypeEncoding(ms[i]);
        int argc = QSNArgCount(enc);
        char ret = (enc && *enc) ? enc[0] : 0;

        /* 只接受：void 返回 + 0~2 个参数；或 BOOL 返回 + 0~1 个参数 */
        BOOL okArgc = (argc >= 0 && argc <= 2);
        BOOL okRet  = (ret == 'v' || ret == 'B' || ret == 'c');
        if (!okArgc || !okRet) {
            QSNLog(@"MISS|%s|%s|enc=%s|argc=%d", class_getName(target), sn, enc ? enc : "-", argc);
            [gLock lock]; gMiss++; [gLock unlock];
            continue;
        }

        slot->orig = method_setImplementation(ms[i], replacement);
        slot->argc = argc;
        QSNLog(@"HOOK|%s|%s|%s|enc=%s|argc=%d",
               tag, class_getName(target), sn, enc ? enc : "-", argc);
        done = YES;
    }
    free(ms);
    return done;
}

static void QSNInstallHooks(void) {
    /* 候选类：只取已加载的，objc_getClass 不会触发类初始化 */
    static const char *cfgClasses[] = {
        "BDASplashPreloadManager", "BDASplashManager", "BDASplashConfig",
        "BDASplashView", "ISLandAdManager", "EVAAdManager", "EVAAdManagerEvent",
    };
    static const char *cfgSel[]  = { "parseConfig", "setConfig", "updateConfig",
                                     "loadConfig", "configWith", "setupWithConfig" };
    static const char *failSel[] = { "onAdShowFailed", "adDidFailToShow", "showFailed",
                                     "onShowFailed", "adShowFailed", "didFailToShow" };
    static const char *showSel[] = { "show", "showAd", "showSplashAd", "showRewardVideoAd" };

    int ncfg = (int)(sizeof(cfgClasses) / sizeof(cfgClasses[0]));
    for (int i = 0; i < ncfg; i++) {
        Class c = objc_getClass(cfgClasses[i]);
        if (!c) continue;

        if (!gCfgSlot.orig &&
            QSNHookOne(c, cfgSel, (int)(sizeof(cfgSel)/sizeof(cfgSel[0])),
                       &gCfgSlot, (IMP)qsn_cfg_patch, "CFG"))
            gHookCfg++;

        if (!gFailSlot.orig &&
            QSNHookOne(c, failSel, (int)(sizeof(failSel)/sizeof(failSel[0])),
                       &gFailSlot, (IMP)qsn_fail_reason, "FAIL"))
            gHookFail++;

        if (!gShowSlot.orig && QSNContains(cfgClasses[i], "Splash")) {
            if (QSNHookOne(c, showSel, (int)(sizeof(showSel)/sizeof(showSel[0])),
                           &gShowSlot, (IMP)qsn_show_proxy, "SHOW"))
                gHookShow++;
        }
    }

    QSNLog(@"HOOKSUM|cfg=%d|fail=%d|show=%d|miss=%d", gHookCfg, gHookFail, gHookShow, gMiss);
}

/* ---- 方法表全量 dump：拿真实入口用 ---- */
static void QSNDumpMethods(void) {
    int total = objc_getClassList(NULL, 0);
    if (total <= 0) return;
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)total);
    if (!list) return;
    int got = objc_getClassList(list, total);

    int dumped = 0;
    for (int i = 0; i < got && dumped < 220; i++) {
        const char *cn = class_getName(list[i]);
        if (!cn || !*cn) continue;
        /* 只 dump 广告/开屏/奖励相关，避免刷爆 syslog */
        if (!(QSNContains(cn, "Splash") || QSNContains(cn, "AdManager") ||
              QSNContains(cn, "Reward") || QSNContains(cn, "Insert") ||
              QSNContains(cn, "EVAAd") || QSNContains(cn, "ISLand")))
            continue;

        unsigned int cnt = 0;
        Method *ms = class_copyMethodList(list[i], &cnt);
        if (!ms) continue;
        for (unsigned int j = 0; j < cnt && dumped < 220; j++) {
            const char *sn = sel_getName(method_getName(ms[j]));
            const char *enc = method_getTypeEncoding(ms[j]);
            QSNLog(@"M|%s|%s|%s", cn, sn, enc ? enc : "-");
            dumped++;
        }
        free(ms);
    }
    free(list);
    QSNLog(@"DUMP|lines=%d", dumped);
}

/* ================= 闸门兜底 ================= */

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
            if (!ms) continue;
            for (unsigned int j = 0; j < cnt; j++) {
                const char *sn = sel_getName(method_getName(ms[j]));
                if (!QSNIsGateSel(sn)) continue;
                const char *enc = method_getTypeEncoding(ms[j]);
                char ret = (enc && *enc) ? enc[0] : 0;
                int argc = QSNArgCount(enc);
                /* 只打无参 BOOL 判定，有参的一律不动 */
                if ((ret == 'B' || ret == 'c') && argc == 0) {
                    method_setImplementation(ms[j], (IMP)qsn_gate_NO);
                    [gLock lock]; gGate++; [gLock unlock];
                    QSNLog(@"GATE|%s|%s", cn, sn);
                }
            }
            free(ms);
        }
    }
    free(list);
    QSNLog(@"GATESUM|patched=%d", gGate);
}

/* ================= 15 秒兜底 ================= */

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
    QSNLog(@"SUM|adPages=%d|seeks=%d|mute=%d|dims=%d|gate=%d|swept=%d",
           gAdPages, gSeeks, gMute, gDims, gGate, gSwept);
}

/* ================= 入口 ================= */

__attribute__((constructor)) static void QSNInit(void) {
    gLock = [NSLock new];
    QSNLog(@"BOOT|%@|bundle=%s", QSN_VER,
           [[[NSBundle mainBundle] bundleIdentifier] UTF8String]);

    /* 1.5s：后台 dump 方法表 + 反射装 hook */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(QSN_HOOK_DELAY * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            QSNDumpMethods();
            QSNInstallHooks();
        }
    });

    /* 8s：开始看护（加速播完 + 静音） */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(QSN_WATCH_DELAY * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        gWatchOn = YES;
        QSNLog(@"WATCH|on");
        QSNTick();
    });

    /* 10s：闸门兜底 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(QSN_GATE_DELAY * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool { QSNPatchGates(); }
    });

    /* 15s：兜底强拆 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(QSN_SWEEP_DELAY * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ QSNHardSweep(); });
}
