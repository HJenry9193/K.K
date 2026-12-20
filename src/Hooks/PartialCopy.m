#import <UIKit/UIKit.h>
#import "KKHooks.h"
#import "KKPreferences.h"
#import "KKRuntimeHelper.h"
#import "KKHookConfig.h"

// ============================================================================
// PartialCopy — Verified against KakaoTalk v26.11.1
// Hooks `-copyToGeneralPasteboard` on `_TtC11TalkAppBase11ChatMessage` and its
// text-bearing subclasses. When the user taps "복사" on any chat bubble, full text
// is copied to UIPasteboard as normal AND a native drag-selectable sheet opens
// so the user can select and copy only a specific portion if desired.
// ============================================================================

@interface NSObject (KKKakaoMessageTextSelectors)
- (NSString *)messageTextForTransmission;
@end

@interface KKPartialCopyViewController : UIViewController
@property (nonatomic, copy) NSString *sourceText;
@property (nonatomic, strong) UITextView *textView;
@end

@implementation KKPartialCopyViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"부분 복사 (K.K)";
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"닫기"
                                                                             style:UIBarButtonItemStylePlain
                                                                            target:self
                                                                            action:@selector(dismissSelf)];

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"선택 복사"
                                                                              style:UIBarButtonItemStyleDone
                                                                             target:self
                                                                             action:@selector(copySelection)];

    UILabel *guideLabel = [[UILabel alloc] init];
    guideLabel.text = @"전체 텍스트가 이미 복사되었습니다. 일부분만 복사하려면 아래에서 드래그 후 '선택 복사'를 누르세요.";
    guideLabel.font = [UIFont systemFontOfSize:12.5];
    guideLabel.textColor = [UIColor secondaryLabelColor];
    guideLabel.numberOfLines = 0;
    guideLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:guideLabel];

    self.textView = [[UITextView alloc] init];
    self.textView.text = self.sourceText ?: @"";
    self.textView.font = [UIFont systemFontOfSize:16.5];
    self.textView.textColor = [UIColor labelColor];
    self.textView.backgroundColor = [UIColor secondarySystemBackgroundColor];
    self.textView.layer.cornerRadius = 10.0;
    self.textView.textContainerInset = UIEdgeInsetsMake(12, 10, 12, 10);
    self.textView.editable = NO;
    self.textView.selectable = YES;
    self.textView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.textView];

    [NSLayoutConstraint activateConstraints:@[
        [guideLabel.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:10.0],
        [guideLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16.0],
        [guideLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16.0],

        [self.textView.topAnchor constraintEqualToAnchor:guideLabel.bottomAnchor constant:10.0],
        [self.textView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16.0],
        [self.textView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16.0],
        [self.textView.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-16.0]
    ]];
}

- (void)copySelection {
    NSRange selRange = self.textView.selectedRange;
    NSString *toCopy = self.sourceText;
    if (selRange.location != NSNotFound && selRange.length > 0 && NSMaxRange(selRange) <= self.textView.text.length) {
        toCopy = [self.textView.text substringWithRange:selRange];
    }
    if (toCopy.length > 0) {
        [UIPasteboard generalPasteboard].string = toCopy;
    }
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)dismissSelf {
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

static BOOL gKKPresentingPartialCopy = NO;
static CFAbsoluteTime gKKLastCopySheetTime = 0.0;

static void KKPresentPartialCopyIfEligible(id messageObj) {
    if (![KKPreferences shared].partialCopy || gKKPresentingPartialCopy) {
        return;
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - gKKLastCopySheetTime < 0.4) {
        return;
    }

    NSString *copiedText = [UIPasteboard generalPasteboard].string;
    if (copiedText.length == 0 && [messageObj respondsToSelector:@selector(messageTextForTransmission)]) {
        copiedText = [messageObj messageTextForTransmission];
    }
    if (copiedText.length <= 1) {
        return;
    }

    gKKLastCopySheetTime = now;
    gKKPresentingPartialCopy = YES;
    // Slight delay lets KakaoTalk's long-press context menu finish dismissing cleanly before presenting our sheet
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.22 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIViewController *presenter = [KKRuntimeHelper topMostViewController];
        if (!presenter || [presenter isKindOfClass:[KKPartialCopyViewController class]]) {
            gKKPresentingPartialCopy = NO;
            return;
        }
        KKPartialCopyViewController *vc = [[KKPartialCopyViewController alloc] init];
        vc.sourceText = copiedText;
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
        nav.modalPresentationStyle = UIModalPresentationPageSheet;
        if (@available(iOS 15.0, *)) {
            UISheetPresentationController *sheet = nav.sheetPresentationController;
            if (sheet) {
                sheet.detents = @[
                    [UISheetPresentationControllerDetent mediumDetent],
                    [UISheetPresentationControllerDetent largeDetent]
                ];
                sheet.prefersGrabberVisible = YES;
            }
        }
        [presenter presentViewController:nav animated:YES completion:^{
            gKKPresentingPartialCopy = NO;
        }];
        // Safety reset in case UIKit drops presentation without invoking completion
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.75 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            gKKPresentingPartialCopy = NO;
        });
    });
}

