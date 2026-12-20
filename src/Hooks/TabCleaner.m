#import <UIKit/UIKit.h>
#import "KKHooks.h"
#import "KKPreferences.h"
#import "KKRuntimeHelper.h"
#import "KKHookConfig.h"

// ============================================================================
// TabCleaner — Verified against KakaoTalk v26.11.1
// KakaoTalk v26.11.1 renders bottom tabs using `_TtC9KakaoTalk14MainTabBarView`,
// which arranges `_TtC9KakaoTalk16MainTabBarButton` controls inside a `UIStackView`.
// Hiding arranged subviews in `UIStackView` automatically redistributes remaining tabs.
// ============================================================================

static void KKAppendControllerDescriptionRecursive(UIViewController *vc, NSMutableString *desc, NSUInteger depth) {
    if (!vc || depth > 2) return;
    [desc appendFormat:@" %@ %@ %@",
     NSStringFromClass([vc class]),
     vc.tabBarItem.title ?: @"",
     vc.title ?: @""];
    if ([vc isKindOfClass:[UINavigationController class]]) {
        UIViewController *root = ((UINavigationController *)vc).viewControllers.firstObject;
        KKAppendControllerDescriptionRecursive(root, desc, depth + 1);
    } else {
        for (UIViewController *child in vc.childViewControllers) {
            KKAppendControllerDescriptionRecursive(child, desc, depth + 1);
        }
    }
}

static NSString *KKUnwrappedControllerDescribe(UIViewController *vc) {
    if (!vc) return @"";
    NSMutableString *desc = [NSMutableString string];
    KKAppendControllerDescriptionRecursive(vc, desc, 0);
    return desc;
}

static void KKCollectViewTextRecursive(UIView *view, NSMutableString *outInfo, NSUInteger depth) {
    if (!view || depth > 3) return;
    if (view.accessibilityLabel.length > 0) {
        [outInfo appendFormat:@" %@", view.accessibilityLabel];
    }
    if (view.accessibilityIdentifier.length > 0) {
        [outInfo appendFormat:@" %@", view.accessibilityIdentifier];
    }
    if ([view isKindOfClass:[UILabel class]]) {
        NSString *t = ((UILabel *)view).text;
        if (t.length > 0) {
            [outInfo appendFormat:@" %@", t];
        }
    }
    for (UIView *sub in view.subviews) {
        KKCollectViewTextRecursive(sub, outInfo, depth + 1);
    }
}

static BOOL KKShouldHideTabString(NSString *combinedInfo) {
    if (combinedInfo.length == 0) return NO;
    KKPreferences *prefs = [KKPreferences shared];
    if (prefs.hiddenTabIdentifiers.count == 0) return NO;

    // Never hide Friends, Chats, or More (Settings access)
    if ([combinedInfo localizedCaseInsensitiveContainsString:@"MoreTab"] ||
        [combinedInfo containsString:@"더보기"]) {
        return NO;
    }

    if ([prefs isTabHidden:@"openchat"] &&
        ([combinedInfo containsString:@"오픈채팅"] ||
         [combinedInfo containsString:@"지금"] ||
         [combinedInfo localizedCaseInsensitiveContainsString:@"OpenChat"] ||
         [combinedInfo localizedCaseInsensitiveContainsString:@"OpenLink"])) {
        return YES;
    }
    if ([prefs isTabHidden:@"shopping"] &&
        ([combinedInfo containsString:@"쇼핑"] ||
         [combinedInfo localizedCaseInsensitiveContainsString:@"Shopping"] ||
         [combinedInfo localizedCaseInsensitiveContainsString:@"Commerce"])) {
        return YES;
    }
    if ([prefs isTabHidden:@"shortform"] &&
        ([combinedInfo containsString:@"숏폼"] ||
         [combinedInfo containsString:@"뷰"] ||
         [combinedInfo localizedCaseInsensitiveContainsString:@"ShortForm"])) {
        return YES;
    }
    if ([prefs isTabHidden:@"kanana"] &&
        ([combinedInfo containsString:@"카나나"] ||
         [combinedInfo localizedCaseInsensitiveContainsString:@"Kanana"])) {
        return YES;
    }
    if ([prefs isTabHidden:@"call"] &&
        ([combinedInfo containsString:@"통화"] ||
         [combinedInfo localizedCaseInsensitiveContainsString:@"CallTab"])) {
        return YES;
    }
    return NO;
}

