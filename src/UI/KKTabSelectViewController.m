#import "KKTabSelectViewController.h"
#import "KKPreferences.h"

@interface KKTabSelectViewController ()
@property (nonatomic, strong) NSArray<NSDictionary<NSString *, NSString *> *> *tabItems;
@end

@implementation KKTabSelectViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"불필요한 탭 숨기기";
    self.tabItems = @[
        @{ @"id": @"openchat",  @"title": @"오픈채팅 / 지금 탭" },
        @{ @"id": @"shopping",  @"title": @"쇼핑 탭" },
        @{ @"id": @"shortform", @"title": @"숏폼 / 뷰 탭" },
        @{ @"id": @"kanana",    @"title": @"카나나 (AI) 탭" },
        @{ @"id": @"call",      @"title": @"통화 탭" }
    ];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.tabItems.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return @"체크한 탭이 하단 메인 탭바에서 숨겨집니다. 친구·채팅·더보기(설정 진입용) 탭은 안전을 위해 항상 유지됩니다.";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *item = self.tabItems[indexPath.row];
    NSString *tabId = item[@"id"];

    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.textLabel.text = item[@"title"];
    cell.accessoryType = [[KKPreferences shared] isTabHidden:tabId]
        ? UITableViewCellAccessoryCheckmark
        : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *item = self.tabItems[indexPath.row];
    NSString *tabId = item[@"id"];
    BOOL currentlyHidden = [[KKPreferences shared] isTabHidden:tabId];
    [[KKPreferences shared] setTabIdentifier:tabId hidden:!currentlyHidden];
    [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationAutomatic];
}

@end
