#import <UIKit/UIKit.h>

// LogHUD：在 App 里悬浮显示 Documents/55bot/bot.log 的最后 12 行。
// 只读文件 + 更新 UILabel，不做任何代码 hook，不需要 JIT。

static UILabel *gHUD = nil;
static NSString *gLogPath = nil;

static UIWindow *currentKeyWindow(void) {
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.isKeyWindow) return w;
            }
        }
    }
    return UIApplication.sharedApplication.keyWindow;
}

static void ensureHUD(void) {
    UIWindow *w = currentKeyWindow();
    if (!w) return;
    if (!gHUD) {
        CGFloat width = w.bounds.size.width;
        gHUD = [[UILabel alloc] initWithFrame:CGRectMake(6, 54, width - 12, 200)];
        gHUD.numberOfLines = 0;
        gHUD.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightRegular];
        gHUD.textColor = [UIColor colorWithRed:0.55 green:1.0 blue:0.55 alpha:1.0];
        gHUD.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.78];
        gHUD.layer.cornerRadius = 6;
        gHUD.layer.masksToBounds = YES;
        gHUD.userInteractionEnabled = NO;
        gHUD.textAlignment = NSTextAlignmentLeft;
        gHUD.text = @"[LogHUD] 等待 bot.log ...";
    }
    if (gHUD.superview != w) {
        [gHUD removeFromSuperview];
        [w addSubview:gHUD];
        [w bringSubviewToFront:gHUD];
    }
}

static void setHUDText(NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{
        ensureHUD();
        if (gHUD) gHUD.text = text;
    });
}

static void pollLog(void) {
    if (gLogPath.length == 0) return;

    NSData *data = [NSData dataWithContentsOfFile:gLogPath];
    if (!data) {
        setHUDText([NSString stringWithFormat:@"[LogHUD] 找不到 bot.log\n%@", gLogPath]);
        return;
    }
    NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!s) return;

    NSArray<NSString *> *all = [s componentsSeparatedByString:@"\n"];
    NSUInteger start = all.count > 12 ? all.count - 12 : 0;
    NSMutableArray<NSString *> *tail = [NSMutableArray array];
    for (NSUInteger i = start; i < all.count; i++) {
        NSString *line = all[i];
        if (line.length > 0) [tail addObject:line];
    }
    NSString *text = [NSString stringWithFormat:@"[LogHUD] 55bot/bot.log\n%@",
                      [tail componentsJoinedByString:@"\n"]];
    setHUDText(text);
}

__attribute__((constructor))
static void LogHUDInit(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    gLogPath = [docs stringByAppendingPathComponent:@"55bot/bot.log"];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        ensureHUD();
        pollLog();
        [NSTimer scheduledTimerWithTimeInterval:1.0
                                        repeats:YES
                                          block:^(NSTimer *timer) {
            pollLog();
        }];
    });
}
