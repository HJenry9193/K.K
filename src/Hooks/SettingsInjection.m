#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "KKHooks.h"
#import "KKSettingsViewController.h"
#import "KKRuntimeHelper.h"
#import "KKHookConfig.h"

static const void *kKKOrigSectionCountKey = &kKKOrigSectionCountKey;

/// Returns the owning MainSettingsViewController ONLY if `tableView` belongs to KakaoTalk's main Settings screen.
static UIViewController *KKGetMainSettingsVC(UITableView *tableView) {
    if (!tableView) return nil;
    Class mainSettingsCls = NSClassFromString(kKKMainSettingsVCClassName);
    if (!mainSettingsCls) return nil;

    UIResponder *resp = tableView.nextResponder;
    while (resp) {
        if ([resp isKindOfClass:mainSettingsCls]) {
            return (UIViewController *)resp;
        }
        resp = resp.nextResponder;
    }
    return nil;
}

static BOOL KKIsAppendedKKSection(UITableView *tableView, NSInteger section) {
    if (!KKGetMainSettingsVC(tableView)) return NO;
    NSNumber *cached = objc_getAssociatedObject(tableView, kKKOrigSectionCountKey);
    if (!cached) return NO;
    return (section == cached.integerValue);
}

@interface KKSettingsInjectionHooks : NSObject
@end

@implementation KKSettingsInjectionHooks

- (NSInteger)kk_numberOfSectionsInTableView:(UITableView *)tableView {
    NSInteger orig = [self kk_numberOfSectionsInTableView:tableView];
    if (KKGetMainSettingsVC(tableView)) {
        objc_setAssociatedObject(tableView, kKKOrigSectionCountKey, @(orig), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return orig + 1;
    }
    return orig;
}

- (NSInteger)kk_tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (KKIsAppendedKKSection(tableView, section)) {
        return 1;
    }
    return [self kk_tableView:tableView numberOfRowsInSection:section];
}

- (CGFloat)kk_tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (KKIsAppendedKKSection(tableView, indexPath.section)) {
        return 54.0;
    }
    return [self kk_tableView:tableView heightForRowAtIndexPath:indexPath];
}

- (CGFloat)kk_tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    if (KKIsAppendedKKSection(tableView, section)) {
        return 38.0;
    }
    return [self kk_tableView:tableView heightForHeaderInSection:section];
}

- (CGFloat)kk_tableView:(UITableView *)tableView heightForFooterInSection:(NSInteger)section {
    if (KKIsAppendedKKSection(tableView, section)) {
        return 24.0;
    }
    return [self kk_tableView:tableView heightForFooterInSection:section];
}

- (UIView *)kk_tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    if (KKIsAppendedKKSection(tableView, section)) {
        UIView *headerView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, tableView.bounds.size.width, 38.0)];
        headerView.backgroundColor = [UIColor clearColor];

        UIView *separator = [[UIView alloc] init];
        separator.backgroundColor = [[UIColor separatorColor] colorWithAlphaComponent:0.35];
        separator.translatesAutoresizingMaskIntoConstraints = NO;
        [headerView addSubview:separator];

        UILabel *label = [[UILabel alloc] init];
        label.text = KK_TWEAK_NAME;
        label.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
        label.textColor = [UIColor secondaryLabelColor];
        label.translatesAutoresizingMaskIntoConstraints = NO;
        [headerView addSubview:label];

        [NSLayoutConstraint activateConstraints:@[
            [separator.topAnchor constraintEqualToAnchor:headerView.topAnchor constant:2.0],
            [separator.leadingAnchor constraintEqualToAnchor:headerView.leadingAnchor constant:18.0],
            [separator.trailingAnchor constraintEqualToAnchor:headerView.trailingAnchor constant:-18.0],
            [separator.heightAnchor constraintEqualToConstant:0.5],

            [label.leadingAnchor constraintEqualToAnchor:headerView.leadingAnchor constant:20.0],
            [label.bottomAnchor constraintEqualToAnchor:headerView.bottomAnchor constant:-6.0]
        ]];
        return headerView;
    }
    return [self kk_tableView:tableView viewForHeaderInSection:section];
}

- (UIView *)kk_tableView:(UITableView *)tableView viewForFooterInSection:(NSInteger)section {
    if (KKIsAppendedKKSection(tableView, section)) {
        return [[UIView alloc] init];
    }
    return [self kk_tableView:tableView viewForFooterInSection:section];
}

