#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <substrate.h>

/*
 * QSNNoAd v2.0 —— 先断广告素材，不动展示管线
 *
 * v1.9 线上实测反馈：hooked=0 seen=0 pass=3，代价是首次启动极卡、
 * 随后被汽水自己的「当前版本不安全」页拦下、还弹「网络出错」。
 * 判定：0.6s 在【主线程】对 ~3 万个类 × 22 选择器 × 实例/类方法做
 * objc 查找（约 130 万次），把启动握手拖到超时，风控/降级页因此触发。
 *
 * v1.9 的报告同时暴露了真实类名：汽水开屏走自研 BDASplash*、岛广告
 * ISLandAd*、EVAAdManager，都不含我原来的关键词，所以 hooked 恒为 0。
 *
 * v2.0 三条改法：
 *   1) 先做【字符串】筛类（30k 次 strstr，毫秒级），只对命中的广告类
 *      做 method lookup，主线程开销从百万次降到几百次。
 *   2) 只打【加载层】preload/loadAd/startLoad 等，不碰 show/play/render
 *      展示管线 —— 没有素材就放不出开屏，也不会卡死启动流程。
 *   3) 补关键词 BDASplash / ISLandAd / EVAAd；展示方法只统计不 hook，
 *      留给下一版按报告决定。
 */

#define QSN_LOADER_N 11
#define QSN_SHOW_N   12
#define QSN_CAND_MAX 40

static NSMutableString *gLog = nil;
static NSMutableSet *gDone = nil;
static NSLock *gLock = nil;
static int gHooked = 0, gSeen = 0, gShowSeen = 0, gPass = 0;
static UITextView *gTV = nil;
static NSMutableArray<NSString *> *gCand = nil;

static char qsn_ret0(id self, SEL _cmd) { return 0; }
static void qsn_retvoid(id self, SEL _cmd) { }

static const char *kLoaders[QSN_LOADER_N] = {
    "preload", "preloadAd", "loadAd", "loadAd:", "loadAdWithRequest:",
    "loadSplashAd", "loadFullScreenAd", "loadRewardVideoAd",
    "loadInterstitialAd", "startLoad", "loadAdData",
};

static const char *kShows[QSN_SHOW_N] = {
    "showAdFromRootViewController:", "showAdFromRootViewController:ritScene:ritSceneDescribe:",
    "showFromRootViewController:", "showWithRootViewController:", "showAd", "show",
    "presentAd", "startPlay", "play", "playAd", "render", "start",
};

/* 打补丁用的关键词（含 v1.9 报告里挖出来的真名） */
static BOOL QSNIsAdClass(const char *cn) {
    static const char *kw[] = {
        "BDASplash", "ISLandAd", "EVAAd", "SCFCompanionAdvertiser",
        "BUNative", "BUAd", "BUSplash", "BURewarded", "ABU", "GroMore",
        "GMAD", "Pangle", "CSJ", "TTAd", "BDAd", "KSAd", "GDTMob",
        "SplashAd", "RewardVideo", "InterstitialAd", "FullscreenVideo",
        "ExpressAd", "RewardedAd", "AdSDK", "BannerAd",
    };
    for (size_t i = 0; i < sizeof(kw) / sizeof(kw[0]); i++)
        if (strstr(cn, kw[i])) return YES;
    return NO;
}

static BOOL QSNIsCandidate(const char *cn) {
    static const char *kw[] = {
        "Splash", "Launch", "Advert", "Luna", "Banner", "Interstitial",
        "Reward", "Promo", "Popup", "ISLand", "EVA", "BDA",
    };
    for (size_t i = 0; i < sizeof(kw) / sizeof(kw[0]); i++)
        if (strstr(cn, kw[i])) return YES;
    return NO;
}

static void QSNAddLine(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    [gLock lock];
    if (gLog.length < 6000) [gLog appendString:s];
    [gLock unlock];
}

