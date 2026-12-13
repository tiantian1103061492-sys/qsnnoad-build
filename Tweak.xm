#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

/*
 * QSNNoAd v2.1 —— 放弃机器码 patch，改 Method 换指针（只换本类自己的 Method）
 *
 * v2.0 闪退原因判定（两条同时存在）：
 *   A) MSHookFunction 是直接把原 IMP 的机器码头几个字节改成跳转。0.45s 时汽水
 *      正在跑启动链，另一条线程可能正执行被改写的函数体 —— 改的瞬间就 SIGSEGV/SIGBUS，
 *      表现就是直接闪退，连报告都来不及画。
 *   B) class_getInstanceMethod() 对「子类没重写」的方法会返回父类的 Method，
 *      对它设 IMP 会连带改掉父类（= 改了整个继承链），这是 v1.8 那类崩溃的同源问题。
 *
 * v2.1 改法：
 *   1) 只用 method_setImplementation 改 Method 结构里的 IMP 指针，
 *      完全不碰可执行代码段 —— 正在跑的线程继续跑老代码，不会崩。
 *   2) 只用 class_copyMethodList() 取「本类自己实现」的方法；
 *      继承来的直接跳过，绝不改父类。
 *   3) 只断加载层（preload 系列 / load 系列 / startLoad），不碰 show/play/render/start。
 */

#define QSN_LOADER_N 8
#define QSN_SHOW_N   8

static NSMutableString *gLog = nil;
static NSLock *gLock = nil;
static int gHooked = 0, gSeen = 0, gShowSeen = 0, gPass = 0, gSkipped = 0;
static UITextView *gTV = nil;

static char qsn_ret0(id self, SEL _cmd) { return 0; }
static void qsn_retvoid(id self, SEL _cmd) { }

static const char *kLoaders[QSN_LOADER_N] = {
    "preload", "preloadAd", "loadAd", "loadAd:",
    "loadSplashAd", "startLoad", "loadFullScreenAd", "loadRewardVideoAd",
};

static const char *kShows[QSN_SHOW_N] = {
    "showAdFromRootViewController:", "showFromRootViewController:",
    "showAd", "show", "play", "startPlay", "render", "start",
};

/* 只认汽水/字节这套真实命名，避免误伤通用业务类 */
static BOOL QSNIsAdClass(const char *cn) {
    static const char *kw[] = {
        "BDASplash", "ISLandAd", "EVAAd", "SCFCompanionAdvertiser",
        "BUNative", "BUAd", "BUSplash", "ABU", "GroMore", "GMAD",
        "Pangle", "CSJ", "KSAd", "GDTMob", "TSKPPOFAdFeed",
    };
    for (size_t i = 0; i < sizeof(kw) / sizeof(kw[0]); i++)
        if (strstr(cn, kw[i])) return YES;
    return NO;
}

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

            if (ret != 'v' && ret != 'B' && ret != 'c') {
                [gLock lock]; gSkipped++; [gLock unlock];
                continue;
            }
            IMP old = method_getImplementation(m);
            if (!old) continue;

            method_setImplementation(m, (ret == 'v') ? (IMP)qsn_retvoid : (IMP)qsn_ret0);

            [gLock lock]; gHooked++; [gLock unlock];
            [gLock lock];
            if (gLog.length < 5000) [gLog appendFormat:@"★ %c%s -%s %s\n", cm ? '+' : '-', cn, kLoaders[i], enc];
            [gLock unlock];
        }
    }

    /* 展示层只统计，交给下一版决定是否要断 */
    for (int i = 0; i < QSN_SHOW_N; i++) {
        SEL sel = sel_registerName(kShows[i]);
        if (QSNOwnMethod(c, sel, NO) || QSNOwnMethod(c, sel, YES)) {
            [gLock lock];
            gShowSeen++;
            if (gLog.length < 5000) [gLog appendFormat:@"→ %s -%s 未动\n", cn, kShows[i]];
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
            gTV = [[UITextView alloc] initWithFrame:
                   CGRectMake(8, 70, w.bounds.size.width - 16, w.bounds.size.height * 0.5)];
            gTV.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.88];
            gTV.textColor = [UIColor whiteColor];
            gTV.font = [UIFont monospacedSystemFontOfSize:9.5 weight:UIFontWeightRegular];
            gTV.editable = NO;
            gTV.layer.cornerRadius = 10;
            gTV.clipsToBounds = YES;
            UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:gTV action:@selector(removeFromSuperview)];
            [gTV addGestureRecognizer:tap];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(240 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [gTV removeFromSuperview];
            });
        }
        if (gTV.superview != w) { [gTV removeFromSuperview]; [w addSubview:gTV]; }

        [gLock lock];
        NSString *head = [NSString stringWithFormat:
            @"QSN v2.1 hooked=%d seen=%d show=%d skip=%d pass=%d\n", gHooked, gSeen, gShowSeen, gSkipped, gPass];
        gTV.text = [head stringByAppendingString:(gLog.length ? gLog : @"(no ad class)\n")];
        [gLock unlock];
    });
}

__attribute__((constructor)) static void QSNInit(void) {
    gLog = [NSMutableString new];
    gLock = [NSLock new];

    /* 1.2s：启动链已过、开屏 preload 尚未落定，且只改指针不动代码段，安全 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool { QSNScan(); }
    });
    /* 8s / 25s 补扫晚注册的类 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool { QSNScan(); }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool { QSNScan(); }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(14.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ QSNRender(); });
}
