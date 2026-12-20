#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <UserNotifications/UserNotifications.h>
#import <CoreData/CoreData.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import "KKHooks.h"
#import "KKPreferences.h"
#import "KKMediaCache.h"
#import "KKRuntimeHelper.h"
#import "KKHookConfig.h"

// ============================================================================
// BackgroundKeepAlive — Real-Time Background Push Alerts & Off-Screen Anti-Delete
// Verified against KakaoTalk v26.11.1 (`UIBackgroundModes` already declares `audio`)
//
// Why sideloaded KakaoTalk misses notifications & off-screen deletions by default:
// 1. Sideloaded personal certificates (`com.iwilab.KakaoTalk.<TEAMID>`) cannot register
//    for Kakao Corp's official Apple APNs push token.
// 2. When entering background, `TalkSceneDelegate -sceneDidEnterBackground:` invokes
//    `ApplicationLifecycleScheduler.didEnterBackground()`, disconnecting LOCO (`CarriageController`)
//    and allowing iOS to suspend the process.
//
// How K.K solves BOTH without requiring paid Apple Developer Push entitlements:
// 1. Plays an in-memory 0-volume digital-silence PCM buffer via `AVAudioPlayer` using
//    `AVAudioSessionCategoryPlayback` + `AVAudioSessionCategoryOptionMixWithOthers`
//    (zero interruption to Music/YouTube/calls, zero Lock Screen Now Playing widget).
// 2. Keeps KakaoTalk's LOCO TCP socket connected in background by intercepting
//    `TalkSceneDelegate -sceneDidEnterBackground:` (balanced symmetrically in
//    `-sceneWillEnterForeground:`) and suppressing idle `CarriageController -disconnect`,
//    while deferring read receipts (`io.DecunreadBuffer`) until foreground activation!
// 3. Observes Core Data `Chat` updates (`NSManagedObjectContextObjectsDidChangeNotification`
//    + `-[Chat updateUnreadCount:]`), caches incoming message text immediately for Anti-Delete,
//    and schedules instant local `UNNotificationRequest` alerts with room title, message body,
//    and deep-link tap navigation (`kakaotalk://chats?chat_id=`).
// ============================================================================

@interface NSObject (KKTalkSharedBaseChatIntrospection)
- (NSString *)displayTitle;
- (NSString *)displayName;
- (NSString *)defaultTitle;
- (BOOL)isMute;
- (BOOL)isMemoChat;
- (BOOL)isNoticeCenterChat;
- (void)updateUnreadCount:(long long)count;
@end

static os_unfair_lock gKKBGLock = OS_UNFAIR_LOCK_INIT;
static BOOL gKKAppInBackground = NO;
static BOOL gKKSuppressedSceneBackground = NO;

static AVAudioPlayer *gKKSilentPlayer = nil;
static dispatch_source_t gKKWatchdogTimer = nil;
static UIBackgroundTaskIdentifier gKKBGTask = 0;
static BOOL gKKHasBGTask = NO;

// Per-chat last known `lastMessageID` + bounded set of already-notified `serverLogID`s
static NSMutableDictionary<NSNumber *, NSNumber *> *gKKKnownLogIDByChat = nil;
static NSMutableOrderedSet<NSNumber *> *gKKNotifiedLogIDs = nil;
static const NSUInteger kKKMaxTrackedLogIDs = 800;
static const void *kKKPendingChatNotifyScheduledKey = &kKKPendingChatNotifyScheduledKey;

static BOOL KKIsAppInBackground(void) {
    os_unfair_lock_lock(&gKKBGLock);
    BOOL val = gKKAppInBackground;
    os_unfair_lock_unlock(&gKKBGLock);
    return val;
}

static void KKSetAppInBackground(BOOL inBG) {
    os_unfair_lock_lock(&gKKBGLock);
    gKKAppInBackground = inBG;
    os_unfair_lock_unlock(&gKKBGLock);
}

BOOL KKShouldDeferReadReceiptsInBackground(void) {
    return KKIsAppInBackground() && [KKPreferences shared].backgroundKeepAlive;
}

#pragma mark - In-Memory Silent WAV & AVAudioSession Keep-Alive

