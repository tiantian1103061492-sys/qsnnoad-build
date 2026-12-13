#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

/*
 * QSNNoAd v2.2 —— 加载层 + 展示层双断，另加 UI 清扫
 *
 * v2.1 实测数据：hooked=2  seen=2  show=24  skip=0  pass=2
 *   → 加载层只命中 2 个（-preload / +preload），广告照样播；
 *   → 报告里 24 条 "未动" 就是真正画广告的那一层：
 *      BDASplashBaseView -show / -play
 *      BDASplashMaterialBaseView -play
 *      BDASplashMaterialVideoContainer -play
 *      BDASplashBaseVideoView -play
 *      BDASplashTwistView -show / BDASplashEnhanceSlideView -show ...
 *   素材有本地缓存时，断加载无效，必须断展示。
 *
 * v2.2 三层：
 *   1) 加载层：preload / loadAd / startLoad 系列，返回空（保留）
 *   2) 展示层：show / play / render 系列，替换成「立刻隐藏自身 + 拆掉所在广告 VC」
 *      —— 不是简单 no-op，否则会留一层黑屏挡着界面
 *   3) 清扫：主线程每 0.6s 遍历一次视图树，凡类名命中广告关键词的视图直接摘掉，
 *      并把栈顶的广告 VC dismiss 掉（兜住没走方法调用的路径）
 *
 * 全部用 method_setImplementation 只改 Method 里的 IMP 指针，不碰代码段；
 * 只取 class_copyMethodList 本类自实现，继承的一律跳过。
 */

#define QSN_LOADER_N 8
#define QSN_SHOW_N   13

static NSMutableString *gLog = nil;
static NSLock *gLock = nil;
static NSMutableSet *gDone = nil;
static int gHooked = 0, gSeen = 0, gShowSeen = 0, gPass = 0, gSkipped = 0, gSwept = 0;
static UITextView *gTV = nil;

static const char *kLoaders[QSN_LOADER_N] = {
    "preload", "preloadAd", "loadAd", "loadAd:",
    "loadSplashAd", "startLoad", "loadFullScreenAd", "loadRewardVideoAd",
};

static const char *kShows[QSN_SHOW_N] = {
    "show", "showAd", "showAd:", "showInView:", "showInView:duration:",
    "showFromRootViewController:", "showAdFromRootViewController:",
    "play", "playAd", "startPlay", "render", "startRender", "display",
};

/* 只认汽水/字节这套真实命名，避免误伤通用业务类 */
static BOOL QSNIsAdClass(const char *cn) {
    if (!cn || !*cn) return NO;
    static const char *kw[] = {
        "BDASplash", "BDAAd", "ISLandAd", "EVAAd", "SCFCompanionAdvertiser",
        "BUAd", "BUSplash", "BUNative", "BURewarded", "ABU", "GroMore", "GMAD",
        "Pangle", "CSJ", "KSAd", "GDTMob", "TSKPPOFAdFeed", "AdView", "AdManager",
        "RewardVideo", "BDReward", "ExpressReward", "MannorAd",
    };
    for (size_t i = 0; i < sizeof(kw) / sizeof(kw[0]); i++)
        if (strstr(cn, kw[i])) return YES;
    return NO;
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

static UIViewController *QSNTopVC(void) {
    UIViewController *vc = QSNKeyWindow().rootViewController;
    int guard = 0;
    while (vc.presentedViewController && guard++ < 32) vc = vc.presentedViewController;
    return vc;
}

/* 立刻隐藏自身，并把包着它的广告 VC 拆掉（不做这一步会留一层黑屏） */
static void QSNHideAd(id self) {
    if (!self) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            if ([self isKindOfClass:[UIView class]]) {
                UIView *v = (UIView *)self;
                if (v != gTV) { [v setHidden:YES]; [v removeFromSuperview]; }
            }
            UIViewController *vc = nil;
            if ([self isKindOfClass:[UIViewController class]]) {
                vc = (UIViewController *)self;
            } else if ([self isKindOfClass:[UIView class]]) {
                UIResponder *r = [(UIView *)self nextResponder];
                int guard = 0;
                while (r && guard++ < 64) {
                    if ([r isKindOfClass:[UIViewController class]]) { vc = (UIViewController *)r; break; }
                    r = [r nextResponder];
                }
            }
            if (!vc) vc = QSNTopVC();
            if (vc && vc.presentingViewController) {
                [vc dismissViewControllerAnimated:NO completion:nil];
            }
            [gLock lock]; gSwept++; [gLock unlock];
        }
    });
}

