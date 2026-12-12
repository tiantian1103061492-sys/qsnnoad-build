#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <substrate.h>

/*
 * QSNNoAd v1.3 - 汽水音乐去广告（低特征版）
 *
 * v1.2 触发了风控页「当前版本不安全」，反推结论：
 *   动态扫描确实命中并替换了真实广告类，但 MSHookMessageEx + imp_implementationWithBlock
 *   会把 Method 的 IMP 指针指向本 dylib 里的 block。
 *   RASP 只要 dladdr(IMP) 或对比原始 IMP，就知道该方法被劫持 -> 风控。
 *
 * v1.3 的改法：
 *   1) 不做 Method IMP 指针替换，改为对「原 IMP 的机器码」做 inline hook
 *      (MSHookFunction)。Method 的 IMP 指针保持不变，仍指向原镜像地址，
 *      dladdr / IMP 比对都通过。
 *   2) 扫描只做一次，且延迟到首次进入前台 6 秒后。v1.2 扫了 4 次、每次都
 *      对所有类调 class_getInstanceMethod（8 万次），这是典型「类枚举」特征。
 *   3) 先按类名过滤，只对名字里带 ad/Ad 的类做 method 探测，调用量降到几百次。
 *   4) 移除 UIApplication sendEvent: hook（高频核心方法，白给特征，且无用）。
 *   5) 报告不再用 UIAlertController，改为自绘半透明 UILabel 浮层，30 秒自动消失，
 *      点一下可关闭。避免 alert 层级被检测，也不再阻塞 App 操作。
 *   6) 移除全部静态 %hook：%hook 底层同样会改 IMP 指针，与 v1.3 目标冲突。
 */

static id QSNDelegate(id ad) {
    if (!ad) return nil;
    if (![ad respondsToSelector:@selector(delegate)]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(ad, @selector(delegate));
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

/* 一次投放被秒过：激励链路 + 关闭回调全发，谁响应就发谁 */
static void QSNBypass(id self) {
    id d = QSNDelegate(self);
    if (!d) return;
    // 激励
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdWillVisible:), self);
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdDidVisible:), self);
    QSNCall2(d, @selector(nativeExpressRewardedVideoAdDidPlayFinish:didFailWithError:), self, nil);
    QSNCall2B(d, @selector(nativeExpressRewardedVideoAdServerRewardDidSucceed:verify:), self, YES);
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdWillClose:), self);
    QSNCall1(d, @selector(nativeExpressRewardedVideoAdDidClose:), self);
    QSNCall2(d, @selector(rewardedVideoAdDidPlayFinish:didFailWithError:), self, nil);
    QSNCall2B(d, @selector(rewardedVideoAdServerRewardDidSucceed:verify:), self, YES);
    QSNCall1(d, @selector(rewardedVideoAdDidClose:), self);
    // 开屏 / 插屏 / 全屏
    QSNCall1(d, @selector(splashAdDidClose:), self);
    QSNCall1(d, @selector(splashAdDidClosed:), self);
    QSNCall1(d, @selector(nativeExpInterstitialAdDidClose:), self);
    QSNCall1(d, @selector(nativeExpressInterstitialAdDidClose:), self);
    QSNCall1(d, @selector(nativeExpressFullscreenVideoAdDidClose:), self);
    QSNCall1(d, @selector(adDidClose:), self);
}

/* 类名过滤：只处理名字里出现 ad 的类（含 Ad / Advert / RewardAd / SplashAd ...） */
static BOOL QSNNameHasAd(const char *cn) {
    if (!cn || !*cn) return NO;
    return strstr(cn, "Ad") || strstr(cn, "ad");
}

static NSMutableString *gReport = nil;
static NSMutableSet *gDoneImps = nil;
static int gHooked = 0;
static int gFound = 0;

