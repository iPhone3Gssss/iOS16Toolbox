//
//  TBState.h  —  跨沙盒状态通道（插件与 tbnetd 共用）
//
//  为什么需要它（1.2.3 的根因）：
//  诊断日志里 SafariPref 一直是 channel=0 —— MobileSafari 是沙盒进程：
//    · 读不到 /var/mobile/Library/Preferences/ 下的插件 plist；
//    · CFPreferencesCopyAppValue 也拿不到别的域（返回 nil）；
//    · AnyUser/AnyHost 同样拿不到。
//  三条通道全断，于是「禁用网址自动补全」的开关在 Safari 里永远是 NO，
//  hook 装得再多也不会拦一次。
//
//  唯一稳定跨沙盒的通道是 Darwin notify：
//  由 root 的 tbnetd / 桌面把开关打包成一个 64 位整数，
//  notify_set_state 发布，Safari 用 notify_get_state 读回来。
//  不需要文件、不需要权限，也不需要 Safari 自己去读偏好。
//
//  ★ 名称、位定义、键名必须与插件完全一致，所以两侧都 include 这个头。
//    （netd/main.m 用相对路径 ../TBState.h，不依赖 -I 参数。）
//

#ifndef TB_STATE_H
#define TB_STATE_H

// 状态通道名。发布方：tbnetd（每 30 秒 + 收到变更通知时）、桌面（收到变更时）。
#define TB_STATE_NAME "com.zengyong.ios16toolbox/state"

// 最高位是「这份状态有效」标记。没有它就无法区分
// 「所有开关都关着」和「还没人发布过」。
#define TB_STATE_VALID          (1ULL << 63)

#define TB_STATE_BIT_AUTOFILL    0
#define TB_STATE_BIT_TRANSPARENT 2
#define TB_STATE_BIT_HOMEBAR     3
#define TB_STATE_BIT_APPLIB      4
#define TB_STATE_BIT_BATTERY     5
#define TB_STATE_BIT_THERMAL     6
#define TB_STATE_BIT_WIFI        7
#define TB_STATE_BIT_BT          8
// 1.8.0：日志总开关。Safari 是沙盒进程，读不到插件 plist，
// 只能靠这一位知道「用户把日志关了」，从而不再发探针通知。
// bit 1 与 9~14 仍空闲（1 是 1.4.0 删掉的浮动 Dock 样式）。
#define TB_STATE_BIT_LOG         9

// 偏好键名（与 Toolbox.h 的 kXxx 宏必须一致）
#define TB_STATE_KEY_AUTOFILL    "DisableSafariAutoFill"
#define TB_STATE_KEY_TRANSPARENT "TransparentDock"
#define TB_STATE_KEY_HOMEBAR     "HideHomeBar"
#define TB_STATE_KEY_APPLIB      "DisableAppLibrary"
#define TB_STATE_KEY_BATTERY     "HideUnknownPart"
#define TB_STATE_KEY_THERMAL     "AntiThermalDim"
#define TB_STATE_KEY_WIFI        "RealWiFiToggle"
#define TB_STATE_KEY_BT          "RealBluetoothToggle"
#define TB_STATE_KEY_LOG         "EnableLogging"

// 布尔键 → 位。用一张共性表，发布方和读取方都按它走，
// 不会出现「一边按 A 打包、另一边按 B 解包」的错位。
//
// ★ 1.4.0：删掉了 FloatingDockStyle（bit 1）与 RecentAppCount（bit 12~15）两项。
//   浮动 Dock 与最近使用功能移除后没有读者也没有写者；位号保留空缺，
//   不影响其它位，也不必让两侧同时改编号。
typedef struct {
    const char *key;
    int         bit;
} TBStateBit;

static const TBStateBit kTBStateBoolBits[] = {
    { TB_STATE_KEY_AUTOFILL,    TB_STATE_BIT_AUTOFILL    },
    { TB_STATE_KEY_TRANSPARENT, TB_STATE_BIT_TRANSPARENT },
    { TB_STATE_KEY_HOMEBAR,     TB_STATE_BIT_HOMEBAR     },
    { TB_STATE_KEY_APPLIB,      TB_STATE_BIT_APPLIB      },
    { TB_STATE_KEY_BATTERY,     TB_STATE_BIT_BATTERY     },
    { TB_STATE_KEY_THERMAL,     TB_STATE_BIT_THERMAL     },
    { TB_STATE_KEY_WIFI,        TB_STATE_BIT_WIFI        },
    { TB_STATE_KEY_BT,          TB_STATE_BIT_BT          },
    { TB_STATE_KEY_LOG,         TB_STATE_BIT_LOG         },
};
#define TB_STATE_BOOL_COUNT ((int)(sizeof(kTBStateBoolBits) / sizeof(kTBStateBoolBits[0])))

#endif /* TB_STATE_H */
