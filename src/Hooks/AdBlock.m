#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "KKHooks.h"
#import "KKPreferences.h"
#import "KKRuntimeHelper.h"
#import "KKHookConfig.h"

// ============================================================================
// AdBlock — 5-Layer Ad & Blank-Section Elimination for KakaoTalk v26.11.1
// Layer 1: NSURLProtocol + NSURLSessionConfiguration blocking AdFit / BizBoard / BrandChip endpoints
//          (`serv*.ds.kakao.com`, `bc.ds.kakao.com`, `display*.ad.daum.net`, `adfit*.kakao.com`, `kyson.kakao.com`)
// Layer 2: Purges AdFitDiskCacheStore / BizBoardAdDiskCache on disk so cached ads disappear immediately
// Layer 3: Short-circuits all AdFitPM Loader, Provider, BizboardManager, and NativeAd binder classes
// Layer 4: Collapses UIKit / UICollectionViewCell / UITableViewCell / SwiftUI hosting ad views to 0x0
// Layer 5: Collapses dedicated UICollectionViewCompositionalLayout ad sections (e.g. Friends Tab top
//          `bizboard` / `globalBizboard` section) to 0.01pt height & zero contentInsets so NO blank
//          banner space remains above "업데이트 프로필" or chat rows!
// ============================================================================

static const void *kKKCollapsedSectionIDsKey = &kKKCollapsedSectionIDsKey;
static const void *kKKCollapsedSectionIdxKey = &kKKCollapsedSectionIdxKey;
static const void *kKKPendingInvalidateKey   = &kKKPendingInvalidateKey;
static __thread BOOL tKKWrappingCompositionalLayout = NO;

@interface NSObject (KKDiffableDataSourceIntrospection)
- (nullable id)sectionIdentifierForIndex:(NSInteger)index;
- (nullable id)itemIdentifierForIndexPath:(NSIndexPath *)indexPath;
@end

#pragma mark - Layer 1: Ad Server Network Blocker (NSURLProtocol)

static BOOL KKIsAdRequestURL(NSURL *url) {
    if (!url) return NO;
    NSString *host = url.host.lowercaseString;
    if (host.length == 0) return NO;

    if ([host hasSuffix:@".ad.daum.net"] ||
        [host isEqualToString:@"ad.daum.net"] ||
        [host isEqualToString:@"serv.ds.kakao.com"] ||
        [host isEqualToString:@"serv-jp.ds.kakao.com"] ||
        [host isEqualToString:@"serv-us.ds.kakao.com"] ||
        [host isEqualToString:@"serv.dev.ds.kakao.com"] ||
        [host isEqualToString:@"bc.ds.kakao.com"] ||
        [host isEqualToString:@"wat.ds.kakao.com"] ||
        [host isEqualToString:@"localconnect.ds.kakao.com"] ||
        [host isEqualToString:@"kyson.kakao.com"] ||
        [host hasPrefix:@"adfit"]) {
        return YES;
    }
    if ([host hasSuffix:@".ds.kakao.com"]) {
        NSString *path = url.path.lowercaseString;
        if ([path hasPrefix:@"/sdk/banner"] ||
            [path hasPrefix:@"/sdk/native"] ||
            [path hasPrefix:@"/sdk/app-nas"]) {
            return YES;
        }
    }
    return NO;
}

@interface KKAdBlockURLProtocol : NSURLProtocol
@end

@implementation KKAdBlockURLProtocol

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    if (![KKPreferences shared].adBlock) return NO;
    return KKIsAdRequestURL(request.URL);
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}

- (void)startLoading {
    KKLog(@"AdBlock blocked network request: %@", self.request.URL.absoluteString);
    NSError *err = [NSError errorWithDomain:NSURLErrorDomain
                                       code:NSURLErrorCancelled
                                   userInfo:nil];
    [self.client URLProtocol:self didFailWithError:err];
}

- (void)stopLoading {
}

@end

@interface KKURLSessionConfigHooks : NSObject
@end

@implementation KKURLSessionConfigHooks

