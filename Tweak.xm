#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <objc/runtime.h>
#import <objc/message.h>

/*
 * QSNNoAd v3.0 —— 零 hook，纯 UI 层代点（v2.9 加固版）
 *
 * ===== 为什么推翻 v2.8 的所有 hook =====
 *
 * v2.8 有三条 hook 路径（配置层关开屏 / 改写失败原因 / show 代理），经交叉复核确认
 * 三条全部可能落空，且其中两条会崩：
 *
 *   A) 只扫 class_copyMethodList(Class)，拿的是实例方法表。
 *      而真机证据是「+BDASplashPreloadManager -preload」，+ 号即类方法。
 *      类方法存在元类里，不扫元类就永远 MISS。
 *
 *   B) replacement 只写了 argc==1 和 else(0) 两支，安装时却允许 argc 0~2。
 *      真实签名 2 参数时会走 else，只填 self/_cmd 两个寄存器，去调用一个
 *      期待 4 个寄存器（self,_cmd,a1,a2）的函数 —— AArch64 下读到脏寄存器，
 *      行为随机，返回值错或直接崩。
 *
 *   C) 闸门兜底用 "Block"/"Security"/"Guard"/"Risk" 这类泛词扫全类表，
 *      会命中 NSBlockOperation、Security.framework 内部类，把系统功能打坏。
 *
 *   D) 三个全局单例 slot，每个 slot 全进程只装一个方法。
 *      BDASplashBaseView 和 BDASplashTwistView 各自实现 -show 时只 hook 到第一个，
 *      另一个分支的广告照播。
 *
 *   E) 最要命的：-show 的返回类型是 BOOL（B16@0:8）。只要 replacement 返回 void，
 *      调用方拿到的 rax 是残留值，随机 YES/NO —— v2.2 黑屏 + 拦截页就是这么来的。
 *
 * ===== v2.9 的做法 =====
 *
 * 零 method_setImplementation，零 MSHookFunction，零 class_getInstanceMethod。
 * 一个字节的代码段都不改，一个 Method 结构都不碰。
 *
 * 只做三件事，全部在 UI 层，等价于「用户自己点了一下跳过」：
 *
 *   1) 找跳过按钮 → 程序化点击
 *      遍历视图树，认 UILabel/UIButton 的文本（跳过 / skip / 关闭 / ×）。
 *      点的是 UIControl 的 sendActionsForControlEvents:UIControlEventTouchUpInside，
 *      走的是控件自己的 target-action，SDK 收到的是真实点击事件。
 *      曝光、回调、状态机、奖励结算全部按用户手动跳过的正常路径走。
 *
 *   2) 找不到跳过按钮 → 加速播放
 *      在广告视图树里找 AVPlayerLayer，把播放器 seek 到 92%、rate 设 3.0。
 *      视频真的播了、进度真的到了、didPlayFinish 真的触发，只是花 2~4 秒。
 *
 *   3) 静音
 *      只对广告视图树里的 AVPlayer 设 volume=0，绝不碰 AVAudioSession，
 *      绝不碰全局 AVPlayer（否则会把汽水自己的音乐一起静音）。
 *
 * ===== 安全纪律 =====
 *   1) 只在检测到「广告页」时才动作，判定依据是 VC/视图类名含 BDASplash/ISLandAd/EVAAd 等
 *   2) 1.2 秒才开始，每 0.12 秒一轮；不做任何阻断，不改任何返回值
 *   3) dismiss 兜底推迟到 12 秒，且仅在既没点到跳过、也没找到播放器时才执行
 *   4) 全程写 syslog（QSN| 前缀），PC 端 autotest.py 直接抓，不依赖屏幕报告
 *   5) 屏幕只留一条 22pt 高的半透明条，4 秒后自动消失，不挡界面、不叠字
 */

#define QSN_VER          @"v3.0"
#define QSN_START_DELAY   1.2
#define QSN_TICK          0.20
#define QSN_DUMP_DELAY    2.5
#define QSN_DISMISS_TICK  60       /* 0.20s * 60 = 12s */
#define QSN_SEEK_RATIO    0.92
#define QSN_RATE          3.0
#define QSN_SCAN_DEPTH    12
#define QSN_PROBE_DEPTH    4

static NSLock *gLock = nil;
static int gTick = 0, gClicks = 0, gSeeks = 0, gMutes = 0, gAdPages = 0, gDismissed = 0;
static BOOL gRun = NO;

static void QSNLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"QSN|%@", s);
}

/* ================= 广告页判定 ================= */

