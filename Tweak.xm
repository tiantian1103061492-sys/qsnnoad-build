#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

/*
 * QSNNoAd v2.3 —— 调原方法 + 走 SDK 自己的跳过路径
 *
 * v2.2 实测：hook=17 show=32 sweep=2，结果「几秒黑屏 → 当前版本不安全」。
 * 两个致命错误：
 *   A) -show 的签名是 B16@0:8（返回 BOOL）。v2.2 直接返回 nil/NO，
 *      调用方判定「展示失败」→ 进异常分支。
 *   B) 把广告 VC 强行 dismiss，启动流程的完成回调永远不触发 → 超时 → 风控页。
 *
 * v2.3 路线：
 *   1) -show / -play / -render 一律**先调原实现**，原样返回它自己的返回值
 *      —— 启动链、完成回调、状态机全部保持原样，不制造任何异常。
 *   2) 调完立刻排队「跳过」：
 *      先试广告对象自己的 skip/close 选择器（走 SDK 正规收尾，回调会正常触发），
 *      再在栈顶广告 VC 的视图树里找标题含「跳过/关闭/skip」的控件，发 TouchUpInside。
 *   3) 上面都没成功才兜底：只 setHidden 把广告视图藏起来，
 *      **不 removeFromSuperview、不 dismiss** —— 让 SDK 自己的计时器正常收尾。
 *   4) 10 秒后才启用清扫（此时启动已完成）：那时出现的插屏/激励广告才做
 *      「摘视图 + 拆 VC」，不影响启动。
 *   5) 加载层 preload/loadAd 仍返回空（v2.1 实测不触发风控，保留）。
 *
 * 全程 method_setImplementation 只改 Method 的 IMP 指针，不碰代码段；
 * 只取 class_copyMethodList 本类自实现，继承跳过。
 */

#define QSN_LOADER_N 8
#define QSN_SHOW_N   13

static NSMutableString *gLog = nil;
static NSLock *gLock = nil;
static NSMutableSet *gDone = nil;
static NSMutableDictionary *gOrig = nil;
static int gHooked = 0, gSeen = 0, gShowSeen = 0, gPass = 0, gSkipTry = 0, gSkipOK = 0, gSwept = 0, gHidden = 0;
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

static const char *kSkipSels[] = {
    "skipAd", "skip", "closeAd", "close", "removeAd", "stopAd",
    "skipButtonClicked", "onSkip", "skipAdWithAnimation", "closeAdView",
    "dismissAd", "finishAd",
};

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

/* 沿继承链找我们记下的原实现 */
static IMP QSNOrigIMP(id self, SEL _cmd) {
    if (!self || !_cmd) return NULL;
    Class c = object_getClass(self);
    const char *sn = sel_getName(_cmd);
    IMP found = NULL;
    [gLock lock];
    int guard = 0;
    while (c && guard++ < 32) {
        NSString *k = [NSString stringWithFormat:@"%s|%s", class_getName(c), sn];
        NSValue *v = [gOrig objectForKey:k];
        if (v) { found = (IMP)[v pointerValue]; break; }
        c = class_getSuperclass(c);
    }
    [gLock unlock];
    return found;
}

/* ---------- 跳过 ---------- */

static BOOL QSNCallSkipSel(id obj) {
    if (!obj) return NO;
    for (size_t i = 0; i < sizeof(kSkipSels) / sizeof(kSkipSels[0]); i++) {
        SEL s = sel_registerName(kSkipSels[i]);
        if (![obj respondsToSelector:s]) continue;
        ((void (*)(id, SEL))objc_msgSend)(obj, s);
        return YES;
    }
    return NO;
}

static BOOL QSNFindSkipControl(UIView *v, int depth) {
    if (!v || depth > 14) return NO;
    NSString *txt = nil;
    if ([v isKindOfClass:[UIButton class]]) {
        UIButton *b = (UIButton *)v;
        txt = [b titleForState:UIControlStateNormal];
        if (!txt.length) txt = b.titleLabel.text;
    }
    if (!txt.length) txt = v.accessibilityLabel;
    if (txt.length) {
        NSString *low = [txt lowercaseString];
        if ([txt containsString:@"跳过"] || [txt containsString:@"关闭"] ||
            [low containsString:@"skip"] || [low containsString:@"close"]) {
            if ([v isKindOfClass:[UIControl class]]) {
                [(UIControl *)v sendActionsForControlEvents:UIControlEventTouchUpInside];
                return YES;
            }
        }
    }
    for (UIView *s in v.subviews) { if (QSNFindSkipControl(s, depth + 1)) return YES; }
    return NO;
}

static BOOL QSNTrySkipOnce(id obj) {
    [gLock lock]; gSkipTry++; [gLock unlock];
    BOOL did = NO;
    if (QSNCallSkipSel(obj)) did = YES;

    UIViewController *vc = QSNTopVC();
    if (vc) {
        if (!did && QSNCallSkipSel(vc)) did = YES;
        if (!did && QSNFindSkipControl(vc.view, 0)) did = YES;
    }
    if (!did && [obj isKindOfClass:[UIView class]]) {
        if (QSNFindSkipControl((UIView *)obj, 0)) did = YES;
    }
    if (did) { [gLock lock]; gSkipOK++; [gLock unlock]; }
    return did;
}

