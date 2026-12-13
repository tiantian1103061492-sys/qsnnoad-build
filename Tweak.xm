#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#import <substrate.h>

/*
 * QSNNoAd v1.9 —— 早启动多轮扫描 + 候选类全量探针
 *
 * v1.8 教训：8 秒后才扫描，开屏广告早在 3-5 秒就播完了，即使 hook 成功也看不到效果。
 * v1.9 改法：
 *   1) 0.6s / 2s / 5s / 12s / 30s 五轮扫描，晚注册的广告类照样补 hook。
 *   2) hook 只认严格广告关键词（避免误伤），但报告里 dump 宽口径候选类名，
 *      让我能看到汽水真实业务类（Luna* / Splash* / Launch*）到底怎么调广告。
 *   3) 报告视图每轮跟着 key window 走（开屏窗口换掉后不会跟着消失）。
 */

#define QSN_SEL_COUNT 22
#define QSN_MAX_LINE  140

static NSMutableString *gLog = nil;
static NSMutableSet *gDone = nil;
static int gHooked = 0;
static int gSeen = 0;
static int gPass = 0;
static UITextView *gTV = nil;

static char qsn_ret0(id self, SEL _cmd) { return 0; }
static void qsn_retvoid(id self, SEL _cmd) { }

static const char *kSelectors[QSN_SEL_COUNT] = {
    /* 展示入口 */
    "showAdFromRootViewController:",
    "showAdFromRootViewController:ritScene:ritSceneDescribe:",
    "showFromRootViewController:",
    "showWithRootViewController:",
    "showAd",
    "show",
    "presentAd",
    /* 加载入口 */
    "loadAd",
    "loadAd:",
    "loadAdWithRequest:",
    "loadSplashAd",
    "loadFullScreenAd",
    "loadRewardVideoAd",
    "loadInterstitialAd",
    "startLoad",
    "preload",
    "preloadAd",
    "start",
    /* 播放 */
    "startPlay",
    "play",
    "playAd",
    "render",
};

/* 严格广告关键词：只有命中的类才会被真 hook */
static BOOL QSNIsAdClass(const char *cn) {
    if (!cn || !*cn) return NO;
    static const char *kw[] = {
        "BUNative", "BUAd", "BUSplash", "BURewarded", "BUInterstitial", "BUFullscreen",
        "ABU", "GroMore", "GMAD", "Pangle", "CSJ", "TTAd", "BDAd", "KSAd", "GDTMob",
        "SplashAd", "RewardVideo", "InterstitialAd", "FullscreenVideo", "ExpressAd",
        "NativeAd", "AdSlot", "AdManager", "AdLoader", "AdView", "RewardedAd",
        "UnifiedAd", "AdnSDK", "AdSDK", "BannerAd", "AdProvider", "AdDelegate",
    };
    for (size_t i = 0; i < sizeof(kw) / sizeof(kw[0]); i++) {
        if (strstr(cn, kw[i])) return YES;
    }
    return NO;
}

/* 宽口径关键词：只记录不 hook，用来暴露汽水自己的广告业务类 */
static BOOL QSNIsAdCandidate(const char *cn) {
    if (!cn || !*cn) return NO;
    static const char *kw[] = {
        "Splash", "Launch", "Advert", "Ad", "Promo", "Banner", "Popup", "Interstitial",
        "Reward", "Luna", "Feed", "Insert", "Guide", "Welcome",
    };
    for (size_t i = 0; i < sizeof(kw) / sizeof(kw[0]); i++) {
        if (strstr(cn, kw[i])) return YES;
    }
    return NO;
}

static BOOL QSNIsSystemClass(const char *cn) {
    static const char *sys[] = {
        "UIView", "UIViewController", "UIWindow", "UIApplication", "UILabel",
        "UIButton", "UIAlertController", "UIAlertAction", "NSObject",
        "UINavigationController", "UITabBarController", "UIResponder", "CALayer",
        "UIScene", "UIWindowScene", "UIStoryboard", "UIViewControllerTransitioning",
    };
    for (size_t i = 0; i < sizeof(sys) / sizeof(sys[0]); i++) {
        if (strcmp(cn, sys[i]) == 0) return YES;
    }
    return NO;
}

static void QSNLogLine(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    if (gLog.length < 12000) [gLog appendString:s];
}

static void QSNDumpImages(void) {
    uint32_t n = _dyld_image_count();
    int hits = 0;
    for (uint32_t i = 0; i < n; i++) {
        const char *nm = _dyld_get_image_name(i);
        if (!nm) continue;
        if (strstr(nm, "BUAdSDK") || strstr(nm, "ABUAdSDK") || strstr(nm, "GroMore") ||
            strstr(nm, "Pangle") || strstr(nm, "CSJ") || strstr(nm, "KSAdSDK") ||
            strstr(nm, "GDTMob") || strstr(nm, "BUFoundation")) {
            const char *base = strrchr(nm, '/');
            base = base ? base + 1 : nm;
            QSNLogLine(@"IMG %s\n", base);
            if (++hits > 12) break;
        }
    }
    if (!hits) QSNLogLine(@"IMG (none: 广告 SDK 未以独立 image 加载)\n");
}