static BOOL QSNHasAny(NSString *s, NSArray<NSString *> *kw) {
    if (!s || s.length == 0) return NO;
    for (NSString *k in kw) if ([s containsString:k]) return YES;
    return NO;
}

/* 真机已确认的类名前缀：BDASplash* / ISLandAd* / EVAAd* / TSKPPOFAd* / TMAndiAd* */
static NSArray<NSString *> *QSNAdWords(void) {
    static NSArray *w = nil;
    if (!w) w = @[ @"BDASplash", @"SplashAd", @"SplashView",
                   @"ISLandAd", @"EVAAd", @"TSKPPOFAd", @"TMAndiAd",
                   @"BURewarded", @"RewardVideo", @"RewardedAd", @"ExpressReward",
                   @"BUSplash", @"BUInterstitial", @"BUFullscreen", @"BUNative",
                   @"AdViewController", @"AdPlayerView" ];
    return w;
}

static BOOL QSNIsAdName(const char *cn) {
    if (!cn || !*cn) return NO;
    return QSNHasAny([NSString stringWithUTF8String:cn], QSNAdWords());
}

/* ================= 窗口 ================= */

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

/* 广告页判定第二道：有些广告不 present，直接挂在主窗口 rootVC 的视图树里，
 * 所以沿视图树往下挖 4 层看类名。 */
static BOOL QSNDigAdView(UIView *v, int depth) {
    if (!v || depth > QSN_PROBE_DEPTH) return NO;
    if (QSNIsAdName(object_getClassName(v))) return YES;
    for (UIView *s in v.subviews) if (QSNDigAdView(s, depth + 1)) return YES;
    return NO;
}

/* 从最高窗口的 rootVC 往下找广告 VC；开屏有时是替换 rootVC，所以 root 本身也查 */
static UIViewController *QSNFindAdVC(void) {
    UIViewController *vc = QSNTopWindow().rootViewController;
    UIViewController *hit = nil;
    int guard = 0;
    while (vc && guard++ < 32) {
        if (QSNIsAdName(object_getClassName(vc))) { hit = vc; break; }
        if (!vc.presentedViewController) break;
        vc = vc.presentedViewController;
    }
    if (hit) return hit;

    /* 第二道：窗口第一层 + rootVC 视图树前 4 层 */
    UIWindow *w = QSNTopWindow();
    for (UIView *s in w.subviews) {
        if (QSNIsAdName(object_getClassName(s))) return w.rootViewController;
    }
    if (w.rootViewController.view && QSNDigAdView(w.rootViewController.view, 0))
        return w.rootViewController;

    /* 第三道：keyWindow 兜底（开屏 window 有时不参与 connectedScenes 排序） */
    UIWindow *kw = [UIApplication sharedApplication].keyWindow;
    if (kw && kw != w) {
        if (kw.rootViewController.view && QSNDigAdView(kw.rootViewController.view, 0))
            return kw.rootViewController;
        for (UIView *s in kw.subviews) {
            if (QSNIsAdName(object_getClassName(s))) return kw.rootViewController;
        }
    }
    return nil;
}

/* ================= 跳过控件 ================= */

static BOOL QSNIsSkipText(NSString *t) {
    if (!t || t.length == 0 || t.length > 14) return NO;
    NSString *l = [t lowercaseString];
    if ([l containsString:@"跳过"]) return YES;
    if ([l containsString:@"skip"]) return YES;
    if ([l containsString:@"关闭"]) return YES;
    if ([l containsString:@"close"]) return YES;
    if ([l containsString:@"×"]) return YES;
    if ([l isEqualToString:@"x"]) return YES;
    return NO;
}

static UIControl *QSNNearestControl(UIView *v) {
    UIView *p = v;
    int g = 0;
    while (p && g++ < 7) {
        if ([p isKindOfClass:[UIControl class]]) return (UIControl *)p;
        p = p.superview;
    }
    return nil;
}

static BOOL QSNFire(UIControl *c) {
    if (!c || !c.enabled) return NO;
    @try {
        /* 先发 TouchUpInside（UIButton 的标准路径） */
        [c sendActionsForControlEvents:UIControlEventTouchUpInside];
        /* 再补一组按下/抬起，兼容靠 touch 事件驱动的自定义控件 */
        [c sendActionsForControlEvents:UIControlEventTouchDown];
        [c sendActionsForControlEvents:UIControlEventTouchUpInside];
        return YES;
    } @catch (NSException *e) {
        QSNLog(@"CLICKERR|%@", e.reason ?: @"-");
        return NO;
    }
}

