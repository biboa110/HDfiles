//
//  HDUI.h
//  HD Files shared UI helpers
//

#import <UIKit/UIKit.h>
#import "HDLocalization.h"

NS_ASSUME_NONNULL_BEGIN

static inline UIBarButtonItemStyle hd_primary_button_style(void)
{
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 260000
    if (@available(iOS 26.0, *)) return UIBarButtonItemStyleProminent;
#endif
    return UIBarButtonItemStylePlain;
}

dispatch_queue_t hd_io(void);

void hd_alert(UIViewController *host, NSString *title, NSString *_Nullable message);
// The controller to present from: an active search (UISearchController shown
// over the host because the host defines the presentation context) counts as
// part of the host's screen, so present from it; otherwise the host itself.
UIViewController *hd_presentation_host(UIViewController *host);
// Settings → Allow Deleting (on by default). When off, every delete, clear and
// clean action is hidden or refused.
BOOL hd_deleting_allowed(void);
void hd_set_deleting_allowed(BOOL allowed);
// Settings → Keep Data Before Restore (on by default). When off, the safety
// backup an app restore makes first is deleted once the restore succeeded.
BOOL hd_keep_before_restore(void);
void hd_set_keep_before_restore(BOOL keep);
// YES (after telling the user) when deleting is turned off.
BOOL hd_refuse_if_deleting_off(UIViewController *host);
// title/message/action titles are localization keys. Pass already-localized
// text and raw data (names, keys, error strings) as HDVerbatim(text) so it is
// shown exactly and never looked up a second time.
UIAlertController *hd_alert_controller(NSString *_Nullable title, NSString *_Nullable message, UIAlertControllerStyle style);
UIAlertAction *hd_alert_action(NSString *title, UIAlertActionStyle style, void (^_Nullable handler)(UIAlertAction *));
NSString *hd_size_text(unsigned long long size);
// "HD Files <version> (<build>)".
NSString *hd_app_version_line(void);
// Height of the strip hd_device_header draws (16 pt of space follow it).
extern const CGFloat kHDDeviceStripHeight;
UIView *hd_device_header(CGFloat width);
// On an iPad at full width the tab bar floats at the top, over the place
// where a navigation prompt is drawn: text put there can't be read.
BOOL hd_tab_bar_covers_prompt(UIViewController *vc);
// "iPhone 17 Pro Max (iPhone18,2) · iOS 27.0.1 (24A446)"
NSString *hd_device_line(void);
UIImage *_Nullable hd_app_icon(NSString *_Nullable bundleID);
// Settings → App Store Icons (off by default): other apps' icons can't be read
// through the engine, so hd_app_icon can fetch them from Apple's App Store
// lookup (sends the bundle ids and the region). Lists showing app icons
// reload on HDStoreIconsChangedNotification (userInfo "ids": bundle ids that
// got an icon; missing when everything changed).
extern NSString *const HDStoreIconsChangedNotification;
BOOL hd_store_icons_enabled(void);
void hd_set_store_icons_enabled(BOOL enabled);
// Choose Icon… (long-press an app): an App Store app's icon the user picked
// for a sideloaded app, shown instead of any other icon (nil image: back to
// the usual icon). Works with App Store Icons off too; posts
// HDStoreIconsChangedNotification once the change is on disk, then calls
// completion on the main thread (saved NO: nothing changed).
BOOL hd_has_chosen_icon(NSString *bundleID);
void hd_set_chosen_icon(NSString *bundleID, UIImage *_Nullable image, void (^_Nullable completion)(BOOL saved));
// App Store search by name (the region's store, then those of the user's
// languages); results as HDStoreIconsSearchResults, nil when no store answered.
// Completions run on the main thread.
void hd_store_search(NSString *term, void (^completion)(NSArray<NSDictionary *> *_Nullable results));
void hd_store_download_icon(NSURL *artwork, void (^completion)(UIImage *_Nullable image));
// Redraws the visible rows (not while editing, so a selection survives).
void hd_reload_visible_rows(UITableView *tableView);
// HD Prism: a soft layered backdrop shared by the redesigned screens.
UIView *hd_prism_background_view(void);
void hd_prism_install_background(UIViewController *vc);
// Settings → New Design: HD Prism (default) or the classic list design.
BOOL hd_prism_enabled(void);
void hd_set_prism_enabled(BOOL enabled);
// Settings → Plain Background (issue #56): the HD Prism screens on a plain
// system background instead of the colored glows. Switching it updates every
// backdrop at once.
BOOL hd_prism_plain_background(void);
void hd_set_prism_plain_background(BOOL plain);
// Settings → Background Color: tints the glows (or, with Plain Background, the
// whole backdrop) with one picked color; nil restores the default colors.
UIColor *_Nullable hd_prism_background_color(void);
void hd_set_prism_background_color(UIColor *_Nullable color);
// The backdrop's colors for dark or light mode, as the settings ask: a base
// gradient and up to four glows (none for Plain Background). Shared by the
// app's backdrop and the Wi-Fi sharing web page.
@interface HDPrismPalette : NSObject
@property (nonatomic, strong) UIColor *baseTop, *baseBottom;
@property (nonatomic, copy) NSArray<UIColor *> *glows;
@end
HDPrismPalette *hd_prism_palette(BOOL dark);



// Read-only scan orchestration runs separately from mutations. Directory-sized
// measurement steps rejoin hd_io(), so foreground requests can run between them.
// Registered at launch: scans pause when HD Files goes to the background,
// unless keepRunning() says a full scan still has background time.
void hd_scan_lifecycle_install(BOOL (*_Nullable keepRunning)(void));
void hd_scan_pause_for_background(void);
dispatch_queue_t hd_scan_queue(void);
void hd_scan_read(void (^work)(void));
// Marks a tab while its scan runs or waits for another scan: a gray "…" or "◷"
// badge on iPhone; on iPad the floating tab bar always draws badges red, so the
// title gets an animated braille spinner (⠋⠙⠹…) or a clock (◷) instead.
typedef NS_ENUM(NSInteger, HDTabBusy) { HDTabBusyNone, HDTabBusyRunning, HDTabBusyWaiting };
@class HDScanTask;
BOOL hd_scan_task_waiting(HDScanTask *task);
// Section header with the status text and, while fraction >= 0, a progress bar.
@interface HDProgressHeaderView : UITableViewHeaderFooterView
- (void)setText:(nullable NSString *)text fraction:(float)fraction;
@end
void hd_set_tab_busy(UIViewController *tabRoot, NSString *title, HDTabBusy state);

NS_ASSUME_NONNULL_END
