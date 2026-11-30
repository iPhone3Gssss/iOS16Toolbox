//
//  HooksClock.m
//
//  时钟 App（com.apple.mobiletimer，进程名 MobileTimer）里的
//  「工作日（含调休）」重复选项。
//
//  目标：跟 iOS 27 原生一样 —— 编辑闹钟 → 重复 → 多一行「工作日（含调休）」，
//  勾上之后什么都不用管，节假日自动不响、调休上班日自动响。
//
//  只动 UITableView 的数据源方法 + 两个展示方法 + 两个按钮回调，
//  不碰布局、不碰生命周期、不碰 viewDidLoad / layoutSubviews：
//
//    MTAAlarmEditSettingViewController  重复页（原生 7 行，勾选式）
//    MTAAlarmEditViewController         编辑页「重复」摘要 + 保存/取消
//
//  1.6.4 起**标记就写在闹钟自己的 repeatSchedule 第 20 位上**（TB_WORKDAY_FLAG）：
//    以前是「时钟把 ID 写进自定义偏好域，桌面再去读」，而时钟是沙盒进程，
//    它写的东西桌面根本读不到（1.6.3 诊断里 matched 一直是 0，闹钟从没被调整过）。
//    改成写进闹钟本身之后，两边读的是同一份数据，不需要任何跨进程传递，
//    而且「关掉 App 再打开」「重启」都不会丢。
//
//  1.6.2 起**不再**改写时钟列表里那行「重复：周一、周二…」：
//    · 那行本来就是 repeatSchedule 的真实翻译，掩码修对之后它显示的就是
//      真正会响的那几天（工作日就是「每个工作日」），比糊一句「工作日（含调休）」
//      更诚实，也不再多一个热路径 hook。
//
//  这些类名在 iOS 14 ~ 17 的时钟 App 里是一致的（iOS 14 的 class-dump 与
//  iOS 17.6.1 的反编译都核对过）。任何一个类/方法找不到就跳过，
//  时钟 App 保持原样 —— 绝不会因为少一个方法就崩。
//
//  ★ 两条必须守住的规则
//    1. 标记**必须等到用户点「存储」才落盘**。用户选完可能点「取消」，
//       那时闹钟根本没保存；提前写标记会让桌面去改一个用户没打算改的闹钟。
//       所以选择时只改内存与界面，保存时才提交。
//    2. 时钟是沙盒进程，读不到节假日表，也不该去读。这里只负责
//       「记录用户选了谁」，位掩码由桌面算。
//

#import "Toolbox.h"

#import <UIKit/UIKit.h>

#define TB_WORKDAY_TITLE @"工作日（含调休）"

// UITableViewCellAccessoryNone = 0，Checkmark = 3
enum { TBAccNone = 0, TBAccCheck = 3 };

#pragma mark - 已保存的标记（cfprefsd，带缓存）

// 读一次要走两趟 XPC，而 cellForRow 会一行一行地问，所以缓存 2 秒；
// 自己改过就立刻作废。
static NSArray *gTBClockIDs = nil;
static CFAbsoluteTime gTBClockIDsAt = 0;

static NSArray *TBClockIDs(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (gTBClockIDs && (now - gTBClockIDsAt) < 2.0) return gTBClockIDs;
    gTBClockIDs = TBWorkdayMarkedIDs();
    gTBClockIDsAt = now;
    return gTBClockIDs;
}

static void TBClockInvalidateIDs(void) {
    gTBClockIDs = nil;
    gTBClockIDsAt = 0;
}

#pragma mark - 本次编辑里还没保存的改动

// 只放内存，绝不提前落盘（见文件头第 1 条）。
// 用户在同一个编辑会话里可能反复改：选工作日 → 又点周一 → 又选回来，
// 这里按「最后一次的意图」覆盖。
static NSMutableSet *gTBPendingMark = nil;      // 待标记
static NSMutableSet *gTBPendingUnmark = nil;    // 待取消

static void TBClockPendingInit(void) {
    if (!gTBPendingMark) gTBPendingMark = [NSMutableSet set];
    if (!gTBPendingUnmark) gTBPendingUnmark = [NSMutableSet set];
}

