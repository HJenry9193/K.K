#import "KKRuntimeHelper.h"
#import "KKPreferences.h"

void KKLog(NSString *format, ...) {
    if (![KKPreferences shared].debugLogging) {
        return;
    }
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[K.K] %@", msg);
}

@implementation KKRuntimeHelper

+ (BOOL)swizzleInstanceMethodOnClass:(Class)targetClass
                    originalSelector:(SEL)originalSelector
                    swizzledSelector:(SEL)swizzledSelector
                    swizzledImpClass:(Class)impClass {
    if (!targetClass || !impClass) {
        return NO;
    }

    Method originalMethod = class_getInstanceMethod(targetClass, originalSelector);
    Method swizzledMethod = class_getInstanceMethod(impClass, swizzledSelector);

    if (!originalMethod || !swizzledMethod) {
        KKLog(@"Swizzle failed: %@ -[%@] (orig=%p, swiz=%p)",
              NSStringFromClass(targetClass),
              NSStringFromSelector(originalSelector),
              (void *)originalMethod,
              (void *)swizzledMethod);
        return NO;
    }

    BOOL addedSwizzled = class_addMethod(targetClass,
                                         swizzledSelector,
                                         method_getImplementation(swizzledMethod),
                                         method_getTypeEncoding(swizzledMethod));
    if (!addedSwizzled) {
        return NO;
    }

    Method targetSwizzledMethod = class_getInstanceMethod(targetClass, swizzledSelector);

    BOOL addedOriginal = class_addMethod(targetClass,
                                         originalSelector,
                                         method_getImplementation(targetSwizzledMethod),
                                         method_getTypeEncoding(targetSwizzledMethod));
    if (addedOriginal) {
        class_replaceMethod(targetClass,
                            swizzledSelector,
                            method_getImplementation(originalMethod),
                            method_getTypeEncoding(originalMethod));
    } else {
        method_exchangeImplementations(originalMethod, targetSwizzledMethod);
    }

    KKLog(@"Swizzled %@ -[%@]", NSStringFromClass(targetClass), NSStringFromSelector(originalSelector));
    return YES;
}

+ (BOOL)swizzleClassMethodOnClass:(Class)targetClass
                 originalSelector:(SEL)originalSelector
                 swizzledSelector:(SEL)swizzledSelector
                 swizzledImpClass:(Class)impClass {
    if (!targetClass || !impClass) {
        return NO;
    }
    Class targetMeta = object_getClass((id)targetClass);
    Class impMeta = object_getClass((id)impClass);
    return [self swizzleInstanceMethodOnClass:targetMeta
                             originalSelector:originalSelector
                             swizzledSelector:swizzledSelector
                             swizzledImpClass:impMeta];
}

+ (nullable NSString *)extractIntegerField:(NSString *)fieldPrefix
                           fromDescription:(nullable NSString *)desc {
    if (desc.length == 0 || fieldPrefix.length == 0) {
        return nil;
    }
    NSRange r = [desc rangeOfString:fieldPrefix];
    if (r.location == NSNotFound) {
        return nil;
    }
    NSUInteger idx = NSMaxRange(r);
    NSUInteger len = desc.length;
    while (idx < len && [desc characterAtIndex:idx] == ' ') {
        idx++;
    }
    NSUInteger start = idx;
    if (idx < len && [desc characterAtIndex:idx] == '-') {
        idx++;
    }
    while (idx < len) {
        unichar c = [desc characterAtIndex:idx];
        if (c < '0' || c > '9') {
            break;
        }
        idx++;
    }
    if (idx <= start || (idx == start + 1 && [desc characterAtIndex:start] == '-')) {
        return nil;
    }
    return [desc substringWithRange:NSMakeRange(start, idx - start)];
}

+ (nullable UIViewController *)topMostViewController {
    UIWindow *keyWindow = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (scene.activationState == UISceneActivationStateForegroundActive &&
            [scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            for (UIWindow *w in ws.windows) {
                if (w.isKeyWindow) {
                    keyWindow = w;
                    break;
                }
            }
            if (!keyWindow && ws.windows.count > 0) {
                keyWindow = ws.windows.firstObject;
            }
            if (keyWindow) break;
        }
    }
    UIViewController *top = keyWindow.rootViewController;
    while (top) {
        if (top.presentedViewController && !top.presentedViewController.isBeingDismissed) {
            top = top.presentedViewController;
        } else if ([top isKindOfClass:[UINavigationController class]]) {
            top = ((UINavigationController *)top).visibleViewController;
        } else if ([top isKindOfClass:[UITabBarController class]]) {
            UIViewController *sel = ((UITabBarController *)top).selectedViewController;
            if (!sel) break;
            top = sel;
        } else {
            break;
        }
    }
    return top;
}

+ (nullable UIViewController *)owningViewControllerForView:(nullable UIView *)view {
    UIResponder *resp = view.nextResponder;
    while (resp) {
        if ([resp isKindOfClass:[UIViewController class]]) {
            return (UIViewController *)resp;
        }
        resp = resp.nextResponder;
    }
    return nil;
}

+ (NSArray<NSString *> *)findClassesContaining:(NSString *)substring {
    NSMutableArray<NSString *> *matches = [NSMutableArray array];
    int numClasses = objc_getClassList(NULL, 0);
    if (numClasses <= 0) return matches;

    Class *classes = (Class *)malloc(sizeof(Class) * numClasses);
    if (!classes) return matches;

    numClasses = objc_getClassList(classes, numClasses);
    for (int i = 0; i < numClasses; i++) {
        NSString *name = NSStringFromClass(classes[i]);
        if ([name localizedCaseInsensitiveContainsString:substring]) {
            [matches addObject:name];
        }
    }
    free(classes);
    return matches;
}

+ (BOOL)isSideloadBuild {
#ifdef KK_SIDELOAD
    return YES;
#else
    return NO;
#endif
}

@end