@interface KKPartialCopyHooks : NSObject
@end

@implementation KKPartialCopyHooks

- (void)kk_base_copyToGeneralPasteboard {
    [self kk_base_copyToGeneralPasteboard];
    KKPresentPartialCopyIfEligible(self);
}

- (void)kk_text_copyToGeneralPasteboard {
    [self kk_text_copyToGeneralPasteboard];
    KKPresentPartialCopyIfEligible(self);
}

- (void)kk_reply_copyToGeneralPasteboard {
    [self kk_reply_copyToGeneralPasteboard];
    KKPresentPartialCopyIfEligible(self);
}

- (void)kk_link_copyToGeneralPasteboard {
    [self kk_link_copyToGeneralPasteboard];
    KKPresentPartialCopyIfEligible(self);
}

- (void)kk_alim_copyToGeneralPasteboard {
    [self kk_alim_copyToGeneralPasteboard];
    KKPresentPartialCopyIfEligible(self);
}

- (void)kk_lev_copyToGeneralPasteboard {
    [self kk_lev_copyToGeneralPasteboard];
    KKPresentPartialCopyIfEligible(self);
}

- (void)kk_pluslev_copyToGeneralPasteboard {
    [self kk_pluslev_copyToGeneralPasteboard];
    KKPresentPartialCopyIfEligible(self);
}

- (void)kk_univ_copyToGeneralPasteboard {
    [self kk_univ_copyToGeneralPasteboard];
    KKPresentPartialCopyIfEligible(self);
}

@end

void KKInitPartialCopyHooks(void) {
    Class imp = [KKPartialCopyHooks class];
    struct {
        NSString *clsName;
        SEL swizSel;
    } targets[] = {
        { kKKChatMessageBaseClassName,  @selector(kk_base_copyToGeneralPasteboard) },
        { kKKTextMessageClassName,      @selector(kk_text_copyToGeneralPasteboard) },
        { kKKReplyMessageClassName,     @selector(kk_reply_copyToGeneralPasteboard) },
        { kKKLinkMessageClassName,      @selector(kk_link_copyToGeneralPasteboard) },
        { kKKAlimtalkMessageClassName,  @selector(kk_alim_copyToGeneralPasteboard) },
        { kKKLeverageMessageClassName,  @selector(kk_lev_copyToGeneralPasteboard) },
        { kKKPlusLeverageMsgClassName,  @selector(kk_pluslev_copyToGeneralPasteboard) },
        { kKKUniversalMessageClassName, @selector(kk_univ_copyToGeneralPasteboard) }
    };

    for (size_t i = 0; i < sizeof(targets) / sizeof(targets[0]); i++) {
        Class cls = NSClassFromString(targets[i].clsName);
        if (cls) {
            [KKRuntimeHelper swizzleInstanceMethodOnClass:cls
                                         originalSelector:@selector(copyToGeneralPasteboard)
                                         swizzledSelector:targets[i].swizSel
                                         swizzledImpClass:imp];
        }
    }
}