+ (NSURLSessionConfiguration *)kk_defaultSessionConfiguration {
    NSURLSessionConfiguration *cfg = [self kk_defaultSessionConfiguration];
    if (cfg && ![cfg.protocolClasses containsObject:[KKAdBlockURLProtocol class]]) {
        NSMutableArray *protos = [NSMutableArray arrayWithObject:[KKAdBlockURLProtocol class]];
        if (cfg.protocolClasses.count > 0) {
            [protos addObjectsFromArray:cfg.protocolClasses];
        }
        cfg.protocolClasses = protos;
    }
    return cfg;
}

+ (NSURLSessionConfiguration *)kk_ephemeralSessionConfiguration {
    NSURLSessionConfiguration *cfg = [self kk_ephemeralSessionConfiguration];
    if (cfg && ![cfg.protocolClasses containsObject:[KKAdBlockURLProtocol class]]) {
        NSMutableArray *protos = [NSMutableArray arrayWithObject:[KKAdBlockURLProtocol class]];
        if (cfg.protocolClasses.count > 0) {
            [protos addObjectsFromArray:cfg.protocolClasses];
        }
        cfg.protocolClasses = protos;
    }
    return cfg;
}

@end

#pragma mark - Layer 2: Purge Cached Disk Ads

static void KKPurgeAdFitDiskCachesAsync(void) {
    if (![KKPreferences shared].adBlock) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray<NSNumber *> *dirs = @[ @(NSCachesDirectory), @(NSApplicationSupportDirectory) ];
        NSArray<NSString *> *markers = @[
            @"AdFit", @"adfit", @"BizBoard", @"bizboard",
            @"CommonAdCache", @"FocusAdCache", @"LaunchAdCache", @"AltAdDiskCache"
        ];
        for (NSNumber *dirNum in dirs) {
            NSString *base = NSSearchPathForDirectoriesInDomains(dirNum.unsignedIntegerValue, NSUserDomainMask, YES).firstObject;
            if (base.length == 0) continue;
            NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:base error:nil];
            for (NSString *entry in entries) {
                if ([entry isEqualToString:@"KKMediaBackup"]) continue;
                for (NSString *marker in markers) {
                    if ([entry containsString:marker]) {
                        NSString *fullPath = [base stringByAppendingPathComponent:entry];
                        [fm removeItemAtPath:fullPath error:nil];
                        KKLog(@"AdBlock purged cached ad store: %@", entry);
                        break;
                    }
                }
            }
        }
    });
}

#pragma mark - Layer 3 & 4: AdFitPM Loaders & UI View/Cell Collapsing

static BOOL KKIsAdViewClassName(NSString *className) {
    if (className.length == 0) return NO;
    // Exclude non-UI Manager/Provider/Factory classes
    if ([className hasSuffix:@"Manager"] ||
        [className hasSuffix:@"Provider"] ||
        [className hasSuffix:@"Factory"] ||
        [className hasSuffix:@"Navigator"] ||
        [className hasSuffix:@"ViewModel"] ||
        [className hasSuffix:@"Coordinator"]) {
        return NO;
    }
    for (NSUInteger i = 0; i < kKKAdViewClassSubstringCount; i++) {
        if ([className localizedCaseInsensitiveContainsString:kKKAdViewClassSubstrings[i]]) {
            return YES;
        }
    }
    return NO;
}

static BOOL KKIsAdViewInstance(UIView *view) {
    if (!view) return NO;
    return KKIsAdViewClassName(NSStringFromClass([view class]));
}

static void KKZeroConstraintsRecursively(UIView *root, int maxDepth) {
    if (![root isKindOfClass:[UIView class]] || maxDepth < 0) return;
    for (NSLayoutConstraint *c in root.constraints) {
        if ((c.firstAttribute == NSLayoutAttributeHeight || c.firstAttribute == NSLayoutAttributeWidth) &&
            c.secondItem == nil && c.constant > 0.0) {
            c.constant = 0.0;
        }
    }
    if (maxDepth > 0) {
        for (UIView *sub in root.subviews) {
            KKZeroConstraintsRecursively(sub, maxDepth - 1);
        }
    }
}

static void KKCollapseSingleView(UIView *view) {
    if (![view isKindOfClass:[UIView class]]) return;
    view.hidden = YES;
    view.alpha = 0.0;
    view.clipsToBounds = YES;
    view.userInteractionEnabled = NO;

    KKZeroConstraintsRecursively(view, 2);

    CGRect f = view.frame;
    if (f.size.height > 0.0) {
        f.size.height = 0.0;
        view.frame = f;
    }
    [view invalidateIntrinsicContentSize];
}

