#import <Foundation/Foundation.h>
#import <Block.h>
#import <dlfcn.h>
#import <os/lock.h>
#import "KKHooks.h"
#import "KKPreferences.h"
#import "KKRuntimeHelper.h"
#import "KKHookConfig.h"
#import "fishhook.h"

// ============================================================================
// Stealth Read — Verified against KakaoTalk v26.11.1
// 1. Intercepts `dispatch_sync` onto `DecunreadProcessBuffer`'s queue
//    labeled `"io.DecunreadBuffer"` (0x100792c30 / 0x100792d20) so entering or
//    scrolling a chat room does not enqueue `DECUNREAD` / `NOTIREAD` packets.
// 2. Swizzles `-[Chat shouldNotiRead]` in `TalkSharedBase.framework` (0x114464).
// 3. Flushes the deferred read-receipt block when the user sends a reply
//    (`onTouchUpSendButton` / `chatInputControllerSendText`) if `stealthReadOnReply` is ON.
// ============================================================================

static void (*orig_dispatch_sync)(dispatch_queue_t queue, DISPATCH_NOESCAPE dispatch_block_t block) = NULL;

static os_unfair_lock gKKReadLock = OS_UNFAIR_LOCK_INIT;
static CFAbsoluteTime gKKAllowReadUntilTime = 0.0;
static dispatch_queue_t gKKDeferredQueue = nil;
static void *gKKDeferredBlockPtr = NULL; // Retained via _Block_copy

static BOOL KKIsReadAllowedNow(void) {
    if (KKShouldDeferReadReceiptsInBackground()) {
        return NO;
    }
    if (![KKPreferences shared].stealthRead) {
        return YES;
    }
    os_unfair_lock_lock(&gKKReadLock);
    BOOL allowed = (CFAbsoluteTimeGetCurrent() < gKKAllowReadUntilTime);
    os_unfair_lock_unlock(&gKKReadLock);
    return allowed;
}

void KKFlushDeferredBackgroundReadReceipts(void) {
    if ([KKPreferences shared].stealthRead) {
        return;
    }
    dispatch_queue_t q = nil;
    void *blkPtr = NULL;

    os_unfair_lock_lock(&gKKReadLock);
    q = gKKDeferredQueue;
    blkPtr = gKKDeferredBlockPtr;
    gKKDeferredQueue = nil;
    gKKDeferredBlockPtr = NULL;
    os_unfair_lock_unlock(&gKKReadLock);

    if (q && blkPtr && orig_dispatch_sync) {
        KKLog(@"BackgroundKeepAlive: flushing deferred read receipt on foreground activation.");
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            dispatch_block_t copiedBlock = (__bridge dispatch_block_t)blkPtr;
            orig_dispatch_sync(q, copiedBlock);
            _Block_release(blkPtr);
        });
    } else if (blkPtr) {
        _Block_release(blkPtr);
    }
}

static void KKFlushDeferredReadReceiptsOnReply(void) {
    KKPreferences *prefs = [KKPreferences shared];
    if (!prefs.stealthRead || !prefs.stealthReadOnReply) {
        return;
    }

    dispatch_queue_t q = nil;
    void *blkPtr = NULL;

    os_unfair_lock_lock(&gKKReadLock);
    gKKAllowReadUntilTime = CFAbsoluteTimeGetCurrent() + 2.5;
    q = gKKDeferredQueue;
    blkPtr = gKKDeferredBlockPtr;
    gKKDeferredQueue = nil;
    gKKDeferredBlockPtr = NULL;
    os_unfair_lock_unlock(&gKKReadLock);

    if (q && blkPtr && orig_dispatch_sync) {
        KKLog(@"StealthRead: flushing deferred read receipt on user reply.");
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            dispatch_block_t copiedBlock = (__bridge dispatch_block_t)blkPtr;
            orig_dispatch_sync(q, copiedBlock);
            _Block_release(blkPtr);
        });
    } else if (blkPtr) {
        _Block_release(blkPtr);
    }
}

