#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

/*
 * QSNNoAd v2.4 —— 隐藏代替跳过 + 关掉风控闸门
 *
 * 实测链路：
 *   v2.1 只 hook preload（2 个）        → 广告照播，不弹「不安全」
 *   v2.2 hide + dismiss VC + 返回 NO     → 黑屏 + 不安全
 *   v2.3 调原实现 + 走 SDK skip 选择器   → 不安全，连报告都没画出来
 * 结论：只要「开屏广告没被正常播完」，汽水就判环境异常。
 *       这是反广告屏蔽闸门，不是签名校验（v1.6/v1.7 零 hook 都正常）。
 *
 * v2.4 三条：
 *   1) 展示层 -show/-play/-render 先调原实现、原样返回 → 广告流程完整走完，
 *      曝光回调正常触发（闸门看不到「缺曝光」）；然后把广告视图 setHidden。
 *      **不调 skip、不 dismiss、不摘视图** —— 交给 SDK 自己的计时器收尾。
 *      代价是启动几秒黑屏，但不再弹「不安全」。
 *   2) 风控闸门：扫类名含 Block/Risk/Security/Safe/Guard/Tamper/Env/Detect 的类，
 *      把它们自己实现的 isBlock/isBlocked/isRisk/isUnsafe/isTampered/... 一律返回 NO。
 *      同时把这些类名和它们的方法名写进报告（供下一版精确定位）。
 *   3) 文本兜底：0.6s 一次扫视图树，发现 UILabel 文本含「不安全」「正规应用市场」
 *      就把所在 VC 拆掉 —— 万一闸门没关住，也不让它挡屏。
 *      20s 后才允许对全屏广告 VC 做强拆（启动已完成）。
 *
 * 全程 method_setImplementation 只改 Method 的 IMP 指针，不碰代码段。
 */

#define QSN_LOADER_N 8
#define QSN_SHOW_N   13

static NSMutableString *gLog = nil;
static NSLock *gLock = nil;
static NSMutableSet *gDone = nil;
static NSMutableDictionary *gOrig = nil;
static int gHooked = 0, gSeen = 0, gPass = 0, gHid = 0, gGate = 0, gRisk = 0, gSwept = 0;
static UITextView *gTV = nil;

/* 所有诊断都往 syslog 里吐一行 QSN|... ，PC 端 autotest.py 直接抓，
   不用再靠手机截图念数字 */
static void QSNLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"QSN|%@", s);
}

static void QSNLogRisk(UIViewController *vc, UIView *hit);
static void QSNLogInventory(void);
static void QSNLogViews(void);
static int gRiskLogged = 0;

static const char *kLoaders[QSN_LOADER_N] = {
    "preload", "preloadAd", "loadAd", "loadAd:",
    "loadSplashAd", "startLoad", "loadFullScreenAd", "loadRewardVideoAd",
};

