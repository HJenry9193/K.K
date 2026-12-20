#import "KKPreferences.h"

NSNotificationName const KKPreferencesDidChangeNotification = @"com.kk.tweak.preferencesDidChange";

static NSString *const kKKAntiDeleteMessage   = @"com.kk.tweak.antiDeleteMessage";
static NSString *const kKKAntiDeleteMedia     = @"com.kk.tweak.antiDeleteMedia";
static NSString *const kKKBackgroundKeepAlive = @"com.kk.tweak.backgroundKeepAlive";
static NSString *const kKKStealthRead         = @"com.kk.tweak.stealthRead";
static NSString *const kKKStealthReadReply  = @"com.kk.tweak.stealthReadOnReply";
static NSString *const kKKAdBlock           = @"com.kk.tweak.adBlock";
static NSString *const kKKHiddenTabs        = @"com.kk.tweak.hiddenTabs";
static NSString *const kKKPartialCopy       = @"com.kk.tweak.partialCopy";
static NSString *const kKKDebugLogging      = @"com.kk.tweak.debugLogging";

@interface KKPreferences ()
@property (nonatomic, strong) NSUserDefaults *defaults;
@end

@implementation KKPreferences {
    BOOL _antiDeleteMessage;
    BOOL _antiDeleteMedia;
    BOOL _backgroundKeepAlive;
    BOOL _stealthRead;
    BOOL _stealthReadOnReply;
    BOOL _adBlock;
    BOOL _partialCopy;
    BOOL _debugLogging;
}

+ (instancetype)shared {
    static KKPreferences *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[KKPreferences alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _defaults = [NSUserDefaults standardUserDefaults];
        [_defaults registerDefaults:@{
            kKKAntiDeleteMessage:   @YES,
            kKKAntiDeleteMedia:     @YES,
            kKKBackgroundKeepAlive: @YES,
            kKKStealthRead:         @NO,
            kKKStealthReadReply:    @YES,
            kKKAdBlock:             @YES,
            kKKHiddenTabs:          @[],
            kKKPartialCopy:         @YES,
            kKKDebugLogging:        @NO
        }];
        [self reloadCachedFlags];
    }
    return self;
}

- (void)reloadCachedFlags {
    _antiDeleteMessage   = [_defaults boolForKey:kKKAntiDeleteMessage];
    _antiDeleteMedia     = [_defaults boolForKey:kKKAntiDeleteMedia];
    _backgroundKeepAlive = [_defaults boolForKey:kKKBackgroundKeepAlive];
    _stealthRead         = [_defaults boolForKey:kKKStealthRead];
    _stealthReadOnReply = [_defaults boolForKey:kKKStealthReadReply];
    _adBlock            = [_defaults boolForKey:kKKAdBlock];
    _partialCopy        = [_defaults boolForKey:kKKPartialCopy];
    _debugLogging       = [_defaults boolForKey:kKKDebugLogging];
}

- (void)postChange {
    [self.defaults synchronize];
    [[NSNotificationCenter defaultCenter] postNotificationName:KKPreferencesDidChangeNotification object:self];
}

#pragma mark - Message & Media

- (BOOL)antiDeleteMessage {
    return _antiDeleteMessage;
}

- (void)setAntiDeleteMessage:(BOOL)antiDeleteMessage {
    _antiDeleteMessage = antiDeleteMessage;
    [self.defaults setBool:antiDeleteMessage forKey:kKKAntiDeleteMessage];
    [self postChange];
}

- (BOOL)antiDeleteMedia {
    return _antiDeleteMedia;
}

- (void)setAntiDeleteMedia:(BOOL)antiDeleteMedia {
    _antiDeleteMedia = antiDeleteMedia;
    [self.defaults setBool:antiDeleteMedia forKey:kKKAntiDeleteMedia];
    [self postChange];
}

- (BOOL)backgroundKeepAlive {
    return _backgroundKeepAlive;
}

- (void)setBackgroundKeepAlive:(BOOL)backgroundKeepAlive {
    _backgroundKeepAlive = backgroundKeepAlive;
    [self.defaults setBool:backgroundKeepAlive forKey:kKKBackgroundKeepAlive];
    [self postChange];
}

#pragma mark - Privacy

- (BOOL)stealthRead {
    return _stealthRead;
}

- (void)setStealthRead:(BOOL)stealthRead {
    _stealthRead = stealthRead;
    [self.defaults setBool:stealthRead forKey:kKKStealthRead];
    [self postChange];
}

- (BOOL)stealthReadOnReply {
    return _stealthReadOnReply;
}

- (void)setStealthReadOnReply:(BOOL)stealthReadOnReply {
    _stealthReadOnReply = stealthReadOnReply;
    [self.defaults setBool:stealthReadOnReply forKey:kKKStealthReadReply];
    [self postChange];
}

#pragma mark - UI & Ads

- (BOOL)adBlock {
    return _adBlock;
}

- (void)setAdBlock:(BOOL)adBlock {
    _adBlock = adBlock;
    [self.defaults setBool:adBlock forKey:kKKAdBlock];
    [self postChange];
}

- (NSArray<NSString *> *)hiddenTabIdentifiers {
    NSArray *arr = [self.defaults stringArrayForKey:kKKHiddenTabs];
    return arr ?: @[];
}

- (void)setHiddenTabIdentifiers:(NSArray<NSString *> *)hiddenTabIdentifiers {
    [self.defaults setObject:(hiddenTabIdentifiers ?: @[]) forKey:kKKHiddenTabs];
    [self postChange];
}

- (BOOL)isTabHidden:(NSString *)identifier {
    return [self.hiddenTabIdentifiers containsObject:identifier];
}

- (void)setTabIdentifier:(NSString *)identifier hidden:(BOOL)hidden {
    NSMutableArray<NSString *> *mutable = [self.hiddenTabIdentifiers mutableCopy];
    if (hidden) {
        if (![mutable containsObject:identifier]) {
            [mutable addObject:identifier];
        }
    } else {
        [mutable removeObject:identifier];
    }
    self.hiddenTabIdentifiers = mutable;
}

#pragma mark - Convenience

- (BOOL)partialCopy {
    return _partialCopy;
}

- (void)setPartialCopy:(BOOL)partialCopy {
    _partialCopy = partialCopy;
    [self.defaults setBool:partialCopy forKey:kKKPartialCopy];
    [self postChange];
}

#pragma mark - Debug

- (BOOL)debugLogging {
    return _debugLogging;
}

- (void)setDebugLogging:(BOOL)debugLogging {
    _debugLogging = debugLogging;
    [self.defaults setBool:debugLogging forKey:kKKDebugLogging];
    [self postChange];
}

- (void)resetToDefaults {
    NSArray *keys = @[
        kKKAntiDeleteMessage, kKKAntiDeleteMedia, kKKBackgroundKeepAlive,
        kKKStealthRead, kKKStealthReadReply,
        kKKAdBlock, kKKHiddenTabs,
        kKKPartialCopy, kKKDebugLogging
    ];
    for (NSString *key in keys) {
        [self.defaults removeObjectForKey:key];
    }
    [self reloadCachedFlags];
    [self postChange];
}

@end