static NSData *KKCreateSilentWAVData(void) {
    static NSData *sSilentWAV = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const uint32_t sampleRate = 8000;
        const uint16_t numChannels = 1;
        const uint16_t bitsPerSample = 16;
        const uint32_t numSamples = sampleRate; // 1.0s loop
        const uint32_t dataBytes = numSamples * numChannels * (bitsPerSample / 8);
        const uint32_t riffChunkSize = 36 + dataBytes;
        const uint32_t byteRate = sampleRate * numChannels * (bitsPerSample / 8);
        const uint16_t blockAlign = numChannels * (bitsPerSample / 8);
        const uint32_t fmtSubchunkSize = 16;
        const uint16_t audioFormatPCM = 1;

        NSMutableData *wav = [NSMutableData dataWithLength:(44 + dataBytes)];
        uint8_t *p = (uint8_t *)wav.mutableBytes;
        memcpy(p + 0,  "RIFF", 4);
        memcpy(p + 4,  &riffChunkSize, 4);
        memcpy(p + 8,  "WAVE", 4);
        memcpy(p + 12, "fmt ", 4);
        memcpy(p + 16, &fmtSubchunkSize, 4);
        memcpy(p + 20, &audioFormatPCM, 2);
        memcpy(p + 22, &numChannels, 2);
        memcpy(p + 24, &sampleRate, 4);
        memcpy(p + 28, &byteRate, 4);
        memcpy(p + 32, &blockAlign, 2);
        memcpy(p + 34, &bitsPerSample, 2);
        memcpy(p + 36, "data", 4);
        memcpy(p + 40, &dataBytes, 4);
        // Remaining `dataBytes` are already zero-initialized by NSMutableData
        sSilentWAV = [wav copy];
    });
    return sSilentWAV;
}

static void KKEndTransitionBackgroundTask(void) {
    if (gKKHasBGTask) {
        UIBackgroundTaskIdentifier task = gKKBGTask;
        gKKHasBGTask = NO;
        gKKBGTask = UIBackgroundTaskInvalid;
        if (task != UIBackgroundTaskInvalid) {
            [[UIApplication sharedApplication] endBackgroundTask:task];
        }
    }
}

static void KKEnsureSilentAudioPlaying(void) {
    if (![KKPreferences shared].backgroundKeepAlive || !KKIsAppInBackground()) {
        return;
    }

    AVAudioSession *session = [AVAudioSession sharedInstance];
    // If another KakaoTalk call (VoiceTalk / FaceTalk) is actively recording/using playAndRecord, don't override its category
    if (![session.category isEqualToString:AVAudioSessionCategoryPlayAndRecord]) {
        [session setCategory:AVAudioSessionCategoryPlayback
                 withOptions:AVAudioSessionCategoryOptionMixWithOthers
                       error:nil];
        [session setActive:YES error:nil];
    }

    if (!gKKSilentPlayer) {
        gKKSilentPlayer = [[AVAudioPlayer alloc] initWithData:KKCreateSilentWAVData() error:nil];
        gKKSilentPlayer.volume = 0.0f;
        gKKSilentPlayer.numberOfLoops = -1;
        [gKKSilentPlayer prepareToPlay];
    }
    if (!gKKSilentPlayer.isPlaying) {
        gKKSilentPlayer.volume = 0.0f;
        [gKKSilentPlayer play];
    }
}

static void KKStartBackgroundKeepAlive(void) {
    if (![KKPreferences shared].backgroundKeepAlive) {
        return;
    }
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            KKStartBackgroundKeepAlive();
        });
        return;
    }

    if (!gKKHasBGTask) {
        UIBackgroundTaskIdentifier task = [[UIApplication sharedApplication] beginBackgroundTaskWithName:@"com.kk.loco.keepalive"
                                                                                       expirationHandler:^{
            KKEnsureSilentAudioPlaying();
            KKEndTransitionBackgroundTask();
        }];
        if (task != UIBackgroundTaskInvalid) {
            gKKBGTask = task;
            gKKHasBGTask = YES;
        }
    }

    KKEnsureSilentAudioPlaying();

    if (!gKKWatchdogTimer) {
        gKKWatchdogTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(gKKWatchdogTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)),
                                  20 * NSEC_PER_SEC,
                                  3 * NSEC_PER_SEC);
        dispatch_source_set_event_handler(gKKWatchdogTimer, ^{
            if (KKIsAppInBackground() && [KKPreferences shared].backgroundKeepAlive) {
                KKEnsureSilentAudioPlaying();
            }
        });
        dispatch_resume(gKKWatchdogTimer);
    }

    // Release transition background task after 4s once AVAudioPlayer has taken over background assertion
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        KKEndTransitionBackgroundTask();
    });

    KKLog(@"BackgroundKeepAlive started silent MixWithOthers keep-alive.");
}

