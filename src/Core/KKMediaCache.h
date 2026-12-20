#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSNotificationName const KKMessageDidMarkDeletedNotification;

@interface KKMediaCache : NSObject

+ (instancetype)shared;

/// Returns YES if `text` is empty, a localized "deleted message" placeholder, or server delete-feed JSON (`{"feedType":14...}`).
+ (BOOL)isPlaceholderOrWipedMessageText:(nullable NSString *)text;

/// True while K.K itself is clearing its backup cache (so file-removal protection allows it).
@property (nonatomic, assign, readonly) BOOL isClearingCache;

/// Directory where deleted messages metadata and media backups are stored.
- (NSString *)cacheDirectoryPath;

/// Caches live incoming message text (from Chat list preview, SQLite INSERT, or Push Notifications) before any deletion occurs.
- (void)cacheLiveMessageText:(nullable NSString *)text forMessageID:(NSString *)messageID;

/// Records a serverLogID as deleted (thread-safe, persisted to disk). Automatically attaches cached live text if `text` is nil.
- (void)markMessageAsDeleted:(NSString *)messageID originalText:(nullable NSString *)text;
- (BOOL)isMessageDeleted:(NSString *)messageID;
- (nullable NSString *)originalTextForDeletedMessage:(NSString *)messageID;

/// Backs up a media file at `sourcePath` before KakaoTalk attempts to remove it.
- (BOOL)backupFileBeforeDeletion:(NSString *)sourcePath;

/// Backs up raw media data for a given message ID.
- (BOOL)backupMediaData:(NSData *)data forMessageID:(NSString *)messageID fileExtension:(NSString *)ext;
- (nullable NSString *)backedUpMediaPathForMessageID:(NSString *)messageID;

/// Cache management
- (unsigned long long)totalCacheSizeInBytes;
- (NSString *)formattedCacheSize;
- (void)clearAllCache;

@end

NS_ASSUME_NONNULL_END
