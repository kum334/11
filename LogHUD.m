#import <UIKit/UIKit.h>

// LogHUD v3
// - 可滚动的 UITextView，显示【完整 bot.log】+【完整 pricing.json】
// - 每秒刷新，保留滚动位置
// - 只读文件 + 更新 UI，不做任何代码 hook

static UITextView *gView = nil;
static UIButton *gToggle = nil;
static NSString *gLogPath = nil;
static NSString *gPricingPath = nil;
static BOOL gCollapsed = NO;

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

static void layoutHUD(void) {
    UIWindow *w = currentKeyWindow();
    if (!w) return;
    CGFloat width = w.bounds.size.width;
    CGFloat height = gCollapsed ? 34.0 : 360.0;
    gView.frame = CGRectMake(6, 44, width - 12, height);
    gToggle.frame = CGRectMake(width - 12 - 34, 46, 32, 28);
}

static void ensureHUD(void) {
    UIWindow *w = currentKeyWindow();
    if (!w) return;
    if (!gView) {
        CGFloat width = w.bounds.size.width;
        gView = [[UITextView alloc] initWithFrame:CGRectMake(6, 44, width - 12, 360)];
        gView.editable = NO;
        gView.selectable = NO;
        gView.scrollEnabled = YES;
        gView.alwaysBounceVertical = YES;
        gView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.82];
        gView.textColor = [UIColor colorWithRed:0.55 green:1.0 blue:0.55 alpha:1.0];
        gView.font = [UIFont monospacedSystemFontOfSize:9.0 weight:UIFontWeightRegular];
        gView.layer.cornerRadius = 6;
        gView.layer.masksToBounds = YES;
        gView.textContainerInset = UIEdgeInsetsMake(4, 4, 4, 4);
        gView.text = @"[LogHUD] 启动中 ...";

        gToggle = [UIButton buttonWithType:UIButtonTypeSystem];
        gToggle.frame = CGRectMake(width - 46, 46, 32, 28);
        [gToggle setTitle:@"缩小" forState:UIControlStateNormal];
        gToggle.titleLabel.font = [UIFont systemFontOfSize:10];
        [gToggle setTitleColor:[UIColor yellowColor] forState:UIControlStateNormal];
        gToggle.backgroundColor = [UIColor colorWithWhite:0.2 alpha:0.9];
        gToggle.layer.cornerRadius = 5;
        __weak typeof(gToggle) weakBtn = gToggle;
        [gToggle addAction:[UIAction actionWithHandler:^(UIAction *a) {
            gCollapsed = !gCollapsed;
            [weakBtn setTitle:(gCollapsed ? @"展开" : @"缩小") forState:UIControlStateNormal];
            layoutHUD();
        }] forControlEvents:UIControlEventTouchUpInside];
    }
    if (gView.superview != w) {
        [gView removeFromSuperview];
        [w addSubview:gView];
    }
    if (gToggle.superview != w) {
        [gToggle removeFromSuperview];
        [w addSubview:gToggle];
    }
    [w bringSubviewToFront:gView];
    [w bringSubviewToFront:gToggle];
    layoutHUD();
}

static NSString *readAll(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return nil;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static NSString *prettyPricing(void) {
    NSData *data = [NSData dataWithContentsOfFile:gPricingPath];
    if (!data) return @"(pricing.json 不存在)";
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (!obj) return @"(pricing.json 解析失败)";
    NSData *pretty = [NSJSONSerialization dataWithJSONObject:obj
                                                     options:NSJSONWritingPrettyPrinted
                                                       error:nil];
    if (!pretty) return @"(pricing.json 格式化失败)";
    return [[NSString alloc] initWithData:pretty encoding:NSUTF8StringEncoding];
}

static void refresh(void) {
    NSString *log = readAll(gLogPath);
    if (!log) log = @"(bot.log 不存在)";
    NSString *pricing = prettyPricing();

    NSString *text = [NSString stringWithFormat:
                      @"===== bot.log =====\n%@\n\n===== pricing.json =====\n%@",
                      log, pricing];

    dispatch_async(dispatch_get_main_queue(), ^{
        ensureHUD();
        if (!gView) return;
        if (gCollapsed) {
            gView.text = [NSString stringWithFormat:@"[LogHUD] 已收起（%lu 字节日志）",
                          (unsigned long)log.length];
            return;
        }
        CGPoint offset = gView.contentOffset;
        gView.text = text;
        CGFloat maxY = MAX(0, gView.contentSize.height - gView.bounds.size.height);
        if (offset.y >= maxY - 30) {
            gView.contentOffset = CGPointMake(0, MAX(0, gView.contentSize.height - gView.bounds.size.height));
        } else {
            gView.contentOffset = offset;
        }
    });
}

__attribute__((constructor))
static void LogHUDInit(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    gLogPath = [docs stringByAppendingPathComponent:@"55bot/bot.log"];
    gPricingPath = [docs stringByAppendingPathComponent:@"55bot/pricing.json"];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        ensureHUD();
        refresh();
        [NSTimer scheduledTimerWithTimeInterval:1.0
                                        repeats:YES
                                          block:^(NSTimer *timer) {
            refresh();
        }];
    });
}