/* 对单个 Method 打补丁；返回 YES 表示本次新增 hook */
static BOOL QSNPatchMethod(Class c, SEL sel, BOOL isClassMethod) {
    Method m = isClassMethod ? class_getClassMethod(c, sel) : class_getInstanceMethod(c, sel);
    if (!m) return NO;

    const char *enc = method_getTypeEncoding(m);
    if (!enc || !*enc) return NO;
    char ret = enc[0];

    gSeen++;

    if (ret != 'v' && ret != 'B' && ret != 'c') {
        if (gLog.length < 9000) QSNLogLine(@"! %c%s -%s ret=%c\n", isClassMethod ? '+' : '-', class_getName(c), sel_getName(sel), ret);
        return NO;
    }

    IMP orig = method_getImplementation(m);
    if (!orig) return NO;

    NSNumber *key = @((uintptr_t)orig);
    if ([gDone containsObject:key]) return NO;

    void *old = NULL;
    if (ret == 'v') MSHookFunction((void *)orig, (void *)qsn_retvoid, &old);
    else            MSHookFunction((void *)orig, (void *)qsn_ret0, &old);

    [gDone addObject:key];
    gHooked++;
    if (gLog.length < 9000) QSNLogLine(@"★ %c%s -%s %s\n", isClassMethod ? '+' : '-', class_getName(c), sel_getName(sel), enc);
    return YES;
}

static void QSNScan(void) {
    if (!gLog) gLog = [NSMutableString new];
    if (!gDone) gDone = [NSMutableSet new];
    gPass++;

    int total = objc_getClassList(NULL, 0);
    if (total <= 0) { QSNLogLine(@"no class list\n"); return; }
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)total);
    if (!list) return;
    int got = objc_getClassList(list, total);

    int dumped = 0;

    for (int i = 0; i < got; i++) {
        Class c = list[i];
        const char *cn = class_getName(c);
        if (!cn || !*cn) continue;
        if (QSNIsSystemClass(cn)) continue;

        BOOL ad = QSNIsAdClass(cn);

        for (int k = 0; k < QSN_SEL_COUNT; k++) {
            SEL sel = sel_registerName(kSelectors[k]);
            BOOL hasInst = class_getInstanceMethod(c, sel) != NULL;
            BOOL hasCls  = class_getClassMethod(c, sel) != NULL;
            if (!hasInst && !hasCls) continue;

            if (ad) {
                if (hasInst) QSNPatchMethod(c, sel, NO);
                if (hasCls)  QSNPatchMethod(c, sel, YES);
            } else if (dumped < QSN_MAX_LINE && QSNIsAdCandidate(cn)) {
                QSNLogLine(@"· %s %s%s\n", cn, hasInst ? "-" : "", sel_getName(sel));
                dumped++;
            }
        }
    }
    free(list);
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
    UIWindow *w = QSNKeyWindow();
    if (!w) return;

    if (!gTV) {
        gTV = [[UITextView alloc] initWithFrame:CGRectInset(w.bounds, 8, 46)];
        gTV.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.90];
        gTV.textColor = [UIColor whiteColor];
        gTV.font = [UIFont monospacedSystemFontOfSize:9.0 weight:UIFontWeightRegular];
        gTV.editable = NO;
        gTV.layer.cornerRadius = 10;
        gTV.clipsToBounds = YES;
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:gTV action:@selector(removeFromSuperview)];
        [gTV addGestureRecognizer:tap];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(300 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [gTV removeFromSuperview];
        });
    }
    if (gTV.superview != w) {
        [gTV removeFromSuperview];
        gTV.frame = CGRectInset(w.bounds, 8, 46);
        [w addSubview:gTV];
    }
    NSString *head = [NSString stringWithFormat:
        @"QSN v1.9  hooked=%d  seen=%d  pass=%d\n※ ★=已拦截 ·=仅记录候选 !跳过\n",
        gHooked, gSeen, gPass];
    gTV.text = [head stringByAppendingString:(gLog.length ? gLog : @"(nothing)\n")];
}

__attribute__((constructor)) static void QSNInit(void) {
    /* 五轮：0.6s 抓启动期已注册的类，后续补抓延迟加载的 SDK */
    double delays[] = {0.6, 2.0, 5.0, 12.0, 30.0};
    for (int i = 0; i < 5; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[i] * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @autoreleasepool {
                QSNScan();
                if (i == 0) QSNDumpImages();
                QSNRender();
            }
        });
    }
}