static void KKStopBackgroundKeepAlive(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            KKStopBackgroundKeepAlive();
        });
        return;
    }
    if (gKKWatchdogTimer) {
        dispatch_source_cancel(gKKWatchdogTimer);
        gKKWatchdogTimer = nil;
    }
    if (gKKSilentPlayer.isPlaying) {
        [gKKSilentPlayer stop];
    }
    KKEndTransitionBackgroundTask();
    KKLog(@"BackgroundKeepAlive stopped silent audio on foreground entry.");
}

#pragma mark - Local Push Notification Delivery & Chat Observation

static void KKRequestLocalNotificationPermissionOnce(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
        [center requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound | UNAuthorizationOptionBadge)
                              completionHandler:^(BOOL granted, NSError * _Nullable error) {
            KKLog(@"BackgroundKeepAlive notification auth granted=%d err=%@", granted, error);
        }];
    });
}

static id KKSafeValueForKey(id obj, NSString *key) {
    if (!obj || key.length == 0) return nil;
    @try {
        return [obj valueForKey:key];
    } @catch (__unused NSException *e) {
        return nil;
    }
}

static NSString *KKFallbackBodyForMessageType(int rawType) {
    int baseType = (rawType & ~(int)kKKDeletedMessageTypeMask);
    switch (baseType) {
        case 2:  return @"사진을 보냈습니다.";
        case 3:  return @"동영상을 보냈습니다.";
        case 5:  return @"음성메시지를 보냈습니다.";
        case 6:
        case 12:
        case 20:
        case 25: return @"이모티콘을 보냈습니다.";
        case 14: return @"투표가 등록되었습니다.";
        case 16: return @"위치를 공유했습니다.";
        case 17: return @"프로필을 공유했습니다.";
        case 18:
        case 27: return @"파일을 보냈습니다.";
        case 23: return @"샵검색 결과를 공유했습니다.";
        case 26: return @"답장 메시지가 도착했습니다.";
        default: return @"새 메시지가 도착했습니다.";
    }
}

static BOOL KKIsChatEntityInstance(id obj) {
    if (!obj || ![obj isKindOfClass:[NSManagedObject class]]) return NO;
    Class chatCls = NSClassFromString(kKKChatEntityClassName);
    if (chatCls && [obj isKindOfClass:chatCls]) {
        return YES;
    }
    NSString *entityName = ((NSManagedObject *)obj).entity.name;
    return [entityName hasSuffix:@"Chat"];
}

