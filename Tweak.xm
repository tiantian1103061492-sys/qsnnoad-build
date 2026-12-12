#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <substrate.h>

/*
 * QSNNoAd v1.4 - 先拆拦截页，再谈去广告
 *
 * v1.3 实测：found=0 hooked=0，拦截页照旧在启动瞬间出现。
 * 这个顺序说明：广告 SDK 根本没被初始化，因为在它之前 App 就被 RASP 拦住了。
 * 所以「找 showAdFromRootViewController」这条路在当前版本上永远命中 0。
 *
 * 拦截页的落点（Android 侧公开逆向已定位，iOS 为同一套 Luna 业务框架）：
 *   com.luna.biz.main.init.blockpackage.PackageBlockDelegate
 *   方法 isBlock(Boolean)  ->  插 return-void 即不再弹「当前版本不安全」
 * iOS 侧对应类名应是 Luna 前缀下的 PackageBlock / BlockPackage 一族。
 *
 * v1.4 只做两件事，不碰广告：
 *   1) 扫类名含 Block / Guard / Risk / Safe / Tamper / Integrity / Jail / Verify / Detect 的类，
 *      把 isBlock 及 isBlock: 一族全部改成 返回 NO / 空实现。
 *   2) 拦 presentViewController:，凡是类名含 Block / Unsafe / Security 的 VC 直接不呈现。
 *      这一条是兜底：即便判定逻辑换了入口，页面也弹不出来。
 *   3) 把命中的类名 + 方法名打到浮层里 —— 这就是下一步要的真机类名清单。
 *
 * 依然不做：dyld 镜像表 hook、sysctl hook、open/access/fopen hook、广告类 IMP 替换。
 */

static NSMutableString *gRep = nil;
static int gKilled = 0;
static int gPresent = 0;

static BOOL QSNInteresting(const char *cn) {
    if (!cn || !*cn) return NO;
    static const char *kw[] = {
        "Block", "block", "Guard", "Risk", "Safe", "safe", "Tamper",
        "Integrity", "Jail", "jail", "Verify", "Detect", "AntiCheat", "Security"
    };
    for (size_t i = 0; i < sizeof(kw) / sizeof(kw[0]); i++)
        if (strstr(cn, kw[i])) return YES;
    return NO;
}

static NSMutableSet *gSeenImp = nil;

/* 把方法改成 返回 NO（BOOL）或 空实现（void），并对原 IMP 做 inline hook，IMP 指针不动 */
static BOOL QSNKill(Class cls, Method m, NSString **desc) {
    if (!m) return NO;
    const char *t = method_getTypeEncoding(m);
    const char *mn = sel_getName(method_getName(m));
    if (!t || !*t || !mn) return NO;
    char r = t[0];
    if (r != 'B' && r != 'c' && r != 'v') return NO;

    IMP orig = method_getImplementation(m);
    if (!orig) return NO;
    NSNumber *key = @((uintptr_t)orig);
    if (!gSeenImp) gSeenImp = [NSMutableSet new];
    if ([gSeenImp containsObject:key]) return NO;

    IMP repl = NULL;
    if (r == 'v') {
        repl = imp_implementationWithBlock(^(id s, ...) { /* no-op */ });
    } else {
        repl = imp_implementationWithBlock(^BOOL(id s, ...) { return NO; });
    }
    if (!repl) return NO;

    void *old = NULL;
    MSHookFunction((void *)orig, (void *)repl, &old);
    [gSeenImp addObject:key];
    gKilled++;
    if (desc) *desc = [NSString stringWithFormat:@"%s -%s %s", class_getName(cls), mn, t];
    return YES;
}

/* 扫一遍所有类，命中 isBlock 一族就杀；同时把「Block 家族」的方法名全部记录 */
static void QSNScanBlock(void) {
    if (!gRep) gRep = [NSMutableString new];

    int total = objc_getClassList(NULL, 0);
    if (total <= 0) return;
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)total);
    if (!list) return;
    int got = objc_getClassList(list, total);

    int dumped = 0;
    for (int i = 0; i < got; i++) {
        Class c = list[i];
        const char *cn = class_getName(c);
        if (!QSNInteresting(cn)) continue;

        unsigned int mc = 0;
        Method *ms = class_copyMethodList(c, &mc);
        BOOL dumpedThis = NO;
        for (unsigned int j = 0; j < mc; j++) {
            const char *mn = sel_getName(method_getName(ms[j]));
            if (!mn) continue;

            if (strncmp(mn, "isBlock", 7) == 0 || strncmp(mn, "isblock", 7) == 0) {
                NSString *d = nil;
                if (QSNKill(c, ms[j], &d)) [gRep appendFormat:@"★ %@\n", d];
                else [gRep appendFormat:@"! %s -%s 未能修改\n", cn, mn];
                continue;
            }

            if (!dumpedThis && dumped < 24) {
                if (!dumped) [gRep appendString:@"\n-- 命中关键词的类 --\n"];
                [gRep appendFormat:@"· %s\n", cn];
                dumped++;
                dumpedThis = YES;
            }
        }
        if (ms) free(ms);
        (void)dumped;
    }
    free(list);
}

static void (*orig_present)(id, SEL, UIViewController *, BOOL, void (^)(void));

static void hook_present(id self, SEL _cmd, UIViewController *vc, BOOL animated, void (^completion)(void)) {
    if (vc) {
        NSString *cn = NSStringFromClass([vc class]);
        if ([cn containsString:@"Block"] || [cn containsString:@"Unsafe"] ||
            [cn containsString:@"Security"] || [cn containsString:@"Jail"]) {
            gPresent++;
            if (gRep) [gRep appendFormat:@"⊘ 拦下呈现 %@\n", cn];
            if (completion) completion();
            return;
        }
    }
    if (orig_present) orig_present(self, _cmd, vc, animated, completion);
}

static void QSNShowOverlay(NSString *text) {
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
    l.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.88];
    l.layer.cornerRadius = 10;
    l.layer.masksToBounds = YES;
    l.userInteractionEnabled = YES;
    l.text = [NSString stringWithFormat:@"QSN v1.4 killed=%d present=%d\n%@", gKilled, gPresent,
                                        text.length ? text : @"(no block class hit)"];
    [l sizeToFit];
    l.frame = CGRectMake(12, 70, w, l.frame.size.height + 16);
    [keyWin addSubview:l];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:l
                                                                         action:@selector(removeFromSuperview)];
    [l addGestureRecognizer:tap];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [l removeFromSuperview]; });
}

/* 三次扫描：0.4s 抓 app 自身类，1.5s 抓已加载框架，4s 补一次 */
static void QSNTimedScan(double delay, BOOL show) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool {
            QSNScanBlock();
            if (show) QSNShowOverlay(gRep);
        }
    });
}

__attribute__((constructor)) static void QSNInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        MSHookMessageEx([UIViewController class],
                        @selector(presentViewController:animated:completion:),
                        (IMP)hook_present, (IMP *)&orig_present);
    });
    QSNTimedScan(0.4, NO);
    QSNTimedScan(1.5, NO);
    QSNTimedScan(4.0, YES);
}
