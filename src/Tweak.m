#import <UIKit/UIKit.h>
#import "Core/KKPreferences.h"
#import "Core/KKRuntimeHelper.h"
#import "Core/KKMediaCache.h"
#import "Core/KKHookConfig.h"
#import "Hooks/KKHooks.h"

static void KKInstallAllHooks(void) {
    KKInitAntiDeleteHooks();
    KKInitStealthReadHooks();
    KKInitAdBlockHooks();
    KKInitTabCleanerHooks();
    KKInitPartialCopyHooks();
    KKInitSettingsInjectionHooks();
}

__attribute__((constructor))
static void KKInitializeTweak(void) {
    @autoreleasepool {
        // Ensure we only activate inside KakaoTalk main app process
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
        NSString *procName = [[NSProcessInfo processInfo] processName] ?: @"";
        if (![procName isEqualToString:@"KakaoTalk"] &&
            ![bundleID hasPrefix:@"com.iwilab.KakaoTalk"]) {
            // Note: Sideloaded IPAs often have a modified bundle ID (e.g. com.iwilab.KakaoTalk.ABC123),
            // while executable processName remains "KakaoTalk". Supporting both ensures sideload compatibility!
            return;
        }

        [KKPreferences shared];
        [KKMediaCache shared];

        NSLog(@"[K.K] Loaded %@ v%@ (%@, bundle=%@)",
              KK_TWEAK_NAME,
              KK_TWEAK_VERSION,
              [KKRuntimeHelper isSideloadBuild] ? @"Sideload" : @"Rootless",
              bundleID);

        KKInstallAllHooks();

        // Idempotent second pass after UIApplication launch in case any Swift/ObjC class
        // was realized lazily after early dyld constructor execution on jailbreak injectors
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *note) {
            KKInstallAllHooks();
        }];
    }
}