static void KKEvaluateChatForCacheAndBackgroundNotification(NSManagedObject *chat, BOOL allowNotification) {
    if (!chat || chat.isDeleted) return;

    NSString *clsName = NSStringFromClass([chat class]);
    if ([clsName containsString:@"ListAdChat"]) return;

    long long chatID = [KKSafeValueForKey(chat, @"chatID") longLongValue];
    long long logID  = [KKSafeValueForKey(chat, @"lastMessageID") longLongValue];
    int msgType      = [KKSafeValueForKey(chat, @"lastMessageType") intValue];
    NSString *rawMsg = KKSafeValueForKey(chat, @"lastMessage");
    if (![rawMsg isKindOfClass:[NSString class]]) rawMsg = nil;

    if (logID <= 0) return;
    NSString *logIDStr = [NSString stringWithFormat:@"%lld", logID];

    // 1. Always cache live preview text into KKMediaCache so off-screen / unread deletions are preserved!
    BOOL isDeletedType = ((msgType & kKKDeletedMessageTypeMask) != 0);
    if (!isDeletedType && ![KKMediaCache isPlaceholderOrWipedMessageText:rawMsg]) {
        [[KKMediaCache shared] cacheLiveMessageText:rawMsg forMessageID:logIDStr];
    } else if (isDeletedType && ([KKPreferences shared].antiDeleteMessage || [KKPreferences shared].antiDeleteMedia)) {
        [[KKMediaCache shared] markMessageAsDeleted:logIDStr originalText:nil];
    }

    // 2. Track per-chat `lastMessageID` progression so old chats never false-trigger alerts
    os_unfair_lock_lock(&gKKBGLock);
    if (!gKKKnownLogIDByChat) {
        gKKKnownLogIDByChat = [NSMutableDictionary dictionary];
    }
    if (!gKKNotifiedLogIDs) {
        gKKNotifiedLogIDs = [NSMutableOrderedSet orderedSet];
    }
    NSNumber *prevLogNum = (chatID > 0) ? gKKKnownLogIDByChat[@(chatID)] : nil;
    long long prevLogID = prevLogNum ? prevLogNum.longLongValue : 0;
    if (chatID > 0 && logID > prevLogID) {
        gKKKnownLogIDByChat[@(chatID)] = @(logID);
    }
    BOOL alreadyNotified = [gKKNotifiedLogIDs containsObject:@(logID)];
    os_unfair_lock_unlock(&gKKBGLock);

    if (!allowNotification || alreadyNotified || !KKIsAppInBackground() || ![KKPreferences shared].backgroundKeepAlive) {
        return;
    }

    // If we knew this room's previous message ID and logID did not advance, it's just a read/meta update — don't notify!
    if (prevLogNum != nil && logID <= prevLogID) {
        return;
    }

    // Skip muted rooms, "나와의 채팅" (MemoChat), NoticeCenter, and rooms with unreadCount <= 0 (outgoing messages!)
    if ([chat respondsToSelector:@selector(isMute)] && [chat isMute]) return;
    if ([chat respondsToSelector:@selector(isMemoChat)] && [chat isMemoChat]) return;
    if ([chat respondsToSelector:@selector(isNoticeCenterChat)] && [chat isNoticeCenterChat]) return;

    long long unreadCount = [KKSafeValueForKey(chat, @"unreadCount") longLongValue];
    if (unreadCount <= 0) {
        return;
    }

    // Resolve notification body (prefer original preserved text if sender deleted it within milliseconds!)
    NSString *body = nil;
    if (![KKMediaCache isPlaceholderOrWipedMessageText:rawMsg]) {
        body = rawMsg;
    } else {
        body = [[KKMediaCache shared] originalTextForDeletedMessage:logIDStr];
    }
    if (body.length == 0) {
        if (isDeletedType) return; // Don't buzz just for a raw delete event if message was already notified
        body = KKFallbackBodyForMessageType(msgType);
    }

    // Resolve room / sender display title
    NSString *title = nil;
    if ([chat respondsToSelector:@selector(displayTitle)]) {
        @try { title = [chat displayTitle]; } @catch (__unused NSException *e) {}
    }
    if (title.length == 0 && [chat respondsToSelector:@selector(displayName)]) {
        @try { title = [chat displayName]; } @catch (__unused NSException *e) {}
    }
    if (title.length == 0 && [chat respondsToSelector:@selector(defaultTitle)]) {
        @try { title = [chat defaultTitle]; } @catch (__unused NSException *e) {}
    }
    if (title.length == 0) {
        title = @"카카오톡";
    }

    // Record as notified before scheduling to guarantee single delivery
    os_unfair_lock_lock(&gKKBGLock);
    if ([gKKNotifiedLogIDs containsObject:@(logID)]) {
        os_unfair_lock_unlock(&gKKBGLock);
        return;
    }
    [gKKNotifiedLogIDs addObject:@(logID)];
    while (gKKNotifiedLogIDs.count > kKKMaxTrackedLogIDs) {
        [gKKNotifiedLogIDs removeObjectAtIndex:0];
    }
    os_unfair_lock_unlock(&gKKBGLock);

    UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
    content.title = title;
    content.body = body;
    content.sound = [UNNotificationSound defaultSound];
    if (chatID > 0) {
        content.threadIdentifier = [NSString stringWithFormat:@"kk.chat.%lld", chatID];
    }
    content.userInfo = @{
        @"kkLocalPush": @YES,
        @"chatID": @(chatID),
        @"logID": @(logID)
    };

    NSString *reqID = [NSString stringWithFormat:@"kk.msg.%lld", logID];
    UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:reqID
                                                                          content:content
                                                                          trigger:nil];
    [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:request
                                                           withCompletionHandler:^(NSError * _Nullable error) {
        if (error) {
            KKLog(@"BackgroundKeepAlive failed to post local notification: %@", error);
        } else {
            KKLog(@"BackgroundKeepAlive posted notification [%@] %@", title, body);
        }
    }];
}

