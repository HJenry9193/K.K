#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>
#import <objc/runtime.h>
#import <sqlite3.h>
#import <dlfcn.h>
#import <unistd.h>
#import <os/lock.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import "KKHooks.h"
#import "KKPreferences.h"
#import "KKMediaCache.h"
#import "KKRuntimeHelper.h"
#import "KKHookConfig.h"
#import "fishhook.h"

static const NSInteger kKKDeletedBadgeTag = 0x4B4B4445; // 'KKDE'
static const void *kKKDeletedMessageAssocKey = &kKKDeletedMessageAssocKey;
static const void *kKKBadgeLeadingConstraintKey = &kKKBadgeLeadingConstraintKey;
static const void *kKKBadgeTrailingConstraintKey = &kKKBadgeTrailingConstraintKey;

@interface NSObject (KKKakaoAntiDeleteSelectors)
- (NSInteger)sectionSentRawValue;
- (id)chatMessage:(long long)row;
// TalkSharedBase.Chat properties
- (NSString *)lastMessage;
- (void)setLastMessage:(NSString *)msg;
- (long long)lastMessageID;
- (int)lastMessageType;
@end

static BOOL KKIsDeletedMessageTypeValue(int64_t val) {
    if ((val & kKKDeletedMessageTypeMask) == 0) return NO;
    int64_t baseType = (val & ~kKKDeletedMessageTypeMask);
    return (baseType >= 1 && baseType < 256);
}

// ============================================================================
// Layer 1: SQLCipher / GRDB Non-Destructive Statement Execution & Column Shield
// ============================================================================
// Why unread messages previously vanished:
// When a message was deleted BEFORE entering the chat room (`SYNCDLMSG` /
// `PendingRewrittenMessageManager`), GRDB ran a full `UPDATE "Message" SET
// "type"=16385, "message"='', "attachment"='', ... WHERE "id"=?`, or `CHATONROOM`
// ran `INSERT OR REPLACE INTO "Message"` with server-wiped `message`/`attachment`!
// Merely stripping `0x4000` from `type` let `sqlite3_step` wipe `message` & `attachment`.
//
// Now we:
// 1. Parse exact 1-based `?` parameter indices (`type`, `id`, `serverLogId`, `message`)
//    for `Message` and `OpenChatMessage` `UPDATE` & `INSERT` statements.
// 2. Intercept `sqlite3_step` on delete-mutation `UPDATE`s and `INSERT OR REPLACE`s so
//    locally stored `message` text and `attachment` media metadata are NEVER overwritten!
// 3. Cache incoming message text from `Chat` list previews, `INSERT`s, and delivered
//    `UNNotification`s so even rooms that hadn't synced `MessageDB` yet before deletion
//    can restore the original text when entering the chat room!
// ============================================================================

static int (*orig_sqlite3_prepare_v2)(sqlite3 *db, const char *zSql, int nByte, sqlite3_stmt **ppStmt, const char **pzTail) = NULL;
static int (*orig_sqlite3_prepare_v3)(sqlite3 *db, const char *zSql, int nByte, unsigned int prepFlags, sqlite3_stmt **ppStmt, const char **pzTail) = NULL;
static int (*orig_sqlite3_bind_int)(sqlite3_stmt *pStmt, int idx, int val) = NULL;
static int (*orig_sqlite3_bind_int64)(sqlite3_stmt *pStmt, int idx, sqlite3_int64 val) = NULL;
static int (*orig_sqlite3_bind_text)(sqlite3_stmt *pStmt, int idx, const char *zData, int nByte, void (*xDel)(void *)) = NULL;
static int (*orig_sqlite3_step)(sqlite3_stmt *pStmt) = NULL;
static int (*orig_sqlite3_reset)(sqlite3_stmt *pStmt) = NULL;
static int (*orig_sqlite3_clear_bindings)(sqlite3_stmt *pStmt) = NULL;
static int (*orig_sqlite3_finalize)(sqlite3_stmt *pStmt) = NULL;
static int (*orig_sqlite3_changes)(sqlite3 *db) = NULL;
static int (*orig_sqlite3_column_int)(sqlite3_stmt *pStmt, int iCol) = NULL;
static sqlite3_int64 (*orig_sqlite3_column_int64)(sqlite3_stmt *pStmt, int iCol) = NULL;
static const unsigned char *(*orig_sqlite3_column_text)(sqlite3_stmt *pStmt, int iCol) = NULL;
static int (*orig_sqlite3_column_count)(sqlite3_stmt *pStmt) = NULL;
static const char *(*orig_sqlite3_column_name)(sqlite3_stmt *pStmt, int N) = NULL;
static sqlite3 *(*orig_sqlite3_db_handle)(sqlite3_stmt *pStmt) = NULL;
static int (*orig_unlink)(const char *path) = NULL;

typedef NS_ENUM(uint8_t, KKStmtKind) {
    KKStmtKindNone = 0,
    KKStmtKindUpdate = 1,
    KKStmtKindInsert = 2,
};

@interface KKTrackedStmt : NSObject
@property (nonatomic, assign) KKStmtKind kind;
@property (nonatomic, copy) NSString *tableName; // @"Message" or @"OpenChatMessage"
@property (nonatomic, assign) int typeParamIdx;
@property (nonatomic, assign) int idParamIdx;
@property (nonatomic, assign) int serverLogIdParamIdx;
@property (nonatomic, assign) int messageParamIdx;

// Per-execution bound parameters
@property (nonatomic, assign) BOOL hasDeletedTypeBound;
@property (nonatomic, assign) sqlite3_int64 boundRawType;
@property (nonatomic, assign) sqlite3_int64 boundId;
@property (nonatomic, assign) sqlite3_int64 boundServerLogId;
@property (nonatomic, copy, nullable) NSString *boundMessageText;
- (void)resetExecutionBindings;
@end

@implementation KKTrackedStmt
- (void)resetExecutionBindings {
    _hasDeletedTypeBound = NO;
    _boundRawType = 0;
    _boundId = 0;
    _boundServerLogId = 0;
    _boundMessageText = nil;
}
@end

static os_unfair_lock gKKStmtLock = OS_UNFAIR_LOCK_INIT;
static CFMutableDictionaryRef gKKTrackedStmts = NULL;
static sqlite3 *gKKFakeChangesDB = NULL;
static __thread BOOL tKKInternalSQLiteCall = NO;
static __thread CFDataRef tKKSubstitutedColumnUTF8 = NULL;

static void KKSetTrackedStmt(sqlite3_stmt *stmt, KKTrackedStmt *info) {
    if (!stmt) return;
    os_unfair_lock_lock(&gKKStmtLock);
    if (!gKKTrackedStmts) {
        gKKTrackedStmts = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, NULL, &kCFTypeDictionaryValueCallBacks);
    }
    if (info) {
        CFDictionarySetValue(gKKTrackedStmts, stmt, (__bridge const void *)info);
    } else {
        CFDictionaryRemoveValue(gKKTrackedStmts, stmt);
    }
    os_unfair_lock_unlock(&gKKStmtLock);
}

static KKTrackedStmt *KKGetTrackedStmt(sqlite3_stmt *stmt) {
    if (!stmt) return nil;
    KKTrackedStmt *found = nil;
    os_unfair_lock_lock(&gKKStmtLock);
    if (gKKTrackedStmts) {
        found = (__bridge KKTrackedStmt *)CFDictionaryGetValue(gKKTrackedStmts, stmt);
    }
    os_unfair_lock_unlock(&gKKStmtLock);
    return found;
}