static UIStackView *KKFindTabStackView(UIView *root) {
    if (!root) return nil;
    if ([root isKindOfClass:[UIStackView class]]) {
        return (UIStackView *)root;
    }
    for (UIView *sub in root.subviews) {
        UIStackView *found = KKFindTabStackView(sub);
        if (found) return found;
    }
    return nil;
}

static void KKApplyTabVisibilityOnMainTabBarView(UIView *tabBarView, UITabBarController *tabVC) {
    if (!tabBarView) return;
    UIStackView *stackView = KKFindTabStackView(tabBarView);
    if (!stackView) return;

    NSArray<UIView *> *buttons = stackView.arrangedSubviews;
    NSArray<UIViewController *> *vcs = [tabVC isKindOfClass:[UITabBarController class]] ? tabVC.viewControllers : nil;

    for (NSUInteger i = 0; i < buttons.count; i++) {
        UIView *btn = buttons[i];
        NSMutableString *info = [NSMutableString string];
        KKCollectViewTextRecursive(btn, info, 0);
        if (vcs && i < vcs.count) {
            [info appendFormat:@" %@", KKUnwrappedControllerDescribe(vcs[i])];
        }

        BOOL hide = KKShouldHideTabString(info);
        if (btn.hidden != hide) {
            btn.hidden = hide;
            KKLog(@"TabCleaner: tab[%lu] (%@) hidden=%d", (unsigned long)i, info, hide);
        }
    }
}

static UIView *KKFindMainTabBarViewInHierarchy(UIView *root) {
    if (!root) return nil;
    Class tabBarViewCls = NSClassFromString(kKKMainTabBarViewClassName);
    if (tabBarViewCls && [root isKindOfClass:tabBarViewCls]) {
        return root;
    }
    for (UIView *sub in root.subviews) {
        UIView *found = KKFindMainTabBarViewInHierarchy(sub);
        if (found) return found;
    }
    return nil;
}

@interface KKTabCleanerHooks : NSObject
@end

@implementation KKTabCleanerHooks

// _TtC9KakaoTalk20MainTabBarController -viewDidLayoutSubviews
- (void)kk_mainTabVC_viewDidLayoutSubviews {
    [self kk_mainTabVC_viewDidLayoutSubviews];
    if ([self isKindOfClass:[UIViewController class]]) {
        UIViewController *vc = (UIViewController *)self;
        UIView *mainTabBar = KKFindMainTabBarViewInHierarchy(vc.view);
        if (mainTabBar) {
            KKApplyTabVisibilityOnMainTabBarView(mainTabBar, [vc isKindOfClass:[UITabBarController class]] ? (UITabBarController *)vc : nil);
        }
    }
}

// _TtC9KakaoTalk20MainTabBarController -tabBarController:shouldSelectViewController:
- (BOOL)kk_tabBarController:(UITabBarController *)tabBarController shouldSelectViewController:(UIViewController *)viewController {
    if (KKShouldHideTabString(KKUnwrappedControllerDescribe(viewController))) {
        return NO;
    }
    return [self kk_tabBarController:tabBarController shouldSelectViewController:viewController];
}

@end

void KKInitTabCleanerHooks(void) {
    Class mainTabVCCls = NSClassFromString(kKKMainTabBarVCClassName);
    if (mainTabVCCls) {
        [KKRuntimeHelper swizzleInstanceMethodOnClass:mainTabVCCls
                                     originalSelector:@selector(viewDidLayoutSubviews)
                                     swizzledSelector:@selector(kk_mainTabVC_viewDidLayoutSubviews)
                                     swizzledImpClass:[KKTabCleanerHooks class]];

        [KKRuntimeHelper swizzleInstanceMethodOnClass:mainTabVCCls
                                     originalSelector:@selector(tabBarController:shouldSelectViewController:)
                                     swizzledSelector:@selector(kk_tabBarController:shouldSelectViewController:)
                                     swizzledImpClass:[KKTabCleanerHooks class]];
    }

    // Live-apply whenever preferences change in K.K Settings (register once)
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        [[NSNotificationCenter defaultCenter] addObserverForName:KKPreferencesDidChangeNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *note) {
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if ([scene isKindOfClass:[UIWindowScene class]]) {
                    for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                        UIView *tabBar = KKFindMainTabBarViewInHierarchy(window);
                        if (tabBar) {
                            UIViewController *owner = [KKRuntimeHelper owningViewControllerForView:tabBar];
                            KKApplyTabVisibilityOnMainTabBarView(tabBar, [owner isKindOfClass:[UITabBarController class]] ? (UITabBarController *)owner : nil);
                        }
                    }
                }
            }
        }];
    });
}