static void KKScheduleCoalescedChatCheck(NSManagedObject *chat, BOOL allowNotification) {
    if (!chat) return;
    BOOL inBG = KKIsAppInBackground();

    // Always run an immediate cache pass for Anti-Delete (zero delay so sub-second deletions are caught!)
    if (!inBG || !allowNotification) {
        KKEvaluateChatForCacheAndBackgroundNotification(chat, NO);
        return;
    }

    NSString *rawMsg = KKSafeValueForKey(chat, @"lastMessage");
    long long logID  = [KKSafeValueForKey(chat, @"lastMessageID") longLongValue];
    int msgType      = [KKSafeValueForKey(chat, @"lastMessageType") intValue];
    if (logID > 0 && (msgType & kKKDeletedMessageTypeMask) == 0 &&
        [rawMsg isKindOfClass:[NSString class]] && ![KKMediaCache isPlaceholderOrWipedMessageText:rawMsg]) {
        [[KKMediaCache shared] cacheLiveMessageText:rawMsg forMessageID:[NSString stringWithFormat:@"%lld", logID]];
    }

    // Coalesce notification check by 120ms so `lastMessageID`, `lastMessage`, and `unreadCount` finish updating together
    NSNumber *scheduled = objc_getAssociatedObject(chat, kKKPendingChatNotifyScheduledKey);
    if (scheduled.boolValue) return;
    objc_setAssociatedObject(chat, kKKPendingChatNotifyScheduledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    NSManagedObjectID *objID = chat.objectID;
    NSManagedObjectContext *ctx = chat.managedObjectContext;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        objc_setAssociatedObject(chat, kKKPendingChatNotifyScheduledKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (ctx && objID) {
            [ctx performBlock:^{
                NSManagedObject *resolved = [ctx existingObjectWithID:objID error:nil];
                if (resolved) {
                    KKEvaluateChatForCacheAndBackgroundNotification(resolved, YES);
                }
            }];
        } else {
            KKEvaluateChatForCacheAndBackgroundNotification(chat, YES);
        }
    });
}

static void KKOpenChatRoomInCurrentProcess(long long chatID) {
    if (chatID <= 0) return;
    NSURL *deepLink = [NSURL URLWithString:[NSString stringWithFormat:@"kakaotalk://chats?chat_id=%lld", chatID]];
    if (!deepLink) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        UIApplication *app = [UIApplication sharedApplication];
        id<UIApplicationDelegate> appDel = app.delegate;
        if ([appDel respondsToSelector:@selector(application:openURL:options:)]) {
            [appDel application:app openURL:deepLink options:@{}];
            return;
        }
        [app openURL:deepLink options:@{} completionHandler:nil];
    });
}

#pragma mark - Swizzled Hooks (SceneDelegate, CarriageController, Chat, TalkAppDelegate)

@interface KKBackgroundKeepAliveHooks : NSObject
@end

@implementation KKBackgroundKeepAliveHooks

// `_TtC9KakaoTalk17TalkSceneDelegate -sceneDidEnterBackground:`
- (void)kk_sceneDidEnterBackground:(UIScene *)scene {
    KKSetAppInBackground(YES);
    if ([KKPreferences shared].backgroundKeepAlive) {
        gKKSuppressedSceneBackground = YES;
        KKStartBackgroundKeepAlive();
        KKLog(@"BackgroundKeepAlive: kept LOCO session alive on sceneDidEnterBackground.");
        return;
    }
    gKKSuppressedSceneBackground = NO;
    [self kk_sceneDidEnterBackground:scene];
}

