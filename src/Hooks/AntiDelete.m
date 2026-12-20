#import <UIKit/UIKit.h>
#import <sqlite3.h>
#import <dlfcn.h>
#import <unistd.h>
#import <os/lock.h>
#import "KKHooks.h"
#import "KKPreferences.h"
#import "KKMediaCache.h"
#import "KKRuntimeHelper.h"
#import "KKHookConfig.h"
#import "fishhook.h"

static const NSInteger kKKDeletedBadgeTag = 0x4B4B4445; // 'KKDE'

@interface NSObject (KKKakaoAntiDeleteSelectors)
- (NSInteger)sectionSentRawValue;
- (id)chatMessage:(long long)row;
@end

// ============================================================================
// Layer 1: SQLCipher / GRDB C Boundary Hooks
// KakaoTalk v26.11.1 marks deleted messages via:
//   `UPDATE Message SET type = (type | 16384), updatedAt = ... WHERE serverLogId IN (...)`
// or parameterized GRDB `UPDATE "Message" SET ... "type"=? ...` with bit 0x4000 (16384).
// ============================================================================

static int (*orig_sqlite3_prepare_v2)(sqlite3 *db, const char *zSql, int nByte, sqlite3_stmt **ppStmt, const char **pzTail) = NULL;
static int (*orig_sqlite3_prepare_v3)(sqlite3 *db, const char *zSql, int nByte, unsigned int prepFlags, sqlite3_stmt **ppStmt, const char **pzTail) = NULL;
static int (*orig_sqlite3_bind_int)(sqlite3_stmt *pStmt, int idx, int val) = NULL;
static int (*orig_sqlite3_bind_int64)(sqlite3_stmt *pStmt, int idx, sqlite3_int64 val) = NULL;
static int (*orig_sqlite3_column_int)(sqlite3_stmt *pStmt, int iCol) = NULL;
static sqlite3_int64 (*orig_sqlite3_column_int64)(sqlite3_stmt *pStmt, int iCol) = NULL;
static int (*orig_sqlite3_column_count)(sqlite3_stmt *pStmt) = NULL;
static const char *(*orig_sqlite3_column_name)(sqlite3_stmt *pStmt, int N) = NULL;
static int (*orig_sqlite3_finalize)(sqlite3_stmt *pStmt) = NULL;
static int (*orig_unlink)(const char *path) = NULL;

static os_unfair_lock gKKStmtLock = OS_UNFAIR_LOCK_INIT;
static CFMutableSetRef gKKMessageUpdateStmts = NULL;

static void KKTrackMessageUpdateStmt(sqlite3_stmt *stmt, BOOL track) {
    if (!stmt) return;
    os_unfair_lock_lock(&gKKStmtLock);
    if (!gKKMessageUpdateStmts) {
        gKKMessageUpdateStmts = CFSetCreateMutable(kCFAllocatorDefault, 0, NULL);
    }
    if (track) {
        CFSetAddValue(gKKMessageUpdateStmts, stmt);
    } else {
        CFSetRemoveValue(gKKMessageUpdateStmts, stmt);
    }
    os_unfair_lock_unlock(&gKKStmtLock);
}

static BOOL KKIsTrackedMessageUpdateStmt(sqlite3_stmt *stmt) {
    if (!stmt) return NO;
    BOOL tracked = NO;
    os_unfair_lock_lock(&gKKStmtLock);
    if (gKKMessageUpdateStmts) {
        tracked = CFSetContainsValue(gKKMessageUpdateStmts, stmt);
    }
    os_unfair_lock_unlock(&gKKStmtLock);
    return tracked;
}

static BOOL KKIsDeletedMessageTypeValue(int64_t val) {
    if ((val & kKKDeletedMessageTypeMask) == 0) return NO;
    int64_t baseType = (val & ~kKKDeletedMessageTypeMask);
    // Valid KakaoTalk user message base types are positive integers (1=Text, 2=Photo, 3=Video, 27=Collage, etc., < 256)
    return (baseType >= 1 && baseType < 256);
}