static void KKCollapseAdView(UIView *view) {
    if (![view isKindOfClass:[UIView class]]) return;
    KKCollapseSingleView(view);

    // If embedded inside a SwiftUI _UIHostingView / UIViewAdaptor or cell contentView,
    // collapse immediate hosting wrappers and enclosing ad cells so no blank card height remains.
    UIView *sup = view.superview;
    for (int depth = 0; depth < 3 && sup != nil; depth++) {
        NSString *supCls = NSStringFromClass([sup class]);
        if ([supCls containsString:@"HostingView"] ||
            [supCls containsString:@"Adaptor"] ||
            KKIsAdViewClassName(supCls)) {
            KKCollapseSingleView(sup);
        }
        sup = sup.superview;
    }
}

static void KKBlockVoidNoArgSelector(NSString *className, SEL sel) {
    Class cls = NSClassFromString(className);
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    IMP origIMP = method_getImplementation(m);
    const char *types = method_getTypeEncoding(m);
    IMP newIMP = imp_implementationWithBlock(^void(id slf) {
        if ([KKPreferences shared].adBlock) {
            if ([slf isKindOfClass:[UIView class]]) {
                KKCollapseAdView((UIView *)slf);
            }
            return;
        }
        ((void (*)(id, SEL))origIMP)(slf, sel);
    });
    class_replaceMethod(cls, sel, newIMP, types);
}

static void KKBlockVoidOneObjSelector(NSString *className, SEL sel) {
    Class cls = NSClassFromString(className);
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    IMP origIMP = method_getImplementation(m);
    const char *types = method_getTypeEncoding(m);
    IMP newIMP = imp_implementationWithBlock(^void(id slf, id arg1) {
        if ([KKPreferences shared].adBlock) {
            if ([arg1 isKindOfClass:[UIView class]]) {
                KKCollapseAdView((UIView *)arg1);
            }
            return;
        }
        ((void (*)(id, SEL, id))origIMP)(slf, sel, arg1);
    });
    class_replaceMethod(cls, sel, newIMP, types);
}

static void KKBlockVoidOneIntSelector(NSString *className, SEL sel) {
    Class cls = NSClassFromString(className);
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    IMP origIMP = method_getImplementation(m);
    const char *types = method_getTypeEncoding(m);
    IMP newIMP = imp_implementationWithBlock(^void(id slf, NSInteger pos) {
        if ([KKPreferences shared].adBlock) {
            return;
        }
        ((void (*)(id, SEL, NSInteger))origIMP)(slf, sel, pos);
    });
    class_replaceMethod(cls, sel, newIMP, types);
}

#pragma mark - Layer 5: UICollectionViewCompositionalLayout Zero-Gap Ad Section Collapsing

static NSCollectionLayoutSection *KKMakeCollapsedLayoutSection(void) {
    // Note: UIKit requires NSCollectionLayoutDimension > 0.0 (0.0 throws an assertion on iOS 15-18).
    // 0.01pt with zero insets/spacing/supplementaries renders as 0 pixels with zero gap!
    NSCollectionLayoutSize *minSize = [NSCollectionLayoutSize
        sizeWithWidthDimension:[NSCollectionLayoutDimension fractionalWidthDimension:1.0]
        heightDimension:[NSCollectionLayoutDimension absoluteDimension:0.01]];
    NSCollectionLayoutItem *item = [NSCollectionLayoutItem itemWithLayoutSize:minSize];
    NSCollectionLayoutGroup *group = [NSCollectionLayoutGroup horizontalGroupWithLayoutSize:minSize subitems:@[item]];
    NSCollectionLayoutSection *section = [NSCollectionLayoutSection sectionWithGroup:group];
    section.contentInsets = NSDirectionalEdgeInsetsZero;
    section.interGroupSpacing = 0.0;
    section.boundarySupplementaryItems = @[];
    section.decorationItems = @[];
    return section;
}