- (void)kk_tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (KKIsAppendedKKSection(tableView, indexPath.section)) {
        return;
    }
    [self kk_tableView:tableView willDisplayCell:cell forRowAtIndexPath:indexPath];
}

- (UITableViewCell *)kk_tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (KKIsAppendedKKSection(tableView, indexPath.section)) {
        static NSString *const kCellID = @"KKMainSettingsEntryCell";
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kCellID];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:kCellID];
        }
        cell.backgroundColor = tableView.backgroundColor ?: [UIColor systemBackgroundColor];
        cell.textLabel.text = [NSString stringWithFormat:@"%@ 설정", KK_TWEAK_NAME];
        cell.textLabel.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightRegular];
        cell.textLabel.textColor = [UIColor labelColor];
        cell.detailTextLabel.text = [NSString stringWithFormat:@"v%@", KK_TWEAK_VERSION];
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
        cell.imageView.image = [UIImage systemImageNamed:@"sparkles"];
        cell.imageView.tintColor = [UIColor labelColor];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    return [self kk_tableView:tableView cellForRowAtIndexPath:indexPath];
}

- (void)kk_tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (KKIsAppendedKKSection(tableView, indexPath.section)) {
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        UIViewController *mainVC = KKGetMainSettingsVC(tableView) ?: [KKRuntimeHelper owningViewControllerForView:tableView];
        if (mainVC) {
            KKSettingsViewController *kkVC = [[KKSettingsViewController alloc] init];
            if (mainVC.navigationController) {
                [mainVC.navigationController pushViewController:kkVC animated:YES];
            } else {
                UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:kkVC];
                [mainVC presentViewController:nav animated:YES completion:nil];
            }
        }
        return;
    }
    [self kk_tableView:tableView didSelectRowAtIndexPath:indexPath];
}

- (BOOL)kk_tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    if (KKIsAppendedKKSection(tableView, indexPath.section)) return NO;
    return [self kk_tableView:tableView canEditRowAtIndexPath:indexPath];
}

- (BOOL)kk_tableView:(UITableView *)tableView shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)indexPath {
    if (KKIsAppendedKKSection(tableView, indexPath.section)) return NO;
    return [self kk_tableView:tableView shouldIndentWhileEditingRowAtIndexPath:indexPath];
}

- (UITableViewCellEditingStyle)kk_tableView:(UITableView *)tableView editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (KKIsAppendedKKSection(tableView, indexPath.section)) return UITableViewCellEditingStyleNone;
    return [self kk_tableView:tableView editingStyleForRowAtIndexPath:indexPath];
}

- (BOOL)kk_tableView:(UITableView *)tableView canMoveRowAtIndexPath:(NSIndexPath *)indexPath {
    if (KKIsAppendedKKSection(tableView, indexPath.section)) return NO;
    return [self kk_tableView:tableView canMoveRowAtIndexPath:indexPath];
}

- (NSIndexPath *)kk_tableView:(UITableView *)tableView
    targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)sourceIndexPath
                         toProposedIndexPath:(NSIndexPath *)proposedDestinationIndexPath {
    if (KKIsAppendedKKSection(tableView, proposedDestinationIndexPath.section)) {
        return sourceIndexPath;
    }
    return [self kk_tableView:tableView
        targetIndexPathForMoveFromRowAtIndexPath:sourceIndexPath
                             toProposedIndexPath:proposedDestinationIndexPath];
}

- (UIContextMenuConfiguration *)kk_tableView:(UITableView *)tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
                                        point:(CGPoint)point {
    if (KKIsAppendedKKSection(tableView, indexPath.section)) return nil;
    return [self kk_tableView:tableView contextMenuConfigurationForRowAtIndexPath:indexPath point:point];
}

- (UISwipeActionsConfiguration *)kk_tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (KKIsAppendedKKSection(tableView, indexPath.section)) return nil;
    return [self kk_tableView:tableView trailingSwipeActionsConfigurationForRowAtIndexPath:indexPath];
}

@end