/// Parses serverLogIds from `WHERE serverLogId IN (12345, 67890)` and rewrites `(type | 16384)` -> `(type | 0)`.
static NSString *KKRewriteMessageDeleteSQLIfNeeded(const char *zSql, int nByte, BOOL *outIsMessageMutation) {
    if (!zSql) return nil;
    NSString *sql = (nByte >= 0)
        ? [[NSString alloc] initWithBytes:zSql length:(NSUInteger)nByte encoding:NSUTF8StringEncoding]
        : [NSString stringWithUTF8String:zSql];
    if (!sql) return nil;

    if (outIsMessageMutation) {
        BOOL touchesMessage = ([sql rangeOfString:@"UPDATE \"Message\"" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                               [sql rangeOfString:@"UPDATE Message " options:NSCaseInsensitiveSearch].location != NSNotFound);
        *outIsMessageMutation = touchesMessage;
    }

    if (![KKPreferences shared].antiDeleteMessage && ![KKPreferences shared].antiDeleteMedia) {
        return nil;
    }

    // Match KakaoTalk v26.11.1's `UPDATE Message SET type = (type | 16384)... WHERE serverLogId IN (...)`
    if ([sql containsString:@"UPDATE Message SET type = (type |"] && [sql containsString:@"16384"]) {
        NSRange inRange = [sql rangeOfString:@"serverLogId IN (" options:NSCaseInsensitiveSearch];
        if (inRange.location != NSNotFound) {
            NSUInteger start = NSMaxRange(inRange);
            NSRange closeParen = [sql rangeOfString:@")" options:0 range:NSMakeRange(start, sql.length - start)];
            if (closeParen.location != NSNotFound) {
                NSString *idList = [sql substringWithRange:NSMakeRange(start, closeParen.location - start)];
                NSArray<NSString *> *parts = [idList componentsSeparatedByString:@","];
                for (NSString *rawID in parts) {
                    NSString *trimmed = [rawID stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    if (trimmed.length > 0) {
                        [[KKMediaCache shared] markMessageAsDeleted:trimmed originalText:nil];
                    }
                }
            }
        }
        NSString *rewritten = [sql stringByReplacingOccurrencesOfString:@"(type | 16384)" withString:@"(type | 0)"];
        KKLog(@"AntiDelete SQL intercepted & neutralized: %@", sql);
        return rewritten;
    }

    return nil;
}

static int kk_sqlite3_prepare_v2(sqlite3 *db, const char *zSql, int nByte, sqlite3_stmt **ppStmt, const char **pzTail) {
    BOOL isMutation = NO;
    NSString *rewritten = KKRewriteMessageDeleteSQLIfNeeded(zSql, nByte, &isMutation);
    int rc;
    if (rewritten) {
        const char *utf8 = [rewritten UTF8String];
        rc = orig_sqlite3_prepare_v2(db, utf8, -1, ppStmt, NULL);
    } else {
        rc = orig_sqlite3_prepare_v2(db, zSql, nByte, ppStmt, pzTail);
    }
    if (rc == SQLITE_OK && isMutation && ppStmt && *ppStmt) {
        KKTrackMessageUpdateStmt(*ppStmt, YES);
    }
    return rc;
}

static int kk_sqlite3_prepare_v3(sqlite3 *db, const char *zSql, int nByte, unsigned int prepFlags, sqlite3_stmt **ppStmt, const char **pzTail) {
    BOOL isMutation = NO;
    NSString *rewritten = KKRewriteMessageDeleteSQLIfNeeded(zSql, nByte, &isMutation);
    int rc;
    if (rewritten) {
        const char *utf8 = [rewritten UTF8String];
        rc = orig_sqlite3_prepare_v3(db, utf8, -1, prepFlags, ppStmt, NULL);
    } else {
        rc = orig_sqlite3_prepare_v3(db, zSql, nByte, prepFlags, ppStmt, pzTail);
    }
    if (rc == SQLITE_OK && isMutation && ppStmt && *ppStmt) {
        KKTrackMessageUpdateStmt(*ppStmt, YES);
    }
    return rc;
}

static int kk_sqlite3_bind_int(sqlite3_stmt *pStmt, int idx, int val) {
    if (([KKPreferences shared].antiDeleteMessage || [KKPreferences shared].antiDeleteMedia) &&
        KKIsDeletedMessageTypeValue(val) &&
        KKIsTrackedMessageUpdateStmt(pStmt)) {
        int stripped = (int)(val & ~kKKDeletedMessageTypeMask);
        KKLog(@"AntiDelete stripped 0x4000 in sqlite3_bind_int: %d -> %d", val, stripped);
        val = stripped;
    }
    return orig_sqlite3_bind_int(pStmt, idx, val);
}

static int kk_sqlite3_bind_int64(sqlite3_stmt *pStmt, int idx, sqlite3_int64 val) {
    if (([KKPreferences shared].antiDeleteMessage || [KKPreferences shared].antiDeleteMedia) &&
        KKIsDeletedMessageTypeValue(val) &&
        KKIsTrackedMessageUpdateStmt(pStmt)) {
        sqlite3_int64 stripped = (val & ~kKKDeletedMessageTypeMask);
        KKLog(@"AntiDelete stripped 0x4000 in sqlite3_bind_int64: %lld -> %lld", val, stripped);
        val = stripped;
    }
    return orig_sqlite3_bind_int64(pStmt, idx, val);
}

static sqlite3_int64 KKUnmaskSelectedMessageTypeIfNeeded(sqlite3_stmt *pStmt, int iCol, sqlite3_int64 val) {
    if (![KKPreferences shared].antiDeleteMessage && ![KKPreferences shared].antiDeleteMedia) {
        return val;
    }
    if (!KKIsDeletedMessageTypeValue(val) || !orig_sqlite3_column_name) {
        return val;
    }
    const char *colName = orig_sqlite3_column_name(pStmt, iCol);
    if (!colName || strcmp(colName, "type") != 0) {
        return val;
    }
    // Also record sibling `serverLogId` column so the UI shows the [삭제됨] badge!
    if (orig_sqlite3_column_count && orig_sqlite3_column_int64) {
        int count = orig_sqlite3_column_count(pStmt);
        for (int c = 0; c < count; c++) {
            const char *sibling = orig_sqlite3_column_name(pStmt, c);
            if (sibling && (strcmp(sibling, "serverLogId") == 0 || strcmp(sibling, "serverLogID") == 0)) {
                sqlite3_int64 logId = orig_sqlite3_column_int64(pStmt, c);
                if (logId > 0) {
                    NSString *logIdStr = [NSString stringWithFormat:@"%lld", logId];
                    [[KKMediaCache shared] markMessageAsDeleted:logIdStr originalText:nil];
                }
                break;
            }
        }
    }
    return (val & ~kKKDeletedMessageTypeMask);
}

static int kk_sqlite3_column_int(sqlite3_stmt *pStmt, int iCol) {
    int val = orig_sqlite3_column_int(pStmt, iCol);
    return (int)KKUnmaskSelectedMessageTypeIfNeeded(pStmt, iCol, val);
}

static sqlite3_int64 kk_sqlite3_column_int64(sqlite3_stmt *pStmt, int iCol) {
    sqlite3_int64 val = orig_sqlite3_column_int64(pStmt, iCol);
    return KKUnmaskSelectedMessageTypeIfNeeded(pStmt, iCol, val);
}

static int kk_sqlite3_finalize(sqlite3_stmt *pStmt) {
    KKTrackMessageUpdateStmt(pStmt, NO);
    return orig_sqlite3_finalize(pStmt);
}

// ============================================================================
// Layer 2: Media File Preservation (Photos & Videos on Disk)
// Prevents KakaoTalk from unlinking/removing cached chat photos & videos.
// ============================================================================

static BOOL KKShouldProtectMediaPath(NSString *path) {
    if (![KKPreferences shared].antiDeleteMedia || [KKMediaCache shared].isClearingCache) {
        return NO;
    }
    if (path.length == 0) return NO;

    // Do not interfere with temporary upload scratch files in tmp/
    if ([path containsString:@"/tmp/"] || [path containsString:@"KKMediaBackup"]) {
        return NO;
    }

    NSString *ext = path.pathExtension.lowercaseString;
    static NSSet<NSString *> *mediaExts = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        mediaExts = [NSSet setWithObjects:
                     @"jpg", @"jpeg", @"png", @"gif", @"webp", @"heic", @"heif",
                     @"mp4", @"mov", @"m4v", @"m4a", @"aac", @"mp3", nil];
    });
    if ([mediaExts containsObject:ext]) {
        return YES;
    }
    // KakaoTalk hashed media cache files inside Caches/ or Documents/Chat...
    if ([path containsString:@"/Message"] ||
        [path containsString:@"/Media"] ||
        [path containsString:@"/Photo"] ||
        [path containsString:@"/Video"] ||
        [path containsString:@"/Image"]) {
        return YES;
    }
    return NO;
}

