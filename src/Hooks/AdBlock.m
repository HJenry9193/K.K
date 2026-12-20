#import <UIKit/UIKit.h>
#import "KKHooks.h"
#import "KKPreferences.h"
#import "KKRuntimeHelper.h"
#import "KKHookConfig.h"

static BOOL KKIsAdViewInstance(UIView *view) {
    if (!view) return NO;
    NSString *className = NSStringFromClass([view class]);
    for (NSUInteger i = 0; i < kKKAdViewClassSubstringCount; i++) {
        if ([className localizedCaseInsensitiveContainsString:kKKAdViewClassSubstrings[i]]) {
            return YES;
        }
    }
    return NO;
}

static void KKCollapseAdView(UIView *view) {
    if (![view isKindOfClass:[UIView class]]) return;
    view.hidden = YES;
    view.alpha = 0.0;
    view.clipsToBounds = YES;
    view.userInteractionEnabled = NO;

    for (NSLayoutConstraint *c in view.constraints) {
        if (c.firstAttribute == NSLayoutAttributeHeight && c.firstItem == (id)view) {
            c.constant = 0.0;
        }
    }
    CGRect f = view.frame;
    if (f.size.height > 0) {
        f.size.height = 0.0;
        view.frame = f;
    }
}

@interface KKAdBlockHooks : NSObject
@end

@implementation KKAdBlockHooks

// UIView -didMoveToSuperview
- (void)kk_didMoveToSuperview {
    [self kk_didMoveToSuperview];

    if (![KKPreferences shared].adBlock) return;
    if (![self isKindOfClass:[UIView class]]) return;

    UIView *view = (UIView *)self;
    if (KKIsAdViewInstance(view)) {
        KKCollapseAdView(view);
        KKLog(@"AdBlock: collapsed %@", NSStringFromClass([view class]));
    }
}

// UICollectionViewCell -applyLayoutAttributes: (for _TtC9KakaoTalk24ChatListADCollectionCell)
- (void)kk_applyLayoutAttributes:(UICollectionViewLayoutAttributes *)layoutAttributes {
    if ([KKPreferences shared].adBlock && [self isKindOfClass:[UIView class]] && KKIsAdViewInstance((UIView *)self)) {
        layoutAttributes.hidden = YES;
        layoutAttributes.alpha = 0.0;
        CGRect frame = layoutAttributes.frame;
        frame.size.height = 0.0;
        layoutAttributes.frame = frame;
    }
    [self kk_applyLayoutAttributes:layoutAttributes];
}

// AdFitPM `_TtC7AdFitPM16BizBoardNativeAd`
- (BOOL)kk_isHiddenAd {
    if ([KKPreferences shared].adBlock) {
        return YES;
    }
    return [self kk_isHiddenAd];
}

- (void)kk_bind:(id)targetView {
    if ([KKPreferences shared].adBlock) {
        if ([targetView isKindOfClass:[UIView class]]) {
            KKCollapseAdView((UIView *)targetView);
        }
        return;
    }
    [self kk_bind:targetView];
}

- (void)kk_bindEx:(id)targetView withAnimation:(BOOL)animated {
    if ([KKPreferences shared].adBlock) {
        if ([targetView isKindOfClass:[UIView class]]) {
            KKCollapseAdView((UIView *)targetView);
        }
        return;
    }
    [self kk_bindEx:targetView withAnimation:animated];
}

// MainTabBarController `-didReciveBottomBannerSettingResponse` (exact typo in KakaoTalk v26.11.1)
- (void)kk_didReciveBottomBannerSettingResponse {
    if ([KKPreferences shared].adBlock) {
        KKLog(@"AdBlock: suppressed MainTabBarController bottom banner ad.");
        return;
    }
    [self kk_didReciveBottomBannerSettingResponse];
}

@end

void KKInitAdBlockHooks(void) {
    Class imp = [KKAdBlockHooks class];

    [KKRuntimeHelper swizzleInstanceMethodOnClass:[UIView class]
                                 originalSelector:@selector(didMoveToSuperview)
                                 swizzledSelector:@selector(kk_didMoveToSuperview)
                                 swizzledImpClass:imp];

    [KKRuntimeHelper swizzleInstanceMethodOnClass:[UICollectionViewCell class]
                                 originalSelector:@selector(applyLayoutAttributes:)
                                 swizzledSelector:@selector(kk_applyLayoutAttributes:)
                                 swizzledImpClass:imp];

    Class bizBoardAdCls = NSClassFromString(kKKBizBoardNativeAdClassName);
    if (bizBoardAdCls) {
        [KKRuntimeHelper swizzleInstanceMethodOnClass:bizBoardAdCls
                                     originalSelector:@selector(isHiddenAd)
                                     swizzledSelector:@selector(kk_isHiddenAd)
                                     swizzledImpClass:imp];
        [KKRuntimeHelper swizzleInstanceMethodOnClass:bizBoardAdCls
                                     originalSelector:@selector(bind:)
                                     swizzledSelector:@selector(kk_bind:)
                                     swizzledImpClass:imp];
        [KKRuntimeHelper swizzleInstanceMethodOnClass:bizBoardAdCls
                                     originalSelector:@selector(bindEx:withAnimation:)
                                     swizzledSelector:@selector(kk_bindEx:withAnimation:)
                                     swizzledImpClass:imp];
    }

    Class mainTabVCCls = NSClassFromString(kKKMainTabBarVCClassName);
    if (mainTabVCCls) {
        [KKRuntimeHelper swizzleInstanceMethodOnClass:mainTabVCCls
                                     originalSelector:@selector(didReciveBottomBannerSettingResponse)
                                     swizzledSelector:@selector(kk_didReciveBottomBannerSettingResponse)
                                     swizzledImpClass:imp];
    }
}