static void kk_dispatch_sync(dispatch_queue_t queue, DISPATCH_NOESCAPE dispatch_block_t block) {
    if (queue && block) {
        // Fast pure-C check on queue label first so 99.99% of dispatch_sync calls touch zero ObjC objects
        const char *label = dispatch_queue_get_label(queue);
        if (label && label[0] == 'i' && strcmp(label, kKKDecunreadQueueLabel) == 0) {
            BOOL bgDefer = KKShouldDeferReadReceiptsInBackground();
            if ((bgDefer || [KKPreferences shared].stealthRead) && !KKIsReadAllowedNow()) {
                os_unfair_lock_lock(&gKKReadLock);
                if (gKKDeferredBlockPtr) {
                    _Block_release(gKKDeferredBlockPtr);
                    gKKDeferredBlockPtr = NULL;
                }
                if (bgDefer || [KKPreferences shared].stealthReadOnReply) {
                    gKKDeferredQueue = queue;
                    gKKDeferredBlockPtr = _Block_copy((__bridge const void *)block);
                }
                os_unfair_lock_unlock(&gKKReadLock);

                KKLog(@"StealthRead/BG: deferred DecunreadProcessBuffer enqueue (bg=%d).", bgDefer);
                return;
            }
        }
    }
    orig_dispatch_sync(queue, block);
}

@interface KKStealthReadHooks : NSObject
@end

@implementation KKStealthReadHooks

// TalkSharedBase `-[Chat shouldNotiRead]`
- (BOOL)kk_shouldNotiRead {
    if (!KKIsReadAllowedNow()) {
        return NO;
    }
    return [self kk_shouldNotiRead];
}

// KakaoTalk `-[_TtC9KakaoTalk16ChatInputBarView onTouchUpSendButton]`
- (void)kk_onTouchUpSendButton {
    KKFlushDeferredReadReceiptsOnReply();
    [self kk_onTouchUpSendButton];
}

// KakaoTalk `-[_TtC9KakaoTalk26BaseChattingViewController chatInputControllerSendText]`
- (void)kk_chatInputControllerSendText {
    KKFlushDeferredReadReceiptsOnReply();
    [self kk_chatInputControllerSendText];
}

// KakaoTalk `-[_TtC9KakaoTalk26BaseChattingViewController keyboardMenuSendMessage:]`
- (void)kk_keyboardMenuSendMessage:(id)msg {
    KKFlushDeferredReadReceiptsOnReply();
    [self kk_keyboardMenuSendMessage:msg];
}

@end

void KKInitStealthReadHooks(void) {
    static BOOL cHookInstalled = NO;
    if (!cHookInstalled) {
        struct kk_rebinding rebindings[] = {
            { "dispatch_sync", (void *)kk_dispatch_sync, (void **)&orig_dispatch_sync }
        };
        kk_rebind_symbols(rebindings, 1);
        if (!orig_dispatch_sync) {
            orig_dispatch_sync = dlsym(RTLD_DEFAULT, "dispatch_sync");
        }
        cHookInstalled = YES;
    }

    Class chatCls = NSClassFromString(kKKChatEntityClassName);
    if (chatCls) {
        [KKRuntimeHelper swizzleInstanceMethodOnClass:chatCls
                                     originalSelector:@selector(shouldNotiRead)
                                     swizzledSelector:@selector(kk_shouldNotiRead)
                                     swizzledImpClass:[KKStealthReadHooks class]];
    }

    Class inputBarCls = NSClassFromString(kKKChatInputBarViewClassName);
    if (inputBarCls) {
        [KKRuntimeHelper swizzleInstanceMethodOnClass:inputBarCls
                                     originalSelector:@selector(onTouchUpSendButton)
                                     swizzledSelector:@selector(kk_onTouchUpSendButton)
                                     swizzledImpClass:[KKStealthReadHooks class]];
    }

    Class baseChattingVCCls = NSClassFromString(kKKBaseChattingVCClassName);
    if (baseChattingVCCls) {
        [KKRuntimeHelper swizzleInstanceMethodOnClass:baseChattingVCCls
                                     originalSelector:@selector(chatInputControllerSendText)
                                     swizzledSelector:@selector(kk_chatInputControllerSendText)
                                     swizzledImpClass:[KKStealthReadHooks class]];

        [KKRuntimeHelper swizzleInstanceMethodOnClass:baseChattingVCCls
                                     originalSelector:@selector(keyboardMenuSendMessage:)
                                     swizzledSelector:@selector(kk_keyboardMenuSendMessage:)
                                     swizzledImpClass:[KKStealthReadHooks class]];
    }
}