static void qsn_show_v(id self, SEL _cmd) { QSNHideAd(self); }
static id   qsn_show_0(id self, SEL _cmd) { QSNHideAd(self); return nil; }

/* 取「本类自己实现」的方法，继承的不返回 */
static Method QSNOwnMethod(Class c, SEL sel, BOOL isClassMethod) {
    Class target = isClassMethod ? object_getClass((id)c) : c;
    if (!target) return NULL;
    unsigned int cnt = 0;
    Method *ms = class_copyMethodList(target, &cnt);
    Method found = NULL;
    for (unsigned int i = 0; i < cnt; i++) {
        if (method_getName(ms[i]) == sel) { found = ms[i]; break; }
    }
    if (ms) free(ms);
    return found;
}

static BOOL QSNClaim(Method m) {
    NSValue *k = [NSValue valueWithPointer:(void *)m];
    BOOL fresh = NO;
    [gLock lock];
    if (![gDone containsObject:k]) { [gDone addObject:k]; fresh = YES; }
    [gLock unlock];
    return fresh;
}

static void QSNPatchClass(Class c) {
    const char *cn = class_getName(c);

    for (int cm = 0; cm < 2; cm++) {
        /* 1) 加载层：返回空 */
        for (int i = 0; i < QSN_LOADER_N; i++) {
            Method m = QSNOwnMethod(c, sel_registerName(kLoaders[i]), cm == 1);
            if (!m) continue;
            const char *enc = method_getTypeEncoding(m);
            if (!enc || !*enc) continue;
            char ret = enc[0];

            [gLock lock]; gSeen++; [gLock unlock];
            if (!QSNClaim(m)) continue;
            if (ret != 'v' && ret != 'B' && ret != 'c') {
                [gLock lock]; gSkipped++; [gLock unlock];
                continue;
            }
            method_setImplementation(m, (ret == 'v') ? (IMP)qsn_show_v : (IMP)qsn_show_0);
            [gLock lock]; gHooked++; [gLock unlock];
            [gLock lock];
            if (gLog.length < 4000) [gLog appendFormat:@"★%c load %s -%s %s\n", cm ? '+' : '-', cn, kLoaders[i], enc];
            [gLock unlock];
        }

        /* 2) 展示层：隐藏自身 + 拆 VC */
        for (int i = 0; i < QSN_SHOW_N; i++) {
            Method m = QSNOwnMethod(c, sel_registerName(kShows[i]), cm == 1);
            if (!m) continue;
            const char *enc = method_getTypeEncoding(m);
            if (!enc || !*enc) continue;
            char ret = enc[0];

            [gLock lock]; gShowSeen++; [gLock unlock];
            if (!QSNClaim(m)) continue;
            if (ret == 'v') {
                method_setImplementation(m, (IMP)qsn_show_v);
            } else if (ret == '@' || ret == 'B' || ret == 'c' || ret == 'q' || ret == 'i' || ret == 'Q') {
                method_setImplementation(m, (IMP)qsn_show_0);
            } else {
                [gLock lock]; gSkipped++; [gLock unlock];
                continue;
            }
            [gLock lock]; gHooked++; [gLock unlock];
            [gLock lock];
            if (gLog.length < 4000) [gLog appendFormat:@"★%c show %s -%s %s\n", cm ? '+' : '-', cn, kShows[i], enc];
            [gLock unlock];
        }
    }
}

