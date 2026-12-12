#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <substrate.h>

/*
 * QSNNoAd v1.5 - 拦截页定位版（修 v1.4 闪退）
 *
 * v1.4 闪退根因：QSNKill 里用了 imp_implementationWithBlock(^BOOL(id s, ...) {...})。
 * 变参 block 的签名编码是 "B@?..."，imp_implementationWithBlock 要靠 block 的
 * signature 生成跳板，变参签名生成出来的跳板是坏的 —— 方法一旦被调用就崩。
 * 而且 v1.4 把「类名含 Safe/Verify/Detect/Security」全都算进来，扫到的类太多，
 * 命中的方法也更杂。
 *
 * v1.5 改法：
 *   1) 替换函数改成固定签名的 C 函数（char ret0 / void retvoid），MSHookFunction
 *      直接打原 IMP 机器码。C ABI 下多出来的寄存器参数被忽略，返回 0 写 w0，绝对安全。
 *   2) 扫描范围收窄：只看类名含 block 的类（PackageBlock / BlockPackage / LunaBlock / NSBlock）。
 *   3) 只杀 selector 正好是 isBlock / isBlock: 的方法。
 *   4) presentViewController 只拦类名含 Unsafe / Security / PackageBlock 的页面。
 *   5) 报告里把「含 block 的类 + 它们的方法名」全打出来 —— 这是下一步写精确 hook 的依据。
 */

#define QSN_MAX_CLASS 40
#define QSN_MAX_METH  10

static NSMutableString *gRep = nil;
static NSMutableSet *gPatched = nil;
static int gKilled = 0;
static int gPresent = 0;

static char qsn_ret0(id self, SEL _cmd) { return 0; }
static void qsn_retvoid(id self, SEL _cmd) { }

static BOOL QSNNameHasBlock(const char *cn) {
    if (!cn || !*cn) return NO;
    return strstr(cn, "Block") || strstr(cn, "block");
}

static void QSNScanBlock(void) {
    if (!gRep) gRep = [NSMutableString new];
    if (!gPatched) gPatched = [NSMutableSet new];

    int total = objc_getClassList(NULL, 0);
    if (total <= 0) return;
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)total);
    if (!list) return;
    int got = objc_getClassList(list, total);

    int dumpedClass = 0;
    for (int i = 0; i < got; i++) {
        Class c = list[i];
        const char *cn = class_getName(c);
        if (!QSNNameHasBlock(cn)) continue;

        unsigned int mc = 0;
        Method *ms = class_copyMethodList(c, &mc);
        NSMutableArray<NSString *> *names = [NSMutableArray array];

        for (unsigned int j = 0; j < mc; j++) {
            const char *mn = sel_getName(method_getName(ms[j]));
            if (!mn) continue;
            if (names.count < QSN_MAX_METH) [names addObject:[NSString stringWithUTF8String:mn]];

            BOOL exact = (strcmp(mn, "isBlock") == 0 || strcmp(mn, "isBlock:") == 0);
            if (!exact) continue;

            const char *t = method_getTypeEncoding(ms[j]);
            if (!t || !*t) continue;
            char r = t[0];
            if (r != 'B' && r != 'c' && r != 'v') {
                [gRep appendFormat:@"! %s -%s 返回类型 %c 未处理\n", cn, mn, r];
                continue;
            }

            IMP orig = method_getImplementation(ms[j]);
            if (!orig) continue;
            NSNumber *key = @((uintptr_t)orig);
            if ([gPatched containsObject:key]) continue;

            void *old = NULL;
            if (r == 'v') MSHookFunction((void *)orig, (void *)qsn_retvoid, &old);
            else          MSHookFunction((void *)orig, (void *)qsn_ret0, &old);
            [gPatched addObject:key];
            gKilled++;
            [gRep appendFormat:@"★ %s -%s %s => 已改为返回 0\n", cn, mn, t];
        }

        if (dumpedClass < QSN_MAX_CLASS && names.count) {
            if (dumpedClass == 0) [gRep appendString:@"\n-- 含 block 的类 --\n"];
            [gRep appendFormat:@"· %s : %@\n", cn, [names componentsJoinedByString:@" "]];
            dumpedClass++;
        }
        if (ms) free(ms);
    }
    free(list);
}

static void (*orig_present)(id, SEL, UIViewController *, BOOL, void (^)(void));

static void hook_present(id self, SEL _cmd, UIViewController *vc, BOOL animated, void (^completion)(void)) {
    if (vc) {
        const char *cn = class_getName([vc class]);
        if (cn && (strstr(cn, "Unsafe") || strstr(cn, "Security") || strstr(cn, "PackageBlock"))) {
            gPresent++;
            if (gRep) [gRep appendFormat:@"⊘ 拦下呈现 %s\n", cn];
            if (completion) completion();
            return;
        }
    }
    if (orig_present) orig_present(self, _cmd, vc, animated, completion);
}

static void QSNShowOverlay(void) {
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
    l.font = [UIFont monospacedSystemFontOfSize:9 weight:UIFontWeightRegular];
    l.textColor = [UIColor whiteColor];
    l.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.9];
    l.layer.cornerRadius = 10;
    l.layer.masksToBounds = YES;
    l.userInteractionEnabled = YES;
    l.text = [NSString stringWithFormat:@"QSN v1.5 killed=%d present=%d\n%@", gKilled, gPresent,
                                        gRep.length ? gRep : @"(no block class)"];
    [l sizeToFit];
    l.frame = CGRectMake(12, 70, w, l.frame.size.height + 16);
    [keyWin addSubview:l];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:l
                                                                         action:@selector(removeFromSuperview)];
    [l addGestureRecognizer:tap];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(90 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [l removeFromSuperview]; });
}

__attribute__((constructor)) static void QSNInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        MSHookMessageEx([UIViewController class],
                        @selector(presentViewController:animated:completion:),
                        (IMP)hook_present, (IMP *)&orig_present);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ @autoreleasepool { QSNScanBlock(); } });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool {
            QSNScanBlock();
            QSNShowOverlay();
        }
    });
}