static BOOL KKIdentifierLooksLikeDedicatedAdSection(id identifier) {
    if (!identifier) return NO;
    NSString *desc = [identifier description];
    if (desc.length == 0) return NO;
    if ([desc localizedCaseInsensitiveContainsString:@"bizboard"] ||
        [desc localizedCaseInsensitiveContainsString:@"adsection"] ||
        [desc localizedCaseInsensitiveContainsString:@"bannerad"]) {
        return YES;
    }
    NSString *clsName = NSStringFromClass([identifier class]);
    if (clsName.length > 0 &&
        ([clsName localizedCaseInsensitiveContainsString:@"bizboard"] ||
         [clsName localizedCaseInsensitiveContainsString:@"adsection"])) {
        return YES;
    }
    return NO;
}

static BOOL KKShouldCollapseCompositionalSection(UICollectionViewCompositionalLayout *layout,
                                                 NSInteger sectionIndex,
                                                 NSCollectionLayoutSection *origSection) {
    if (!layout || ![KKPreferences shared].adBlock) return NO;

    // Never collapse an orthogonal horizontal carousel (such as Friends "업데이트 프로필 3",
    // which holds real friends alongside an individual UpdateProfileADSlotCell item).
    if (origSection && origSection.orthogonalScrollingBehavior != UICollectionLayoutSectionOrthogonalScrollingBehaviorNone) {
        return NO;
    }

    UICollectionView *cv = layout.collectionView;
    id dataSource = cv.dataSource;

    // 1. Check diffable data source section identifier (collapses immediately on first layout pass!)
    id secID = nil;
    if (dataSource && [dataSource respondsToSelector:@selector(sectionIdentifierForIndex:)]) {
        @try {
            secID = [dataSource sectionIdentifierForIndex:sectionIndex];
        } @catch (__unused NSException *e) {
            secID = nil;
        }
    }
    if (KKIdentifierLooksLikeDedicatedAdSection(secID)) {
        return YES;
    }

    // 2. Check if this single-item section's item identifier is a BizBoard / Ad item
    if (cv && sectionIndex >= 0 && sectionIndex < [cv numberOfSections]) {
        NSInteger itemCount = [cv numberOfItemsInSection:sectionIndex];
        if (itemCount == 1 && dataSource && [dataSource respondsToSelector:@selector(itemIdentifierForIndexPath:)]) {
            @try {
                id itemID = [dataSource itemIdentifierForIndexPath:[NSIndexPath indexPathForItem:0 inSection:sectionIndex]];
                if (KKIdentifierLooksLikeDedicatedAdSection(itemID)) {
                    return YES;
                }
            } @catch (__unused NSException *e) {}
        }
    }

    // 3. Check section identifiers / indices recorded when an ad cell was dequeued in this layout
    if (secID) {
        NSSet *collapsedIDs = objc_getAssociatedObject(layout, kKKCollapsedSectionIDsKey);
        if ([collapsedIDs containsObject:secID]) {
            return YES;
        }
    }
    NSMutableIndexSet *collapsedIndices = objc_getAssociatedObject(layout, kKKCollapsedSectionIdxKey);
    if (sectionIndex >= 0 && [collapsedIndices containsIndex:(NSUInteger)sectionIndex]) {
        // Verify the section still only holds <= 1 item so shifted multi-item sections are never collapsed
        if (!cv || (sectionIndex < [cv numberOfSections] && [cv numberOfItemsInSection:sectionIndex] <= 1)) {
            return YES;
        } else {
            [collapsedIndices removeIndex:(NSUInteger)sectionIndex];
        }
    }

    return NO;
}