static NSString *KKCleanSQLIdentifier(NSString *raw) {
    return [[raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
            stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\"'`[]"]];
}

static KKTrackedStmt *KKAnalyzeMessageMutationSQL(NSString *sql) {
    if (sql.length < 12) return nil;
    NSString *trimmed = [sql stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

    // Fast pre-check
    if ([trimmed rangeOfString:@"Message" options:NSCaseInsensitiveSearch].location == NSNotFound) {
        return nil;
    }

    NSRegularExpression *updateRe = nil;
    NSRegularExpression *insertRe = nil;
    static NSRegularExpression *sUpdateRe = nil;
    static NSRegularExpression *sInsertRe = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sUpdateRe = [NSRegularExpression regularExpressionWithPattern:@"^UPDATE\\s+(?:OR\\s+\\w+\\s+)?[\"`\\[]?(Message|OpenChatMessage)[\"`\\]]?\\s+SET\\s+"
                                                              options:NSRegularExpressionCaseInsensitive
                                                                error:nil];
        sInsertRe = [NSRegularExpression regularExpressionWithPattern:@"^(?:INSERT(?:\\s+OR\\s+\\w+)?|REPLACE)\\s+INTO\\s+[\"`\\[]?(Message|OpenChatMessage)[\"`\\]]?\\s*\\(([^)]+)\\)\\s*VALUES"
                                                              options:NSRegularExpressionCaseInsensitive
                                                                error:nil];
    });
    updateRe = sUpdateRe;
    insertRe = sInsertRe;

    NSTextCheckingResult *insMatch = [insertRe firstMatchInString:trimmed options:0 range:NSMakeRange(0, trimmed.length)];
    if (insMatch && insMatch.numberOfRanges >= 3) {
        NSString *rawTable = [trimmed substringWithRange:[insMatch rangeAtIndex:1]];
        NSString *tableName = ([rawTable caseInsensitiveCompare:@"OpenChatMessage"] == NSOrderedSame) ? @"OpenChatMessage" : @"Message";
        NSString *colsStr = [trimmed substringWithRange:[insMatch rangeAtIndex:2]];
        NSArray<NSString *> *cols = [colsStr componentsSeparatedByString:@","];

        KKTrackedStmt *info = [[KKTrackedStmt alloc] init];
        info.kind = KKStmtKindInsert;
        info.tableName = tableName;
        for (NSUInteger i = 0; i < cols.count; i++) {
            NSString *col = KKCleanSQLIdentifier(cols[i]);
            int idx1 = (int)(i + 1);
            if ([col caseInsensitiveCompare:@"type"] == NSOrderedSame) info.typeParamIdx = idx1;
            else if ([col caseInsensitiveCompare:@"id"] == NSOrderedSame) info.idParamIdx = idx1;
            else if ([col caseInsensitiveCompare:@"serverLogId"] == NSOrderedSame) info.serverLogIdParamIdx = idx1;
            else if ([col caseInsensitiveCompare:@"message"] == NSOrderedSame) info.messageParamIdx = idx1;
        }
        return info;
    }

    NSTextCheckingResult *updMatch = [updateRe firstMatchInString:trimmed options:0 range:NSMakeRange(0, trimmed.length)];
    if (updMatch && updMatch.numberOfRanges >= 2) {
        NSString *rawTable = [trimmed substringWithRange:[updMatch rangeAtIndex:1]];
        NSString *tableName = ([rawTable caseInsensitiveCompare:@"OpenChatMessage"] == NSOrderedSame) ? @"OpenChatMessage" : @"Message";

        KKTrackedStmt *info = [[KKTrackedStmt alloc] init];
        info.kind = KKStmtKindUpdate;
        info.tableName = tableName;

        // Walk '?' placeholders outside single/double-quoted literals to map `col = ?`
        int paramIdx = 0;
        BOOL inSingle = NO;
        BOOL inDouble = NO;
        NSUInteger len = trimmed.length;
        for (NSUInteger pos = 0; pos < len; pos++) {
            unichar ch = [trimmed characterAtIndex:pos];
            if (ch == '\'' && !inDouble) { inSingle = !inSingle; continue; }
            if (ch == '"' && !inSingle)  { inDouble = !inDouble; continue; }
            if (!inSingle && !inDouble && ch == '?') {
                paramIdx++;
                // Scan backwards before '=' to extract the column identifier
                NSInteger back = (NSInteger)pos - 1;
                while (back >= 0 && [[NSCharacterSet whitespaceAndNewlineCharacterSet] characterIsMember:[trimmed characterAtIndex:(NSUInteger)back]]) {
                    back--;
                }
                if (back >= 0 && [trimmed characterAtIndex:(NSUInteger)back] == '=') {
                    back--;
                    while (back >= 0 && [[NSCharacterSet whitespaceAndNewlineCharacterSet] characterIsMember:[trimmed characterAtIndex:(NSUInteger)back]]) {
                        back--;
                    }
                    if (back >= 0 && ([trimmed characterAtIndex:(NSUInteger)back] == '"' || [trimmed characterAtIndex:(NSUInteger)back] == '`')) {
                        back--;
                    }
                    NSInteger endIdent = back;
                    while (back >= 0) {
                        unichar ic = [trimmed characterAtIndex:(NSUInteger)back];
                        if ((ic >= 'a' && ic <= 'z') || (ic >= 'A' && ic <= 'Z') || (ic >= '0' && ic <= '9') || ic == '_') {
                            back--;
                        } else {
                            break;
                        }
                    }
                    if (endIdent > back) {
                        NSString *ident = [trimmed substringWithRange:NSMakeRange((NSUInteger)(back + 1), (NSUInteger)(endIdent - back))];
                        if ([ident caseInsensitiveCompare:@"type"] == NSOrderedSame && info.typeParamIdx == 0) {
                            info.typeParamIdx = paramIdx;
                        } else if ([ident caseInsensitiveCompare:@"id"] == NSOrderedSame) {
                            info.idParamIdx = paramIdx;
                        } else if ([ident caseInsensitiveCompare:@"serverLogId"] == NSOrderedSame) {
                            info.serverLogIdParamIdx = paramIdx;
                        } else if ([ident caseInsensitiveCompare:@"message"] == NSOrderedSame && info.messageParamIdx == 0) {
                            info.messageParamIdx = paramIdx;
                        }
                    }
                }
            }
        }
        return info;
    }

    return nil;
}

