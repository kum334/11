#import <Foundation/Foundation.h>
#import <sqlite3.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <string.h>
#import <stdarg.h>
#import <stdlib.h>

// Bot2
// - 自己扫库、匹配、游标、详细日志
// - 发送复用 Bot.dylib 的 _deliverMany（打开会话/校验/输入/发送）
// - 原版 Bot.dylib 的 _tick 会被补成 ret，只保留悬浮开关/⚙ 规则管理
// - 日志写到 Documents/55bot/bot.log，LogHUD 直接显示

static NSString *gHome;
static NSString *gBotDir;
static NSString *gCfgPath;
static NSString *gLogPath;
static NSString *gDbRoot;
static NSMutableDictionary<NSString *, NSNumber *> *gCursors;
static NSMutableDictionary<NSString *, NSValue *> *gDbs;
static BOOL gBusy;
static long long gLaunchMs;
static BOOL gBooted;
static BOOL gWasEnabled;
static dispatch_queue_t gQueue;
static void (*gDeliverMany)(NSString *, NSArray *, void (^)(BOOL));
static void (*gGoToList)(void);

#pragma mark - 日志

static void blog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    static NSDateFormatter *df;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HH:mm:ss.SSS";
    });

    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [df stringFromDate:[NSDate date]], msg];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];

    static NSLock *lock;
    static dispatch_once_t once2;
    dispatch_once(&once2, ^{ lock = [[NSLock alloc] init]; });
    [lock lock];

    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:gLogPath]) {
        [fm createFileAtPath:gLogPath contents:nil attributes:nil];
    }
    NSDictionary *attrs = [fm attributesOfItemAtPath:gLogPath error:nil];
    if ([attrs fileSize] > 300000) {
        NSData *all = [NSData dataWithContentsOfFile:gLogPath];
        if (all.length > 60000) {
            NSData *tail = [all subdataWithRange:NSMakeRange(all.length - 60000, 60000)];
            [tail writeToFile:gLogPath atomically:YES];
        }
    }
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:gLogPath];
    if (fh) {
        @try {
            [fh seekToEndOfFile];
            [fh writeData:data];
            [fh closeFile];
        } @catch (NSException *e) {}
    }
    [lock unlock];
}

#pragma mark - 符号查找

static uintptr_t imageBase(const char *needle) {
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *name = _dyld_get_image_name(i);
        if (name && strstr(name, needle)) {
            return (uintptr_t)_dyld_get_image_header(i);
        }
    }
    return 0;
}

static uintptr_t findSymbol(uintptr_t base, const char *want) {
    if (!base) return 0;
    const struct mach_header_64 *h = (const struct mach_header_64 *)base;
    if (h->magic != MH_MAGIC_64) return 0;
    uintptr_t cur = base + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < h->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cur;
        if (lc->cmd == LC_SYMTAB) {
            const struct symtab_command *st = (const struct symtab_command *)lc;
            const struct nlist_64 *syms = (const struct nlist_64 *)(base + st->symoff);
            const char *strs = (const char *)(base + st->stroff);
            for (uint32_t j = 0; j < st->nsyms; j++) {
                const char *nm = strs + syms[j].n_un.n_strx;
                if (strcmp(nm, want) == 0) return base + syms[j].n_value;
            }
        }
        cur += lc->cmdsize;
    }
    return 0;
}

static void findDeliver(void) {
    if (gDeliverMany) return;
    uintptr_t base = imageBase("Bot.dylib");
    if (!base) return;
    uintptr_t sym = findSymbol(base, "_deliverMany");
    if (sym) {
        gDeliverMany = (void (*)(NSString *, NSArray *, void (^)(BOOL)))sym;
        blog(@"[init] _deliverMany=%p base=%p", (void *)sym, (void *)base);
    }
    uintptr_t gl = findSymbol(base, "_goToList");
    if (gl) {
        gGoToList = (void (*)(void))gl;
        blog(@"[init] _goToList=%p", (void *)gl);
    }
}

#pragma mark - SQLite

static sqlite3 *dbHandle(NSString *path) {
    NSValue *v = gDbs[path];
    if (v) return (sqlite3 *)v.pointerValue;
    sqlite3 *db = NULL;
    int rc = sqlite3_open_v2(path.UTF8String, &db, SQLITE_OPEN_READONLY, NULL);
    if (rc != SQLITE_OK) {
        if (db) sqlite3_close(db);
        blog(@"[db] open FAIL %@ rc=%d", path.lastPathComponent, rc);
        return NULL;
    }
    sqlite3_busy_timeout(db, 2000);
    gDbs[path] = [NSValue valueWithPointer:db];
    return db;
}

