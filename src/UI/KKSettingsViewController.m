#import "KKSettingsViewController.h"
#import "KKTabSelectViewController.h"
#import "KKPreferences.h"
#import "KKMediaCache.h"
#import "KKRuntimeHelper.h"
#import "KKHookConfig.h"

typedef NS_ENUM(NSInteger, KKSettingsSection) {
    KKSettingsSectionAntiDelete = 0,
    KKSettingsSectionPrivacy,
    KKSettingsSectionUIAds,
    KKSettingsSectionConvenience,
    KKSettingsSectionStorageInfo,
    KKSettingsSectionCount
};

@implementation KKSettingsViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = KK_TWEAK_NAME;
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
}

#pragma mark - Table View Data Source

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return KKSettingsSectionCount;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case KKSettingsSectionAntiDelete:  return 3;
        case KKSettingsSectionPrivacy:     return 2;
        case KKSettingsSectionUIAds:       return 2;
        case KKSettingsSectionConvenience: return 1;
        case KKSettingsSectionStorageInfo: return 3;
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case KKSettingsSectionAntiDelete:  return @"메시지 & 미디어 보존";
        case KKSettingsSectionPrivacy:     return @"프라이버시";
        case KKSettingsSectionUIAds:       return @"광고 & UI";
        case KKSettingsSectionConvenience: return @"편의 기능";
        case KKSettingsSectionStorageInfo: return @"저장 공간 & 정보";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    switch (section) {
        case KKSettingsSectionAntiDelete:
            return @"상대방이 삭제한 메시지·사진·동영상을 보존하고 삭제됨 배지를 표시합니다. 앱을 앱 전환기에서 위로 밀어 강제 종료하지 않고 백그라운드에 두면 화면이 꺼져 있을 때도 실시간 알림과 삭제 메시지 보존이 작동합니다.";
        case KKSettingsSectionPrivacy:
            return @"몰래 읽기를 켜면 채팅방에 들어가도 상대방 화면의 숫자 1이 사라지지 않습니다.";
        case KKSettingsSectionStorageInfo:
            return [NSString stringWithFormat:@"%@ v%@ (%@)",
                    KK_TWEAK_NAME,
                    KK_TWEAK_VERSION,
                    [KKRuntimeHelper isSideloadBuild] ? @"Sideload" : @"Rootless"];
        default:
            return nil;
    }
}