/* 兜底：只隐藏，不摘、不 dismiss —— SDK 自己的计时器能正常收尾 */
static void QSNHideAdViews(int depth, UIView *v) {
    if (!v || depth > 12) return;
    if (v == gTV) return;
    const char *cn = object_getClassName(v);
    if (cn && QSNIsAdClass(cn)) {
        [v setHidden:YES];
        [gLock lock]; gHidden++; [gLock unlock];
        return;
    }
    for (UIView *s in v.subviews) QSNHideAdViews(depth + 1, s);
}

static void QSNHideAdViewsInWindow(void) {
    UIWindow *w = QSNKeyWindow();
    if (w) QSNHideAdViews(0, w);
}

static void QSNScheduleSkip(id obj);

static void QSNRetrySkip(id obj, int remain) {
    if (QSNTrySkipOnce(obj)) return;
    if (remain > 1) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ QSNRetrySkip(obj, remain - 1); });
    } else {
        /* 三轮都没跳掉：藏起来，流程交给 SDK 自己收尾 */
        if ([obj isKindOfClass:[UIView class]] && (id)obj != gTV) [(UIView *)obj setHidden:YES];
        QSNHideAdViewsInWindow();
    }
}

static void QSNScheduleSkip(id obj) {
    if (!obj) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.20 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ QSNRetrySkip(obj, 4); });
}

/* ---------- 展示层：先调原实现，再跳过 ---------- */

static void qsn_show_v(id self, SEL _cmd) {
    IMP o = QSNOrigIMP(self, _cmd);
    if (o) ((void (*)(id, SEL))o)(self, _cmd);
    QSNScheduleSkip(self);
}
static BOOL qsn_show_B(id self, SEL _cmd) {
    IMP o = QSNOrigIMP(self, _cmd);
    BOOL r = o ? ((BOOL (*)(id, SEL))o)(self, _cmd) : YES;
    QSNScheduleSkip(self);
    return r;
}
static id qsn_show_obj(id self, SEL _cmd) {
    IMP o = QSNOrigIMP(self, _cmd);
    id r = o ? ((id (*)(id, SEL))o)(self, _cmd) : nil;
    QSNScheduleSkip(self);
    return r;
}

/* ---------- 打补丁 ---------- */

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

static void QSNStoreOrig(Class c, SEL sel, IMP old) {
    NSString *k = [NSString stringWithFormat:@"%s|%s", class_getName(c), sel_getName(sel)];
    [gLock lock];
    if (old && ![gOrig objectForKey:k]) gOrig[k] = [NSValue valueWithPointer:(void *)old];
    [gLock unlock];
}

static void QSNPatchClass(Class c) {
    const char *cn = class_getName(c);

    for (int cm = 0; cm < 2; cm++) {
        /* 1) 加载层：返回空（不调原实现） */
        for (int i = 0; i < QSN_LOADER_N; i++) {
            SEL sel = sel_registerName(kLoaders[i]);
            Method m = QSNOwnMethod(c, sel, cm == 1);
            if (!m) continue;
            const char *enc = method_getTypeEncoding(m);
            if (!enc || !*enc) continue;
            char ret = enc[0];

            [gLock lock]; gSeen++; [gLock unlock];
            if (!QSNClaim(m)) continue;
            if (ret != 'v' && ret != 'B' && ret != 'c') continue;

            QSNStoreOrig(c, sel, method_getImplementation(m));
            method_setImplementation(m, (ret == 'v') ? (IMP)qsn_show_v : (IMP)qsn_show_B);
            [gLock lock]; gHooked++; [gLock unlock];
            [gLock lock];
            if (gLog.length < 3500) [gLog appendFormat:@"★%c load %s -%s %s\n", cm ? '+' : '-', cn, kLoaders[i], enc];
            [gLock unlock];
        }

        /* 2) 展示层：先调原实现，再走跳过 */
        for (int i = 0; i < QSN_SHOW_N; i++) {
            SEL sel = sel_registerName(kShows[i]);
            Method m = QSNOwnMethod(c, sel, cm == 1);
            if (!m) continue;
            const char *enc = method_getTypeEncoding(m);
            if (!enc || !*enc) continue;
            char ret = enc[0];

            [gLock lock]; gShowSeen++; [gLock unlock];
            if (!QSNClaim(m)) continue;

            IMP repl = NULL;
            if (ret == 'v') repl = (IMP)qsn_show_v;
            else if (ret == 'B' || ret == 'c') repl = (IMP)qsn_show_B;
            else if (ret == '@') repl = (IMP)qsn_show_obj;
            if (!repl) continue;

            QSNStoreOrig(c, sel, method_getImplementation(m));
            method_setImplementation(m, repl);
            [gLock lock]; gHooked++; [gLock unlock];
            [gLock lock];
            if (gLog.length < 3500) [gLog appendFormat:@"★%c show %s -%s %s\n", cm ? '+' : '-', cn, kShows[i], enc];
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

/* ---------- 10 秒后的清扫（启动已完成，可以强硬） ---------- */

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
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)),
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
            @"QSN v2.3 hook=%d skipTry=%d skipOK=%d sweep=%d hid=%d pass=%d\n点一下关闭\n",
            gHooked, gSkipTry, gSkipOK, gSwept, gHidden, gPass];
        gTV.text = [head stringByAppendingString:(gLog.length ? gLog : @"(no ad class)\n")];
        [gLock unlock];
    });
}

__attribute__((constructor)) static void QSNInit(void) {
    gLog = [NSMutableString new];
    gLock = [NSLock new];
    gDone = [NSMutableSet new];
    gOrig = [NSMutableDictionary new];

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

    /* 清扫从 10s 开始，启动已完成，此时才允许摘视图/拆 VC */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ QSNSweepTick(40); });

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ QSNRender(); });
}