static BOOL TBClockPendingIsMark(NSString *alarmID) {
    TBClockPendingInit();
    return (alarmID.length && [gTBPendingMark containsObject:alarmID]);
}

static BOOL TBClockPendingIsUnmark(NSString *alarmID) {
    TBClockPendingInit();
    return (alarmID.length && [gTBPendingUnmark containsObject:alarmID]);
}

static void TBClockPendingSet(NSString *alarmID, BOOL marked) {
    if (![alarmID isKindOfClass:[NSString class]] || !alarmID.length) return;
    TBClockPendingInit();
    if (marked) {
        [gTBPendingUnmark removeObject:alarmID];
        [gTBPendingMark addObject:alarmID];
    } else {
        [gTBPendingMark removeObject:alarmID];
        [gTBPendingUnmark addObject:alarmID];
    }
}

// 取出快照并立刻清空：0.6 秒的延迟里用户可能又打开了另一个闹钟，
// 那时候新会话的改动不能跟这一次混在一起。
static NSArray *TBClockPendingDrain(BOOL *hasAny) {
    TBClockPendingInit();
    NSArray *marks = [gTBPendingMark allObjects];
    NSArray *unmarks = [gTBPendingUnmark allObjects];
    [gTBPendingMark removeAllObjects];
    [gTBPendingUnmark removeAllObjects];
    if (hasAny) *hasAny = (marks.count + unmarks.count) > 0;
    return @[ marks, unmarks ];
}

static void TBClockCommitSnapshot(NSArray *marks, NSArray *unmarks) {
    for (NSString *aid in marks) TBWorkdayMarkAlarm(aid, YES);
    for (NSString *aid in unmarks) TBWorkdayMarkAlarm(aid, NO);
    TBClockInvalidateIDs();

    // 标记位已经随闹钟存进 mobiletimerd 了，通知一下桌面立刻重算。
    // （ID 列表没变化时 TBWorkdayMarkAlarm 会提前返回、不发通知，所以这里补一次；
    //   重复发没有副作用：桌面重算一次发现不用改就不动。）
    @try {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)TB_NOTIFY_WORKDAY_CHANGED,
                                             NULL, NULL, true);
    } @catch (__unused NSException *e) {}

    TBLog(@"clock", @"已提交本次编辑的「工作日（含调休）」改动（%lu 增 / %lu 减）",
          (unsigned long)marks.count, (unsigned long)unmarks.count);
}

// 降级：如果这个版本的时钟 App 没有 _doneButtonClicked:（没装上保存 hook），
// 就退化成「选完立刻提交」。牺牲「取消也生效」这一点正确性，
// 换功能不至于完全不生效 —— 宁可多改一次，也不要看起来能用实际不动。
static BOOL gTBClockImmediateCommit = NO;

static void TBClockFlushIfImmediate(void) {
    if (!gTBClockImmediateCommit) return;
    BOOL hasAny = NO;
    NSArray *snapshot = TBClockPendingDrain(&hasAny);
    if (!hasAny) return;
    TBClockCommitSnapshot(snapshot[0], snapshot[1]);
}

static void TBClockPendingDiscard(void) {
    TBClockPendingInit();
    [gTBPendingMark removeAllObjects];
    [gTBPendingUnmark removeAllObjects];
}

#pragma mark - 小工具