static int kk_unlink(const char *path) {
    if (path) {
        NSString *nsPath = [NSString stringWithUTF8String:path];
        if (KKShouldProtectMediaPath(nsPath)) {
            [[KKMediaCache shared] backupFileBeforeDeletion:nsPath];
            KKLog(@"AntiDelete blocked unlink() on media file: %@", nsPath.lastPathComponent);
            return 0; // Pretend removal succeeded so file remains intact in place
        }
    }
    return orig_unlink(path);
}

@interface KKFileManagerHooks : NSObject
@end

@implementation KKFileManagerHooks

- (BOOL)kk_removeItemAtPath:(NSString *)path error:(NSError **)error {
    if (KKShouldProtectMediaPath(path)) {
        [[KKMediaCache shared] backupFileBeforeDeletion:path];
        KKLog(@"AntiDelete blocked removeItemAtPath: %@", path.lastPathComponent);
        return YES;
    }
    return [self kk_removeItemAtPath:path error:error];
}

- (BOOL)kk_removeItemAtURL:(NSURL *)URL error:(NSError **)error {
    if (URL.isFileURL && KKShouldProtectMediaPath(URL.path)) {
        [[KKMediaCache shared] backupFileBeforeDeletion:URL.path];
        KKLog(@"AntiDelete blocked removeItemAtURL: %@", URL.path.lastPathComponent);
        return YES;
    }
    return [self kk_removeItemAtURL:URL error:error];
}