/* 只在已确认是广告类的 Class 上调，开销可控 */
static BOOL QSNPatchClass(Class c, BOOL dumpShow) {
    const char *cn = class_getName(c);
    BOOL any = NO;
    for (int i = 0; i < QSN_LOADER_N; i++) {
        SEL sel = sel_registerName(kLoaders[i]);
        for (int cm = 0; cm < 2; cm++) {
            Method m = cm ? class_getClassMethod(c, sel) : class_getInstanceMethod(c, sel);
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
            BOOL dup = [gDone containsObject:key];
            if (!dup) { [gDone addObject:key]; gHooked++; }
            [gLock unlock];
            if (dup) continue;
            void *old = NULL;
            if (ret == 'v') MSHookFunction((void *)orig, (void *)qsn_retvoid, &old);
            else            MSHookFunction((void *)orig, (void *)qsn_ret0, &old);
            QSNAddLine(@"★ %c%s -%s %s\n", cm ? '+' : '-', cn, kLoaders[i], enc);
            any = YES;
        }
    }
    if (dumpShow) {
        for (int i = 0; i < QSN_SHOW_N; i++) {
            SEL sel = sel_registerName(kShows[i]);
            if (class_getInstanceMethod(c, sel) || class_getClassMethod(c, sel)) {
                [gLock lock]; gShowSeen++; [gLock unlock];
                QSNAddLine(@"→ %s -%s (只记录未 hook)\n", cn, kShows[i]);
            }
        }
    }
    return any;
}

/* 字符串先筛，再进 objc：主线程可安全调用 */
static void QSNScan(BOOL fullDump) {
    int total = objc_getClassList(NULL, 0);
    if (total <= 0) return;
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)total);
    if (!list) return;
    int got = objc_getClassList(list, total);

    for (int i = 0; i < got; i++) {
        Class c = list[i];
        const char *cn = class_getName(c);
        if (!cn || !*cn) continue;

        if (QSNIsAdClass(cn)) {
            QSNPatchClass(c, NO);
        } else if (fullDump && QSNIsCandidate(cn)) {
            [gLock lock];
            if (gCand.count < QSN_CAND_MAX) [gCand addObject:[NSString stringWithUTF8String:cn]];
            [gLock unlock];
        }
    }
    free(list);
    [gLock lock]; gPass++; [gLock unlock];
}

static UIWindow *QSNKeyWindow(void) {
    UIWindow *fb = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if (![s isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in [(UIWindowScene *)s windows]) {
                if (!fb) fb = w;
                if (w.isKeyWindow) return w;
            }
        }
    }
    if (!fb) fb = [UIApplication sharedApplication].keyWindow;
    return fb;
}

static void QSNRender(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *w = QSNKeyWindow();
        if (!w) return;
        if (!gTV) {
            CGFloat h = w.bounds.size.height * 0.55;
            gTV = [[UITextView alloc] initWithFrame:CGRectMake(8, 60, w.bounds.size.width - 16, h)];
            gTV.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.88];
            gTV.textColor = [UIColor whiteColor];
            gTV.font = [UIFont monospacedSystemFontOfSize:9.0 weight:UIFontWeightRegular];
            gTV.editable = NO;
            gTV.scrollEnabled = YES;
            gTV.layer.cornerRadius = 10;
            gTV.clipsToBounds = YES;
            UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:gTV action:@selector(removeFromSuperview)];
            [gTV addGestureRecognizer:tap];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(240 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [gTV removeFromSuperview];
            });
        }
        if (gTV.superview != w) {
            [gTV removeFromSuperview];
            [w addSubview:gTV];
        }
        [gLock lock];
        NSMutableString *body = [NSMutableString stringWithFormat:
            @"QSN v2.0  hooked=%d  load=%d  show=%d  pass=%d\n※ 只断加载层，展示层未动\n",
            gHooked, gSeen, gShowSeen, gPass];
        [body appendString:(gLog.length ? gLog : @"(no ad class matched)\n")];
        if (gCand.count) {
            [body appendString:@"-- candidates --\n"];
            for (NSString *n in gCand) [body appendFormat:@"· %@\n", n];
        }
        [gLock unlock];
        gTV.text = body;
    });
}

__attribute__((constructor)) static void QSNInit(void) {
    gLog = [NSMutableString new];
    gDone = [NSMutableSet new];
    gCand = [NSMutableArray new];
    gLock = [NSLock new];

    /* 第一轮只做字符串筛类 + 少量 method lookup，主线程毫秒级 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ QSNScan(NO); });

    /* 后续轮次全部丢后台，不再拖累启动与网络握手 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool { QSNScan(YES); }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(18.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool { QSNScan(YES); QSNRender(); }
    });

    /* 报告放在开屏结束之后，不遮启动画面、不抢焦点 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(14.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ QSNRender(); });
}
