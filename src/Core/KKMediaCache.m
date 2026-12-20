#import "KKMediaCache.h"
#import "KKRuntimeHelper.h"

NSNotificationName const KKMessageDidMarkDeletedNotification = @"com.kk.tweak.messageDidMarkDeleted";

static NSString *const kKKDeletedIndexFile = @"deleted_messages.plist";
static NSString *const kKKLiveTextIndexFile = @"live_message_texts.plist";
static const NSUInteger kKKMaxLiveTextCacheCount = 2500;

@interface KKMediaCache ()
@property (nonatomic, strong) NSString *baseDir;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *deletedMessages;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *liveTextCache;
@property (nonatomic, strong) NSMutableArray<NSString *> *liveTextOrder;
@property (nonatomic, strong) dispatch_queue_t ioQueue;
@property (nonatomic, assign, readwrite) BOOL isClearingCache;
@end

@implementation KKMediaCache

+ (instancetype)shared {
    static KKMediaCache *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[KKMediaCache alloc] init];
    });
    return instance;
}

+ (BOOL)isPlaceholderOrWipedMessageText:(nullable NSString *)text {
    if (text.length == 0) return YES;
    NSString *trimmed = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return YES;
    if ([trimmed isEqualToString:@"삭제된 메시지입니다."] ||
        [trimmed isEqualToString:@"메시지가 삭제되었습니다."] ||
        [trimmed isEqualToString:@"삭제된 메시지"] ||
        [trimmed isEqualToString:@"Deleted message."] ||
        [trimmed isEqualToString:@"This message has been deleted."] ||
        [trimmed isEqualToString:@"{}"]) {
        return YES;
    }
    if ([trimmed hasPrefix:@"{"] && [trimmed containsString:@"\"feedType\""]) {
        return YES;
    }
    return NO;
}

+ (nullable NSString *)sanitizeOriginalText:(nullable NSString *)text {
    if ([self isPlaceholderOrWipedMessageText:text]) {
        return nil;
    }
    if ([text hasPrefix:@"[삭제됨] "]) {
        NSString *stripped = [text substringFromIndex:[@"[삭제됨] " length]];
        return [self isPlaceholderOrWipedMessageText:stripped] ? nil : stripped;
    }
    return text;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
        _baseDir = [paths.firstObject stringByAppendingPathComponent:@"KKMediaBackup"];
        _ioQueue = dispatch_queue_create("com.kk.tweak.mediacache", DISPATCH_QUEUE_SERIAL);

        [[NSFileManager defaultManager] createDirectoryAtPath:_baseDir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];

        NSString *indexPath = [_baseDir stringByAppendingPathComponent:kKKDeletedIndexFile];
        NSDictionary *loaded = [NSDictionary dictionaryWithContentsOfFile:indexPath];
        _deletedMessages = loaded ? [loaded mutableCopy] : [NSMutableDictionary dictionary];

        NSString *livePath = [_baseDir stringByAppendingPathComponent:kKKLiveTextIndexFile];
        NSDictionary *loadedLive = [NSDictionary dictionaryWithContentsOfFile:livePath];
        _liveTextCache = loadedLive ? [loadedLive mutableCopy] : [NSMutableDictionary dictionary];
        _liveTextOrder = [NSMutableArray arrayWithArray:_liveTextCache.allKeys];
    }
    return self;
}

- (NSString *)cacheDirectoryPath {
    return self.baseDir;
}

- (void)persistIndexLocked {
    NSString *indexPath = [self.baseDir stringByAppendingPathComponent:kKKDeletedIndexFile];
    [self.deletedMessages writeToFile:indexPath atomically:YES];
}

- (void)persistLiveCacheLocked {
    NSString *livePath = [self.baseDir stringByAppendingPathComponent:kKKLiveTextIndexFile];
    [self.liveTextCache writeToFile:livePath atomically:YES];
}

- (void)cacheLiveMessageText:(nullable NSString *)text forMessageID:(NSString *)messageID {
    if (messageID.length == 0 || [messageID isEqualToString:@"0"]) return;
    NSString *cleanText = [KKMediaCache sanitizeOriginalText:text];
    if (cleanText.length == 0) return;

    dispatch_sync(self.ioQueue, ^{
        NSString *prev = self.liveTextCache[messageID];
        if (![prev isEqualToString:cleanText]) {
            if (!prev) {
                [self.liveTextOrder addObject:messageID];
                if (self.liveTextOrder.count > kKKMaxLiveTextCacheCount) {
                    NSString *oldest = self.liveTextOrder.firstObject;
                    if (oldest) {
                        [self.liveTextCache removeObjectForKey:oldest];
                        [self.liveTextOrder removeObjectAtIndex:0];
                    }
                }
            }
            self.liveTextCache[messageID] = cleanText;
            [self persistLiveCacheLocked];
        }

        // If already marked deleted without text, backfill immediately
        NSString *delExisting = self.deletedMessages[messageID];
        if (delExisting && delExisting.length == 0) {
            self.deletedMessages[messageID] = cleanText;
            [self persistIndexLocked];
        }
    });
}