- (UITableViewCell *)switchCellWithTitle:(NSString *)title
                                subtitle:(nullable NSString *)subtitle
                                    isOn:(BOOL)isOn
                                     tag:(NSInteger)tag {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.text = title;
    cell.detailTextLabel.text = subtitle;
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];

    UISwitch *toggle = [[UISwitch alloc] init];
    toggle.on = isOn;
    toggle.tag = tag;
    [toggle addTarget:self action:@selector(switchChanged:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    KKPreferences *prefs = [KKPreferences shared];

    switch (indexPath.section) {
        case KKSettingsSectionAntiDelete:
            if (indexPath.row == 0) {
                return [self switchCellWithTitle:@"삭제된 메시지 보기"
                                        subtitle:@"삭제된 텍스트 유지 및 삭제됨 배지 표시"
                                            isOn:prefs.antiDeleteMessage
                                             tag:100];
            } else if (indexPath.row == 1) {
                return [self switchCellWithTitle:@"삭제된 사진·영상 보존"
                                        subtitle:@"수신 미디어 자동 백업"
                                            isOn:prefs.antiDeleteMedia
                                             tag:101];
            } else {
                return [self switchCellWithTitle:@"백그라운드 실시간 알림 & 삭제 보존"
                                        subtitle:@"앱을 닫아도 알림 수신 및 삭제 메시지 보존"
                                            isOn:prefs.backgroundKeepAlive
                                             tag:102];
            }

        case KKSettingsSectionPrivacy:
            if (indexPath.row == 0) {
                return [self switchCellWithTitle:@"몰래 읽기"
                                        subtitle:@"채팅방 진입 시 읽음 표시 차단"
                                            isOn:prefs.stealthRead
                                             tag:200];
            } else {
                return [self switchCellWithTitle:@"답장 시 읽음 처리"
                                        subtitle:@"메시지를 보낼 때만 읽음 전송"
                                            isOn:prefs.stealthReadOnReply
                                             tag:201];
            }

        case KKSettingsSectionUIAds:
            if (indexPath.row == 0) {
                return [self switchCellWithTitle:@"광고 제거"
                                        subtitle:@"채팅 목록 배너 및 인앱 광고 숨김"
                                            isOn:prefs.adBlock
                                             tag:300];
            } else {
                UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
                cell.textLabel.text = @"불필요한 탭 숨기기";
                cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu개 숨김", (unsigned long)prefs.hiddenTabIdentifiers.count];
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                return cell;
            }

        case KKSettingsSectionConvenience:
            return [self switchCellWithTitle:@"말풍선 부분 복사"
                                    subtitle:@"원하는 텍스트만 선택해서 복사"
                                        isOn:prefs.partialCopy
                                         tag:400];

        case KKSettingsSectionStorageInfo:
            if (indexPath.row == 0) {
                UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
                cell.textLabel.text = @"백업 미디어 캐시 비우기";
                cell.textLabel.textColor = [UIColor systemRedColor];
                cell.detailTextLabel.text = [[KKMediaCache shared] formattedCacheSize];
                return cell;
            } else if (indexPath.row == 1) {
                return [self switchCellWithTitle:@"디버그 로그"
                                        subtitle:@"콘솔에 K.K 후킹 상태 출력"
                                            isOn:prefs.debugLogging
                                             tag:500];
            } else {
                UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
                cell.textLabel.text = @"설정 초기화";
                cell.textLabel.textColor = [UIColor systemRedColor];
                return cell;
            }
    }

    return [[UITableViewCell alloc] init];
}

#pragma mark - Actions

- (void)switchChanged:(UISwitch *)sender {
    KKPreferences *prefs = [KKPreferences shared];
    switch (sender.tag) {
        case 100: prefs.antiDeleteMessage   = sender.isOn; break;
        case 101: prefs.antiDeleteMedia     = sender.isOn; break;
        case 102: prefs.backgroundKeepAlive = sender.isOn; break;
        case 200: prefs.stealthRead       = sender.isOn; break;
        case 201: prefs.stealthReadOnReply = sender.isOn; break;
        case 300: prefs.adBlock           = sender.isOn; break;
        case 400: prefs.partialCopy       = sender.isOn; break;
        case 500: prefs.debugLogging      = sender.isOn; break;
        default: break;
    }
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == KKSettingsSectionUIAds && indexPath.row == 1) {
        KKTabSelectViewController *tabVC = [[KKTabSelectViewController alloc] init];
        [self.navigationController pushViewController:tabVC animated:YES];
        return;
    }

    if (indexPath.section == KKSettingsSectionStorageInfo && indexPath.row == 0) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"캐시 비우기"
                                                                       message:@"백업된 삭제 메시지 기록과 사진·영상 캐시를 모두 삭제할까요?"
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"취소" style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"삭제" style:UIAlertActionStyleDestructive handler:^(UIAlertAction * _Nonnull action) {
            [[KKMediaCache shared] clearAllCache];
            [self.tableView reloadData];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    if (indexPath.section == KKSettingsSectionStorageInfo && indexPath.row == 2) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"설정 초기화"
                                                                       message:@"모든 K.K 설정을 기본값으로 되돌릴까요?"
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"취소" style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"초기화" style:UIAlertActionStyleDestructive handler:^(UIAlertAction * _Nonnull action) {
            [[KKPreferences shared] resetToDefaults];
            [self.tableView reloadData];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
    }
}

@end