@end

// ============================================================================
// Layer 3: In-Memory `ChatMessage` & `ChattingTableViewController` Badge Hooks
// ============================================================================

@interface KKChatMessageAntiDeleteHooks : NSObject
@end

@implementation KKChatMessageAntiDeleteHooks

- (id)kk_updateType:(int)newType {
    if ([KKPreferences shared].antiDeleteMessage && KKIsDeletedMessageTypeValue(newType)) {
        NSString *logID = [KKRuntimeHelper extractIntegerField:@"serverLogID:" fromDescription:[self description]];
        if (logID.length > 0) {
            [[KKMediaCache shared] markMessageAsDeleted:logID originalText:nil];
        }
        KKLog(@"AntiDelete blocked ChatMessage -updateType:%d for serverLogID=%@", newType, logID ?: @"?");
        return self;
    }
    return [self kk_updateType:newType];
}

- (void)kk_chat_tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)indexPath {
    [self kk_chat_tableView:tableView willDisplayCell:cell forRowAtIndexPath:indexPath];

    if (![cell isKindOfClass:[UITableViewCell class]]) return;
    UIView *hostView = cell.contentView ?: cell;
    UILabel *badge = (UILabel *)[hostView viewWithTag:kKKDeletedBadgeTag];

    if (![KKPreferences shared].antiDeleteMessage) {
        badge.hidden = YES;
        return;
    }

    BOOL isDeleted = NO;
    if ([self respondsToSelector:@selector(sectionSentRawValue)] &&
        [self respondsToSelector:@selector(chatMessage:)]) {
        NSInteger sentSection = [self sectionSentRawValue];
        if (indexPath.section == sentSection) {
            id msg = [self chatMessage:(long long)indexPath.row];
            if (msg) {
                NSString *logID = [KKRuntimeHelper extractIntegerField:@"serverLogID:" fromDescription:[msg description]];
                if (logID.length > 0 && [[KKMediaCache shared] isMessageDeleted:logID]) {
                    isDeleted = YES;
                }
            }
        }
    }

    if (isDeleted) {
        if (!badge) {
            badge = [[UILabel alloc] init];
            badge.tag = kKKDeletedBadgeTag;
            badge.text = @" 삭제됨 ";
            badge.font = [UIFont systemFontOfSize:10.0 weight:UIFontWeightBold];
            badge.textColor = [UIColor whiteColor];
            badge.backgroundColor = [[UIColor systemRedColor] colorWithAlphaComponent:0.88];
            badge.layer.cornerRadius = 4.5;
            badge.clipsToBounds = YES;
            badge.translatesAutoresizingMaskIntoConstraints = NO;
            [hostView addSubview:badge];

            [NSLayoutConstraint activateConstraints:@[
                [badge.topAnchor constraintEqualToAnchor:hostView.topAnchor constant:2.0],
                [badge.trailingAnchor constraintEqualToAnchor:hostView.trailingAnchor constant:-12.0],
                [badge.heightAnchor constraintEqualToConstant:16.0]
            ]];
        }
        badge.hidden = NO;
        [hostView bringSubviewToFront:badge];
    } else {
        badge.hidden = YES;
    }
}

@end

