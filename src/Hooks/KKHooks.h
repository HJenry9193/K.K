#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

void KKInitAntiDeleteHooks(void);
void KKInitStealthReadHooks(void);
void KKInitAdBlockHooks(void);
void KKInitTabCleanerHooks(void);
void KKInitPartialCopyHooks(void);
void KKInitSettingsInjectionHooks(void);
void KKInitBackgroundKeepAliveHooks(void);

/// True while the app is backgrounded with LOCO Keep-Alive active so open chat rooms do not auto-mark messages read while the screen is off.
BOOL KKShouldDeferReadReceiptsInBackground(void);

/// Flushes any read receipt deferred solely due to background keep-alive once the user returns to the app (if stealthRead is OFF).
void KKFlushDeferredBackgroundReadReceipts(void);

#ifdef __cplusplus
}
#endif
