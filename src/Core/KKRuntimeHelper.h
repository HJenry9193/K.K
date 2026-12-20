#import <UIKit/UIKit.h>
#import <objc/runtime.h>

NS_ASSUME_NONNULL_BEGIN

void KKLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

@interface KKRuntimeHelper : NSObject

/// Swizzles an instance method safely using ObjC runtime (works on both Jailbreak & Sideload).
+ (BOOL)swizzleInstanceMethodOnClass:(Class)targetClass
                    originalSelector:(SEL)originalSelector
                    swizzledSelector:(SEL)swizzledSelector
                     swizzledImpClass:(Class)impClass;

/// Swizzles a class (+) method safely using ObjC metaclass.
+ (BOOL)swizzleClassMethodOnClass:(Class)targetClass
                 originalSelector:(SEL)originalSelector
                 swizzledSelector:(SEL)swizzledSelector
                  swizzledImpClass:(Class)impClass;

/// Extracts a 64-bit integer field such as @"serverLogID:" from `-[ChatMessage description]`.
+ (nullable NSString *)extractIntegerField:(NSString *)fieldPrefix
                           fromDescription:(nullable NSString *)desc;

/// Finds the topmost visible UIViewController in the active foreground window scene.
+ (nullable UIViewController *)topMostViewController;

/// Walks a UIView's responder chain to find its owning UIViewController.
+ (nullable UIViewController *)owningViewControllerForView:(nullable UIView *)view;

/// Searches loaded ObjC classes whose name contains the given substring.
+ (NSArray<NSString *> *)findClassesContaining:(NSString *)substring;

/// Returns YES if compiled with SIDELOAD=1.
+ (BOOL)isSideloadBuild;

@end

NS_ASSUME_NONNULL_END
