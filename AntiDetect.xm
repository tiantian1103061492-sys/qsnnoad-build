#import <Foundation/Foundation.h>

/*
 * AntiDetect v1.3 - 整体下线
 *
 * v1.1/v1.2 里这里 hook 了 NSFileManager fileExistsAtPath: / UIApplication canOpenURL: /
 * NSProcessInfo environment。前两个是全进程高频方法，RASP 常拿它们做 integrity 探针；
 * 第三个改动 environment 返回对象本身就可疑。
 *
 * 当前主要矛盾是「不被风控识别」，反检测是次要目标，且不成熟的 hook 本身
 * 就是新的检测面。所以这一版全部移除，只留一个空符号让 Makefile 文件列表不为空。
 * 等去广告功能稳定下来，再按实测到的具体检测点逐个补，不预先铺。
 */

__attribute__((unused)) static void QSNAntiDetectDisabledPlaceholder(void) {}