static const char *kShows[QSN_SHOW_N] = {
    "show", "showAd", "showAd:", "showInView:", "showInView:duration:",
    "showFromRootViewController:", "showAdFromRootViewController:",
    "play", "playAd", "startPlay", "render", "startRender", "display",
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

/* 风控闸门类：名字里带这些词的 */
static BOOL QSNIsGateClass(const char *cn) {
    if (!cn || !*cn) return NO;
    static const char *kw[] = {
        "Block", "block", "Risk", "risk", "Security", "Security",
        "SafeMode", "Guard", "Tamper", "EnvCheck", "EnvDetect",
        "Detect", "Unsafe", "Illegal", "Jailbreak",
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

static UIViewController *QSNTopVC(void) __attribute__((unused));
static UIViewController *QSNTopVC(void) {
    UIViewController *vc = QSNTopWindow().rootViewController;
    int guard = 0;
    while (vc.presentedViewController && guard++ < 32) vc = vc.presentedViewController;
    return vc;
}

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

/* ---------- 展示层：调原实现 + 隐藏 ---------- */

static void QSNHideAdViews(UIView *v, int depth) {
    if (!v || depth > 12) return;
    if (v == gTV) return;
    const char *cn = object_getClassName(v);
    if (cn && QSNIsAdClass(cn)) {
        if (!v.isHidden) {
            [v setHidden:YES];
            [gLock lock]; gHid++; [gLock unlock];
        }
        return;
    }
    for (UIView *s in v.subviews) QSNHideAdViews(s, depth + 1);
}

static void QSNHideAdViewsNow(void) {
    UIWindow *w = QSNTopWindow();
    if (w) QSNHideAdViews(w, 0);
}

static void qsn_show_v(id self, SEL _cmd) {
    IMP o = QSNOrigIMP(self, _cmd);
    if (o) ((void (*)(id, SEL))o)(self, _cmd);
    QSNHideAdViewsNow();
}
static BOOL qsn_show_B(id self, SEL _cmd) {
    IMP o = QSNOrigIMP(self, _cmd);
    BOOL r = o ? ((BOOL (*)(id, SEL))o)(self, _cmd) : YES;
    QSNHideAdViewsNow();
    return r;
}
static id qsn_show_obj(id self, SEL _cmd) {
    IMP o = QSNOrigIMP(self, _cmd);
    id r = o ? ((id (*)(id, SEL))o)(self, _cmd) : nil;
    QSNHideAdViewsNow();
    return r;
}

/* ---------- 闸门：一律返回 NO ---------- */

static BOOL qsn_gate_B(id self, SEL _cmd) { return NO; }
static id   qsn_gate_obj(id self, SEL _cmd) { return nil; }

/* ---------- 方法工具 ---------- */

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
            if (gLog.length < 3000) [gLog appendFormat:@"★%c load %s -%s %s\n", cm ? '+' : '-', cn, kLoaders[i], enc];
            [gLock unlock];
        }

        for (int i = 0; i < QSN_SHOW_N; i++) {
            SEL sel = sel_registerName(kShows[i]);
            Method m = QSNOwnMethod(c, sel, cm == 1);
            if (!m) continue;
            const char *enc = method_getTypeEncoding(m);
            if (!enc || !*enc) continue;
            char ret = enc[0];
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
            if (gLog.length < 3000) [gLog appendFormat:@"★%c show %s -%s %s\n", cm ? '+' : '-', cn, kShows[i], enc];
            [gLock unlock];
        }
    }
}

/* 闸门类：dump 名字 + 方法名，并把 BOOL 判定打回 NO */
static void QSNPatchGate(Class c) {
    const char *cn = class_getName(c);

    [gLock lock];
    if (gLog.length < 3000) [gLog appendFormat:@"G %s\n", cn];
    [gLock unlock];

    for (int cm = 0; cm < 2; cm++) {
        Class target = cm ? object_getClass((id)c) : c;
        unsigned int cnt = 0;
        Method *ms = class_copyMethodList(target, &cnt);
        int dumped = 0;
        for (unsigned int i = 0; i < cnt; i++) {
            const char *sn = sel_getName(method_getName(ms[i]));
            const char *enc = method_getTypeEncoding(ms[i]);
            char ret = (enc && *enc) ? enc[0] : 0;

            [gLock lock];
            if (dumped < 6 && gLog.length < 3000)
                [gLog appendFormat:@"  %c[%s %s] %s\n", cm ? '+' : '-', cn, sn, enc ? enc : "?"];
            [gLock unlock];
            dumped++;

            if (!QSNIsGateSel(sn)) continue;
            if (!QSNClaim(ms[i])) continue;
            if (ret == 'B' || ret == 'c') {
                method_setImplementation(ms[i], (IMP)qsn_gate_B);
            } else if (ret == '@') {
                method_setImplementation(ms[i], (IMP)qsn_gate_obj);
            } else {
                continue;
            }
            [gLock lock]; gGate++; [gLock unlock];
        }
        if (ms) free(ms);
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
        else if (QSNIsGateClass(cn)) QSNPatchGate(c);
    }
    free(list);
    [gLock lock]; gPass++; [gLock unlock];
}

/* ---------- 文本兜底：找「不安全」页 ---------- */

static BOOL QSNHasRiskText(UIView *v, int depth, int *nodes) {
    if (!v || depth > 14) return NO;
    if (++(*nodes) > 2500) return NO;
    if (v == gTV) return NO;
    if ([v isKindOfClass:[UILabel class]] || [v isKindOfClass:[UITextView class]]) {
        NSString *t = [(UILabel *)v text];
        if (t.length && ([t containsString:@"不安全"] || [t containsString:@"正规应用市场"]))
            return YES;
    }
    for (UIView *s in v.subviews) if (QSNHasRiskText(s, depth + 1, nodes)) return YES;
    return NO;
}