static NSString *TBClockAlarmID(id alarm) {
    if (!alarm) return nil;
    @try {
        SEL sel = NSSelectorFromString(@"alarmIDString");
        if (![alarm respondsToSelector:sel]) return nil;
        id value = ((id (*)(id, SEL))objc_msgSend)(alarm, sel);
        if ([value isKindOfClass:[NSString class]] && [(NSString *)value length]) {
            return (NSString *)value;
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

static uint64_t TBClockAlarmRepeat(id alarm) {
    if (!alarm) return 0;
    @try {
        SEL sel = NSSelectorFromString(@"repeatSchedule");
        if (![alarm respondsToSelector:sel]) return 0;
        return ((uint64_t (*)(id, SEL))objc_msgSend)(alarm, sel);
    } @catch (__unused NSException *e) {}
    return 0;
}

// 「这个闹钟现在是工作日模式吗」—— 先看闹钟自己身上的标记位（主要通道），
// 再看已保存的旧式 ID 列表（1.6.3 及以前的兼容），最后叠加本次编辑还没保存的改动。
static BOOL TBClockIsWorkdayAlarm(id alarm) {
    NSString *aid = TBClockAlarmID(alarm);
    if (TBClockPendingIsMark(aid)) return YES;
    if (TBClockPendingIsUnmark(aid)) return NO;
    if (TBClockAlarmRepeat(alarm) & TB_WORKDAY_FLAG) return YES;
    return (aid.length && [TBClockIDs() containsObject:aid]);
}

static void TBClockSetRepeatOn(id alarm, uint64_t mask) {
    if (!alarm) return;
    @try {
        SEL sel = NSSelectorFromString(@"setRepeatSchedule:");
        if (![alarm respondsToSelector:sel]) return;
        ((void (*)(id, SEL, uint64_t))objc_msgSend)(alarm, sel, mask);
    } @catch (__unused NSException *e) {}
}

// 通知编辑页「闹钟改过了」，否则「重复」那一行的摘要不会刷新。
static void TBClockNotifyEdited(id settingVC, id alarm) {
    if (!settingVC || !alarm) return;
    @try {
        id delegate = [settingVC valueForKey:@"delegate"];
        SEL sel = NSSelectorFromString(@"alarmEditSettingController:didEditAlarm:");
        if (!delegate || ![delegate respondsToSelector:sel]) return;
        ((void (*)(id, SEL, id, id))objc_msgSend)(delegate, sel, settingVC, alarm);
    } @catch (__unused NSException *e) {}
}

#pragma mark - 重复页（MTAAlarmEditSettingViewController）

// 行数：重复页是唯一返回 7 的（铃声页 / 标签页都只返回 1）。
// 所以「原方法返回 7」就等于「这个页面是重复页」，不必去读私有 ivar。
static NSInteger (*tb_orig_settingRows)(id, SEL, UITableView *, NSInteger);
static NSInteger tb_settingRows(id self, SEL _cmd, UITableView *tableView, NSInteger section) {
    NSInteger rows = tb_orig_settingRows ? tb_orig_settingRows(self, _cmd, tableView, section) : 0;
    @try {
        if (rows == 7 && TBWorkdayFeatureEnabled()) return 8;
    } @catch (__unused NSException *e) {}
    return rows;
}

static id (*tb_orig_settingCell)(id, SEL, UITableView *, NSIndexPath *);
static id tb_settingCell(id self, SEL _cmd, UITableView *tableView, NSIndexPath *indexPath) {
    @try {
        if (indexPath && indexPath.section == 0 && TBWorkdayFeatureEnabled()) {
            id alarm = nil;
            @try { alarm = [self valueForKey:@"alarm"]; } @catch (__unused NSException *e) {}
            BOOL isWorkday = TBClockIsWorkdayAlarm(alarm);

            if (indexPath.row == 7) {
                // 借第 0 行的 cell 来生成：字号、文字颜色、背景色、选中高亮
                // 全都是这个页面原生的那一套，比自己 alloc 一个更像原装。
                // dequeue 只给「已离开屏幕」的 cell，不会跟第 0 行抢同一个。
                NSIndexPath *first = [NSIndexPath indexPathForRow:0 inSection:0];
                id cell = tb_orig_settingCell ? tb_orig_settingCell(self, _cmd, tableView, first) : nil;
                if (cell) {
                    UITableViewCell *real = (UITableViewCell *)cell;
                    real.textLabel.text = TB_WORKDAY_TITLE;
                    real.accessoryType = isWorkday ? TBAccCheck : TBAccNone;
                }
                return cell;
            }

            if (indexPath.row < 7 && isWorkday) {
                // 工作日模式下真实掩码是「未来 7 天窗口」，画出来会跟
                // 「工作日（含调休）」自相矛盾 —— 把 7 天的勾都藏起来。
                id cell = tb_orig_settingCell ? tb_orig_settingCell(self, _cmd, tableView, indexPath) : nil;
                if (cell) ((UITableViewCell *)cell).accessoryType = TBAccNone;
                return cell;
            }
        }
    } @catch (__unused NSException *e) {}

    return tb_orig_settingCell ? tb_orig_settingCell(self, _cmd, tableView, indexPath) : nil;
}

static void (*tb_orig_settingSelect)(id, SEL, UITableView *, NSIndexPath *);
static void tb_settingSelect(id self, SEL _cmd, UITableView *tableView, NSIndexPath *indexPath) {
    @try {
        if (indexPath && indexPath.section == 0 && TBWorkdayFeatureEnabled()) {
            id alarm = nil;
            @try { alarm = [self valueForKey:@"alarm"]; } @catch (__unused NSException *e) {}
            NSString *alarmID = TBClockAlarmID(alarm);

            // ---- 点「工作日（含调休）」：进入 / 退出 ----
            if (indexPath.row == 7 && alarm) {
                BOOL wasMarked = TBClockIsWorkdayAlarm(alarm);

                if (wasMarked) {
                    // 退出：重复清空（用户下次进来就是普通闹钟）。
                    // 标记位跟着掩码一起清零 —— 桌面看不到标记就不再管这个闹钟。
                    @try { [self setValue:@0 forKey:@"repeatSchedule"]; } @catch (__unused NSException *e) {}
                    TBClockSetRepeatOn(alarm, 0);
                    TBClockPendingSet(alarmID, NO);
                } else {
                    // 进入：先给「周一至周五 + 标记位」的底子；桌面收到通知后会按
                    // 节假日重算成未来 7 天的窗口（这一步在保存之后才会发生）。
                    // 0x1F = bit0~bit4 = 周一~周五（周一是 bit0，别写成 0x3E）；
                    // 0x100000 是给桌面认的标记位，iOS 自己不读这一位。
                    uint64_t base = TB_WORKDAY_MASK_WEEKDAYS | TB_WORKDAY_FLAG;
                    @try { [self setValue:@(base) forKey:@"repeatSchedule"]; } @catch (__unused NSException *e) {}
                    TBClockSetRepeatOn(alarm, base);
                    if (alarmID.length) {
                        TBClockPendingSet(alarmID, YES);
                    } else {
                        // 没有 ID 也能用：标记在闹钟身上，不再依赖 ID。
                        TBLog(@"clock", @"这个闹钟没有 alarmIDString，仍按标记位记住「工作日（含调休）」");
                    }
                }

                @try { TBClockFlushIfImmediate(); } @catch (__unused NSException *e) {}

                [tableView reloadData];
                [tableView deselectRowAtIndexPath:indexPath animated:YES];
                TBClockNotifyEdited(self, alarm);
                return;
            }

            // ---- 点周一到周日任意一行：退出工作日模式，从空白开始重选 ----
            // 不清空的话，原生 toggle 会拿「界面上显示的勾」去做位运算，
            // 而工作日模式下我们并没画真实掩码 —— 两者不一致，点一下会变成「取消」。
            if (indexPath.row < 7 && TBClockIsWorkdayAlarm(alarm)) {
                @try { [self setValue:@0 forKey:@"repeatSchedule"]; } @catch (__unused NSException *e) {}
                TBClockSetRepeatOn(alarm, 0);
                TBClockPendingSet(alarmID, NO);
                @try { TBClockFlushIfImmediate(); } @catch (__unused NSException *e) {}
                [tableView reloadData];
            }
        }
    } @catch (__unused NSException *e) {}

    if (tb_orig_settingSelect) tb_orig_settingSelect(self, _cmd, tableView, indexPath);
}

#pragma mark - 编辑页（MTAAlarmEditViewController）

// section 1 = 设置项（重复 / 标签 / 铃声 / 稍后提醒），row 0 = 重复。
// 结构在 iOS 14 ~ 17 都一样；万一哪一版改了，这里最多是不生效。
static id (*tb_orig_editCell)(id, SEL, UITableView *, NSIndexPath *);
static id tb_editCell(id self, SEL _cmd, UITableView *tableView, NSIndexPath *indexPath) {
    id cell = tb_orig_editCell ? tb_orig_editCell(self, _cmd, tableView, indexPath) : nil;
    @try {
        if (cell && indexPath.section == 1 && indexPath.row == 0 && TBWorkdayFeatureEnabled()) {
            id alarm = nil;
            @try { alarm = [self valueForKey:@"editedAlarm"]; } @catch (__unused NSException *e) {}
            if (TBClockIsWorkdayAlarm(alarm)) {
                UITableViewCell *real = (UITableViewCell *)cell;
                real.detailTextLabel.text = TB_WORKDAY_TITLE;
            }
        }
    } @catch (__unused NSException *e) {}
    return cell;
}

// 保存：先把闹钟存进去，稍等再把标记落盘并通知桌面。
// 顺序很重要 —— 桌面收到通知就要去读这个闹钟，读太早只会读到旧值。
static void (*tb_orig_editDone)(id, SEL, id);
static void tb_editDone(id self, SEL _cmd, id sender) {
    if (tb_orig_editDone) tb_orig_editDone(self, _cmd, sender);

    @try {
        BOOL hasAny = NO;
        NSArray *snapshot = TBClockPendingDrain(&hasAny);
        if (!hasAny) return;
        NSArray *marks = snapshot[0];
        NSArray *unmarks = snapshot[1];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try { TBClockCommitSnapshot(marks, unmarks); } @catch (__unused NSException *e) {}
        });
    } @catch (__unused NSException *e) {}
}

// 取消：这次编辑里的改动全部作废。
static void (*tb_orig_editCancel)(id, SEL, id);
static void tb_editCancel(id self, SEL _cmd, id sender) {
    @try { TBClockPendingDiscard(); } @catch (__unused NSException *e) {}
    if (tb_orig_editCancel) tb_orig_editCancel(self, _cmd, sender);
}

#pragma mark - 安装

void TBIInstallClockHooks(void) {
    int installed = 0;

    Class settingVC = NSClassFromString(@"MTAAlarmEditSettingViewController");
    Class editVC    = NSClassFromString(@"MTAAlarmEditViewController");

    if (settingVC) {
        // 三个 UITableView 数据源方法：self + _cmd + 2 = 4 个参数
        if (TBInstallHook(settingVC, "tableView:numberOfRowsInSection:", 4,
                          (IMP)tb_settingRows, (IMP *)&tb_orig_settingRows, NO)) installed++;
        if (TBInstallHook(settingVC, "tableView:cellForRowAtIndexPath:", 4,
                          (IMP)tb_settingCell, (IMP *)&tb_orig_settingCell, NO)) installed++;
        if (TBInstallHook(settingVC, "tableView:didSelectRowAtIndexPath:", 4,
                          (IMP)tb_settingSelect, (IMP *)&tb_orig_settingSelect, NO)) installed++;
    }
    if (editVC) {
        if (TBInstallHook(editVC, "tableView:cellForRowAtIndexPath:", 4,
                          (IMP)tb_editCell, (IMP *)&tb_orig_editCell, NO)) installed++;
        // 两个按钮回调：self + _cmd + sender = 3 个参数
        BOOL doneHooked = TBInstallHook(editVC, "_doneButtonClicked:", 3,
                                        (IMP)tb_editDone, (IMP *)&tb_orig_editDone, NO);
        if (doneHooked) installed++;
        if (TBInstallHook(editVC, "_cancelButtonClicked:", 3,
                          (IMP)tb_editCancel, (IMP *)&tb_orig_editCancel, NO)) installed++;
        // 没有保存按钮就收不到「提交」的时机，退化成选完立刻生效
        gTBClockImmediateCommit = !doneHooked;
    }
    TBLog(@"clock", @"时钟 App 重复选项：重复页 %@ · 编辑页 %@ · 接管 %d 项",
          settingVC ? @"有" : @"无",
          editVC ? @"有" : @"无",
          installed);
}
