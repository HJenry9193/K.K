#import "KKPreferences.h"

NSNotificationName const KKPreferencesDidChangeNotification = @"com.kk.tweak.preferencesDidChange";

static NSString *const kKKAntiDeleteMessage = @"com.kk.tweak.antiDeleteMessage";
static NSString *const kKKAntiDeleteMedia   = @"com.kk.tweak.antiDeleteMedia";
static NSString *const kKKStealthRead       = @"com.kk.tweak.stealthRead";
static NSString *const kKKStealthReadReply  = @"com.kk.tweak.stealthReadOnReply";
static NSString *const kKKAdBlock           = @"com.kk.tweak.adBlock";
static NSString *const kKKHiddenTabs        = @"com.kk.tweak.hiddenTabs";
static NSString *const kKKPartialCopy       = @"com.kk.tweak.partialCopy";
static NSString *const kKKDebugLogging      = @"com.kk.tweak.debugLogging";

@interface KKPreferences ()
@property (nonatomic, strong) NSUserDefaults *defaults;
@end

@implementation KKPreferences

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
            kKKAntiDeleteMessage: @YES,
            kKKAntiDeleteMedia:   @YES,
            kKKStealthRead:       @NO,
            kKKStealthReadReply:  @YES,
            kKKAdBlock:           @YES,
            kKKHiddenTabs:        @[],
            kKKPartialCopy:       @YES,
            kKKDebugLogging:      @NO
        }];
    }
    return self;
}

- (void)postChange {
    [self.defaults synchronize];
    [[NSNotificationCenter defaultCenter] postNotificationName:KKPreferencesDidChangeNotification object:self];
}

#pragma mark - Message & Media

- (BOOL)antiDeleteMessage {
    return [self.defaults boolForKey:kKKAntiDeleteMessage];
}

- (void)setAntiDeleteMessage:(BOOL)antiDeleteMessage {
    [self.defaults setBool:antiDeleteMessage forKey:kKKAntiDeleteMessage];
    [self postChange];
}

- (BOOL)antiDeleteMedia {
    return [self.defaults boolForKey:kKKAntiDeleteMedia];
}

- (void)setAntiDeleteMedia:(BOOL)antiDeleteMedia {
    [self.defaults setBool:antiDeleteMedia forKey:kKKAntiDeleteMedia];
    [self postChange];
}

#pragma mark - Privacy

- (BOOL)stealthRead {
    return [self.defaults boolForKey:kKKStealthRead];
}

- (void)setStealthRead:(BOOL)stealthRead {
    [self.defaults setBool:stealthRead forKey:kKKStealthRead];
    [self postChange];
}

- (BOOL)stealthReadOnReply {
    return [self.defaults boolForKey:kKKStealthReadReply];
}

- (void)setStealthReadOnReply:(BOOL)stealthReadOnReply {
    [self.defaults setBool:stealthReadOnReply forKey:kKKStealthReadReply];
    [self postChange];
}

#pragma mark - UI & Ads

- (BOOL)adBlock {
    return [self.defaults boolForKey:kKKAdBlock];
}

- (void)setAdBlock:(BOOL)adBlock {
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
    return [self.defaults boolForKey:kKKPartialCopy];
}

- (void)setPartialCopy:(BOOL)partialCopy {
    [self.defaults setBool:partialCopy forKey:kKKPartialCopy];
    [self postChange];
}

#pragma mark - Debug

- (BOOL)debugLogging {
    return [self.defaults boolForKey:kKKDebugLogging];
}

- (void)setDebugLogging:(BOOL)debugLogging {
    [self.defaults setBool:debugLogging forKey:kKKDebugLogging];
    [self postChange];
}

- (void)resetToDefaults {
    NSArray *keys = @[
        kKKAntiDeleteMessage, kKKAntiDeleteMedia,
        kKKStealthRead, kKKStealthReadReply,
        kKKAdBlock, kKKHiddenTabs,
        kKKPartialCopy, kKKDebugLogging
    ];
    for (NSString *key in keys) {
        [self.defaults removeObjectForKey:key];
    }
    [self postChange];
}

@end