static UIViewController *QSNOwningVC(UIView *v) {
    UIResponder *r = v;
    int guard = 0;
    while (r && guard++ < 64) {
        if ([r isKindOfClass:[UIViewController class]]) return (UIViewController *)r;
        r = [r nextResponder];
    }
    return nil;
}

static UIView *QSNFindRiskView(UIView *v, int depth, int *nodes) {
    if (!v || depth > 14) return NULL;
    if (++(*nodes) > 2500) return NULL;
    if (v == gTV) return NULL;
    int n2 = 0;
    if (QSNHasRiskText(v, 0, &n2)) return v;
    for (UIView *s in v.subviews) {
        UIView *f = QSNFindRiskView(s, depth + 1, nodes);
        if (f) return f;
    }
    return NULL;
}

static void QSNWatchTick(int remain, BOOL aggressive) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            /* 1) 广告视图持续压暗 */
            QSNHideAdViewsNow();

            /* 2) 风险页检测 */
            UIWindow *w = QSNTopWindow();
            if (w) {
                int nodes = 0;
                UIView *hit = QSNFindRiskView(w, 0, &nodes);
                if (hit) {
                    UIViewController *vc = QSNOwningVC(hit);
                    [gLock lock]; gRisk++; [gLock unlock];
                    if (!gRiskLogged) { gRiskLogged = 1; QSNLogRisk(vc, hit); }
                    if (vc && vc.presentingViewController) {
                        [vc dismissViewControllerAnimated:NO completion:nil];
                    } else if (vc && vc.view) {
                        [vc.view setHidden:YES];
                    } else {
                        [hit setHidden:YES];
                    }
                }
            }

            /* 3) 启动完成后的强拆（仅限全屏广告 VC） */
            if (aggressive && w) {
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
                               dispatch_get_main_queue(), ^{ QSNWatchTick(remain - 1, aggressive); });
            }
        }
    });
}

/* ---------- syslog 诊断 dump ---------- */

static void QSNLogInventory(void) {
    int total = objc_getClassList(NULL, 0);
    if (total <= 0) return;
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)total);
    if (!list) return;
    int got = objc_getClassList(list, total);
    int adN = 0, gateN = 0;
    for (int i = 0; i < got; i++) {
        Class c = list[i];
        const char *cn = class_getName(c);
        if (!cn || !*cn) continue;
        BOOL isAd = QSNIsAdClass(cn);
        BOOL isGate = isAd ? NO : QSNIsGateClass(cn);
        if (!isAd && !isGate) continue;

        NSMutableString *ms = [NSMutableString string];
        for (int cm = 0; cm < 2; cm++) {
            Class t = cm ? object_getClass((id)c) : c;
            unsigned int cnt = 0;
            Method *mm = class_copyMethodList(t, &cnt);
            int shown = 0;
            for (unsigned int k = 0; k < cnt && shown < 14; k++) {
                const char *sn = sel_getName(method_getName(mm[k]));
                const char *enc = method_getTypeEncoding(mm[k]);
                [ms appendFormat:@"%c%s(%s) ", cm ? '+' : '-', sn, enc ? enc : "?"];
                shown++;
            }
            if (mm) free(mm);
        }
        QSNLog(@"%@|%s|%@", isAd ? @"ADS" : @"GATE", cn, ms);
        if (isAd) adN++; else gateN++;
    }
    free(list);
    QSNLog(@"INV|ad=%d|gate=%d|hook=%d|hid=%d|gateHit=%d|risk=%d", adN, gateN, gHooked, gHid, gGate, gRisk);
}

static void QSNLogTree(UIView *v, int depth, int *n) {
    if (!v || depth > 8 || *n > 170) return;
    (*n)++;
    NSMutableString *pad = [NSMutableString string];
    for (int i = 0; i < depth; i++) [pad appendString:@"  "];
    QSNLog(@"VIEW|%@%s|hid=%d|a=%.2f", pad, object_getClassName(v),
           v.isHidden ? 1 : 0, (double)v.alpha);
    for (UIView *s in v.subviews) QSNLogTree(s, depth + 1, n);
}

