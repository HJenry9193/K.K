#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface KKMediaCache : NSObject

+ (instancetype)shared;

/// True while K.K itself is clearing its backup cache (so file-removal protection allows it).
@property (nonatomic, assign, readonly) BOOL isClearingCache;

/// Directory where deleted messages metadata and media backups are stored.
- (NSString *)cacheDirectoryPath;

/// Records a serverLogID as deleted (thread-safe, persisted to disk).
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