static NSString *KKRewriteLiteralDeleteSQLIfNeeded(const char *zSql, int nByte, KKTrackedStmt **outTracked) {
    if (!zSql) return nil;
    NSString *sql = (nByte >= 0)
        ? [[NSString alloc] initWithBytes:zSql length:(NSUInteger)nByte encoding:NSUTF8StringEncoding]
        : [NSString stringWithUTF8String:zSql];
    if (!sql) return nil;

    if (outTracked) {
        *outTracked = KKAnalyzeMessageMutationSQL(sql);
    }

    if (![KKPreferences shared].antiDeleteMessage && ![KKPreferences shared].antiDeleteMedia) {
        return nil;
    }

    if ([sql containsString:@"SET type = (type |"] && [sql containsString:@"16384"]) {
        NSRange inRange = [sql rangeOfString:@"serverLogId IN (" options:NSCaseInsensitiveSearch];
        if (inRange.location != NSNotFound) {
            NSUInteger start = NSMaxRange(inRange);
            NSRange closeParen = [sql rangeOfString:@")" options:0 range:NSMakeRange(start, sql.length - start)];
            if (closeParen.location != NSNotFound) {
                NSString *idList = [sql substringWithRange:NSMakeRange(start, closeParen.location - start)];
                for (NSString *rawID in [idList componentsSeparatedByString:@","]) {
                    NSString *trimmedID = [rawID stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    if (trimmedID.length > 0) {
                        [[KKMediaCache shared] markMessageAsDeleted:trimmedID originalText:nil];
                    }
                }
            }
        }
        // Exact 14-byte replacement preserves pzTail byte offsets for GRDB
        return [sql stringByReplacingOccurrencesOfString:@"(type | 16384)" withString:@"(type |     0)"];
    }

    return nil;
}

/// Queries existing row content directly via `orig_sqlite3_*` without triggering hooks.
static BOOL KKLookupExistingRowInDB(sqlite3 *db,
                                    NSString *tableName,
                                    sqlite3_int64 rowId,
                                    sqlite3_int64 serverLogId,
                                    sqlite3_int64 *outServerLogId,
                                    NSString **outMessage,
                                    NSString **outAttachment) {
    if (!db || !orig_sqlite3_prepare_v2 || !orig_sqlite3_step || !orig_sqlite3_finalize || !orig_sqlite3_bind_int64) {
        return NO;
    }
    if (rowId <= 0 && serverLogId <= 0) return NO;

    NSString *whereCol = (serverLogId > 0) ? @"serverLogId" : @"id";
    sqlite3_int64 keyVal = (serverLogId > 0) ? serverLogId : rowId;
    NSString *query = [NSString stringWithFormat:@"SELECT serverLogId, message, attachment FROM \"%@\" WHERE \"%@\" = ? LIMIT 1",
                       tableName ?: @"Message", whereCol];

    BOOL found = NO;
    tKKInternalSQLiteCall = YES;
    sqlite3_stmt *qStmt = NULL;
    if (orig_sqlite3_prepare_v2(db, query.UTF8String, -1, &qStmt, NULL) == SQLITE_OK && qStmt) {
        orig_sqlite3_bind_int64(qStmt, 1, keyVal);
        if (orig_sqlite3_step(qStmt) == SQLITE_ROW) {
            found = YES;
            if (outServerLogId && orig_sqlite3_column_int64) {
                *outServerLogId = orig_sqlite3_column_int64(qStmt, 0);
            }
            if (outMessage && orig_sqlite3_column_text) {
                const unsigned char *m = orig_sqlite3_column_text(qStmt, 1);
                *outMessage = m ? [NSString stringWithUTF8String:(const char *)m] : nil;
            }
            if (outAttachment && orig_sqlite3_column_text) {
                const unsigned char *a = orig_sqlite3_column_text(qStmt, 2);
                *outAttachment = a ? [NSString stringWithUTF8String:(const char *)a] : nil;
            }
        }
        orig_sqlite3_finalize(qStmt);
    }
    tKKInternalSQLiteCall = NO;
    return found;
}

static int kk_sqlite3_prepare_v2(sqlite3 *db, const char *zSql, int nByte, sqlite3_stmt **ppStmt, const char **pzTail) {
    if (tKKInternalSQLiteCall) {
        return orig_sqlite3_prepare_v2(db, zSql, nByte, ppStmt, pzTail);
    }
    KKTrackedStmt *tracked = nil;
    NSString *rewritten = KKRewriteLiteralDeleteSQLIfNeeded(zSql, nByte, &tracked);
    int rc;
    if (rewritten) {
        const char *utf8 = [rewritten UTF8String];
        const char *rewrittenTail = NULL;
        rc = orig_sqlite3_prepare_v2(db, utf8, -1, ppStmt, pzTail ? &rewrittenTail : NULL);
        if (pzTail) {
            *pzTail = rewrittenTail ? (zSql + (rewrittenTail - utf8)) : zSql;
        }
    } else {
        rc = orig_sqlite3_prepare_v2(db, zSql, nByte, ppStmt, pzTail);
    }
    if (rc == SQLITE_OK && tracked && ppStmt && *ppStmt) {
        KKSetTrackedStmt(*ppStmt, tracked);
    }
    return rc;
}

static int kk_sqlite3_prepare_v3(sqlite3 *db, const char *zSql, int nByte, unsigned int prepFlags, sqlite3_stmt **ppStmt, const char **pzTail) {
    if (tKKInternalSQLiteCall) {
        return orig_sqlite3_prepare_v3(db, zSql, nByte, prepFlags, ppStmt, pzTail);
    }
    KKTrackedStmt *tracked = nil;
    NSString *rewritten = KKRewriteLiteralDeleteSQLIfNeeded(zSql, nByte, &tracked);
    int rc;
    if (rewritten) {
        const char *utf8 = [rewritten UTF8String];
        const char *rewrittenTail = NULL;
        rc = orig_sqlite3_prepare_v3(db, utf8, -1, prepFlags, ppStmt, pzTail ? &rewrittenTail : NULL);
        if (pzTail) {
            *pzTail = rewrittenTail ? (zSql + (rewrittenTail - utf8)) : zSql;
        }
    } else {
        rc = orig_sqlite3_prepare_v3(db, zSql, nByte, prepFlags, ppStmt, pzTail);
    }
    if (rc == SQLITE_OK && tracked && ppStmt && *ppStmt) {
        KKSetTrackedStmt(*ppStmt, tracked);
    }
    return rc;
}

static void KKRecordIntBindingOnTrackedStmt(KKTrackedStmt *info, int idx, sqlite3_int64 val) {
    if (!info) return;
    if (idx == info.typeParamIdx) {
        info.boundRawType = val;
        info.hasDeletedTypeBound = KKIsDeletedMessageTypeValue(val);
    } else if (idx == info.idParamIdx) {
        info.boundId = val;
    } else if (idx == info.serverLogIdParamIdx) {
        info.boundServerLogId = val;
    }
}

static int kk_sqlite3_bind_int(sqlite3_stmt *pStmt, int idx, int val) {
    if (!tKKInternalSQLiteCall) {
        KKTrackedStmt *info = KKGetTrackedStmt(pStmt);
        if (info) {
            KKRecordIntBindingOnTrackedStmt(info, idx, (sqlite3_int64)val);
        }
    }
    return orig_sqlite3_bind_int(pStmt, idx, val);
}

static int kk_sqlite3_bind_int64(sqlite3_stmt *pStmt, int idx, sqlite3_int64 val) {
    if (!tKKInternalSQLiteCall) {
        KKTrackedStmt *info = KKGetTrackedStmt(pStmt);
        if (info) {
            KKRecordIntBindingOnTrackedStmt(info, idx, val);
        }
    }
    return orig_sqlite3_bind_int64(pStmt, idx, val);
}

static int kk_sqlite3_bind_text(sqlite3_stmt *pStmt, int idx, const char *zData, int nByte, void (*xDel)(void *)) {
    if (!tKKInternalSQLiteCall && zData) {
        KKTrackedStmt *info = KKGetTrackedStmt(pStmt);
        if (info && idx == info.messageParamIdx) {
            NSString *str = (nByte >= 0)
                ? [[NSString alloc] initWithBytes:zData length:(NSUInteger)nByte encoding:NSUTF8StringEncoding]
                : [NSString stringWithUTF8String:zData];
            info.boundMessageText = str;
        }
    }
    return orig_sqlite3_bind_text(pStmt, idx, zData, nByte, xDel);
}

static int kk_sqlite3_step(sqlite3_stmt *pStmt) {
    if (tKKInternalSQLiteCall) {
        return orig_sqlite3_step(pStmt);
    }

    KKTrackedStmt *info = KKGetTrackedStmt(pStmt);
    if (!info) {
        return orig_sqlite3_step(pStmt);
    }

    BOOL antiDeleteActive = ([KKPreferences shared].antiDeleteMessage || [KKPreferences shared].antiDeleteMedia);

    // Case 1: Normal non-deleted INSERT -> cache incoming text so we have it even if deleted later!
    if (info.kind == KKStmtKindInsert && !info.hasDeletedTypeBound) {
        if (info.boundServerLogId > 0 && info.boundMessageText.length > 0) {
            NSString *logIdStr = [NSString stringWithFormat:@"%lld", info.boundServerLogId];
            [[KKMediaCache shared] cacheLiveMessageText:info.boundMessageText forMessageID:logIdStr];
        }
        return orig_sqlite3_step(pStmt);
    }

    if (!antiDeleteActive || !info.hasDeletedTypeBound) {
        return orig_sqlite3_step(pStmt);
    }

    sqlite3 *db = orig_sqlite3_db_handle ? orig_sqlite3_db_handle(pStmt) : NULL;

    // Case 2: Destructive Delete UPDATE (`PendingRewrittenMessageManager` / `SYNCDLMSG`)!
    // Block the step completely so SQLite retains original `type`, `message`, and `attachment`!
    if (info.kind == KKStmtKindUpdate) {
        sqlite3_int64 resolvedLogId = info.boundServerLogId;
        NSString *existingMsg = nil;
        if (db) {
            KKLookupExistingRowInDB(db, info.tableName, info.boundId, info.boundServerLogId, &resolvedLogId, &existingMsg, NULL);
        }
        if (resolvedLogId > 0) {
            NSString *logIdStr = [NSString stringWithFormat:@"%lld", resolvedLogId];
            [[KKMediaCache shared] markMessageAsDeleted:logIdStr originalText:existingMsg];
        }
        KKLog(@"AntiDelete blocked destructive SQLite UPDATE on %@ (serverLogId=%lld, id=%lld)",
              info.tableName, resolvedLogId, info.boundId);
        os_unfair_lock_lock(&gKKStmtLock);
        gKKFakeChangesDB = db;
        os_unfair_lock_unlock(&gKKStmtLock);
        [info resetExecutionBindings];
        return SQLITE_DONE;
    }

    // Case 3: Deleted INSERT / INSERT OR REPLACE (`MCHATLOGS` / `CHATONROOM` on first room entry after deletion)
    if (info.kind == KKStmtKindInsert && info.boundServerLogId > 0) {
        NSString *logIdStr = [NSString stringWithFormat:@"%lld", info.boundServerLogId];
        sqlite3_int64 existingLogId = 0;
        NSString *existingMsg = nil;
        NSString *existingAtt = nil;

        // 3a. If local DB already has this message with real text or media attachment, do NOT overwrite it!
        if (db && KKLookupExistingRowInDB(db, info.tableName, 0, info.boundServerLogId, &existingLogId, &existingMsg, &existingAtt)) {
            BOOL hasLocalContent = (![KKMediaCache isPlaceholderOrWipedMessageText:existingMsg] ||
                                    (existingAtt.length > 2 && ![existingAtt isEqualToString:@"{}"]));
            if (hasLocalContent) {
                [[KKMediaCache shared] markMessageAsDeleted:logIdStr originalText:existingMsg];
                KKLog(@"AntiDelete blocked INSERT OR REPLACE from overwriting preserved local row serverLogId=%@", logIdStr);
                os_unfair_lock_lock(&gKKStmtLock);
                gKKFakeChangesDB = db;
                os_unfair_lock_unlock(&gKKStmtLock);
                [info resetExecutionBindings];
                return SQLITE_DONE;
            }
        }

        // 3b. Row was not in MessageDB yet — check if we captured its original text earlier (e.g. from Chat list preview or Push)!
        NSString *preservedText = nil;
        if (![KKMediaCache isPlaceholderOrWipedMessageText:info.boundMessageText]) {
            preservedText = info.boundMessageText;
        } else {
            preservedText = [[KKMediaCache shared] originalTextForDeletedMessage:logIdStr];
        }

        if (preservedText.length > 0 && info.typeParamIdx > 0) {
            [[KKMediaCache shared] markMessageAsDeleted:logIdStr originalText:preservedText];
            sqlite3_int64 cleanType = (info.boundRawType & ~kKKDeletedMessageTypeMask);
            if (cleanType <= 0) cleanType = 1;
            orig_sqlite3_bind_int64(pStmt, info.typeParamIdx, cleanType);
            if (info.messageParamIdx > 0 && [KKMediaCache isPlaceholderOrWipedMessageText:info.boundMessageText]) {
                orig_sqlite3_bind_text(pStmt, info.messageParamIdx, preservedText.UTF8String, -1, SQLITE_TRANSIENT);
            }
            KKLog(@"AntiDelete restored unread deleted message during INSERT for serverLogId=%@", logIdStr);
        }
    }

    return orig_sqlite3_step(pStmt);
}

static int kk_sqlite3_changes(sqlite3 *db) {
    if (!tKKInternalSQLiteCall && db) {
        BOOL shouldFake = NO;
        os_unfair_lock_lock(&gKKStmtLock);
        if (gKKFakeChangesDB == db) {
            gKKFakeChangesDB = NULL;
            shouldFake = YES;
        }
        os_unfair_lock_unlock(&gKKStmtLock);
        if (shouldFake) {
            return 1;
        }
    }
    return orig_sqlite3_changes(db);
}

static int kk_sqlite3_reset(sqlite3_stmt *pStmt) {
    if (!tKKInternalSQLiteCall) {
        KKTrackedStmt *info = KKGetTrackedStmt(pStmt);
        if (info) [info resetExecutionBindings];
    }
    return orig_sqlite3_reset(pStmt);
}

static int kk_sqlite3_clear_bindings(sqlite3_stmt *pStmt) {
    if (!tKKInternalSQLiteCall) {
        KKTrackedStmt *info = KKGetTrackedStmt(pStmt);
        if (info) [info resetExecutionBindings];
    }
    return orig_sqlite3_clear_bindings(pStmt);
}

static int kk_sqlite3_finalize(sqlite3_stmt *pStmt) {
    KKSetTrackedStmt(pStmt, nil);
    return orig_sqlite3_finalize(pStmt);
}

static sqlite3_int64 KKFindSiblingServerLogIdInSelect(sqlite3_stmt *pStmt) {
    if (!orig_sqlite3_column_count || !orig_sqlite3_column_name || !orig_sqlite3_column_int64) {
        return 0;
    }
    int count = orig_sqlite3_column_count(pStmt);
    for (int c = 0; c < count; c++) {
        const char *sibling = orig_sqlite3_column_name(pStmt, c);
        if (sibling && (strcmp(sibling, "serverLogId") == 0 || strcmp(sibling, "serverLogID") == 0)) {
            return orig_sqlite3_column_int64(pStmt, c);
        }
    }
    return 0;
}

static BOOL KKSelectRowHasRestorableContent(sqlite3_stmt *pStmt, NSString *logIdStr) {
    if (logIdStr.length > 0 && [[KKMediaCache shared] originalTextForDeletedMessage:logIdStr].length > 0) {
        return YES;
    }
    if (!orig_sqlite3_column_count || !orig_sqlite3_column_name || !orig_sqlite3_column_text) {
        return NO;
    }
    int count = orig_sqlite3_column_count(pStmt);
    for (int c = 0; c < count; c++) {
        const char *sibling = orig_sqlite3_column_name(pStmt, c);
        if (!sibling) continue;
        if (strcmp(sibling, "message") == 0) {
            const unsigned char *rawMsg = orig_sqlite3_column_text(pStmt, c);
            NSString *msgStr = rawMsg ? [NSString stringWithUTF8String:(const char *)rawMsg] : nil;
            if (![KKMediaCache isPlaceholderOrWipedMessageText:msgStr]) {
                return YES;
            }
        } else if (strcmp(sibling, "attachment") == 0) {
            const unsigned char *rawAtt = orig_sqlite3_column_text(pStmt, c);
            if (rawAtt && strlen((const char *)rawAtt) > 2 && strcmp((const char *)rawAtt, "{}") != 0) {
                return YES;
            }
        }
    }
    return NO;
}

static sqlite3_int64 KKUnmaskSelectedMessageTypeIfNeeded(sqlite3_stmt *pStmt, int iCol, sqlite3_int64 val) {
    if (tKKInternalSQLiteCall) return val;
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
    sqlite3_int64 logId = KKFindSiblingServerLogIdInSelect(pStmt);
    NSString *logIdStr = (logId > 0) ? [NSString stringWithFormat:@"%lld", logId] : nil;

    // Only unmask 0x4000 when we actually have real text, media attachment, or cached text to display!
    if (!KKSelectRowHasRestorableContent(pStmt, logIdStr)) {
        return val;
    }
    if (logIdStr.length > 0) {
        [[KKMediaCache shared] markMessageAsDeleted:logIdStr originalText:nil];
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

static const unsigned char *kk_sqlite3_column_text(sqlite3_stmt *pStmt, int iCol) {
    const unsigned char *raw = orig_sqlite3_column_text(pStmt, iCol);
    if (tKKInternalSQLiteCall || ![KKPreferences shared].antiDeleteMessage || !orig_sqlite3_column_name) {
        return raw;
    }
    const char *colName = orig_sqlite3_column_name(pStmt, iCol);
    if (!colName || strcmp(colName, "message") != 0) {
        return raw;
    }
    NSString *currentStr = raw ? [NSString stringWithUTF8String:(const char *)raw] : nil;
    sqlite3_int64 logId = KKFindSiblingServerLogIdInSelect(pStmt);
    if (logId <= 0) return raw;
    NSString *logIdStr = [NSString stringWithFormat:@"%lld", logId];

    if (![KKMediaCache isPlaceholderOrWipedMessageText:currentStr]) {
        [[KKMediaCache shared] cacheLiveMessageText:currentStr forMessageID:logIdStr];
        return raw;
    }

    NSString *preserved = [[KKMediaCache shared] originalTextForDeletedMessage:logIdStr];
    if (preserved.length > 0) {
        [[KKMediaCache shared] markMessageAsDeleted:logIdStr originalText:preserved];
        const char *utf8 = preserved.UTF8String;
        if (utf8) {
            if (tKKSubstitutedColumnUTF8) {
                CFRelease(tKKSubstitutedColumnUTF8);
                tKKSubstitutedColumnUTF8 = NULL;
            }
            tKKSubstitutedColumnUTF8 = CFDataCreate(kCFAllocatorDefault, (const UInt8 *)utf8, (CFIndex)strlen(utf8) + 1);
            if (tKKSubstitutedColumnUTF8) {
                return (const unsigned char *)CFDataGetBytePtr(tKKSubstitutedColumnUTF8);
            }
        }
    }
    return raw;
}

// ============================================================================
// Layer 2: Media File Preservation (Photos & Videos on Disk)
// ============================================================================

static BOOL KKShouldProtectMediaPath(NSString *path) {
    if (![KKPreferences shared].antiDeleteMedia || [KKMediaCache shared].isClearingCache) {
        return NO;
    }
    if (path.length == 0) return NO;
    if ([path containsString:@"/tmp/"] ||
        [path containsString:@"KKMediaBackup"] ||
        [path containsString:@"AdFit"] ||
        [path containsString:@"BizBoard"]) {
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
            return 0;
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
        return YES;
    }
    return [self kk_removeItemAtPath:path error:error];
}

- (BOOL)kk_removeItemAtURL:(NSURL *)URL error:(NSError **)error {
    if (URL.isFileURL && KKShouldProtectMediaPath(URL.path)) {
        [[KKMediaCache shared] backupFileBeforeDeletion:URL.path];
        return YES;
    }
    return [self kk_removeItemAtURL:URL error:error];
}

@end

// ============================================================================
// Layer 3: Real-Time `Chat` Preview Vault + `ChatMessage` + Push Harvester + Badge
// ============================================================================

@interface KKChatListPreviewAntiDeleteHooks : NSObject
@end

@implementation KKChatListPreviewAntiDeleteHooks

- (void)kk_setLastMessageID:(long long)msgID {
    [self kk_setLastMessageID:msgID];
    if (msgID > 0 && [self respondsToSelector:@selector(lastMessage)] && [self respondsToSelector:@selector(lastMessageType)]) {
        if (!KKIsDeletedMessageTypeValue([self lastMessageType])) {
            NSString *cur = [self lastMessage];
            if (![KKMediaCache isPlaceholderOrWipedMessageText:cur]) {
                [[KKMediaCache shared] cacheLiveMessageText:cur forMessageID:[NSString stringWithFormat:@"%lld", msgID]];
            }
        }
    }
}

- (void)kk_setLastMessage:(NSString *)msg {
    long long msgID = [self respondsToSelector:@selector(lastMessageID)] ? [self lastMessageID] : 0;
    NSString *logIdStr = (msgID > 0) ? [NSString stringWithFormat:@"%lld", msgID] : nil;

    if (logIdStr.length > 0) {
        if (![KKMediaCache isPlaceholderOrWipedMessageText:msg]) {
            [[KKMediaCache shared] cacheLiveMessageText:msg forMessageID:logIdStr];
        } else if ([KKPreferences shared].antiDeleteMessage) {
            NSString *preserved = [[KKMediaCache shared] originalTextForDeletedMessage:logIdStr];
            if (preserved.length > 0) {
                [[KKMediaCache shared] markMessageAsDeleted:logIdStr originalText:preserved];
                NSString *badgedPreview = [preserved hasPrefix:@"[삭제됨] "]
                    ? preserved
                    : [NSString stringWithFormat:@"[삭제됨] %@", preserved];
                [self kk_setLastMessage:badgedPreview];
                return;
            }
        }
    }
    [self kk_setLastMessage:msg];
}

- (void)kk_setLastMessageType:(int)type {
    if ([KKPreferences shared].antiDeleteMessage && KKIsDeletedMessageTypeValue(type)) {
        long long msgID = [self respondsToSelector:@selector(lastMessageID)] ? [self lastMessageID] : 0;
        NSString *curMsg = [self respondsToSelector:@selector(lastMessage)] ? [self lastMessage] : nil;
        if (msgID > 0) {
            NSString *logIdStr = [NSString stringWithFormat:@"%lld", msgID];
            [[KKMediaCache shared] markMessageAsDeleted:logIdStr originalText:curMsg];
            NSString *preserved = [[KKMediaCache shared] originalTextForDeletedMessage:logIdStr];
            if (preserved.length > 0) {
                type = (int)(type & ~kKKDeletedMessageTypeMask);
                if (![curMsg hasPrefix:@"[삭제됨] "] && [self respondsToSelector:@selector(setLastMessage:)]) {
                    [self setLastMessage:[NSString stringWithFormat:@"[삭제됨] %@", preserved]];
                }
            }
        }
    }
    [self kk_setLastMessageType:type];
}

@end

static void KKHarvestDeliveredPushNotifications(void) {
    if (![KKPreferences shared].antiDeleteMessage) return;
    [[UNUserNotificationCenter currentNotificationCenter] getDeliveredNotificationsWithCompletionHandler:^(NSArray<UNNotification *> *notifications) {
        for (UNNotification *noti in notifications) {
            UNNotificationContent *content = noti.request.content;
            NSString *body = content.body;
            if ([KKMediaCache isPlaceholderOrWipedMessageText:body]) continue;

            NSDictionary *userInfo = content.userInfo;
            id rawLogId = userInfo[@"logId"] ?: userInfo[@"log_id"] ?: userInfo[@"serverLogId"];
            if (!rawLogId && [userInfo[@"chatLog"] isKindOfClass:[NSDictionary class]]) {
                rawLogId = userInfo[@"chatLog"][@"logId"] ?: userInfo[@"chatLog"][@"log_id"];
            }
            if (rawLogId) {
                NSString *logIdStr = [NSString stringWithFormat:@"%@", rawLogId];
                if (logIdStr.length > 0 && ![logIdStr isEqualToString:@"0"]) {
                    [[KKMediaCache shared] cacheLiveMessageText:body forMessageID:logIdStr];
                }
            }
        }
    }];
}

static NSHashTable<UIViewController *> *gKKActiveChatTableVCs = nil;

static NSString *KKExtractServerLogIDFromMessage(id msg) {
    if (!msg) return nil;
    NSString *desc = [msg description];
    if (desc.length == 0) return nil;
    NSString *logID = [KKRuntimeHelper extractIntegerField:@"serverLogID:" fromDescription:desc];
    if (logID.length == 0) {
        logID = [KKRuntimeHelper extractIntegerField:@"serverLogId:" fromDescription:desc];
    }
    if (logID.length == 0) {
        logID = [KKRuntimeHelper extractIntegerField:@"logID:" fromDescription:desc];
    }
    return ([logID isEqualToString:@"0"]) ? nil : logID;
}

/// Walks `root` subviews (depth <= 4) to locate `_TtC9KakaoTalk19UserMessageCellView` (or subclass)
/// and extracts both its `message` ivar and horizontal bubble center so we know left vs right alignment.
static UIView *KKFindMessageCellViewInHierarchy(UIView *root, int depth) {
    if (!root || depth > 4) return nil;
    NSString *clsName = NSStringFromClass([root class]);
    if ([clsName containsString:@"MessageCellView"]) {
        return root;
    }
    for (UIView *sub in root.subviews) {
        UIView *found = KKFindMessageCellViewInHierarchy(sub, depth + 1);
        if (found) return found;
    }
    return nil;
}

static id KKExtractChatMessageFromCell(UITableViewCell *cell) {
    UIView *msgCellView = KKFindMessageCellViewInHierarchy(cell, 0);
    if (!msgCellView) return nil;
    Ivar msgIvar = class_getInstanceVariable([msgCellView class], "message");
    if (msgIvar) {
        return object_getIvar(msgCellView, msgIvar);
    }
    return nil;
}

static BOOL KKDetectIsOutgoingRightAlignedBubble(UITableViewCell *cell, UIView *msgCellView) {
    CGFloat cellWidth = cell.bounds.size.width;
    if (cellWidth < 100.0) cellWidth = UIScreen.mainScreen.bounds.size.width;
    UIView *probeRoot = msgCellView ?: cell.contentView;
    if (!probeRoot) return NO;

    // Inspect visible subviews inside UserMessageCellView / contentView to determine where the main bubble sits
    CGFloat weightedMidX = 0.0;
    CGFloat maxArea = 0.0;
    for (UIView *sub in probeRoot.subviews) {
        if (sub.hidden || sub.alpha < 0.05 || sub.tag == kKKDeletedBadgeTag) continue;
        CGRect frameInCell = [sub convertRect:sub.bounds toView:cell];
        if (frameInCell.size.width >= cellWidth * 0.92 || frameInCell.size.width < 16.0 || frameInCell.size.height < 16.0) {
            continue;
        }
        CGFloat area = frameInCell.size.width * frameInCell.size.height;
        if (area > maxArea) {
            maxArea = area;
            weightedMidX = CGRectGetMidX(frameInCell);
        }
    }
    if (maxArea > 0.0) {
        return (weightedMidX > cellWidth * 0.54);
    }
    return NO;
}

static BOOL KKIsChatMessageMarkedDeleted(id msg) {
    if (!msg) return NO;
    NSNumber *assoc = objc_getAssociatedObject(msg, kKKDeletedMessageAssocKey);
    if (assoc.boolValue) {
        return YES;
    }
    NSString *logID = KKExtractServerLogIDFromMessage(msg);
    if (logID.length > 0 && [[KKMediaCache shared] isMessageDeleted:logID]) {
        objc_setAssociatedObject(msg, kKKDeletedMessageAssocKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return YES;
    }
    return NO;
}

static void KKApplyDeletedBadgeStateToCell(id chattingTableVC,
                                           UITableView *tableView,
                                           UITableViewCell *cell,
                                           NSIndexPath *indexPath) {
    if (![cell isKindOfClass:[UITableViewCell class]]) return;

    // Remove any legacy badge placed inside contentView in older builds
    UIView *legacyInContent = (cell.contentView != (UIView *)cell) ? [cell.contentView viewWithTag:kKKDeletedBadgeTag] : nil;
    if (legacyInContent) {
        [legacyInContent removeFromSuperview];
    }

    UILabel *badge = (UILabel *)[cell viewWithTag:kKKDeletedBadgeTag];
    if (![KKPreferences shared].antiDeleteMessage) {
        badge.hidden = YES;
        return;
    }

    id msg = KKExtractChatMessageFromCell(cell);
    if (!msg && chattingTableVC && indexPath && [chattingTableVC respondsToSelector:@selector(chatMessage:)]) {
        // Section 0 is the main message list in ChattingTableViewController (`sectionSentRawValue` is the transient sending section)
        BOOL canQueryRow = (indexPath.section == 0);
        if (!canQueryRow && [chattingTableVC respondsToSelector:@selector(sectionSentRawValue)]) {
            canQueryRow = (indexPath.section != [chattingTableVC sectionSentRawValue]);
        }
        if (canQueryRow) {
            @try {
                msg = [chattingTableVC chatMessage:(long long)indexPath.row];
            } @catch (__unused NSException *e) {
                msg = nil;
            }
        }
    }

    BOOL isDeleted = KKIsChatMessageMarkedDeleted(msg);
    if (isDeleted) {
        if (!badge) {
            badge = [[UILabel alloc] init];
            badge.tag = kKKDeletedBadgeTag;
            badge.text = @"  삭제됨  ";
            badge.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightBold];
            badge.textColor = [UIColor whiteColor];
            badge.backgroundColor = [[UIColor systemRedColor] colorWithAlphaComponent:0.92];
            badge.layer.cornerRadius = 8.5;
            badge.layer.zPosition = 9999.0;
            badge.clipsToBounds = YES;
            badge.userInteractionEnabled = NO;
            badge.translatesAutoresizingMaskIntoConstraints = NO;
            [cell addSubview:badge];

            NSLayoutConstraint *leadingC = [badge.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:14.0];
            NSLayoutConstraint *trailingC = [badge.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-14.0];
            objc_setAssociatedObject(badge, kKKBadgeLeadingConstraintKey, leadingC, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(badge, kKKBadgeTrailingConstraintKey, trailingC, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

            [NSLayoutConstraint activateConstraints:@[
                [badge.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
                [badge.heightAnchor constraintEqualToConstant:17.0],
                trailingC
            ]];
        }

        UIView *msgCellView = KKFindMessageCellViewInHierarchy(cell, 0);
        BOOL isOutgoing = KKDetectIsOutgoingRightAlignedBubble(cell, msgCellView);
        NSLayoutConstraint *leadingC = objc_getAssociatedObject(badge, kKKBadgeLeadingConstraintKey);
        NSLayoutConstraint *trailingC = objc_getAssociatedObject(badge, kKKBadgeTrailingConstraintKey);
        if (leadingC && trailingC) {
            if (isOutgoing) {
                trailingC.active = NO;
                leadingC.active = YES;
            } else {
                leadingC.active = NO;
                trailingC.active = YES;
            }
        }

        badge.hidden = NO;
        [cell bringSubviewToFront:badge];
    } else {
        badge.hidden = YES;
    }
}

static UITableView *KKFindTableViewInController(UIViewController *vc) {
    if (!vc || !vc.isViewLoaded) return nil;
    if ([vc isKindOfClass:[UITableViewController class]]) {
        return ((UITableViewController *)vc).tableView;
    }
    if ([vc.view isKindOfClass:[UITableView class]]) {
        return (UITableView *)vc.view;
    }
    for (UIView *sub in vc.view.subviews) {
        if ([sub isKindOfClass:[UITableView class]]) {
            return (UITableView *)sub;
        }
    }
    return nil;
}

static void KKRefreshVisibleChatCellsForDeletedBadge(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            KKRefreshVisibleChatCellsForDeletedBadge();
        });
        return;
    }
    for (UIViewController *vc in [gKKActiveChatTableVCs allObjects]) {
        UITableView *tv = KKFindTableViewInController(vc);
        if (!tv || !tv.window) continue;
        for (NSIndexPath *ip in [tv indexPathsForVisibleRows]) {
            UITableViewCell *cell = [tv cellForRowAtIndexPath:ip];
            if (cell) {
                KKApplyDeletedBadgeStateToCell(vc, tv, cell, ip);
            }
        }
    }
}

@interface KKChatMessageAntiDeleteHooks : NSObject
@end

@implementation KKChatMessageAntiDeleteHooks

- (id)kk_updateType:(int)newType {
    if ([KKPreferences shared].antiDeleteMessage && KKIsDeletedMessageTypeValue(newType)) {
        objc_setAssociatedObject(self, kKKDeletedMessageAssocKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        NSString *logID = KKExtractServerLogIDFromMessage(self);
        if (logID.length > 0) {
            [[KKMediaCache shared] markMessageAsDeleted:logID originalText:nil];
        } else {
            KKRefreshVisibleChatCellsForDeletedBadge();
        }
        KKLog(@"AntiDelete blocked ChatMessage -updateType:%d for serverLogID=%@", newType, logID ?: @"?");
        return self;
    }
    return [self kk_updateType:newType];
}

- (void)kk_chat_tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)indexPath {
    [self kk_chat_tableView:tableView willDisplayCell:cell forRowAtIndexPath:indexPath];

    if ([self isKindOfClass:[UIViewController class]]) {
        if (!gKKActiveChatTableVCs) {
            gKKActiveChatTableVCs = [NSHashTable weakObjectsHashTable];
        }
        [gKKActiveChatTableVCs addObject:(UIViewController *)self];
    }
    KKApplyDeletedBadgeStateToCell(self, tableView, cell, indexPath);
}

- (void)kk_didDeletedMessage:(id)arg {
    [self kk_didDeletedMessage:arg];
    KKRefreshVisibleChatCellsForDeletedBadge();
}

- (void)kk_onNotifyChatMessageDeleted:(id)note {
    [self kk_onNotifyChatMessageDeleted:note];
    KKRefreshVisibleChatCellsForDeletedBadge();
}

@end

static BOOL KKImageLinksSQLCipher(const struct mach_header *header) {
    if (!header || header->magic != MH_MAGIC_64) {
        return NO;
    }
    const struct mach_header_64 *h64 = (const struct mach_header_64 *)header;
    uintptr_t cur = (uintptr_t)h64 + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < h64->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cur;
        if (lc->cmdsize == 0) break;
        if (lc->cmd == LC_LOAD_DYLIB || lc->cmd == LC_LOAD_WEAK_DYLIB || lc->cmd == LC_REEXPORT_DYLIB) {
            const struct dylib_command *dc = (const struct dylib_command *)lc;
            if (dc->dylib.name.offset < lc->cmdsize) {
                const char *depName = (const char *)lc + dc->dylib.name.offset;
                if (strstr(depName, "SQLCipher") != NULL) {
                    return YES;
                }
            }
        }
        cur += lc->cmdsize;
    }
    return NO;
}

static void KKRebindSQLCipherImageCallback(const struct mach_header *header, intptr_t slide) {
    if (!KKImageLinksSQLCipher(header)) {
        return;
    }
    struct kk_rebinding sqliteRebindings[] = {
        { "sqlite3_prepare_v2",     (void *)kk_sqlite3_prepare_v2,     (void **)&orig_sqlite3_prepare_v2 },
        { "sqlite3_prepare_v3",     (void *)kk_sqlite3_prepare_v3,     (void **)&orig_sqlite3_prepare_v3 },
        { "sqlite3_bind_int",       (void *)kk_sqlite3_bind_int,       (void **)&orig_sqlite3_bind_int },
        { "sqlite3_bind_int64",     (void *)kk_sqlite3_bind_int64,     (void **)&orig_sqlite3_bind_int64 },
        { "sqlite3_bind_text",      (void *)kk_sqlite3_bind_text,      (void **)&orig_sqlite3_bind_text },
        { "sqlite3_step",           (void *)kk_sqlite3_step,           (void **)&orig_sqlite3_step },
        { "sqlite3_reset",          (void *)kk_sqlite3_reset,          (void **)&orig_sqlite3_reset },
        { "sqlite3_clear_bindings", (void *)kk_sqlite3_clear_bindings, (void **)&orig_sqlite3_clear_bindings },
        { "sqlite3_finalize",       (void *)kk_sqlite3_finalize,       (void **)&orig_sqlite3_finalize },
        { "sqlite3_changes",        (void *)kk_sqlite3_changes,        (void **)&orig_sqlite3_changes },
        { "sqlite3_column_int",     (void *)kk_sqlite3_column_int,     (void **)&orig_sqlite3_column_int },
        { "sqlite3_column_int64",   (void *)kk_sqlite3_column_int64,   (void **)&orig_sqlite3_column_int64 },
        { "sqlite3_column_text",    (void *)kk_sqlite3_column_text,    (void **)&orig_sqlite3_column_text }
    };
    kk_rebind_symbols_image(header, slide, sqliteRebindings, sizeof(sqliteRebindings) / sizeof(sqliteRebindings[0]));
}

void KKInitAntiDeleteHooks(void) {
    static BOOL cHooksInstalled = NO;
    if (!cHooksInstalled) {
        NSString *fwDir = [[NSBundle mainBundle] privateFrameworksPath];
        NSString *sqlcipherPath = [fwDir stringByAppendingPathComponent:@"SQLCipher.framework/SQLCipher"];
        void *sqlcipherHandle = sqlcipherPath.length > 0 ? dlopen(sqlcipherPath.UTF8String, RTLD_LAZY) : NULL;
        if (!sqlcipherHandle) {
            sqlcipherHandle = dlopen("@rpath/SQLCipher.framework/SQLCipher", RTLD_LAZY);
        }

        if (sqlcipherHandle) {
            orig_sqlite3_prepare_v2     = dlsym(sqlcipherHandle, "sqlite3_prepare_v2");
            orig_sqlite3_prepare_v3     = dlsym(sqlcipherHandle, "sqlite3_prepare_v3");
            orig_sqlite3_bind_int       = dlsym(sqlcipherHandle, "sqlite3_bind_int");
            orig_sqlite3_bind_int64     = dlsym(sqlcipherHandle, "sqlite3_bind_int64");
            orig_sqlite3_bind_text      = dlsym(sqlcipherHandle, "sqlite3_bind_text");
            orig_sqlite3_step           = dlsym(sqlcipherHandle, "sqlite3_step");
            orig_sqlite3_reset          = dlsym(sqlcipherHandle, "sqlite3_reset");
            orig_sqlite3_clear_bindings = dlsym(sqlcipherHandle, "sqlite3_clear_bindings");
            orig_sqlite3_finalize       = dlsym(sqlcipherHandle, "sqlite3_finalize");
            orig_sqlite3_changes        = dlsym(sqlcipherHandle, "sqlite3_changes");
            orig_sqlite3_column_int     = dlsym(sqlcipherHandle, "sqlite3_column_int");
            orig_sqlite3_column_int64   = dlsym(sqlcipherHandle, "sqlite3_column_int64");
            orig_sqlite3_column_text    = dlsym(sqlcipherHandle, "sqlite3_column_text");
            orig_sqlite3_column_count   = dlsym(sqlcipherHandle, "sqlite3_column_count");
            orig_sqlite3_column_name    = dlsym(sqlcipherHandle, "sqlite3_column_name");
            orig_sqlite3_db_handle      = dlsym(sqlcipherHandle, "sqlite3_db_handle");

            _dyld_register_func_for_add_image(KKRebindSQLCipherImageCallback);
        } else {
            KKLog(@"AntiDelete warning: SQLCipher.framework handle could not be opened.");
        }

        struct kk_rebinding unlinkRebinding[] = {
            { "unlink", (void *)kk_unlink, (void **)&orig_unlink }
        };
        kk_rebind_symbols(unlinkRebinding, 1);
        if (!orig_unlink) {
            orig_unlink = dlsym(RTLD_DEFAULT, "unlink");
        }

        KKHarvestDeliveredPushNotifications();
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *note) {
            KKHarvestDeliveredPushNotifications();
        }];
        [[NSNotificationCenter defaultCenter] addObserverForName:KKMessageDidMarkDeletedNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *note) {
            KKRefreshVisibleChatCellsForDeletedBadge();
        }];
        [[NSNotificationCenter defaultCenter] addObserverForName:KKPreferencesDidChangeNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *note) {
            KKRefreshVisibleChatCellsForDeletedBadge();
        }];

        cHooksInstalled = YES;
    }

    // Protect media files from NSFileManager removal (excluding AdFit caches!)
    [KKRuntimeHelper swizzleInstanceMethodOnClass:[NSFileManager class]
                                 originalSelector:@selector(removeItemAtPath:error:)
                                 swizzledSelector:@selector(kk_removeItemAtPath:error:)
                                 swizzledImpClass:[KKFileManagerHooks class]];

    [KKRuntimeHelper swizzleInstanceMethodOnClass:[NSFileManager class]
                                 originalSelector:@selector(removeItemAtURL:error:)
                                 swizzledSelector:@selector(kk_removeItemAtURL:error:)
                                 swizzledImpClass:[KKFileManagerHooks class]];

    // Hook TalkSharedBase `Chat` lastMessage setters for unread Chat List capture & `[삭제됨]` preview
    Class chatEntityCls = NSClassFromString(kKKChatEntityClassName);
    if (chatEntityCls) {
        [KKRuntimeHelper swizzleInstanceMethodOnClass:chatEntityCls
                                     originalSelector:@selector(setLastMessageID:)
                                     swizzledSelector:@selector(kk_setLastMessageID:)
                                     swizzledImpClass:[KKChatListPreviewAntiDeleteHooks class]];
        [KKRuntimeHelper swizzleInstanceMethodOnClass:chatEntityCls
                                     originalSelector:@selector(setLastMessage:)
                                     swizzledSelector:@selector(kk_setLastMessage:)
                                     swizzledImpClass:[KKChatListPreviewAntiDeleteHooks class]];
        [KKRuntimeHelper swizzleInstanceMethodOnClass:chatEntityCls
                                     originalSelector:@selector(setLastMessageType:)
                                     swizzledSelector:@selector(kk_setLastMessageType:)
                                     swizzledImpClass:[KKChatListPreviewAntiDeleteHooks class]];
    }

    // Hook ChatMessage -updateType:
    Class chatMsgCls = NSClassFromString(kKKChatMessageBaseClassName);
    if (chatMsgCls) {
        [KKRuntimeHelper swizzleInstanceMethodOnClass:chatMsgCls
                                     originalSelector:@selector(updateType:)
                                     swizzledSelector:@selector(kk_updateType:)
                                     swizzledImpClass:[KKChatMessageAntiDeleteHooks class]];
    }

    // Hook ChattingTableViewController & BaseChattingViewController for live [삭제됨] badge rendering
    Class chattingTableVCCls = NSClassFromString(kKKChattingTableVCClassName);
    if (chattingTableVCCls) {
        [KKRuntimeHelper swizzleInstanceMethodOnClass:chattingTableVCCls
                                     originalSelector:@selector(tableView:willDisplayCell:forRowAtIndexPath:)
                                     swizzledSelector:@selector(kk_chat_tableView:willDisplayCell:forRowAtIndexPath:)
                                     swizzledImpClass:[KKChatMessageAntiDeleteHooks class]];
        [KKRuntimeHelper swizzleInstanceMethodOnClass:chattingTableVCCls
                                     originalSelector:@selector(didDeletedMessage:)
                                     swizzledSelector:@selector(kk_didDeletedMessage:)
                                     swizzledImpClass:[KKChatMessageAntiDeleteHooks class]];
    }
    Class baseChattingVCCls = NSClassFromString(kKKBaseChattingVCClassName);
    if (baseChattingVCCls) {
        [KKRuntimeHelper swizzleInstanceMethodOnClass:baseChattingVCCls
                                     originalSelector:@selector(onNotifyChatMessageDeleted:)
                                     swizzledSelector:@selector(kk_onNotifyChatMessageDeleted:)
                                     swizzledImpClass:[KKChatMessageAntiDeleteHooks class]];
    }
}