/* 手势触发：很多广告的「跳过」是 UILabel + UITapGestureRecognizer，没有 UIControl，
 * sendActions 完全无效。走 _targets KVC 直接调 target-action，等价于识别成功一次 tap。 */
static BOOL QSNFireGesture(UIView *v) {
    if (!v || v.gestureRecognizers.count == 0) return NO;
    for (UIGestureRecognizer *g in v.gestureRecognizers) {
        if (![g isKindOfClass:[UITapGestureRecognizer class]]) continue;
        @try {
            NSArray *targets = [g valueForKey:@"_targets"];
            for (id t in targets) {
                id target = [t valueForKey:@"_target"];
                NSString *selName = [t valueForKey:@"_action"];
                if (!target || selName.length == 0) continue;
                SEL sel = NSSelectorFromString(selName);
                if (sel && [target respondsToSelector:sel]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(target, sel, g);
                    QSNLog(@"GEST|%s|%s", object_getClassName(v), selName.UTF8String);
                    return YES;
                }
            }
        } @catch (NSException *e) { }
    }
    return NO;
}

/* 一个节点上的「点击」全路径：先 UIControl，再手势 */
static BOOL QSNTryTap(UIView *v) {
    UIControl *c = QSNNearestControl(v);
    if (c && QSNFire(c)) return YES;
    if (QSNFireGesture(v)) return YES;
    /* 兄弟节点上可能挂着手势 */
    UIView *p = v.superview;
    int g = 0;
    while (p && g++ < 3) {
        if (QSNFireGesture(p)) return YES;
        p = p.superview;
    }
    return NO;
}

/* ================= 播放器：seek + 静音 ================= */

static void QSNNudgePlayer(AVPlayer *p) {
    if (!p) return;

    if (p.volume > 0.01f) {
        p.volume = 0.0f;
        [gLock lock]; gMutes++; [gLock unlock];
    }

    AVPlayerItem *it = p.currentItem;
    if (it) {
        CMTime dur = it.duration;
        CMTime cur = p.currentTime;
        if (CMTIME_IS_NUMERIC(dur) && CMTIME_IS_NUMERIC(cur)) {
            double d = CMTimeGetSeconds(dur);
            double c = CMTimeGetSeconds(cur);
            if (d > 3.0 && c < d * (QSN_SEEK_RATIO - 0.05)) {
                [p seekToTime:CMTimeMakeWithSeconds(d * QSN_SEEK_RATIO, 600)
             toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
                [gLock lock]; gSeeks++; [gLock unlock];
                QSNLog(@"SEEK|%.1f->%.1f|dur=%.1f", c, d * QSN_SEEK_RATIO, d);
            }
        }
    }
    /* 只在正在播放时提速，暂停态设 rate 会强制起播 */
    if (p.rate > 0.01 && p.rate < QSN_RATE) [p setRate:QSN_RATE];
}

/* ================= 视图树扫描 ================= */

static void QSNScan(UIView *v, int depth, BOOL *clicked, BOOL *player) {
    if (!v || depth > QSN_SCAN_DEPTH) return;
    if (v.hidden || v.alpha < 0.02) return;

    if ([v.layer isKindOfClass:[AVPlayerLayer class]]) {
        AVPlayer *p = [(AVPlayerLayer *)v.layer player];
        if (p) { *player = YES; QSNNudgePlayer(p); }
    }

    if (!*clicked) {
        NSString *txt = nil;
        if ([v isKindOfClass:[UILabel class]]) {
            txt = ((UILabel *)v).text;
        } else if ([v isKindOfClass:[UIButton class]]) {
            UIButton *b = (UIButton *)v;
            txt = [b titleForState:UIControlStateNormal] ?: [b titleForState:UIControlStateSelected];
            if (!txt.length) txt = [b titleForState:UIControlStateHighlighted];
        }
        if (QSNIsSkipText(txt)) {
            if (QSNTryTap(v)) {
                *clicked = YES;
                [gLock lock]; gClicks++; [gLock unlock];
                QSNLog(@"CLICK|%s|text=%@", object_getClassName(v), txt);
                return;
            } else {
                QSNLog(@"CLICKMISS|%s|text=%@", object_getClassName(v), txt);
            }
        }
    }

    for (UIView *s in v.subviews) QSNScan(s, depth + 1, clicked, player);
}

/* ================= 主循环 ================= */

static void QSNTick(void) {
    if (!gRun) return;
    gTick++;

    UIViewController *vc = QSNFindAdVC();
    if (vc) {
        [gLock lock]; gAdPages++; [gLock unlock];

        UIWindow *w = QSNTopWindow();
        BOOL clicked = NO, player = NO;
        if (w) QSNScan(w, 0, &clicked, &player);

        /* 12 秒兜底：跳过点不到、也没找到播放器，才拆广告 VC */
        if (!clicked && !player && gTick == QSN_DISMISS_TICK) {
            if (vc.presentingViewController) {
                [vc dismissViewControllerAnimated:NO completion:nil];
                [gLock lock]; gDismissed++; [gLock unlock];
                QSNLog(@"DISMISS|%s", object_getClassName(vc));
            }
        }
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(QSN_TICK * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ QSNTick(); });
}

/* ================= 屏幕状态条（不挡界面） ================= */

static void QSNBar(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *w = QSNTopWindow();
        if (!w) return;
        UILabel *bar = [[UILabel alloc] initWithFrame:CGRectMake(0, 58, w.bounds.size.width, 22)];
        bar.font = [UIFont systemFontOfSize:10 weight:UIFontWeightMedium];
        bar.textColor = [UIColor whiteColor];
        bar.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
        bar.textAlignment = NSTextAlignmentCenter;
        bar.userInteractionEnabled = NO;
        bar.text = [NSString stringWithFormat:@"QSN %@  ad=%d click=%d seek=%d mute=%d",
                    QSN_VER, gAdPages, gClicks, gSeeks, gMutes];
        [w addSubview:bar];
        [w bringSubviewToFront:bar];
        [UIView animateWithDuration:0.4 delay:4.0 options:0
                         animations:^{ bar.alpha = 0.0; }
                         completion:^(BOOL f) { [bar removeFromSuperview]; }];
    });
}