static NSArray<NSDictionary *> *dbQuery(NSString *path, NSString *sql, NSArray *params) {
    sqlite3 *db = dbHandle(path);
    if (!db) return @[];
    sqlite3_stmt *st = NULL;
    if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &st, NULL) != SQLITE_OK) {
        blog(@"[db] prepare FAIL %@: %s", sql, sqlite3_errmsg(db));
        return @[];
    }
    int idx = 1;
    for (id p in params) {
        if ([p isKindOfClass:[NSNumber class]]) {
            sqlite3_bind_int64(st, idx++, [p longLongValue]);
        } else {
            sqlite3_bind_text(st, idx++, [p description].UTF8String, -1, SQLITE_TRANSIENT);
        }
    }
    NSMutableArray *rows = [NSMutableArray array];
    while (sqlite3_step(st) == SQLITE_ROW) {
        int n = sqlite3_column_count(st);
        NSMutableDictionary *row = [NSMutableDictionary dictionary];
        for (int i = 0; i < n; i++) {
            const char *cn = sqlite3_column_name(st, i);
            NSString *key = cn ? [NSString stringWithUTF8String:cn] : [NSString stringWithFormat:@"c%d", i];
            int type = sqlite3_column_type(st, i);
            if (type == SQLITE_NULL) {
                row[key] = [NSNull null];
            } else if (type == SQLITE_INTEGER) {
                row[key] = @(sqlite3_column_int64(st, i));
            } else {
                const unsigned char *txt = sqlite3_column_text(st, i);
                row[key] = txt ? [NSString stringWithUTF8String:(const char *)txt] : [NSNull null];
            }
        }
        [rows addObject:row];
    }
    sqlite3_finalize(st);
    return rows;
}

#pragma mark - 配置 / DB 根目录 / 会话

static NSDictionary *loadConfig(void) {
    NSData *d = [NSData dataWithContentsOfFile:gCfgPath];
    if (!d) return @{};
    id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    return [o isKindOfClass:[NSDictionary class]] ? o : @{};
}

static double mtimeOf(NSString *path) {
    NSDictionary *a = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    return a ? [a[NSFileModificationDate] timeIntervalSince1970] : 0;
}

static NSString *detectDbRoot(void) {
    NSString *lib = [gHome stringByAppendingPathComponent:@"Library"];
    NSArray *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:lib error:nil];
    NSString *best = nil;
    double bestT = -1;
    for (NSString *name in names) {
        if (name.length == 0) continue;
        BOOL digits = YES;
        for (NSUInteger i = 0; i < name.length; i++) {
            unichar c = [name characterAtIndex:i];
            if (c < '0' || c > '9') { digits = NO; break; }
        }
        if (!digits) continue;
        NSString *dir = [lib stringByAppendingPathComponent:name];
        NSString *recent = [dir stringByAppendingPathComponent:@"new_RecentMessageTable.sqlite"];
        if (![[NSFileManager defaultManager] fileExistsAtPath:recent]) continue;
        double t = MAX(mtimeOf(recent), mtimeOf([dir stringByAppendingPathComponent:@"new_ContactTableNew.sqlite"]));
        if (t > bestT) { bestT = t; best = dir; }
    }
    return best;
}

static void ensureDbRoot(void) {
    if (gDbRoot && [[NSFileManager defaultManager] fileExistsAtPath:[gDbRoot stringByAppendingPathComponent:@"new_RecentMessageTable.sqlite"]]) return;
    gDbRoot = detectDbRoot();
    blog(@"[db] root=%@", gDbRoot ? gDbRoot.lastPathComponent : @"未登录/未找到");
}

static NSArray<NSDictionary *> *conversations(void) {
    if (!gDbRoot) return @[];
    NSArray *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:gDbRoot error:nil];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *name in names) {
        if (name.length == 0) continue;
        BOOL digits = YES;
        for (NSUInteger i = 0; i < name.length; i++) {
            unichar c = [name characterAtIndex:i];
            if (c < '0' || c > '9') { digits = NO; break; }
        }
        if (digits) {
            [out addObject:@{@"dir": name, @"cid": name}];
        } else if ([name hasPrefix:@"group_"]) {
            NSString *cid = [name substringFromIndex:6];
            if (cid.length) [out addObject:@{@"dir": name, @"cid": cid}];
        }
    }
    return out;
}