void KKInitAntiDeleteHooks(void) {
    // Resolve helper column inspection functions directly from KakaoTalk's SQLCipher.framework
    void *sqlcipherHandle = dlopen("@rpath/SQLCipher.framework/SQLCipher", RTLD_LAZY | RTLD_NOLOAD);
    if (!sqlcipherHandle) {
        // Locate loaded SQLCipher image via dyld if @rpath lookup differs
        sqlcipherHandle = RTLD_DEFAULT;
    }
    orig_sqlite3_column_count = (int (*)(sqlite3_stmt *))dlsym(sqlcipherHandle, "sqlite3_column_count");
    orig_sqlite3_column_name  = (const char *(*)(sqlite3_stmt *, int))dlsym(sqlcipherHandle, "sqlite3_column_name");

    // 1. Rebind SQLCipher & POSIX unlink symbols across KakaoTalk and GRDB frameworks
    struct kk_rebinding rebindings[] = {
        { "sqlite3_prepare_v2",   (void *)kk_sqlite3_prepare_v2,   (void **)&orig_sqlite3_prepare_v2 },
        { "sqlite3_prepare_v3",   (void *)kk_sqlite3_prepare_v3,   (void **)&orig_sqlite3_prepare_v3 },
        { "sqlite3_bind_int",     (void *)kk_sqlite3_bind_int,     (void **)&orig_sqlite3_bind_int },
        { "sqlite3_bind_int64",   (void *)kk_sqlite3_bind_int64,   (void **)&orig_sqlite3_bind_int64 },
        { "sqlite3_column_int",   (void *)kk_sqlite3_column_int,   (void **)&orig_sqlite3_column_int },
        { "sqlite3_column_int64", (void *)kk_sqlite3_column_int64, (void **)&orig_sqlite3_column_int64 },
        { "sqlite3_finalize",     (void *)kk_sqlite3_finalize,     (void **)&orig_sqlite3_finalize },
        { "unlink",               (void *)kk_unlink,               (void **)&orig_unlink }
    };
    kk_rebind_symbols(rebindings, sizeof(rebindings) / sizeof(rebindings[0]));

    // Defensive dlsym fallbacks in case any symbol was not yet rebound at constructor time
    if (!orig_sqlite3_prepare_v2)   orig_sqlite3_prepare_v2   = dlsym(sqlcipherHandle, "sqlite3_prepare_v2");
    if (!orig_sqlite3_prepare_v3)   orig_sqlite3_prepare_v3   = dlsym(sqlcipherHandle, "sqlite3_prepare_v3");
    if (!orig_sqlite3_bind_int)     orig_sqlite3_bind_int     = dlsym(sqlcipherHandle, "sqlite3_bind_int");
    if (!orig_sqlite3_bind_int64)   orig_sqlite3_bind_int64   = dlsym(sqlcipherHandle, "sqlite3_bind_int64");
    if (!orig_sqlite3_column_int)   orig_sqlite3_column_int   = dlsym(sqlcipherHandle, "sqlite3_column_int");
    if (!orig_sqlite3_column_int64) orig_sqlite3_column_int64 = dlsym(sqlcipherHandle, "sqlite3_column_int64");
    if (!orig_sqlite3_finalize)     orig_sqlite3_finalize     = dlsym(sqlcipherHandle, "sqlite3_finalize");
    if (!orig_unlink)               orig_unlink               = dlsym(RTLD_DEFAULT, "unlink");

    // 2. Protect media files from NSFileManager removal
    [KKRuntimeHelper swizzleInstanceMethodOnClass:[NSFileManager class]
                                 originalSelector:@selector(removeItemAtPath:error:)
                                 swizzledSelector:@selector(kk_removeItemAtPath:error:)
                                 swizzledImpClass:[KKFileManagerHooks class]];

    [KKRuntimeHelper swizzleInstanceMethodOnClass:[NSFileManager class]
                                 originalSelector:@selector(removeItemAtURL:error:)
                                 swizzledSelector:@selector(kk_removeItemAtURL:error:)
                                 swizzledImpClass:[KKFileManagerHooks class]];

    // 3. Hook ChatMessage -updateType:
    Class chatMsgCls = NSClassFromString(kKKChatMessageBaseClassName);
    if (chatMsgCls) {
        [KKRuntimeHelper swizzleInstanceMethodOnClass:chatMsgCls
                                     originalSelector:@selector(updateType:)
                                     swizzledSelector:@selector(kk_updateType:)
                                     swizzledImpClass:[KKChatMessageAntiDeleteHooks class]];
    }

    // 4. Hook ChattingTableViewController -tableView:willDisplayCell:forRowAtIndexPath: for [삭제됨] badge
    Class chattingTableVCCls = NSClassFromString(kKKChattingTableVCClassName);
    if (chattingTableVCCls) {
        [KKRuntimeHelper swizzleInstanceMethodOnClass:chattingTableVCCls
                                     originalSelector:@selector(tableView:willDisplayCell:forRowAtIndexPath:)
                                     swizzledSelector:@selector(kk_chat_tableView:willDisplayCell:forRowAtIndexPath:)
                                     swizzledImpClass:[KKChatMessageAntiDeleteHooks class]];
    }
}