/* ================= 诊断 dump（只进 syslog） ================= */

static void QSNDump(void) {
    @autoreleasepool {
        int total = objc_getClassList(NULL, 0);
        if (total <= 0) return;
        Class *list = (Class *)malloc(sizeof(Class) * (size_t)total);
        if (!list) return;
        int got = objc_getClassList(list, total);

        int dumped = 0;
        for (int i = 0; i < got && dumped < 240; i++) {
            const char *cn = class_getName(list[i]);
            if (!cn || !*cn) continue;
            if (!(QSNIsAdName(cn) ||
                  strstr(cn, "Splash") || strstr(cn, "Reward") || strstr(cn, "Insert")))
                continue;

            /* 实例方法 */
            unsigned int cnt = 0;
            Method *ms = class_copyMethodList(list[i], &cnt);
            if (ms) {
                for (unsigned int j = 0; j < cnt && dumped < 240; j++) {
                    QSNLog(@"M|%s|-%s|%s", cn,
                           sel_getName(method_getName(ms[j])),
                           method_getTypeEncoding(ms[j]) ?: "-");
                    dumped++;
                }
                free(ms);
            }

            /* 类方法（元类）—— v2.8 漏掉的就是这一块 */
            Class meta = object_getClass((id)list[i]);
            if (meta) {
                cnt = 0;
                ms = class_copyMethodList(meta, &cnt);
                if (ms) {
                    for (unsigned int j = 0; j < cnt && dumped < 240; j++) {
                        QSNLog(@"M|%s|+%s|%s", cn,
                               sel_getName(method_getName(ms[j])),
                               method_getTypeEncoding(ms[j]) ?: "-");
                        dumped++;
                    }
                    free(ms);
                }
            }
        }
        free(list);
        QSNLog(@"DUMP|lines=%d", dumped);
    }
}

/* ================= 入口 ================= */

__attribute__((constructor)) static void QSNInit(void) {
    gLock = [NSLock new];
    QSNLog(@"BOOT|%@|bundle=%s|mode=ui-only-no-hook|tick=%.2f|depth=%d", QSN_VER,
           [[[NSBundle mainBundle] bundleIdentifier] UTF8String] ?: "-",
           QSN_TICK, QSN_SCAN_DEPTH);

    /* 2.5s：后台 dump 方法表，给下一版定精确类名用（不改任何东西） */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(QSN_DUMP_DELAY * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ QSNDump(); });

    /* 1.2s：主线程开始代点（零 hook，纯 UI 层） */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(QSN_START_DELAY * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        gRun = YES;
        QSNLog(@"WATCH|on|tick=%.2fs", QSN_TICK);
        QSNTick();
    });

    /* 8s：状态条（4 秒后自动淡出） */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ QSNBar(); });

    /* 20s：汇总 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        QSNLog(@"SUM|adPages=%d|clicks=%d|seeks=%d|mutes=%d|dismissed=%d|ticks=%d",
               gAdPages, gClicks, gSeeks, gMutes, gDismissed, gTick);
    });
}