static void KKRecordAdSectionOnCollectionView(UICollectionView *cv, NSIndexPath *indexPath) {
    if (!cv || !indexPath || ![KKPreferences shared].adBlock) return;
    UICollectionViewLayout *rawLayout = cv.collectionViewLayout;
    if (![rawLayout isKindOfClass:[UICollectionViewCompositionalLayout class]]) return;

    NSInteger sec = indexPath.section;
    if (sec < 0 || sec >= [cv numberOfSections]) return;

    // Only collapse dedicated banner sections (1 ad cell in the section), never multi-item friend lists
    if ([cv numberOfItemsInSection:sec] > 1) return;

    id dataSource = cv.dataSource;
    id secID = nil;
    if (dataSource && [dataSource respondsToSelector:@selector(sectionIdentifierForIndex:)]) {
        @try {
            secID = [dataSource sectionIdentifierForIndex:sec];
        } @catch (__unused NSException *e) {
            secID = nil;
        }
    }

    BOOL newlyAdded = NO;
    if (secID) {
        NSMutableSet *idSet = objc_getAssociatedObject(rawLayout, kKKCollapsedSectionIDsKey);
        if (!idSet) {
            idSet = [NSMutableSet set];
            objc_setAssociatedObject(rawLayout, kKKCollapsedSectionIDsKey, idSet, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (![idSet containsObject:secID]) {
            [idSet addObject:secID];
            newlyAdded = YES;
        }
    } else {
        NSMutableIndexSet *idxSet = objc_getAssociatedObject(rawLayout, kKKCollapsedSectionIdxKey);
        if (!idxSet) {
            idxSet = [NSMutableIndexSet indexSet];
            objc_setAssociatedObject(rawLayout, kKKCollapsedSectionIdxKey, idxSet, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (![idxSet containsIndex:(NSUInteger)sec]) {
            [idxSet addIndex:(NSUInteger)sec];
            newlyAdded = YES;
        }
    }

    if (newlyAdded) {
        NSNumber *pending = objc_getAssociatedObject(rawLayout, kKKPendingInvalidateKey);
        if (!pending.boolValue) {
            objc_setAssociatedObject(rawLayout, kKKPendingInvalidateKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            dispatch_async(dispatch_get_main_queue(), ^{
                objc_setAssociatedObject(rawLayout, kKKPendingInvalidateKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                [rawLayout invalidateLayout];
                [cv setNeedsLayout];
                KKLog(@"AdBlock collapsed dedicated CompositionalLayout ad section %ld in %@",
                      (long)sec, NSStringFromClass([cv.delegate class]));
            });
        }
    }
}

@interface KKCompositionalLayoutBox : NSObject
@property (nonatomic, weak) UICollectionViewCompositionalLayout *layout;
@end

@implementation KKCompositionalLayoutBox
@end

@interface KKAdBlockHooks : NSObject
@end

@implementation KKAdBlockHooks

// UICollectionViewCompositionalLayout -initWithSectionProvider:
- (id)kk_initWithSectionProvider:(UICollectionViewCompositionalLayoutSectionProvider)sectionProvider {
    if (!sectionProvider || tKKWrappingCompositionalLayout) {
        return [self kk_initWithSectionProvider:sectionProvider];
    }
    KKCompositionalLayoutBox *box = [[KKCompositionalLayoutBox alloc] init];
    UICollectionViewCompositionalLayoutSectionProvider wrapped = ^NSCollectionLayoutSection *(NSInteger sectionIndex, id<NSCollectionLayoutEnvironment> env) {
        NSCollectionLayoutSection *origSection = sectionProvider(sectionIndex, env);
        if (origSection && KKShouldCollapseCompositionalSection(box.layout, sectionIndex, origSection)) {
            return KKMakeCollapsedLayoutSection();
        }
        return origSection;
    };
    tKKWrappingCompositionalLayout = YES;
    id initialized = [self kk_initWithSectionProvider:wrapped];
    tKKWrappingCompositionalLayout = NO;
    if ([initialized isKindOfClass:[UICollectionViewCompositionalLayout class]]) {
        box.layout = (UICollectionViewCompositionalLayout *)initialized;
    }
    return initialized;
}

// UICollectionViewCompositionalLayout -initWithSectionProvider:configuration:
- (id)kk_initWithSectionProvider:(UICollectionViewCompositionalLayoutSectionProvider)sectionProvider
                   configuration:(UICollectionViewCompositionalLayoutConfiguration *)configuration {
    if (!sectionProvider || tKKWrappingCompositionalLayout) {
        return [self kk_initWithSectionProvider:sectionProvider configuration:configuration];
    }
    KKCompositionalLayoutBox *box = [[KKCompositionalLayoutBox alloc] init];
    UICollectionViewCompositionalLayoutSectionProvider wrapped = ^NSCollectionLayoutSection *(NSInteger sectionIndex, id<NSCollectionLayoutEnvironment> env) {
        NSCollectionLayoutSection *origSection = sectionProvider(sectionIndex, env);
        if (origSection && KKShouldCollapseCompositionalSection(box.layout, sectionIndex, origSection)) {
            return KKMakeCollapsedLayoutSection();
        }
        return origSection;
    };
    tKKWrappingCompositionalLayout = YES;
    id initialized = [self kk_initWithSectionProvider:wrapped configuration:configuration];
    tKKWrappingCompositionalLayout = NO;
    if ([initialized isKindOfClass:[UICollectionViewCompositionalLayout class]]) {
        box.layout = (UICollectionViewCompositionalLayout *)initialized;
    }
    return initialized;
}

// UICollectionView -dequeueReusableCellWithReuseIdentifier:forIndexPath:
- (UICollectionViewCell *)kk_dequeueReusableCellWithReuseIdentifier:(NSString *)identifier forIndexPath:(NSIndexPath *)indexPath {
    UICollectionViewCell *cell = [self kk_dequeueReusableCellWithReuseIdentifier:identifier forIndexPath:indexPath];
    if (cell && [KKPreferences shared].adBlock &&
        (KKIsAdViewInstance(cell) || KKIsAdViewClassName(identifier))) {
        KKCollapseAdView(cell);
        KKRecordAdSectionOnCollectionView((UICollectionView *)self, indexPath);
    }
    return cell;
}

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

// UIView -setHidden: (prevent KakaoTalk from unhiding ad views)
- (void)kk_setHidden:(BOOL)hidden {
    if (!hidden && [KKPreferences shared].adBlock && [self isKindOfClass:[UIView class]] && KKIsAdViewInstance((UIView *)self)) {
        [self kk_setHidden:YES];
        return;
    }
    [self kk_setHidden:hidden];
}

// UICollectionViewCell -applyLayoutAttributes:
- (void)kk_applyLayoutAttributes:(UICollectionViewLayoutAttributes *)layoutAttributes {
    if ([KKPreferences shared].adBlock && [self isKindOfClass:[UIView class]] && KKIsAdViewInstance((UIView *)self)) {
        layoutAttributes.hidden = YES;
        layoutAttributes.alpha = 0.0;
        CGRect frame = layoutAttributes.frame;
        frame.size = CGSizeZero;
        layoutAttributes.frame = frame;
        layoutAttributes.size = CGSizeZero;
    }
    [self kk_applyLayoutAttributes:layoutAttributes];
}

// UICollectionViewCell -preferredLayoutAttributesFittingAttributes:
- (UICollectionViewLayoutAttributes *)kk_preferredLayoutAttributesFittingAttributes:(UICollectionViewLayoutAttributes *)layoutAttributes {
    UICollectionViewLayoutAttributes *attrs = [self kk_preferredLayoutAttributesFittingAttributes:layoutAttributes];
    if ([KKPreferences shared].adBlock && [self isKindOfClass:[UIView class]] && KKIsAdViewInstance((UIView *)self)) {
        attrs.hidden = YES;
        attrs.alpha = 0.0;
        CGRect frame = attrs.frame;
        frame.size = CGSizeZero;
        attrs.frame = frame;
        attrs.size = CGSizeZero;
    }
    return attrs;
}

// AdFitPM `_TtC7AdFitPM16BizBoardNativeAd`
- (BOOL)kk_isHiddenAd {
    if ([KKPreferences shared].adBlock) {
        return YES;
    }
    return [self kk_isHiddenAd];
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

// AdFitPM `_TtC7AdFitPM16BizBoardProvider`
- (BOOL)kk_loadWithUserObject:(id)u contentObject:(id)c duplicateKey:(id)k {
    if ([KKPreferences shared].adBlock) {
        return NO;
    }
    return [self kk_loadWithUserObject:u contentObject:c duplicateKey:k];
}

// AdFitPM `_TtC7AdFitPM19AdFitNativeAdLoader`
- (void)kk_loadAdWithKeyword:(id)kw regionId:(id)reg duplicateKey:(id)dk {
    if ([KKPreferences shared].adBlock) {
        return;
    }
    [self kk_loadAdWithKeyword:kw regionId:reg duplicateKey:dk];
}

// AdFitPM `_TtC7AdFitPM22AdFitQuickViewAdLoader`
- (void)kk_loadAdWithKeyword:(id)kw regionId:(id)reg {
    if ([KKPreferences shared].adBlock) {
        return;
    }
    [self kk_loadAdWithKeyword:kw regionId:reg];
}

// MainTabBarController `-didReciveBottomBannerSettingResponse`
- (void)kk_didReciveBottomBannerSettingResponse {
    if ([KKPreferences shared].adBlock) {
        return;
    }
    [self kk_didReciveBottomBannerSettingResponse];
}

@end

void KKInitAdBlockHooks(void) {
    static BOOL installedOnce = NO;
    Class imp = [KKAdBlockHooks class];

    if (!installedOnce) {
        installedOnce = YES;

        // 1. Network-level AdFit / BizBoard / BrandChip blocker
        [NSURLProtocol registerClass:[KKAdBlockURLProtocol class]];
        [KKRuntimeHelper swizzleClassMethodOnClass:[NSURLSessionConfiguration class]
                                  originalSelector:@selector(defaultSessionConfiguration)
                                  swizzledSelector:@selector(kk_defaultSessionConfiguration)
                                  swizzledImpClass:[KKURLSessionConfigHooks class]];
        [KKRuntimeHelper swizzleClassMethodOnClass:[NSURLSessionConfiguration class]
                                  originalSelector:@selector(ephemeralSessionConfiguration)
                                  swizzledSelector:@selector(kk_ephemeralSessionConfiguration)
                                  swizzledImpClass:[KKURLSessionConfigHooks class]];

        // 2. Purge any previously cached BizBoard / AdFit ads on disk
        KKPurgeAdFitDiskCachesAsync();
        [[NSNotificationCenter defaultCenter] addObserverForName:KKPreferencesDidChangeNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *note) {
            KKPurgeAdFitDiskCachesAsync();
        }];

        // 3. Block AdFitPM `-loadAd` / `-bind:` / `-adViewDidReceiveAd:` across all AdFitPM & Bizboard managers
        NSArray<NSString *> *loadAdClasses = @[
            @"_TtC7AdFitPM14BizBoardAdView",
            @"_TtC7AdFitPM23AdFitGlobalBannerAdView",
            @"_TtC7AdFitPM17AdFitBannerAdView",
            @"_TtC7AdFitPM17AdFitFlexibleView",
            @"_TtC7AdFitPM17BrandChipAdLoader",
            @"_TtC7AdFitPM18AdFitFocusAdLoader",
            @"_TtC7AdFitPM11NasAdLoader",
            @"_TtC7AdFitPM14ThreadAdLoader"
        ];
        for (NSString *clsName in loadAdClasses) {
            KKBlockVoidNoArgSelector(clsName, @selector(loadAd));
        }

        NSArray<NSString *> *bindClasses = @[
            @"_TtC7AdFitPM16BizBoardNativeAd",
            @"_TtC7AdFitPM13AdFitNativeAd",
            @"_TtC7AdFitPM18FriendFeedNativeAd",
            @"_TtC7AdFitPM16AdFitQuickViewAd",
            @"_TtC7AdFitPM12AdFitFocusAd"
        ];
        for (NSString *clsName in bindClasses) {
            KKBlockVoidOneObjSelector(clsName, @selector(bind:));
        }
        KKBlockVoidOneObjSelector(@"_TtC7AdFitPM12AdFitFocusAd", @selector(bindWebView:));
        KKBlockVoidOneObjSelector(@"_TtC7AdFitPM16BizBoardProvider", @selector(firstLoadWithDuplicateKey:));
        KKBlockVoidOneObjSelector(@"_TtC7AdFitPM19AdFitNativeAdLoader", @selector(parseWithData:));
        KKBlockVoidOneObjSelector(@"_TtC23FriendsFeedPresentation32FriendsListGlobalBizboardManager", @selector(adViewDidReceiveAd:));
        KKBlockVoidOneObjSelector(@"_TtC9KakaoTalk21GlobalBizboardManager", @selector(adViewDidReceiveAd:));

        KKBlockVoidOneIntSelector(@"_TtC7AdFitPM18FriendFeedAdLoader", @selector(loadAdWithPosition:));
        KKBlockVoidOneIntSelector(@"_TtC7AdFitPM23ShortFormNativeAdLoader", @selector(loadAdWithPosition:));
    }

    // 4. CompositionalLayout & UICollectionView section-collapsing swizzles (idempotent)
    [KKRuntimeHelper swizzleInstanceMethodOnClass:[UICollectionViewCompositionalLayout class]
                                 originalSelector:@selector(initWithSectionProvider:)
                                 swizzledSelector:@selector(kk_initWithSectionProvider:)
                                 swizzledImpClass:imp];

    [KKRuntimeHelper swizzleInstanceMethodOnClass:[UICollectionViewCompositionalLayout class]
                                 originalSelector:@selector(initWithSectionProvider:configuration:)
                                 swizzledSelector:@selector(kk_initWithSectionProvider:configuration:)
                                 swizzledImpClass:imp];

    [KKRuntimeHelper swizzleInstanceMethodOnClass:[UICollectionView class]
                                 originalSelector:@selector(dequeueReusableCellWithReuseIdentifier:forIndexPath:)
                                 swizzledSelector:@selector(kk_dequeueReusableCellWithReuseIdentifier:forIndexPath:)
                                 swizzledImpClass:imp];

    // 5. UIKit & UICollectionViewCell & AdFitPM ObjC swizzles (idempotent)
    [KKRuntimeHelper swizzleInstanceMethodOnClass:[UIView class]
                                 originalSelector:@selector(didMoveToSuperview)
                                 swizzledSelector:@selector(kk_didMoveToSuperview)
                                 swizzledImpClass:imp];

    [KKRuntimeHelper swizzleInstanceMethodOnClass:[UIView class]
                                 originalSelector:@selector(setHidden:)
                                 swizzledSelector:@selector(kk_setHidden:)
                                 swizzledImpClass:imp];

    [KKRuntimeHelper swizzleInstanceMethodOnClass:[UICollectionViewCell class]
                                 originalSelector:@selector(applyLayoutAttributes:)
                                 swizzledSelector:@selector(kk_applyLayoutAttributes:)
                                 swizzledImpClass:imp];

    [KKRuntimeHelper swizzleInstanceMethodOnClass:[UICollectionViewCell class]
                                 originalSelector:@selector(preferredLayoutAttributesFittingAttributes:)
                                 swizzledSelector:@selector(kk_preferredLayoutAttributesFittingAttributes:)
                                 swizzledImpClass:imp];

    Class bizBoardAdCls = NSClassFromString(kKKBizBoardNativeAdClassName);
    if (bizBoardAdCls) {
        [KKRuntimeHelper swizzleInstanceMethodOnClass:bizBoardAdCls
                                     originalSelector:@selector(isHiddenAd)
                                     swizzledSelector:@selector(kk_isHiddenAd)
                                     swizzledImpClass:imp];
        [KKRuntimeHelper swizzleInstanceMethodOnClass:bizBoardAdCls
                                     originalSelector:@selector(bindEx:withAnimation:)
                                     swizzledSelector:@selector(kk_bindEx:withAnimation:)
                                     swizzledImpClass:imp];
    }

    Class bizBoardProviderCls = NSClassFromString(kKKBizBoardProviderClassName);
    if (bizBoardProviderCls) {
        [KKRuntimeHelper swizzleInstanceMethodOnClass:bizBoardProviderCls
                                     originalSelector:@selector(loadWithUserObject:contentObject:duplicateKey:)
                                     swizzledSelector:@selector(kk_loadWithUserObject:contentObject:duplicateKey:)
                                     swizzledImpClass:imp];
    }

    Class nativeLoaderCls = NSClassFromString(@"_TtC7AdFitPM19AdFitNativeAdLoader");
    if (nativeLoaderCls) {
        [KKRuntimeHelper swizzleInstanceMethodOnClass:nativeLoaderCls
                                     originalSelector:@selector(loadAdWithKeyword:regionId:duplicateKey:)
                                     swizzledSelector:@selector(kk_loadAdWithKeyword:regionId:duplicateKey:)
                                     swizzledImpClass:imp];
    }

    Class quickLoaderCls = NSClassFromString(@"_TtC7AdFitPM22AdFitQuickViewAdLoader");
    if (quickLoaderCls) {
        [KKRuntimeHelper swizzleInstanceMethodOnClass:quickLoaderCls
                                     originalSelector:@selector(loadAdWithKeyword:regionId:)
                                     swizzledSelector:@selector(kk_loadAdWithKeyword:regionId:)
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
