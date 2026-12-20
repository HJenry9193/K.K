#import <Foundation/Foundation.h>

// ============================================================================
// K.K Hook Target Configuration — Verified against KakaoTalk iOS v26.11.1
// ============================================================================

#define KK_TWEAK_NAME @"K.K"
#define KK_TWEAK_VERSION @"0.1.2"

// LocoChatLogObjectType.deletedMask bitflag in SQLite `Message.type` column (1 << 14 = 16384)
static const int64_t kKKDeletedMessageTypeMask __attribute__((unused)) = 0x4000;

// 1. Settings Screen (KakaoTalk v26.11.1)
static NSString *const kKKMainSettingsVCClassName   __attribute__((unused)) = @"_TtC9KakaoTalk26MainSettingsViewController";
static NSString *const kKKSettingsActionsClassName  __attribute__((unused)) = @"_TtC11TalkAppBase19SettingsViewActions";

// 2. Chatting Room & Message Hierarchy (KakaoTalk v26.11.1)
static NSString *const kKKChattingTableVCClassName  __attribute__((unused)) = @"_TtC9KakaoTalk27ChattingTableViewController";
static NSString *const kKKBaseChattingVCClassName   __attribute__((unused)) = @"_TtC9KakaoTalk26BaseChattingViewController";
static NSString *const kKKChatInputBarViewClassName __attribute__((unused)) = @"_TtC9KakaoTalk16ChatInputBarView";

static NSString *const kKKChatMessageBaseClassName  __attribute__((unused)) = @"_TtC11TalkAppBase11ChatMessage";
static NSString *const kKKTextMessageClassName      __attribute__((unused)) = @"_TtC11TalkAppBase11TextMessage";
static NSString *const kKKPhotoMessageClassName     __attribute__((unused)) = @"_TtC11TalkAppBase12PhotoMessage";
static NSString *const kKKMovieMessageClassName     __attribute__((unused)) = @"_TtC11TalkAppBase12MovieMessage";
static NSString *const kKKCollageMessageClassName   __attribute__((unused)) = @"_TtC11TalkAppBase14CollageMessage";
static NSString *const kKKReplyMessageClassName     __attribute__((unused)) = @"_TtC11TalkAppBase12ReplyMessage";
static NSString *const kKKLinkMessageClassName      __attribute__((unused)) = @"_TtC11TalkAppBase11LinkMessage";
static NSString *const kKKAlimtalkMessageClassName  __attribute__((unused)) = @"_TtC11TalkAppBase15AlimtalkMessage";
static NSString *const kKKLeverageMessageClassName  __attribute__((unused)) = @"_TtC11TalkAppBase15LeverageMessage";
static NSString *const kKKPlusLeverageMsgClassName  __attribute__((unused)) = @"_TtC11TalkAppBase19PlusLeverageMessage";
static NSString *const kKKUniversalMessageClassName __attribute__((unused)) = @"_TtC11TalkAppBase16UniversalMessage";

// 3. Stealth Read, Chat List Preview & Background LOCO Keep-Alive
static NSString *const kKKChatEntityClassName         __attribute__((unused)) = @"Chat";
static const char *const kKKDecunreadQueueLabel       __attribute__((unused)) = "io.DecunreadBuffer";
static NSString *const kKKTalkSceneDelegateClassName  __attribute__((unused)) = @"_TtC9KakaoTalk17TalkSceneDelegate";
static NSString *const kKKTalkAppDelegateClassName    __attribute__((unused)) = @"_TtC9KakaoTalk15TalkAppDelegate";
static NSString *const kKKCarriageControllerClassName __attribute__((unused)) = @"_TtC9Messaging18CarriageController";

// 4. Main Tab Bar (KakaoTalk v26.11.1)
static NSString *const kKKMainTabBarVCClassName     __attribute__((unused)) = @"_TtC9KakaoTalk20MainTabBarController";
static NSString *const kKKMainTabBarViewClassName   __attribute__((unused)) = @"_TtC9KakaoTalk14MainTabBarView";
static NSString *const kKKMainTabBarButtonClassName __attribute__((unused)) = @"_TtC9KakaoTalk16MainTabBarButton";

// 5. AdFitPM & In-App Ads (KakaoTalk v26.11.1 — Friends, Updated Profiles, Chats, OpenChat, More, ShortForm)
static NSString *const kKKBizBoardNativeAdClassName __attribute__((unused)) = @"_TtC7AdFitPM16BizBoardNativeAd";
static NSString *const kKKBizBoardProviderClassName __attribute__((unused)) = @"_TtC7AdFitPM16BizBoardProvider";

static NSString *const kKKAdViewClassSubstrings[] __attribute__((unused)) = {
    @"BizboardCell",
    @"BizBoardCell",
    @"BizboardCollectionCell",
    @"ChatsGlobalBizboardCell",
    @"FriendsListGlobalBizboardCell",
    @"FriendsBirthdayListBizboardCell",
    @"GlobalBizboardCollectionCell",
    @"GlobalBizBoardCell",
    @"BizBoardAdView",
    @"BizBoardMediaView",
    @"BizboardMainMediaContainer",
    @"BizboardAdIconContainer",
    @"LocalBizboardUIView",
    @"OpenChatBizBoardView",
    @"BizBoardBanner",
    @"UpdateProfileADSlotCell",
    @"ProfileADFeedCell",
    @"FriendFeedADCell",
    @"PlusFriendAdCell",
    @"PlusFriendADSectionCell",
    @"PlusFriendsAdSectionCell",
    @"PlusFriendsAdCollectionViewCell",
    @"RecommendListPlusFriendAdCell",
    @"RecommendListPlusFriendADSectionCell",
    @"RecommendListPlusFriendsAdCollectionViewCell",
    @"ChatListADCollectionCell",
    @"ChatsListAdCell",
    @"ShortFormTabContentADCell",
    @"NativeADUIView",
    @"AdFitGlobalBannerAdView",
    @"AdFitBannerAdView",
    @"AdFitFlexibleView",
    @"AdFitAdView",
    @"AdFitMediaView",
    @"VirtualAdView",
    @"NasAdView",
    @"QuickViewAdView",
    @"BannerWrappedView",
    @"PlainNativeAdView",
    @"MultiNativeAdView",
    @"LaunchNativeAdView",
    @"VTAdView",
    @"BannerAdView"
};
static const NSUInteger kKKAdViewClassSubstringCount __attribute__((unused)) =
    sizeof(kKKAdViewClassSubstrings) / sizeof(kKKAdViewClassSubstrings[0]);
