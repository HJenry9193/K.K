#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSNotificationName const KKPreferencesDidChangeNotification;

@interface KKPreferences : NSObject

+ (instancetype)shared;

// Message & Media
@property (nonatomic, assign) BOOL antiDeleteMessage;
@property (nonatomic, assign) BOOL antiDeleteMedia;
@property (nonatomic, assign) BOOL backgroundKeepAlive;

// Privacy
@property (nonatomic, assign) BOOL stealthRead;
@property (nonatomic, assign) BOOL stealthReadOnReply;

// UI & Ads
@property (nonatomic, assign) BOOL adBlock;
@property (nonatomic, copy) NSArray<NSString *> *hiddenTabIdentifiers;

// Convenience
@property (nonatomic, assign) BOOL partialCopy;

// Debug
@property (nonatomic, assign) BOOL debugLogging;

- (BOOL)isTabHidden:(NSString *)identifier;
- (void)setTabIdentifier:(NSString *)identifier hidden:(BOOL)hidden;
- (void)resetToDefaults;

@end

NS_ASSUME_NONNULL_END