static void QSNLogViews(void) {
    UIWindow *w = QSNTopWindow();
    if (!w) { QSNLog(@"VIEW|no-window"); return; }
    int n = 0;
    QSNLog(@"VIEW|ROOT|%s|rootVC=%s", object_getClassName(w),
           w.rootViewController ? object_getClassName(w.rootViewController) : "nil");
    QSNLogTree(w, 0, &n);
    QSNLog(@"VIEW|count=%d", n);
}

static void QSNLogRisk(UIViewController *vc, UIView *hit) {
    QSNLog(@"RISK|HIT|%s", hit ? object_getClassName(hit) : "?");
    Class c = vc ? [vc class] : Nil;
    NSMutableString *chain = [NSMutableString string];
    int g = 0;
    while (c && g++ < 12) {
        [chain appendFormat:@"%s<", class_getName(c)];
        c = class_getSuperclass(c);
    }
    QSNLog(@"RISK|VC|%s|CHAIN|%@", vc ? object_getClassName(vc) : "?", chain);
    if (vc) {
        unsigned int cnt = 0;
        Method *ms = class_copyMethodList([vc class], &cnt);
        NSMutableString *ml = [NSMutableString string];
        for (unsigned int i = 0; i < cnt && i < 36; i++)
            [ml appendFormat:@"%s ", sel_getName(method_getName(ms[i]))];
        if (ms) free(ms);
        QSNLog(@"RISK|VCMS|%@", ml);
    }
    UIWindow *w = QSNTopWindow();
    QSNLog(@"RISK|WIN|%s|ROOT|%s", w ? object_getClassName(w) : "?",
           (w && w.rootViewController) ? object_getClassName(w.rootViewController) : "?");
}

/* ---------- 报告 ---------- */

static void QSNRender(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *w = QSNTopWindow();
        if (!w) return;
        if (!gTV) {
            gTV = [[UITextView alloc] initWithFrame:
                   CGRectMake(6, 60, w.bounds.size.width - 12, w.bounds.size.height * 0.34)];
            gTV.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.86];
            gTV.textColor = [UIColor whiteColor];
            gTV.font = [UIFont monospacedSystemFontOfSize:7.5 weight:UIFontWeightRegular];
            gTV.editable = NO;
            gTV.layer.cornerRadius = 8;
            gTV.clipsToBounds = YES;
            UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:gTV action:@selector(removeFromSuperview)];
            [gTV addGestureRecognizer:tap];
        }
        if (gTV.superview != w) { [gTV removeFromSuperview]; [w addSubview:gTV]; }
        [w bringSubviewToFront:gTV];

        [gLock lock];
        NSString *head = [NSString stringWithFormat:
            @"QSN v2.5 hook=%d hid=%d gate=%d risk=%d sweep=%d pass=%d\n点一下关闭\n",
            gHooked, gHid, gGate, gRisk, gSwept, gPass];
        gTV.text = [head stringByAppendingString:(gLog.length ? gLog : @"(no ad class)\n")];
        [gLock unlock];
    });
}

__attribute__((constructor)) static void QSNInit(void) {
    gLog = [NSMutableString new];
    gLock = [NSLock new];
    gDone = [NSMutableSet new];
    gOrig = [NSMutableDictionary new];

    QSNLog(@"BOOT|v2.5|bundle=%s", [[[NSBundle mainBundle] bundleIdentifier] UTF8String]);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool { QSNScan(); }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool { QSNScan(); }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(18.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool { QSNScan(); }
    });

    /* 0.8s 起看护，前 40 次轻量（不拆 VC），之后 30 次允许强拆 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ QSNWatchTick(40, NO); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ QSNWatchTick(40, YES); });

    /* 报告早出，6s / 12s / 25s 各刷一次，且置顶到最上层窗口 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ QSNRender(); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ QSNRender(); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ QSNRender(); });

    /* syslog 诊断：视图树 + 类清单，PC 端自动抓 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ QSNLogViews(); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool { QSNLogInventory(); }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(14.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ QSNLogViews(); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(22.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool { QSNLogInventory(); }
    });
}