// `_TtC9KakaoTalk17TalkSceneDelegate -sceneWillEnterForeground:`
- (void)kk_sceneWillEnterForeground:(UIScene *)scene {
    KKStopBackgroundKeepAlive();
    if (gKKSuppressedSceneBackground) {
        gKKSuppressedSceneBackground = NO;
        KKLog(@"BackgroundKeepAlive: balanced sceneWillEnterForeground after suppressed background.");
        return;
    }
    [self kk_sceneWillEnterForeground:scene];
}

// `_TtC9KakaoTalk17TalkSceneDelegate -sceneDidBecomeActive:`
- (void)kk_sceneDidBecomeActive:(UIScene *)scene {
    KKSetAppInBackground(NO);
    KKStopBackgroundKeepAlive();
    [self kk_sceneDidBecomeActive:scene];
    KKFlushDeferredBackgroundReadReceipts();
}

// `_TtC9Messaging18CarriageController -disconnect`
// Prevent idle background LOCO socket teardown while still allowing `-forceDisconnect` on Wi-Fi <-> Cellular handoff!
- (void)kk_carriage_disconnect {
    if (KKIsAppInBackground() && [KKPreferences shared].backgroundKeepAlive) {
        KKLog(@"BackgroundKeepAlive: blocked idle CarriageController -disconnect in background.");
        return;
    }
    [self kk_carriage_disconnect];
}

// `TalkSharedBase.Chat -updateUnreadCount:`
- (void)kk_bg_updateUnreadCount:(long long)count {
    [self kk_bg_updateUnreadCount:count];
    if ([self isKindOfClass:[NSManagedObject class]]) {
        KKScheduleCoalescedChatCheck((NSManagedObject *)self, (count > 0));
    }
}

// `_TtC9KakaoTalk15TalkAppDelegate -userNotificationCenter:willPresentNotification:withCompletionHandler:`
- (void)kk_userNotificationCenter:(UNUserNotificationCenter *)center
          willPresentNotification:(UNNotification *)notification
            withCompletionHandler:(void (^)(UNNotificationPresentationOptions options))completionHandler {
    NSDictionary *userInfo = notification.request.content.userInfo;
    if ([userInfo[@"kkLocalPush"] boolValue]) {
        if (completionHandler) {
            if (KKIsAppInBackground()) {
                completionHandler(UNNotificationPresentationOptionBanner |
                                  UNNotificationPresentationOptionList |
                                  UNNotificationPresentationOptionSound);
            } else {
                completionHandler(UNNotificationPresentationOptionNone);
            }
        }
        return;
    }
    [self kk_userNotificationCenter:center willPresentNotification:notification withCompletionHandler:completionHandler];
}

// `_TtC9KakaoTalk15TalkAppDelegate -userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:`
- (void)kk_userNotificationCenter:(UNUserNotificationCenter *)center
   didReceiveNotificationResponse:(UNNotificationResponse *)response
            withCompletionHandler:(void (^)(void))completionHandler {
    NSDictionary *userInfo = response.notification.request.content.userInfo;
    if ([userInfo[@"kkLocalPush"] boolValue]) {
        long long chatID = [userInfo[@"chatID"] longLongValue];
        if (chatID > 0) {
            KKOpenChatRoomInCurrentProcess(chatID);
        }
        if (completionHandler) {
            completionHandler();
        }
        return;
    }
    [self kk_userNotificationCenter:center didReceiveNotificationResponse:response withCompletionHandler:completionHandler];
}

@end

