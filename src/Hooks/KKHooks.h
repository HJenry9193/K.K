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

#ifdef __cplusplus
}
#endif