- (void)markMessageAsDeleted:(NSString *)messageID originalText:(nullable NSString *)text {
    if (messageID.length == 0 || [messageID isEqualToString:@"0"]) return;
    NSString *cleanText = [KKMediaCache sanitizeOriginalText:text];
    __block BOOL changed = NO;
    dispatch_sync(self.ioQueue, ^{
        NSString *resolvedText = cleanText;
        if (resolvedText.length == 0) {
            resolvedText = self.liveTextCache[messageID];
        }
        NSString *existing = self.deletedMessages[messageID];
        if (!existing || (existing.length == 0 && resolvedText.length > 0)) {
            self.deletedMessages[messageID] = resolvedText ?: @"";
            [self persistIndexLocked];
            changed = YES;
        }
    });
    if (changed) {
        KKLog(@"Recorded deleted serverLogID=%@ (hasText=%d)", messageID, cleanText.length > 0);
    }
    NSString *copiedID = [messageID copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:KKMessageDidMarkDeletedNotification
                                                            object:self
                                                          userInfo:@{ @"logID": copiedID }];
    });
}

- (BOOL)isMessageDeleted:(NSString *)messageID {
    if (messageID.length == 0) return NO;
    __block BOOL deleted = NO;
    dispatch_sync(self.ioQueue, ^{
        deleted = (self.deletedMessages[messageID] != nil);
    });
    return deleted;
}

- (nullable NSString *)originalTextForDeletedMessage:(NSString *)messageID {
    if (messageID.length == 0) return nil;
    __block NSString *text = nil;
    dispatch_sync(self.ioQueue, ^{
        text = self.deletedMessages[messageID];
        if (text.length == 0) {
            text = self.liveTextCache[messageID];
        }
    });
    return text.length > 0 ? text : nil;
}

- (BOOL)backupFileBeforeDeletion:(NSString *)sourcePath {
    if (sourcePath.length == 0 || [sourcePath hasPrefix:self.baseDir]) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:sourcePath]) return NO;

    NSString *fileName = sourcePath.lastPathComponent;
    if (fileName.length == 0) return NO;

    NSString *destPath = [self.baseDir stringByAppendingPathComponent:fileName];
    __block BOOL ok = NO;
    dispatch_sync(self.ioQueue, ^{
        if ([fm fileExistsAtPath:destPath]) {
            ok = YES;
        } else {
            ok = [fm copyItemAtPath:sourcePath toPath:destPath error:nil];
        }
    });
    if (ok) {
        KKLog(@"Backed up media file before deletion: %@", fileName);
    }
    return ok;
}

- (BOOL)backupMediaData:(NSData *)data forMessageID:(NSString *)messageID fileExtension:(NSString *)ext {
    if (data.length == 0 || messageID.length == 0) return NO;
    NSString *safeExt = ext.length > 0 ? ext : @"bin";
    NSString *filename = [NSString stringWithFormat:@"%@.%@", messageID, safeExt];
    NSString *filePath = [self.baseDir stringByAppendingPathComponent:filename];

    __block BOOL success = NO;
    dispatch_sync(self.ioQueue, ^{
        if (![[NSFileManager defaultManager] fileExistsAtPath:filePath]) {
            success = [data writeToFile:filePath atomically:YES];
        } else {
            success = YES;
        }
    });
    return success;
}

- (nullable NSString *)backedUpMediaPathForMessageID:(NSString *)messageID {
    if (messageID.length == 0) return nil;
    __block NSString *foundPath = nil;
    dispatch_sync(self.ioQueue, ^{
        NSArray<NSString *> *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:self.baseDir error:nil];
        NSString *prefix = [messageID stringByAppendingString:@"."];
        for (NSString *file in files) {
            if ([file hasPrefix:prefix]) {
                foundPath = [self.baseDir stringByAppendingPathComponent:file];
                break;
            }
        }
    });
    return foundPath;
}

- (unsigned long long)totalCacheSizeInBytes {
    __block unsigned long long total = 0;
    dispatch_sync(self.ioQueue, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:self.baseDir error:nil];
        for (NSString *file in files) {
            NSString *fullPath = [self.baseDir stringByAppendingPathComponent:file];
            NSDictionary *attrs = [fm attributesOfItemAtPath:fullPath error:nil];
            total += [attrs fileSize];
        }
    });
    return total;
}

- (NSString *)formattedCacheSize {
    unsigned long long bytes = [self totalCacheSizeInBytes];
    return [NSByteCountFormatter stringFromByteCount:bytes countStyle:NSByteCountFormatterCountStyleFile];
}

- (void)clearAllCache {
    self.isClearingCache = YES;
    dispatch_sync(self.ioQueue, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:self.baseDir error:nil];
        for (NSString *file in files) {
            NSString *fullPath = [self.baseDir stringByAppendingPathComponent:file];
            [fm removeItemAtPath:fullPath error:nil];
        }
        [self.deletedMessages removeAllObjects];
        [self.liveTextCache removeAllObjects];
        [self.liveTextOrder removeAllObjects];
    });
    self.isClearingCache = NO;
    KKLog(@"Cleared all K.K media backup cache.");
}

@end