void KKInitBackgroundKeepAliveHooks(void) {
    static BOOL observersInstalled = NO;
    Class imp = [KKBackgroundKeepAliveHooks class];

    if (!observersInstalled) {
        observersInstalled = YES;

        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];

        // Observe Core Data Chat changes across all contexts (works regardless of @dynamic accessor synthesis order!)
        [nc addObserverForName:NSManagedObjectContextObjectsDidChangeNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            NSDictionary *info = note.userInfo;
            if (!info) return;
            NSArray<NSString *> *activeKeys = @[ NSInsertedObjectsKey, NSUpdatedObjectsKey ];
            for (NSString *key in activeKeys) {
                NSSet *objs = info[key];
                if (![objs isKindOfClass:[NSSet class]]) continue;
                for (id obj in objs) {
                    if (KKIsChatEntityInstance(obj)) {
                        KKScheduleCoalescedChatCheck((NSManagedObject *)obj, YES);
                    }
                }
            }
            NSSet *refreshed = info[NSRefreshedObjectsKey];
            if ([refreshed isKindOfClass:[NSSet class]]) {
                for (id obj in refreshed) {
                    if (KKIsChatEntityInstance(obj)) {
                        KKScheduleCoalescedChatCheck((NSManagedObject *)obj, NO);
                    }
                }
            }
        }];

        // Fallback UIApplication lifecycle observers (also covers non-scene / LiveContainer transitions)
        [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
            KKSetAppInBackground(YES);
            KKStartBackgroundKeepAlive();
        }];

        [nc addObserverForName:UIApplicationWillEnterForegroundNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
            KKStopBackgroundKeepAlive();
        }];

        [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
            KKSetAppInBackground(NO);
            KKStopBackgroundKeepAlive();
            KKRequestLocalNotificationPermissionOnce();
            KKFlushDeferredBackgroundReadReceipts();
        }];

        // Resume silent audio keep-alive automatically after phone calls / Siri / alarm interruptions end
        [nc addObserverForName:AVAudioSessionInterruptionNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
            NSUInteger type = [note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
            if (type == AVAudioSessionInterruptionTypeEnded && KKIsAppInBackground()) {
                KKEnsureSilentAudioPlaying();
            }
        }];
    }

    Class sceneDelCls = NSClassFromString(kKKTalkSceneDelegateClassName);
    if (sceneDelCls) {
        [KKRuntimeHelper swizzleInstanceMethodOnClass:sceneDelCls
                                     originalSelector:@selector(sceneDidEnterBackground:)
                                     swizzledSelector:@selector(kk_sceneDidEnterBackground:)
                                     swizzledImpClass:imp];
        [KKRuntimeHelper swizzleInstanceMethodOnClass:sceneDelCls
                                     originalSelector:@selector(sceneWillEnterForeground:)
                                     swizzledSelector:@selector(kk_sceneWillEnterForeground:)
                                     swizzledImpClass:imp];
        [KKRuntimeHelper swizzleInstanceMethodOnClass:sceneDelCls
                                     originalSelector:@selector(sceneDidBecomeActive:)
                                     swizzledSelector:@selector(kk_sceneDidBecomeActive:)
                                     swizzledImpClass:imp];
    }

    Class carriageCls = NSClassFromString(kKKCarriageControllerClassName);
    if (carriageCls) {
        [KKRuntimeHelper swizzleInstanceMethodOnClass:carriageCls
                                     originalSelector:@selector(disconnect)
                                     swizzledSelector:@selector(kk_carriage_disconnect)
                                     swizzledImpClass:imp];
    }

    Class chatCls = NSClassFromString(kKKChatEntityClassName);
    if (chatCls) {
        [KKRuntimeHelper swizzleInstanceMethodOnClass:chatCls
                                     originalSelector:@selector(updateUnreadCount:)
                                     swizzledSelector:@selector(kk_bg_updateUnreadCount:)
                                     swizzledImpClass:imp];
    }

    Class appDelCls = NSClassFromString(kKKTalkAppDelegateClassName);
    if (appDelCls) {
        [KKRuntimeHelper swizzleInstanceMethodOnClass:appDelCls
                                     originalSelector:@selector(userNotificationCenter:willPresentNotification:withCompletionHandler:)
                                     swizzledSelector:@selector(kk_userNotificationCenter:willPresentNotification:withCompletionHandler:)
                                     swizzledImpClass:imp];
        [KKRuntimeHelper swizzleInstanceMethodOnClass:appDelCls
                                     originalSelector:@selector(userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:)
                                     swizzledSelector:@selector(kk_userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:)
                                     swizzledImpClass:imp];
    }
}
