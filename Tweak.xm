#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>

/*
 * QSNNoAd v1.6 —— 空壳探针版
 * 无 hook、无 substrate、不扫描类、不改任何方法。
 * 唯一动作：启动 4 秒后在主窗口贴一个 UILabel，证明 dylib 被加载且进程未崩。
 *
 * 二分定位：
 *   标签出现      → 注入链路通，之前闪退来自 hook 代码
 *   仍然闪退      → TrollFools 对 com.soda.music 的注入方式本身不兼容
 *   能开无标签    → dylib 未加载（Filter 不匹配或注入未生效）
 */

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

static void QSNTag(NSString *text) {
    UIWindow *w = QSNKeyWindow();
    if (!w) return;

    CGFloat width = w.bounds.size.width - 32.0;
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 96.0, width, 56.0)];
    label.text = text;
    label.textColor = [UIColor whiteColor];
    label.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.78];
    label.font = [UIFont boldSystemFontOfSize:14.0];
    label.numberOfLines = 0;
    label.textAlignment = NSTextAlignmentCenter;
    label.layer.cornerRadius = 9.0;
    label.clipsToBounds = YES;
    label.userInteractionEnabled = YES;
    [w addSubview:label];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [label removeFromSuperview];
    });
}

__attribute__((constructor)) static void QSNInit(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool {
            QSNTag(@"QSN v1.6 LOADED\n无 hook 空壳 · 见字即通");
        }
    });
}
