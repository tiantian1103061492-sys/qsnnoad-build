#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>

/*
 * QSNNoAd v1.7 —— 弹窗验证版
 *
 * 建立在 v1.6 空壳版已验证「不闪退」的基础上。
 * 本版依然零 hook、零 substrate 依赖、不碰任何系统或业务方法，
 * 只多了一个 UIAlertController：启动 4 秒后弹出「用了不烧心加强版！！！」。
 *
 * 弹窗拿不到 top view controller 时最多重试 4 次（1.5 秒一次），
 * 仍失败就静默放弃，绝不抛异常、绝不阻塞主线程。
 */

#pragma mark - 窗口与控制器定位

static UIWindow *QSNKeyWindow(void) {
    UIWindow *fallback = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in [(UIWindowScene *)scene windows]) {
                if (!fallback) fallback = w;
                if (w.isKeyWindow) return w;
            }
        }
    }
    if (!fallback) {
        fallback = [UIApplication sharedApplication].keyWindow;
    }
    return fallback;
}

static UIViewController *QSNTopViewController(void) {
    UIViewController *vc = QSNKeyWindow().rootViewController;
    if (!vc) return nil;
    while (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) {
        vc = vc.presentedViewController;
    }
    return vc;
}

#pragma mark - 弹窗

static NSInteger gAttempt = 0;

static void QSNShowAlert(void) {
    UIViewController *top = QSNTopViewController();
    if (!top || top.isBeingPresented || top.isBeingDismissed) {
        if (++gAttempt <= 4) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                @autoreleasepool { QSNShowAlert(); }
            });
        }
        return;
    }

    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"不烧心"
                                            message:@"用了不烧心加强版！！！"
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                              style:UIAlertActionStyleDefault
                                            handler:nil]];

    @try {
        [top presentViewController:alert animated:YES completion:nil];
    } @catch (NSException *e) {
        // 任何呈现异常都吞掉，绝不让它在主线程冒泡
    }
}

#pragma mark - 入口

__attribute__((constructor)) static void QSNInit(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool { QSNShowAlert(); }
    });
}