void KKInitSettingsInjectionHooks(void) {
    Class actionsClass = NSClassFromString(kKKSettingsActionsClassName);
    if (!actionsClass) {
        KKLog(@"SettingsInjection: %@ not found!", kKKSettingsActionsClassName);
        return;
    }

    Class imp = [KKSettingsInjectionHooks class];
    [KKRuntimeHelper swizzleInstanceMethodOnClass:actionsClass originalSelector:@selector(numberOfSectionsInTableView:) swizzledSelector:@selector(kk_numberOfSectionsInTableView:) swizzledImpClass:imp];
    [KKRuntimeHelper swizzleInstanceMethodOnClass:actionsClass originalSelector:@selector(tableView:numberOfRowsInSection:) swizzledSelector:@selector(kk_tableView:numberOfRowsInSection:) swizzledImpClass:imp];
    [KKRuntimeHelper swizzleInstanceMethodOnClass:actionsClass originalSelector:@selector(tableView:heightForRowAtIndexPath:) swizzledSelector:@selector(kk_tableView:heightForRowAtIndexPath:) swizzledImpClass:imp];
    [KKRuntimeHelper swizzleInstanceMethodOnClass:actionsClass originalSelector:@selector(tableView:heightForHeaderInSection:) swizzledSelector:@selector(kk_tableView:heightForHeaderInSection:) swizzledImpClass:imp];
    [KKRuntimeHelper swizzleInstanceMethodOnClass:actionsClass originalSelector:@selector(tableView:heightForFooterInSection:) swizzledSelector:@selector(kk_tableView:heightForFooterInSection:) swizzledImpClass:imp];
    [KKRuntimeHelper swizzleInstanceMethodOnClass:actionsClass originalSelector:@selector(tableView:viewForHeaderInSection:) swizzledSelector:@selector(kk_tableView:viewForHeaderInSection:) swizzledImpClass:imp];
    [KKRuntimeHelper swizzleInstanceMethodOnClass:actionsClass originalSelector:@selector(tableView:viewForFooterInSection:) swizzledSelector:@selector(kk_tableView:viewForFooterInSection:) swizzledImpClass:imp];
    [KKRuntimeHelper swizzleInstanceMethodOnClass:actionsClass originalSelector:@selector(tableView:willDisplayCell:forRowAtIndexPath:) swizzledSelector:@selector(kk_tableView:willDisplayCell:forRowAtIndexPath:) swizzledImpClass:imp];
    [KKRuntimeHelper swizzleInstanceMethodOnClass:actionsClass originalSelector:@selector(tableView:cellForRowAtIndexPath:) swizzledSelector:@selector(kk_tableView:cellForRowAtIndexPath:) swizzledImpClass:imp];
    [KKRuntimeHelper swizzleInstanceMethodOnClass:actionsClass originalSelector:@selector(tableView:didSelectRowAtIndexPath:) swizzledSelector:@selector(kk_tableView:didSelectRowAtIndexPath:) swizzledImpClass:imp];
    [KKRuntimeHelper swizzleInstanceMethodOnClass:actionsClass originalSelector:@selector(tableView:canEditRowAtIndexPath:) swizzledSelector:@selector(kk_tableView:canEditRowAtIndexPath:) swizzledImpClass:imp];
    [KKRuntimeHelper swizzleInstanceMethodOnClass:actionsClass originalSelector:@selector(tableView:shouldIndentWhileEditingRowAtIndexPath:) swizzledSelector:@selector(kk_tableView:shouldIndentWhileEditingRowAtIndexPath:) swizzledImpClass:imp];
    [KKRuntimeHelper swizzleInstanceMethodOnClass:actionsClass originalSelector:@selector(tableView:editingStyleForRowAtIndexPath:) swizzledSelector:@selector(kk_tableView:editingStyleForRowAtIndexPath:) swizzledImpClass:imp];
    [KKRuntimeHelper swizzleInstanceMethodOnClass:actionsClass originalSelector:@selector(tableView:canMoveRowAtIndexPath:) swizzledSelector:@selector(kk_tableView:canMoveRowAtIndexPath:) swizzledImpClass:imp];
    [KKRuntimeHelper swizzleInstanceMethodOnClass:actionsClass originalSelector:@selector(tableView:targetIndexPathForMoveFromRowAtIndexPath:toProposedIndexPath:) swizzledSelector:@selector(kk_tableView:targetIndexPathForMoveFromRowAtIndexPath:toProposedIndexPath:) swizzledImpClass:imp];
    [KKRuntimeHelper swizzleInstanceMethodOnClass:actionsClass originalSelector:@selector(tableView:contextMenuConfigurationForRowAtIndexPath:point:) swizzledSelector:@selector(kk_tableView:contextMenuConfigurationForRowAtIndexPath:point:) swizzledImpClass:imp];
    [KKRuntimeHelper swizzleInstanceMethodOnClass:actionsClass originalSelector:@selector(tableView:trailingSwipeActionsConfigurationForRowAtIndexPath:) swizzledSelector:@selector(kk_tableView:trailingSwipeActionsConfigurationForRowAtIndexPath:) swizzledImpClass:imp];
}