/* 对原 IMP 做 inline hook，Method 的 IMP 指针不动 */
static BOOL QSNInlineHook(Class cls, SEL sel, NSString **line) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    const char *t = method_getTypeEncoding(m);
    if (!t || !*t) return NO;

    IMP orig = method_getImplementation(m);
    if (!orig) return NO;

    NSNumber *key = @((uintptr_t)orig);
    if ([gDoneImps containsObject:key]) return NO;   // 同一 IMP 已被 inline 过
    if (!strchr(t, '@') || !strchr(t, ':')) return NO;

    IMP newImp = NULL;
    if (t[0] == 'B') {
        newImp = imp_implementationWithBlock(^BOOL(id s, id vc) {
            QSNBypass(s);
            return NO;
        });
    } else if (t[0] == 'v') {
        newImp = imp_implementationWithBlock(^(id s, id vc) {
            QSNBypass(s);
        });
    } else {
        return NO;
    }
    if (!newImp) return NO;

    void *old = NULL;
    MSHookFunction((void *)orig, (void *)newImp, &old);
    [gDoneImps addObject:key];
    gHooked++;
    if (line) *line = [NSString stringWithFormat:@"%s %s %s", class_getName(cls), sel_getName(sel), t];
    return YES;
}

static void QSNScan(void) {
    if (!gReport) gReport = [NSMutableString new];
    if (!gDoneImps) gDoneImps = [NSMutableSet new];

    SEL s1 = NSSelectorFromString(@"showAdFromRootViewController:");
    SEL s4 = NSSelectorFromString(@"showAdFromRootViewController:ritScene:ritSceneDescribe:");

    int total = objc_getClassList(NULL, 0);
    if (total <= 0) return;
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)total);
    if (!list) return;
    int got = objc_getClassList(list, total);

    for (int i = 0; i < got; i++) {
        const char *cn = class_getName(list[i]);
        if (!QSNNameHasAd(cn)) continue;      // 先按名字滤掉 99%，避免类枚举特征

        Class c = list[i];
        Method m1 = class_getInstanceMethod(c, s1);
        Method m4 = class_getInstanceMethod(c, s4);
        if (!m1 && !m4) continue;

        gFound++;
        NSString *line = nil;
        if (m1 && QSNInlineHook(c, s1, &line)) {
            [gReport appendFormat:@"★ %@\n", line];
        } else if (m1) {
            const char *t = method_getTypeEncoding(m1);
            [gReport appendFormat:@"· %s show1 only %s\n", cn, t ? t : "?"];
        } else if (m4) {
            const char *t = method_getTypeEncoding(m4);
            [gReport appendFormat:@"· %s show4 only %s\n", cn, t ? t : "?"];
        }
    }
    free(list);
}

static void QSNShowOverlay(NSString *text) {
    if (!text.length) return;
    UIWindow *keyWin = nil;
    for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)sc).windows) {
            if (w.isKeyWindow) { keyWin = w; break; }
        }
        if (keyWin) break;
    }
    if (!keyWin) return;

    CGFloat w = keyWin.bounds.size.width - 24;
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(12, 70, w, 10)];
    l.numberOfLines = 0;
    l.font = [UIFont monospacedSystemFontOfSize:9.5 weight:UIFontWeightRegular];
    l.textColor = [UIColor whiteColor];
    l.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.86];
    l.layer.cornerRadius = 10;
    l.layer.masksToBounds = YES;
    l.text = [NSString stringWithFormat:@"QSN v1.3  found=%d hooked=%d\n%@", gFound, gHooked, text];
    [l sizeToFit];
    l.frame = CGRectMake(12, 70, w, l.frame.size.height + 16);
    l.userInteractionEnabled = YES;
    l.textAlignment = NSTextAlignmentLeft;
    [keyWin addSubview:l];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:l
                                                                         action:@selector(removeFromSuperview)];
    [l addGestureRecognizer:tap];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [l removeFromSuperview]; });
}

static void QSNBoot(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool {
            QSNScan();
            QSNShowOverlay(gReport.length ? gReport : @"(no ad class found)");
        }
    });
}

__attribute__((constructor)) static void QSNInit(void) {
    // 什么重活都不在 %ctor 阶段做：先切回主队列，再挂首次 active 通知。
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *n) {
                        QSNBoot();
                    }];
    });
    // 兜底：某些启动路径可能收不到 becameActive，15 秒后强制跑一次（QSNBoot 有 done 保护）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        QSNBoot();
    });
}