static NSString *contactName(NSString *cid) {
    NSString *cdb = [gDbRoot stringByAppendingPathComponent:@"new_ContactTableNew.sqlite"];
    NSArray *rows = dbQuery(cdb, @"SELECT uid, nickName, remarkName FROM ContactTableNew WHERE uid = ?",
                            @[@([cid longLongValue])]);
    if (rows.count) {
        NSString *remark = rows[0][@"remarkName"];
        if ([remark isKindOfClass:[NSString class]] && remark.length) return remark;
        NSString *nick = rows[0][@"nickName"];
        if ([nick isKindOfClass:[NSString class]] && nick.length) return nick;
    }
    NSString *rdb = [gDbRoot stringByAppendingPathComponent:@"new_RecentMessageTable.sqlite"];
    NSArray *r2 = dbQuery(rdb, @"SELECT targetName FROM RecentMessageTable WHERE targetId = ?",
                          @[@([cid longLongValue])]);
    if (r2.count) {
        NSString *tn = r2[0][@"targetName"];
        if ([tn isKindOfClass:[NSString class]] && tn.length) return tn;
    }
    return nil;
}

static long long cursorFor(NSString *dir) {
    NSNumber *n = gCursors[dir];
    if (n) return n.longLongValue;
    // 第一次看到这个会话：游标直接设成当前最新一条，历史消息全部跳过
    NSString *db = [[gDbRoot stringByAppendingPathComponent:dir] stringByAppendingPathComponent:@"new_chatMessageTable.sqlite"];
    NSArray *rows = dbQuery(db, @"SELECT MAX(sendTime) AS m FROM chatMessageTable", @[]);
    long long v = 0;
    if (rows.count && rows[0][@"m"] != [NSNull null]) v = [rows[0][@"m"] longLongValue];
    gCursors[dir] = @(v);
    return v;
}

#pragma mark - 文本匹配

static NSRegularExpression *gReSpace;
static NSRegularExpression *gRePunct;
static NSRegularExpression *gReFiller;

static void initRegex(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gReSpace = [NSRegularExpression regularExpressionWithPattern:@"[\\s　]+" options:0 error:nil];
        gRePunct = [NSRegularExpression regularExpressionWithPattern:
                    @"[，。！？、,.!?~～…:：;；\"'“”‘’（）()\\[\\]【】<>《》/\\\\|+_-]" options:0 error:nil];
        // 注意：故意不包含单独的「钱」，这样关键词「钱钱钱」能匹配
        gReFiller = [NSRegularExpression regularExpressionWithPattern:
                     @"多少钱|多少|几块|几多|什么价|啥价|怎么卖|咋卖|怎么出|还有吗|有没有|有货吗|有货|在吗|一个|请问|问下|我想买|我想|收|卖|价格|价钱|价|吗|呢|啊|的|了|老板|谢谢|能便宜|便宜点|便宜|一下|现在|现货|咋样|怎么样|还有|么"
                                                              options:0 error:nil];
    });
}

static NSString *regexRemove(NSRegularExpression *re, NSString *s) {
    if (!re || !s.length) return s ?: @"";
    return [re stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@""];
}

static NSString *normStr(NSString *t) {
    if (!t) return @"";
    NSString *s = [t lowercaseString];
    s = regexRemove(gReSpace, s);
    s = regexRemove(gRePunct, s);
    return s;
}

static NSString *coreStr(NSString *t) {
    NSString *x = normStr(t);
    x = [x stringByReplacingOccurrencesOfString:@"[0-9]" withString:@""
                                     options:NSRegularExpressionSearch range:NSMakeRange(0, x.length)];
    x = regexRemove(gReFiller, x);
    return x;
}

static NSUInteger lcsLen(NSString *a, NSString *b) {
    NSUInteger la = a.length, lb = b.length;
    if (!la || !lb) return 0;
    unichar *ca = malloc(sizeof(unichar) * la);
    unichar *cb = malloc(sizeof(unichar) * lb);
    [a getCharacters:ca range:NSMakeRange(0, la)];
    [b getCharacters:cb range:NSMakeRange(0, lb)];
    NSUInteger *prev = calloc(lb + 1, sizeof(NSUInteger));
    NSUInteger *cur = calloc(lb + 1, sizeof(NSUInteger));
    for (NSUInteger i = 1; i <= la; i++) {
        cur[0] = 0;
        for (NSUInteger j = 1; j <= lb; j++) {
            if (ca[i - 1] == cb[j - 1]) cur[j] = prev[j - 1] + 1;
            else cur[j] = prev[j] > cur[j - 1] ? prev[j] : cur[j - 1];
        }
        NSUInteger *tmp = prev; prev = cur; cur = tmp;
    }
    NSUInteger r = prev[lb];
    free(ca); free(cb); free(prev); free(cur);
    return r;
}

