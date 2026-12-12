#import <Foundation/Foundation.h>

/*
 * AntiDetect.xm —— v1.4 起本文件为空占位。
 *
 * v1.1 在这里挂了 3 个只读探针（fileExistsAtPath / canOpenURL / environment），
 * v1.3 全部移除。理由：这三个都是进程内高频系统方法，RASP 本身就拿它们当检测点，
 * 在没确认拦截页触发点之前乱挂只会增加暴露面。
 *
 * 当前策略是「先拆拦截页」——直接改判定结果，而不是伪装环境。
 * 等 v1.4 的浮层报出真实类名后，再决定要不要往这里加对抗。
 */