static void QSNScan(void) {
    int total = objc_getClassList(NULL, 0);
    if (total <= 0) return;
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)total);
    if (!list) return;
    int got = objc_getClassList(list, total);

    for (int i = 0; i < got; i++) {
        Class c = list[i];
        const char *cn = class_getName(c);
        if (!cn || !*cn) continue;
        if (QSNIsAdClass(cn)) QSNPatchClass(c);
    }
    free(list);
    [gLock lock]; gPass++; [gLock unlock];
}

/* ---------- UI 清扫 ---------- */

static void QSNSweepTree(UIView *v, int depth, NSMutableArray *hits) {
    if (!v || depth > 12 || hits.count > 200) return;
    if (v == gTV) return;
    const char *cn = object_getClassName(v);
    if (QSNIsAdClass(cn)) { [hits addObject:v]; return; }
    for (UIView *s in v.subviews) QSNSweepTree(s, depth + 1, hits);
}

static void QSNSweepTick(int remain) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            UIWindow *w = QSNKeyWindow();
            if (w) {
                NSMutableArray *hits = [NSMutableArray array];
                QSNSweepTree(w, 0, hits);
                for (UIView *v in hits) {
                    [v setHidden:YES];
                    [v removeFromSuperview];
                    [gLock lock]; gSwept++; [gLock unlock];
                }
                /* 栈顶如果还是广告 VC，直接拆 */
                UIViewController *vc = w.rootViewController;
                int guard = 0;
                while (vc && guard++ < 32) {
                    const char *cn = object_getClassName(vc);
                    if (QSNIsAdClass(cn) && vc.presentingViewController) {
                        [vc dismissViewControllerAnimated:NO completion:nil];
                        [gLock lock]; gSwept++; [gLock unlock];
                        break;
                    }
                    if (!vc.presentedViewController) break;
                    vc = vc.presentedViewController;
                }
            }
            if (remain > 1) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{ QSNSweepTick(remain - 1); });
            }
        }
    });
}

/* ---------- 报告 ---------- */

static void QSNRender(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *w = QSNKeyWindow();
        if (!w) return;
        if (!gTV) {
            gTV = [[UITextView alloc] initWithFrame:
                   CGRectMake(6, 60, w.bounds.size.width - 12, w.bounds.size.height * 0.30)];
            gTV.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.85];
            gTV.textColor = [UIColor whiteColor];
            gTV.font = [UIFont monospacedSystemFontOfSize:8.0 weight:UIFontWeightRegular];
            gTV.editable = NO;
            gTV.layer.cornerRadius = 8;
            gTV.clipsToBounds = YES;
            UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:gTV action:@selector(removeFromSuperview)];
            [gTV addGestureRecognizer:tap];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ [gTV removeFromSuperview]; });
        }
        if (gTV.superview != w) { [gTV removeFromSuperview]; [w addSubview:gTV]; }

        [gLock lock];
        NSString *head = [NSString stringWithFormat:
            @"QSN v2.2 hook=%d show=%d sweep=%d pass=%d skip=%d\n点一下关闭\n",
            gHooked, gShowSeen, gSwept, gPass, gSkipped];
        gTV.text = [head stringByAppendingString:(gLog.length ? gLog : @"(no ad class)\n")];
        [gLock unlock];
    });
}

__attribute__((constructor)) static void QSNInit(void) {
    gLog = [NSMutableString new];
    gLock = [NSLock new];
    gDone = [NSMutableSet new];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool { QSNScan(); }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool { QSNScan(); }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool { QSNScan(); }
    });

    /* 清扫：0.6s 一次，前 20 秒持续 34 次，之后交给 20s 补扫后的长尾 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ QSNSweepTick(34); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ QSNSweepTick(30); });

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ QSNRender(); });
}