static double coverage(NSString *sample, NSString *text) {
    NSString *s = coreStr(sample);
    NSString *t = coreStr(text);
    if (!s.length || !t.length) return 0;
    if ([s isEqualToString:t]) return 1;
    if ([t rangeOfString:s].location != NSNotFound) return 1;
    double byOrder = (double)lcsLen(s, t) / (double)s.length;
    NSMutableDictionary<NSString *, NSNumber *> *pool = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < s.length; i++) {
        NSString *k = [NSString stringWithFormat:@"%C", [s characterAtIndex:i]];
        pool[k] = @(pool[k].integerValue + 1);
    }
    NSUInteger total = 0;
    for (NSUInteger i = 0; i < t.length; i++) {
        NSString *k = [NSString stringWithFormat:@"%C", [t characterAtIndex:i]];
        NSInteger n = pool[k].integerValue;
        if (n > 0) { pool[k] = @(n - 1); total++; }
    }
    double byChars = (double)total / (double)s.length;
    return MAX(byOrder, byChars);
}

static NSString *ruleReply(NSDictionary *rule) {
    id mn = rule[@"min"], mx = rule[@"max"];
    BOOL hasRange = mn && mx && mn != [NSNull null] && mx != [NSNull null];
    if (hasRange) {
        long long lo = [mn longLongValue], hi = [mx longLongValue];
        if (lo > hi) { long long t = lo; lo = hi; hi = t; }
        long long v = lo + (long long)arc4random_uniform((uint32_t)(hi - lo + 1));
        NSString *rep = [rule[@"reply"] description];
        if (rep && rep.length && ![rep isEqualToString:@"(null)"]) {
            return [NSString stringWithFormat:@"%@ %lld", rep, v];
        }
        return [NSString stringWithFormat:@"%lld", v];
    }
    NSString *rep = [rule[@"reply"] description];
    return (rep && ![rep isEqualToString:@"(null)"]) ? rep : @"";
}

static NSString *matchRules(NSString *text, NSArray *rules, double minSim) {
    if (![rules isKindOfClass:[NSArray class]] || !rules.count) return nil;
    if (!coreStr(text).length) return nil;
    for (id obj in rules) {
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *rule = obj;
        NSArray *kws = rule[@"keywords"];
        if (![kws isKindOfClass:[NSArray class]] || !kws.count) continue;
        NSString *sample = kws.count == 1 ? [kws[0] description] : [kws componentsJoinedByString:@""];
        if (!coreStr(sample).length) continue;
        double cov = coverage(sample, text);
        if (cov >= minSim) {
            return ruleReply(rule);
        }
    }
    return nil;
}

static NSString *renderMatch(NSString *text, NSDictionary *cfg, NSString *name, NSString *uid) {
    double sim = 0.8;
    id s = cfg[@"similarity"];
    if (s && s != [NSNull null]) sim = [s doubleValue];
    if (sim <= 0) sim = 0.8;

    NSArray *groups = cfg[@"perCustomer"];
    if ([groups isKindOfClass:[NSArray class]]) {
        for (id g in groups) {
            if (![g isKindOfClass:[NSDictionary class]]) continue;
            NSArray *who = g[@"who"];
            BOOL hit = NO;
            if ([who isKindOfClass:[NSArray class]]) {
                for (id w in who) {
                    NSString *ws = [w description];
                    if (name && [normStr(ws) isEqualToString:normStr(name)]) { hit = YES; break; }
                    if (uid && [ws isEqualToString:uid]) { hit = YES; break; }
                }
            }
            if (!hit) continue;
            NSString *res = matchRules(text, g[@"rules"], sim);
            if (res.length) return res;
            break;
        }
    }
    return matchRules(text, cfg[@"rules"], sim);
}

#pragma mark - 轮询

static void scheduleNext(void);

static void doTick(void) {
    @try {
    if (gBusy) {
        blog(@"[t] busy=1 skip");
        scheduleNext();
        return;
    }
    gBusy = YES;
    if (!gDeliverMany) findDeliver();

    ensureDbRoot();
    NSDictionary *cfg = loadConfig();
    NSArray *rules = cfg[@"rules"];
    blog(@"[t] tick root=%@ rules=%lu enabled=%@ deliver=%d",
         gDbRoot.lastPathComponent ?: @"nil",
         (unsigned long)([rules isKindOfClass:[NSArray class]] ? rules.count : 0),
         cfg[@"enabled"] ?: @"?", gDeliverMany != NULL);

    if (!gDbRoot) { gBusy = NO; scheduleNext(); return; }
    id en = cfg[@"enabled"];
    BOOL enabled = YES;
    if ([en isKindOfClass:[NSNumber class]] || [en isKindOfClass:[NSString class]]) {
        enabled = [en boolValue];
    }
    if (!enabled) {
        gWasEnabled = NO;
        blog(@"[t] paused（只推进游标，不回）");
        for (NSDictionary *c in conversations()) {
            NSString *dir = c[@"dir"];
            long long since = cursorFor(dir);
            NSString *db = [[gDbRoot stringByAppendingPathComponent:dir] stringByAppendingPathComponent:@"new_chatMessageTable.sqlite"];
            NSArray *rows = dbQuery(db, @"SELECT msgId, sendTime FROM chatMessageTable WHERE sendFlag = 0 AND sendTime > ? ORDER BY sendTime ASC LIMIT 50", @[@(since)]);
            for (NSDictionary *row in rows) {
                id tv = row[@"sendTime"];
                if (![tv isKindOfClass:[NSNumber class]]) continue;
                long long tt = [tv longLongValue];
                if (tt > gCursors[dir].longLongValue) gCursors[dir] = @(tt);
            }
        }
        gBusy = NO;
        scheduleNext();
        return;
    }
    if (!gWasEnabled) {
        // 刚从“暂停”切到“开启”：把所有会话游标压到当前最新，暂停期间的消息全部跳过
        for (NSDictionary *c in conversations()) {
            NSString *dir = c[@"dir"];
            NSString *db = [[gDbRoot stringByAppendingPathComponent:dir] stringByAppendingPathComponent:@"new_chatMessageTable.sqlite"];
            NSArray *rows = dbQuery(db, @"SELECT MAX(sendTime) AS m FROM chatMessageTable", @[]);
            long long v = 0;
            if (rows.count && rows[0][@"m"] != [NSNull null]) v = [rows[0][@"m"] longLongValue];
            gCursors[dir] = @(v);
        }
        gWasEnabled = YES;
        blog(@"[t] enabled -> rebaseline cursors（暂停期间消息已跳过）");
        gBusy = NO;
        scheduleNext();
        return;
    }
    if (!gDeliverMany) {
        blog(@"[t] _deliverMany 未找到，Bot.dylib 可能没加载");
        gBusy = NO;
        scheduleNext();
        return;
    }

    NSArray *convs = conversations();
    NSString *pendingName = nil;
    NSString *pendingText = nil;

    for (NSDictionary *c in convs) {
        NSString *dir = c[@"dir"];
        NSString *cid = c[@"cid"];
        long long since = cursorFor(dir);
        NSString *db = [[gDbRoot stringByAppendingPathComponent:dir] stringByAppendingPathComponent:@"new_chatMessageTable.sqlite"];
        NSString *sql = @"SELECT msgId, sendUid, sendTime, content, messageType, isLogicDelete, chatType, atMe FROM chatMessageTable WHERE sendFlag = 0 AND sendTime > ? ORDER BY sendTime ASC LIMIT 20";
        NSArray *rows = dbQuery(db, sql, @[@(since)]);
        blog(@"[t] conv %@ cursor=%lld rows=%lu", dir, since, (unsigned long)rows.count);

        for (NSDictionary *row in rows) {
            id tv = row[@"sendTime"];
            long long t = [tv isKindOfClass:[NSNumber class]] ? [tv longLongValue] : 0;
            if (t > gCursors[dir].longLongValue) gCursors[dir] = @(t);

            // 启动后 5 秒内的消息一律跳过，躲开启动时的批量同步
            if (t < gLaunchMs + 3000) {
                blog(@"[t]  skip startup t=%lld id=%@ content=%@", t, row[@"msgId"], row[@"content"]);
                continue;
            }

            id del = row[@"isLogicDelete"];
            if ([del isKindOfClass:[NSString class]] && [del isEqualToString:@"1"]) {
                blog(@"[t]  skip deleted id=%@", row[@"msgId"]);
                continue;
            }
            NSString *content = row[@"content"];
            if (![content isKindOfClass:[NSString class]] || !content.length) {
                blog(@"[t]  skip empty id=%@", row[@"msgId"]);
                continue;
            }
            id mt = row[@"messageType"];
            if ([mt isKindOfClass:[NSString class]] && ![mt isEqualToString:@"0"]) {
                blog(@"[t]  skip non-text type=%@ content=%@", mt, content);
                continue;
            }
            NSString *name = contactName(cid);
            if (!name.length) {
                blog(@"[t]  no name dir=%@ cid=%@ content=%@", dir, cid, content);
                continue;
            }
            NSString *reply = renderMatch(content, cfg, name, cid);
            if (!reply.length) {
                blog(@"[m] no match: \"%@\" (dir=%@ cid=%@ name=%@)", content, dir, cid, name);
                continue;
            }
            blog(@"[m] HIT: \"%@\" -> \"%@\" (dir=%@ cid=%@ name=%@ t=%lld id=%@)", content, reply, dir, cid, name, t, row[@"msgId"]);
            pendingName = name;
            pendingText = reply;
            break;
        }
        if (pendingText) break;
    }

    if (!pendingText) {
        gBusy = NO;
        scheduleNext();
        return;
    }

    double delay = 0;
    id dv = cfg[@"delay"];
    if ([dv isKindOfClass:[NSNumber class]] || [dv isKindOfClass:[NSString class]]) {
        delay = [dv doubleValue];
    }
    if (delay < 0) delay = 0;
    if (delay > 60) delay = 60;

    NSString *name = pendingName;
    NSString *text = pendingText;
    __block BOOL finished = NO;

    blog(@"[s] deliver -> %@ : %@ (delay=%.1fs)", name, text, delay);

    // 强制先回到会话列表，避免“当前界面有输入框”被 _ensureChat 误判成已经在目标会话
    if (gGoToList) {
        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                gGoToList();
                blog(@"[s] goToList ok (main)");
            } @catch (NSException *e) {
                blog(@"[x] goToList exception %@: %@", e.name, e.reason);
            }
        });
    }

    double wait = delay + (gGoToList ? 0.6 : 0.0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)), gQueue, ^{
        @try {
        gDeliverMany(name, @[text], ^(BOOL ok) {
            if (finished) return;
            finished = YES;
            blog(@"[s] deliver callback ok=%d -> %@", ok, text);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), gQueue, ^{
                gBusy = NO;
                scheduleNext();
            });
        });
        } @catch (NSException *e) {
            blog(@"[x] deliver exception %@: %@", e.name, e.reason);
            finished = YES;
            gBusy = NO;
            scheduleNext();
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25.0 * NSEC_PER_SEC)), gQueue, ^{
            if (finished) return;
            finished = YES;
            blog(@"[s] deliver TIMEOUT 25s -> %@", text);
            gBusy = NO;
            scheduleNext();
        });
    });
    } @catch (NSException *e) {
        blog(@"[x] tick exception %@: %@", e.name, e.reason);
        gBusy = NO;
        scheduleNext();
    }
}

static void scheduleNext(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), gQueue, ^{
        doTick();
    });
}

__attribute__((constructor))
static void Bot2Init(void) {
    initRegex();
    gQueue = dispatch_queue_create("bot2.tick", DISPATCH_QUEUE_SERIAL);
    gHome = NSHomeDirectory();
    gBotDir = [gHome stringByAppendingPathComponent:@"Documents/55bot"];
    gCfgPath = [gBotDir stringByAppendingPathComponent:@"pricing.json"];
    gLogPath = [gBotDir stringByAppendingPathComponent:@"bot.log"];
    gCursors = [NSMutableDictionary dictionary];
    gDbs = [NSMutableDictionary dictionary];
    gBooted = NO;
    gLaunchMs = (long long)([[NSDate date] timeIntervalSince1970] * 1000.0);

    [[NSFileManager defaultManager] createDirectoryAtPath:gBotDir
                              withIntermediateDirectories:YES attributes:nil error:nil];

    blog(@"=== Bot2 启动 ===");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), gQueue, ^{
        findDeliver();
        ensureDbRoot();
        // 先把已有会话的游标设到 MAX，避免把历史消息全部回一遍
        if (gDbRoot) {
            for (NSDictionary *c in conversations()) {
                cursorFor(c[@"dir"]);
            }
        }
        gBooted = YES;
        blog(@"[init] booted launch=%lld cursors=%lu", gLaunchMs, (unsigned long)gCursors.count);
        scheduleNext();
    });
}
