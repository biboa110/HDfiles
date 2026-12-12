//
//  HDApps.m
//  HD Files app backup and restore manager
//  GPL-3.0-or-later.
//

#import "HDApps.h"
#import "HDShortcuts.h"
#import "HDDir.h"
#import "HDUI.h"
#import "HDScanTask.h"
#import "HDScanJournal.h"
#import "HDSharing.h"
#import "HDAccess.h"
#import "HDLaunchServices.h"
#import "HDHealth.h"
#import "HDCore.h"
#import "HDAppsSupport.h"
#import "HDArchive.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <errno.h>
#import <sys/mount.h>
#import <sys/stat.h>

#pragma mark - Apps manager

@interface HDAppItem : NSObject
@property (nonatomic, copy) NSString *container;
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSString *name;
@property (nonatomic) unsigned long long bytes;
@property (nonatomic) BOOL sizeKnown;
@property (nonatomic) BOOL hasAccess;
@property (nonatomic) BOOL hasIdentity;
@property (nonatomic) dev_t containerDevice;
@property (nonatomic) ino_t containerInode;
@property (nonatomic, copy) NSArray<NSDictionary *> *backups;
@property (nonatomic) NSInteger installState;   // HDInstallState
// An App Group folder rather than an app: bundleID is the group identifier,
// container the group folder, and its backups have one part, "Group".
@property (nonatomic) BOOL isGroup;
@end
@implementation HDAppItem
@end

#pragma mark - Choose Icon

// Long-press an app → Choose Icon…: search the App Store by name and pick the
// app whose icon a sideloaded copy (re-signed under another bundle id) shows.
@interface HDIconPickerViewController : UITableViewController <UISearchBarDelegate>
- (instancetype)initWithBundleID:(NSString *)bundleID name:(NSString *)name;
@end

@implementation HDIconPickerViewController {
    NSString *_bundleID;
    NSString *_term;
    NSArray<NSDictionary *> *_results;
    NSString *_status;   // shown instead of results: searching, nothing found, offline
    NSUInteger _generation;
    NSCache<NSURL *, UIImage *> *_thumbs;
    NSMutableSet<NSURL *> *_loading;
    UISearchBar *_searchBar;
    BOOL _picking, _saving, _closed;
}

- (instancetype)initWithBundleID:(NSString *)bundleID name:(NSString *)name
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _bundleID = [bundleID copy];
        // A name that is the bundle id itself says little: search its last part.
        _term = [name isEqualToString:bundleID] ? [bundleID componentsSeparatedByString:@"."].lastObject : [name copy];
        _thumbs = [NSCache new];
        _loading = [NSMutableSet new];
        self.title = HDLocalized(@"Choose Icon");
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    // The app's own word, not UIKit's system item (that follows the system language).
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:HDLocalized(@"Cancel") style:UIBarButtonItemStylePlain
                                                                            target:self action:@selector(cancel)];
    if (hd_has_chosen_icon(_bundleID))
        self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:HDLocalized(@"Reset Icon") style:UIBarButtonItemStylePlain
                                                                                 target:self action:@selector(resetIcon)];
    _searchBar = [UISearchBar new];
    _searchBar.placeholder = HDLocalized(@"Search the App Store");
    _searchBar.text = _term;
    _searchBar.delegate = self;
    _searchBar.returnKeyType = UIReturnKeySearch;
    [_searchBar sizeToFit];
    self.tableView.tableHeaderView = _searchBar;
    self.tableView.rowHeight = 64;
    // Nothing is sent before Search is tapped: the footer saying the search
    // text goes to Apple is on screen first.
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    if (!_results.count && !_status) [_searchBar becomeFirstResponder];
}

// Closing drops a download still on its way: it must not pick an icon after
// Cancel or Reset.
- (void)close
{
    _closed = YES;
    _generation++;
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)cancel { [self close]; }

- (void)resetIcon { [self apply:nil]; }

// Saves the choice (nil: back to the usual icon) and closes once it is on
// disk; a failure is shown and the sheet stays.
- (void)apply:(UIImage *)image
{
    if (_closed || _saving) return;
    _saving = YES;
    _picking = NO;
    self.navigationItem.leftBarButtonItem.enabled = NO;
    self.navigationItem.rightBarButtonItem.enabled = NO;
    __weak typeof(self) weakSelf = self;
    hd_set_chosen_icon(_bundleID, image, ^(BOOL saved) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_saving = NO;
        strongSelf.navigationItem.leftBarButtonItem.enabled = YES;
        strongSelf.navigationItem.rightBarButtonItem.enabled = YES;
        if (saved) [strongSelf close];
        else hd_alert(strongSelf, HDLocalized(@"Save failed"), nil);
    });
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar
{
    [searchBar resignFirstResponder];
    [self search:searchBar.text];
}

- (void)search:(NSString *)term
{
    NSString *trimmed = [term stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!trimmed.length) return;
    NSUInteger generation = ++_generation;
    _picking = NO;   // a download for the old results is dropped
    _results = @[];
    _status = HDLocalized(@"Searching…");
    [self.tableView reloadData];
    __weak typeof(self) weakSelf = self;
    hd_store_search(trimmed, ^(NSArray<NSDictionary *> *results) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || generation != strongSelf->_generation) return;
        strongSelf->_results = results ?: @[];
        strongSelf->_status = !results ? HDLocalized(@"Couldn't reach the App Store.")
                            : !results.count ? HDLocalized(@"No apps found.") : nil;
        [strongSelf.tableView reloadData];
    });
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return _status ? 1 : (NSInteger)_results.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    return HDLocalized(@"Pick the App Store app whose icon this app should show. The search text is sent to Apple.");
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"result"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"result"];
    UIListContentConfiguration *content = UIListContentConfiguration.subtitleCellConfiguration;
    if (_status) {
        content.text = _status;
        content.textProperties.color = UIColor.secondaryLabelColor;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.contentConfiguration = content;
        return cell;
    }
    NSDictionary *result = _results[(NSUInteger)indexPath.row];
    NSURL *art = result[@"artwork"];
    content.text = result[@"name"];
    NSString *seller = result[@"seller"];
    content.secondaryText = seller.length ? [NSString stringWithFormat:@"%@ · %@", seller, result[@"bundleId"]] : result[@"bundleId"];
    content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    content.image = [_thumbs objectForKey:art] ?: [UIImage systemImageNamed:@"app.dashed"];
    content.imageProperties.maximumSize = CGSizeMake(44, 44);
    content.imageProperties.reservedLayoutSize = CGSizeMake(44, 44);
    content.imageProperties.cornerRadius = 10;
    content.imageProperties.tintColor = UIColor.tertiaryLabelColor;
    cell.contentConfiguration = content;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    if (![_thumbs objectForKey:art] && ![_loading containsObject:art]) {
        [_loading addObject:art];
        NSUInteger generation = _generation;
        __weak typeof(self) weakSelf = self;
        hd_store_download_icon(art, ^(UIImage *image) {
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf->_loading removeObject:art];
            if (!image || generation != strongSelf->_generation) return;
            [strongSelf->_thumbs setObject:image forKey:art];
            NSUInteger row = [strongSelf->_results indexOfObjectPassingTest:^BOOL(NSDictionary *r, NSUInteger __unused i, BOOL *__unused stop) {
                return [r[@"artwork"] isEqual:art];
            }];
            if (row != NSNotFound && !strongSelf->_status)
                [strongSelf.tableView reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:(NSInteger)row inSection:0]]
                                            withRowAnimation:UITableViewRowAnimationNone];
        });
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (_status || _picking || _saving || _closed || (NSUInteger)indexPath.row >= _results.count) return;
    NSURL *art = _results[(NSUInteger)indexPath.row][@"artwork"];
    UIImage *thumb = [_thumbs objectForKey:art];
    if (thumb) { [self apply:thumb]; return; }
    _picking = YES;
    NSUInteger generation = _generation;   // a new search, Cancel or Reset drops this download
    __weak typeof(self) weakSelf = self;
    hd_store_download_icon(art, ^(UIImage *image) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_closed || generation != strongSelf->_generation) return;
        strongSelf->_picking = NO;
        if (!image) { hd_alert(strongSelf, HDLocalized(@"Couldn't reach the App Store."), nil); return; }
        [strongSelf apply:image];
    });
}

@end

// What a restore would change: the result of comparing a backup with the
// live data, grouped by what happened since the backup.
@interface HDBackupCompareViewController : UITableViewController
- (instancetype)initWithResult:(NSDictionary<NSString *, NSArray<NSString *> *> *)result backupLabel:(NSString *)label
                       restore:(void (^)(void))restore;
@end

@implementation HDBackupCompareViewController {
    NSDictionary<NSString *, NSArray<NSString *> *> *_result;
    NSArray<NSString *> *_kinds;   // the kinds that have items, in display order
    NSString *_label;
    void (^_restore)(void);
}

// Long lists stay usable: the Log has every path.
static const NSUInteger kHDCompareShown = 300;

- (instancetype)initWithResult:(NSDictionary<NSString *, NSArray<NSString *> *> *)result backupLabel:(NSString *)label
                       restore:(void (^)(void))restore
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _result = [result copy];
        _label = [label copy];
        _restore = [restore copy];
        NSMutableArray *kinds = [NSMutableArray new];
        for (NSString *kind in @[@"changed", @"deleted", @"new", @"unreadable"])
            if (result[kind].count) [kinds addObject:kind];
        _kinds = kinds;
        self.title = HDLocalizedNullable(@"Backup and Current Data");
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    if (hd_prism_enabled()) {
        hd_prism_install_background(self);
        self.tableView.backgroundColor = [UIColor clearColor];
    }
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:HDLocalizedNullable(@"Restore…")
        style:UIBarButtonItemStylePlain target:self action:@selector(restoreTapped)];
    if (!_kinds.count) {
        UIContentUnavailableConfiguration *config = [UIContentUnavailableConfiguration emptyConfiguration];
        config.image = [UIImage systemImageNamed:@"checkmark.circle"];
        config.text = HDLocalized(@"Nothing Differs");
        config.secondaryText = HDLocalizedFormat(@"The current data matches the backup from %@.", _label);
        self.contentUnavailableConfiguration = config;
    }
}

- (void)restoreTapped
{
    void (^restore)(void) = _restore;
    [self.navigationController popViewControllerAnimated:YES];
    if (restore) dispatch_async(dispatch_get_main_queue(), restore);
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return (NSInteger)_kinds.count; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return (NSInteger)MIN(_result[_kinds[(NSUInteger)section]].count, kHDCompareShown);
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    NSString *kind = _kinds[(NSUInteger)section];
    unsigned long count = (unsigned long)_result[kind].count;
    if ([kind isEqualToString:@"changed"]) return HDLocalizedFormat(@"Changed since the backup (%lu)", count);
    if ([kind isEqualToString:@"deleted"]) return HDLocalizedFormat(@"Deleted since the backup (%lu)", count);
    if ([kind isEqualToString:@"new"]) return HDLocalizedFormat(@"New since the backup (%lu)", count);
    return HDLocalizedFormat(@"Could not be read (%lu)", count);
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    NSString *kind = _kinds[(NSUInteger)section];
    NSString *text = [kind isEqualToString:@"changed"] ? HDLocalized(@"A restore replaces these with the backup's version.")
        : [kind isEqualToString:@"deleted"] ? HDLocalized(@"A restore brings these back.")
        : [kind isEqualToString:@"new"] ? HDLocalized(@"A restore removes these.")
        : HDLocalized(@"These files have the same size as in the backup, but could not be read to compare them.");
    if (_result[kind].count > kHDCompareShown)
        text = [text stringByAppendingFormat:@" %@", HDLocalizedFormat(@"The first %lu are shown; the Log lists all of them.", (unsigned long)kHDCompareShown)];
    return text;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"item"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"item"];
    NSString *kind = _kinds[(NSUInteger)indexPath.section];
    NSString *relative = _result[kind][(NSUInteger)indexPath.row];
    UIListContentConfiguration *c = cell.defaultContentConfiguration;
    c.text = relative.lastPathComponent;
    NSString *folder = relative.stringByDeletingLastPathComponent;
    c.secondaryText = folder.length ? folder : nil;
    c.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    c.secondaryTextProperties.numberOfLines = 2;
    c.image = [UIImage systemImageNamed:[kind isEqualToString:@"changed"] ? @"pencil.circle"
                                        : [kind isEqualToString:@"deleted"] ? @"minus.circle"
                                        : [kind isEqualToString:@"new"] ? @"plus.circle" : @"questionmark.circle"];
    cell.contentConfiguration = c;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}

@end

@interface HDAppsViewController () <UIDocumentPickerDelegate>
@end

@implementation HDAppsViewController {
    HDScanTask *_scanTask;
    NSDictionary *_shownScanResult;
    BOOL _resumeScan;
    BOOL _refreshingBackups;
    NSString *_listNote;   // what the navigation prompt would say, where the tab bar covers it

    NSArray<HDAppItem *> *_apps;
    NSArray<HDAppItem *> *_visibleApps;
    NSString *_query;
    NSString *_status;
    float _fraction;   // progress bar under the status; negative hides it
    BOOL _busy;
    HDScanCancellation *_scanCancellation;
    NSUInteger _scanGeneration;
    BOOL _scanning;
    NSArray<NSString *> *_indexTitles;
    NSDictionary<NSString *, NSNumber *> *_indexRows;
    NSString *_restoreBundleID;
    HDAppItem *_importApp;
}

- (instancetype)initRestoringBundleID:(NSString *)bundleID
{
    if ((self = [self init])) _restoreBundleID = [bundleID copy];
    return self;
}

static NSString *const kHDAppsSortByNamePref = @"HDAppsSortByName";
// 0 all apps, 1 Apple's, 2 everyone else's, 3 apps with a backup.
static NSString *const kHDAppsFilterPref = @"HDAppsFilter";
// 4 installed, 5 offloaded (issue #28).

typedef NS_ENUM(NSInteger, HDInstallState) { HDInstallUnknown = 0, HDInstallInstalled, HDInstallOffloaded };

// An offloaded app keeps a placeholder bundle (Info.plist and icons) but its
// executable is removed. The bundle path comes from the LaunchServices
// database; *why gets the reason for the Log.
static HDInstallState hd_app_install_state(NSString *bundleID, NSString **why)
{
    NSString *path = bundleID.length ? hd_bundle_path_for_id(bundleID) : nil;
    if (!path.length) { *why = @"no bundle path: not in the app database"; return HDInstallUnknown; }
    // Built-in apps live on the read-only system volume, which this app can't
    // read; they can't be offloaded (removable Apple apps live in bundle
    // containers like everyone else's).
    if ([path hasPrefix:@"/Applications/"] || [path hasPrefix:@"/System/"]) {
        *why = @"built-in: system volume";
        return HDInstallInstalled;
    }
    // Checking whether a path exists works even where reading is refused
    // (iOS 26): the program is almost always named like the bundle
    // (Drive.app/Drive), so finding it there settles "installed" without
    // Info.plist.
    struct stat guessed;
    NSString *guess = [path stringByAppendingPathComponent:path.lastPathComponent.stringByDeletingPathExtension];
    if (lstat(guess.fileSystemRepresentation, &guessed) == 0 && S_ISREG(guessed.st_mode)) {
        *why = @"installed: executable present";
        return HDInstallInstalled;
    }
    NSString *plistPath = [path stringByAppendingPathComponent:@"Info.plist"];
    // Installed apps' bundles refuse reading (iOS 26 and 27.0.1), while an
    // offloaded app's placeholder bundle can be read. A plain read first (no
    // Log line); a token only while tokens for bundles have ever helped.
    NSError *plainError = nil;
    NSData *data = [NSData dataWithContentsOfFile:plistPath options:0 error:&plainError];
    int plainErrno = (int)[plainError.userInfo[NSUnderlyingErrorKey] code];
    static NSInteger tokenAttempts, tokenSuccesses;
    BOOL tryToken = NO;
    @synchronized ([HDAppItem class]) { tryToken = !data && (tokenSuccesses > 0 || tokenAttempts < 3); }
    NSString *readError = nil;
    if (tryToken) {
        data = (hd_grant(path.stringByDeletingLastPathComponent) || hd_grant(path)) ? hd_read(plistPath, 4 * 1024 * 1024, &readError) : nil;
        @synchronized ([HDAppItem class]) { tokenAttempts++; if (data) tokenSuccesses++; }
    }
    id info = data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil] : nil;
    if (![info isKindOfClass:NSDictionary.class]) {
        struct stat st;
        BOOL bundleThere = lstat(path.fileSystemRepresentation, &st) == 0;
        BOOL denied = plainErrno == EPERM || plainErrno == EACCES || plainError.code == NSFileReadNoPermissionError;
        if (!data && bundleThere && denied) {
            *why = [NSString stringWithFormat:@"refused: %@ can't be read", path.lastPathComponent];
            return HDInstallUnknown;
        }
        *why = [NSString stringWithFormat:@"%@: %@ (%@)", data ? @"Info.plist not a dictionary" : @"Info.plist unreadable",
                plistPath, data ? @"bad plist" : (readError ?: plainError.localizedDescription ?: @"no reason")];
        if (!data && !bundleThere) *why = [*why stringByAppendingString:@", bundle not visible"];
        return HDInstallUnknown;
    }
    NSString *executable = [info[@"CFBundleExecutable"] isKindOfClass:NSString.class] ? info[@"CFBundleExecutable"] : nil;
    if (!executable.length || [executable containsString:@"/"]) { *why = @"no CFBundleExecutable: in Info.plist"; return HDInstallUnknown; }
    NSString *exePath = [path stringByAppendingPathComponent:executable];
    struct stat st;
    if (lstat(exePath.fileSystemRepresentation, &st) == 0) { *why = @"installed: executable present"; return HDInstallInstalled; }
    int err = errno;
    if (hd_stat(exePath, &st)) { *why = @"installed: executable present"; return HDInstallInstalled; }
    if (err == ENOENT) { *why = [NSString stringWithFormat:@"offloaded: %@ missing from %@", executable, path]; return HDInstallOffloaded; }
    *why = [NSString stringWithFormat:@"executable unchecked: %@ (%s)", exePath, strerror(err)];
    return HDInstallUnknown;
}

static BOOL hd_app_is_apple(HDAppItem *app)
{
    return [app.bundleID hasPrefix:@"com.apple."];
}

static NSString *hd_apps_index_letter(NSString *name)
{
    if (!name.length) return @"#";
    NSString *first = [[name substringWithRange:[name rangeOfComposedCharacterSequenceAtIndex:0]]
                       stringByFoldingWithOptions:NSDiacriticInsensitiveSearch | NSCaseInsensitiveSearch locale:nil].uppercaseString;
    unichar c = first.length ? [first characterAtIndex:0] : 0;
    return (c >= 'A' && c <= 'Z') ? [NSString stringWithCharacters:&c length:1] : @"#";
}

static NSArray<NSString *> *kAppDataParts(void) { return @[@"Documents", @"Library", @"tmp"]; }
static NSArray<NSString *> *kAppBackupParts(void) { return @[@"Documents", @"Library"]; }

// Where a backup part lives in the live folder: an app's Documents or Library
// inside its container, or for an App Group the group folder itself.
static NSString *hd_part_path(NSString *container, NSString *part)
{
    return [part isEqualToString:kHDGroupBackupPart] ? container : [container stringByAppendingPathComponent:part];
}

static NSString *hd_app_backup_root_for_bundle(NSString *bundleID)
{
    if (!HDAppsSupportBundleIDValid(bundleID)) return nil;
    return [hd_app_backup_root() stringByAppendingPathComponent:bundleID];
}

// An app backup is AppBackups/<bundle id>/<date>/{Documents,Library} plus a
// manifest. It is built in a hidden staging folder and only renamed into
// place, with the manifest, once every file was copied: a failed or
// interrupted backup never shows up as one that can be restored.
static NSString *const kBackupManifest = @".wqbackup.plist";
// Checklist entry of a before-restore copy taken while the data kept changing.
static NSString *const kBackupTakenWhileChanging = @"TakenWhileChanging";
// Per-file listing of each part (path -> kind, size, digest prefix), written
// next to the manifest. It is only used to name the files that changed when a
// part no longer matches its manifest hash; it is never trusted for restore.
static NSString *const kBackupListing = @".wqbackup-files.plist";
static NSString *const kBackupStagingPrefix = @".incomplete-";
static NSString *const kBackupReasonBeforeRestore = @"Before restore";

static NSDictionary *hd_backup_manifest(NSString *backup)
{
    struct stat st;
    NSString *path = [backup stringByAppendingPathComponent:kBackupManifest];
    if (lstat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) return nil;
    NSDictionary *manifest = [NSDictionary dictionaryWithContentsOfFile:path];
    return [manifest isKindOfClass:NSDictionary.class] ? manifest : nil;
}

static BOOL hd_backup_root_child(NSString *path, NSString *bundleID)
{
    NSString *root = [hd_app_backup_root_for_bundle(bundleID) stringByStandardizingPath];
    if (!root.length) return NO;
    NSString *parent = [path.stringByDeletingLastPathComponent stringByStandardizingPath];
    NSString *name = path.lastPathComponent;
    return [parent isEqualToString:root] && name.length && ![name hasPrefix:@"."];
}

static BOOL hd_backup_parts_on_disk(NSString *backup, NSString *bundleID, NSArray<NSString *> *expectedParts,
                                    BOOL hasManifest, NSString **error)
{
    NSArray<NSString *> *allowed = HDAppsSupportBackupParts(bundleID);
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *listError = nil;
    NSArray *children = [fm contentsOfDirectoryAtPath:backup error:&listError];
    if (!children) {
        if (error) *error = listError.localizedDescription ?: HDLocalized(@"The backup folder cannot be read");
        return NO;
    }
    NSMutableSet *actual = [NSMutableSet set];
    for (NSString *name in children) {
        if (hasManifest && [name isEqualToString:kBackupManifest]) continue;
        if (hasManifest && [name isEqualToString:kBackupListing]) {
            struct stat listingStat;
            if (lstat([backup stringByAppendingPathComponent:name].fileSystemRepresentation, &listingStat) == 0 &&
                S_ISREG(listingStat.st_mode)) continue;
            if (error) *error = HDLocalizedFormat(@"The backup contains an unexpected item: %@", name);
            return NO;
        }
        if (![allowed containsObject:name]) {
            if (error) *error = HDLocalizedFormat(@"The backup contains an unexpected item: %@", name);
            return NO;
        }
        NSString *part = [backup stringByAppendingPathComponent:name];
        struct stat st;
        if (lstat(part.fileSystemRepresentation, &st) != 0 || !S_ISDIR(st.st_mode)) {
            if (error) *error = HDLocalizedFormat(@"The backup part %@ is not a directory", name);
            return NO;
        }
        NSError *partError = nil;
        if (![fm contentsOfDirectoryAtPath:part error:&partError]) {
            if (error) *error = HDLocalizedFormat(@"The backup part %@ cannot be read: %@", name,
                                 partError.localizedDescription ?: HDLocalized(@"unknown error"));
            return NO;
        }
        [actual addObject:name];
    }
    if (![actual isEqualToSet:[NSSet setWithArray:expectedParts]]) {
        if (error) *error = HDLocalized(@"The backup manifest does not match the on-disk parts");
        return NO;
    }
    return YES;
}

// Strict validation is used for current backups and recovery material. A
// no-manifest directory is accepted only as an explicitly unverified legacy
// backup; it never supplies implicit purge instructions for recovery.
static BOOL hd_validate_backup(NSString *backup, NSString *bundleID, BOOL allowLegacy,
                               NSArray<NSString *> **partsOut, NSDictionary **manifestOut,
                               BOOL *verifiedOut, NSString **error)
{
    if (!hd_backup_root_child(backup, bundleID)) {
        if (error) *error = HDLocalized(@"The backup path is outside this app's backup folder");
        return NO;
    }
    struct stat backupStat;
    if (lstat(backup.fileSystemRepresentation, &backupStat) != 0 || !S_ISDIR(backupStat.st_mode)) {
        if (error) *error = HDLocalized(@"The backup folder is missing");
        return NO;
    }
    NSString *manifestPath = [backup stringByAppendingPathComponent:kBackupManifest];
    struct stat manifestStat;
    int manifestResult = lstat(manifestPath.fileSystemRepresentation, &manifestStat);
    if (manifestResult != 0 && errno != ENOENT) {
        if (error) *error = [NSString stringWithFormat:@"Cannot inspect the backup manifest (errno %d)", errno];
        return NO;
    }
    BOOL hasManifest = manifestResult == 0;
    if (hasManifest && !S_ISREG(manifestStat.st_mode)) {
        if (error) *error = HDLocalized(@"The backup manifest is not a regular file");
        return NO;
    }
    NSDictionary *manifest = hasManifest ? hd_backup_manifest(backup) : nil;
    NSArray<NSString *> *parts = nil;
    BOOL verified = NO;
    if (hasManifest) {
        NSString *manifestError = nil;
        if (!HDAppsSupportManifestFields(manifest, bundleID, &parts, &manifestError)) {
            if (error) *error = manifestError ? HDLocalized(manifestError) : HDLocalized(@"The backup manifest is invalid");
            return NO;
        }
        verified = YES;
    } else {
        if (!allowLegacy || HDAppsSupportIsGroupID(bundleID)) {   // App Group backups always had one
            if (error) *error = HDLocalized(@"The safety backup has no typed manifest");
            return NO;
        }
        NSMutableArray *legacyParts = [NSMutableArray new];
        NSError *listError = nil;
        NSArray *children = [NSFileManager.defaultManager contentsOfDirectoryAtPath:backup error:&listError];
        if (!children) {
            if (error) *error = listError.localizedDescription ?: HDLocalized(@"The legacy backup cannot be read");
            return NO;
        }
        for (NSString *name in children) {
            if (![(@[@"Documents", @"Library"]) containsObject:name]) {
                if (error) *error = HDLocalizedFormat(@"The legacy backup contains an unexpected item: %@", name);
                return NO;
            }
            [legacyParts addObject:name];
        }
        parts = [legacyParts sortedArrayUsingSelector:@selector(compare:)];
    }
    if (!hd_backup_parts_on_disk(backup, bundleID, parts, hasManifest, error)) return NO;
    if (partsOut) *partsOut = parts;
    if (manifestOut) *manifestOut = manifest;
    if (verifiedOut) *verifiedOut = verified;
    return YES;
}

// Newest first. Current backups are ordered by their manifest timestamp and
// numeric collision sequence, never by the display name's text ordering.
static NSArray<NSDictionary *> *hd_app_backups(NSString *bundleID)
{
    NSString *root = hd_app_backup_root_for_bundle(bundleID);
    NSArray *names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:nil];
    NSMutableArray *out = [NSMutableArray new];
    for (NSString *name in names) {
        if ([name hasPrefix:@"."]) continue;
        NSString *path = [root stringByAppendingPathComponent:name];
        struct stat st;
        if (lstat(path.fileSystemRepresentation, &st) != 0 || !S_ISDIR(st.st_mode)) continue;
        NSString *validationError = nil;
        NSArray *parts = nil;
        NSDictionary *manifest = nil;
        BOOL verified = NO;
        BOOL valid = hd_validate_backup(path, bundleID, YES, &parts, &manifest, &verified, &validationError);
        BOOL hasManifest = lstat([[path stringByAppendingPathComponent:kBackupManifest] fileSystemRepresentation], &st) == 0;
        if (!valid && !hasManifest) continue;
        NSDate *created = [manifest[@"Created"] isKindOfClass:NSDate.class] ? manifest[@"Created"] :
            [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil][NSFileModificationDate] ?: NSDate.distantPast;
        NSUInteger sequence = HDAppsSupportBackupSequence(name);
        if (HDAppsSupportIsInteger(manifest[@"Sequence"]) && [manifest[@"Sequence"] unsignedIntegerValue])
            sequence = [manifest[@"Sequence"] unsignedIntegerValue];
        [out addObject:@{ @"path": path, @"name": name, @"verified": @(valid && verified),
                          @"reason": valid ? (manifest[@"Reason"] ?: @"") : (validationError ?: HDLocalized(@"invalid manifest")),
                          @"created": created, @"sequence": @(sequence),
                          @"changing": @(valid && [manifest[kBackupTakenWhileChanging] isEqual:@YES]) }];
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return HDAppsSupportCompareBackupMetadata(b[@"created"], [b[@"sequence"] unsignedIntegerValue], b[@"name"],
                                                    a[@"created"], [a[@"sequence"] unsignedIntegerValue], a[@"name"]);
    }];
    return out;
}

static NSString *hd_backup_label(NSDictionary *__unused backup)
{
    NSString *label = backup[@"name"];
    if ([backup[@"reason"] length]) label = [label stringByAppendingFormat:@" (%@)", HDLocalized(backup[@"reason"])];
    if ([backup[@"changing"] boolValue]) label = [label stringByAppendingString:HDLocalized(@" (taken while the app was writing)")];
    if (![backup[@"verified"] boolValue]) label = [label stringByAppendingString:HDLocalized(@" (older, unverified)")];
    return label;
}

static BOOL hd_validate_container(NSString *container, NSString *bundleID, dev_t expectedDevice,
                                  ino_t expectedInode, NSString **error)
{
    struct stat st;
    if (lstat(container.fileSystemRepresentation, &st) != 0 || !S_ISDIR(st.st_mode)) {
        if (error) *error = HDLocalized(@"The app container no longer exists or is not a directory");
        return NO;
    }
    if (expectedDevice && expectedInode && (st.st_dev != expectedDevice || st.st_ino != expectedInode)) {
        if (error) *error = HDLocalized(@"The app container was replaced after it was scanned");
        return NO;
    }
    NSString *label = hd_container_label(container);
    if (!label.length || ![label isEqualToString:bundleID]) {
        if (error) *error = HDLocalized(@"The app container identity no longer matches the selected app");
        return NO;
    }
    return YES;
}

// Sockets, FIFOs and device files are not copied and not compared (see
// HDAppsSupportTreeSignatureOmitting); *omitted gets how many were left out.
// *sourceChanged: the copy failed only because the source was written to
// meanwhile, so trying again may work (a live app container).
static BOOL hd_copy_part_and_verify_noting(NSString *src, NSString *dst, NSUInteger *omitted,
                                           BOOL *sourceChanged, NSString **error)
{
    if (omitted) *omitted = 0;
    if (sourceChanged) *sourceChanged = NO;
    BOOL sourceBeforeExists = NO;
    NSString *sourceBefore = HDAppsSupportTreeSignature(src, YES, &sourceBeforeExists, error);
    if (!sourceBefore) return NO;
    if (!hd_copy_contents(src, dst, error)) {
        // A file deleted mid-copy fails the copy itself.
        if (sourceChanged) {
            NSString *now = HDAppsSupportTreeSignature(src, YES, NULL, NULL);
            if (now && ![now isEqualToString:sourceBefore]) *sourceChanged = YES;
        }
        return NO;
    }
    BOOL srcExists = NO, dstExists = NO;
    NSString *sourceAfter = HDAppsSupportTreeSignature(src, YES, &srcExists, error);
    NSUInteger sourceOmitted = 0;
    NSString *sourceShape = HDAppsSupportTreeSignatureOmitting(src, NO, NULL, &sourceOmitted, error);
    NSString *destinationShape = HDAppsSupportTreeSignature(dst, NO, &dstExists, error);
    if (!sourceAfter || !sourceShape || !destinationShape || !sourceBeforeExists || !srcExists || !dstExists ||
        ![sourceBefore isEqualToString:sourceAfter] ||
        ![sourceShape isEqualToString:destinationShape]) {
        if (error && *error) return NO;
        if (sourceAfter && sourceShape && destinationShape && ![sourceBefore isEqualToString:sourceAfter] &&
            [sourceShape isEqualToString:destinationShape]) {
            // Same files, but the source's dates or inodes moved: something
            // wrote to it while it was copied.
            hd_log(@"copy %@: the source changed while it was copied (the copy itself matches)", src);
            if (sourceChanged) *sourceChanged = YES;
            if (error) *error = HDLocalized(@"The source changed while it was being copied");
            return NO;
        }
        // Name what differs, so a report says which file is the problem.
        NSUInteger total = 0;
        NSArray<NSString *> *differences = HDAppsSupportTreeShapeDifferences(src, dst, 20, &total);
        hd_log(@"copy %@ -> %@: the copy doesn't match (%lu difference(s)%@)", src, dst, (unsigned long)total,
               [sourceBefore isEqualToString:sourceAfter ?: @""] ? @"" : @"; the source also changed meanwhile");
        for (NSString *line in differences) hd_log(@"  %@", line);
        if (total > differences.count) hd_log(@"  … and %lu more", (unsigned long)(total - differences.count));
        // An item added or removed in a live source mid-copy lands here too.
        if (sourceChanged && sourceAfter && ![sourceBefore isEqualToString:sourceAfter]) *sourceChanged = YES;
        NSString *first = differences.firstObject;
        if (error) *error = first.length
            ? HDLocalizedFormat(@"The copy doesn't match the original (%@); the Log lists every difference", first)
            : HDLocalized(@"The copied tree could not be verified (the source changed or the copy is incomplete)");
        return NO;
    }
    if (sourceOmitted) hd_log(@"copy %@: %lu sockets, pipes or device files left out", src, (unsigned long)sourceOmitted);
    if (omitted) *omitted = sourceOmitted;
    return YES;
}

static BOOL hd_copy_part_and_verify(NSString *src, NSString *dst, NSUInteger *omitted, NSString **error)
{
    return hd_copy_part_and_verify_noting(src, dst, omitted, NULL, error);
}

// An App Group folder's own metadata file stays (it holds the folder's
// identity); Documents, Library and tmp can't hold a file with that name.
static BOOL hd_purge_and_verify(NSString *dir, unsigned long long *freed, NSString **error)
{
    if (!hd_purge_contents_keeping_metadata(dir, freed)) return NO;
    struct stat st;
    if (!hd_stat(dir, &st)) return YES;   // a missing part is an acceptable empty result
    if (!S_ISDIR(st.st_mode)) {
        if (error) *error = [NSString stringWithFormat:@"%@ is not a directory", dir.lastPathComponent];
        return NO;
    }
    NSError *listError = nil;
    NSArray *remaining = [[NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:&listError]
                          filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF != %@", kHDContainerMetadataName]];
    if (!remaining) {
        if (error) *error = listError.localizedDescription ?: HDLocalizedFormat(@"Cannot read %@", dir.lastPathComponent);
        return NO;
    }
    if (remaining.count) {
        if (error) *error = HDLocalizedFormat(@"Some items remain in %@; keep the app closed and try again", dir.lastPathComponent);
        return NO;
    }
    return YES;
}

// Copies the app's Documents and Library into a new complete backup. Returns
// its path, or nil with *error (nothing is left behind then).
// Copies Documents and Library from `container` (an app's data container,
// or for imports a local folder) into a new verified backup of bundleID.
// `stillValid` (optional) re-checks the source before and after publishing.
// `extraManifest` (optional) adds entries to the manifest (e.g. an import's
// confirmed identity conflict).
static NSString *hd_make_backup_tolerating(NSString *bundleID, NSString *container, NSString *reason,
                                           NSDictionary *extraManifest, BOOL tolerant, BOOL *keptChanging,
                                           BOOL (^stillValid)(NSString **error), NSString **error);

static NSString *hd_make_backup_from(NSString *bundleID, NSString *container, NSString *reason,
                                     NSDictionary *extraManifest,
                                     BOOL (^stillValid)(NSString **error), NSString **error)
{
    return hd_make_backup_tolerating(bundleID, container, reason, extraManifest, NO, NULL, stillValid, error);
}

// `tolerant`: when the data still changes after every attempt, one more copy
// is taken as it comes and marked in its checklist: files written during the
// copy may be caught half-way. Only for the copy kept before a restore the
// user confirmed. *keptChanging (optional) says that a strict backup failed
// for this reason alone, so the caller can ask.
static NSString *hd_make_backup_tolerating(NSString *bundleID, NSString *container, NSString *reason,
                                           NSDictionary *extraManifest, BOOL tolerant, BOOL *keptChanging,
                                           BOOL (^stillValid)(NSString **error), NSString **error)
{
    if (keptChanging) *keptChanging = NO;
    if (!HDAppsSupportBundleIDValid(bundleID)) {
        if (error) *error = HDLocalized(@"The app identifier is not a valid bundle identifier");
        return nil;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    if (stillValid && !stillValid(error)) return nil;
    NSString *root = hd_app_backup_root_for_bundle(bundleID);
    if (!root.length) {
        if (error) *error = HDLocalized(@"Cannot locate the app backup folder");
        return nil;
    }
    [fm createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:nil];
    for (NSString *name in [fm contentsOfDirectoryAtPath:root error:nil])   // leftovers of interrupted runs
        if ([name hasPrefix:kBackupStagingPrefix]) [fm removeItemAtPath:[root stringByAppendingPathComponent:name] error:nil];

    NSString *staging = [root stringByAppendingPathComponent:
                         [kBackupStagingPrefix stringByAppendingString:NSUUID.UUID.UUIDString]];
    if (![fm createDirectoryAtPath:staging withIntermediateDirectories:NO attributes:nil error:nil]) {
        if (error) *error = HDLocalized(@"Cannot create the backup folder");
        return nil;
    }
    // Access first: without a token for the container, lstat of its parts can
    // report "no such file" and the backup would come out empty. An app's
    // data container always holds at least Library, so a container that
    // can't be listed, or seems to hold neither part, fails the backup.
    hd_grant(container);
    NSString *listError = nil;
    NSArray<NSString *> *top = hd_list(container, &listError);
    if (!top) {
        [fm removeItemAtPath:staging error:nil];
        if (error) *error = HDLocalizedFormat(@"HD Files has no access to the app's data right now (%@). Nothing was backed up; try again.",
                                              listError ?: @"no token");
        return nil;
    }
    BOOL group = HDAppsSupportIsGroupID(bundleID);
    NSArray<NSString *> *backupParts = HDAppsSupportBackupParts(bundleID);
    if (!group && ![top containsObject:@"Documents"] && ![top containsObject:@"Library"]) {
        [fm removeItemAtPath:staging error:nil];
        if (error) *error = HDLocalized(@"The app's data folder holds neither Documents nor Library, so there is nothing to back up.");
        return nil;
    }
    NSMutableArray *parts = [NSMutableArray new];
    NSMutableDictionary<NSString *, NSString *> *partHashes = [NSMutableDictionary new];
    NSMutableDictionary<NSString *, NSDictionary *> *partListings = [NSMutableDictionary new];
    NSMutableDictionary<NSString *, NSNumber *> *omittedSpecial = [NSMutableDictionary new];
    BOOL ok = YES;
    // A live app (or iOS on its behalf: launch snapshots, caches, an
    // extension) can write while the copy runs, most of all right after the
    // app was installed or opened. Each attempt must be snapshot-consistent;
    // when only the source moved, wait and try again, and log what changed
    // between attempts so a report names the files.
    static const NSUInteger kAttempts = 3;
    NSMutableDictionary<NSString *, NSDictionary *> *changedState = nil;
    BOOL takenWhileChanging = NO;
    // The user already saw three strict attempts fail before agreeing to a
    // tolerant copy: one more strict try, then the copy as it comes.
    const NSUInteger strictAttempts = tolerant ? 1 : kAttempts;
    for (NSUInteger attempt = 1; attempt <= strictAttempts + (tolerant ? 1 : 0); attempt++) {
        BOOL changed = NO;
        // The pass after the last strict attempt takes the copy as it comes.
        BOOL lenient = attempt > strictAttempts;
        ok = YES;
        // A part the app created since the last attempt belongs to this one:
        // with the first listing it was skipped and then counted as a change
        // in every attempt.
        NSArray<NSString *> *listedNow = attempt > 1 ? hd_list(container, NULL) : nil;
        if (listedNow) top = listedNow;
        if (error) *error = nil;
        [parts removeAllObjects]; [partHashes removeAllObjects];
        [partListings removeAllObjects]; [omittedSpecial removeAllObjects];
        for (NSString *name in [fm contentsOfDirectoryAtPath:staging error:nil])
            [fm removeItemAtPath:[staging stringByAppendingPathComponent:name] error:nil];
        NSMutableDictionary<NSString *, NSString *> *sourceStates = [NSMutableDictionary new];
        for (NSString *part in backupParts) {
            NSString *src = hd_part_path(container, part);
            struct stat st;
            if (!group && ![top containsObject:part]) continue;   // the app has none (decided from the container listing)
            if (!hd_stat(src, &st)) { ok = NO; if (error) *error = HDLocalizedFormat(@"Cannot access %@", part); break; }
            BOOL sourceExists = NO;
            NSString *sourceState = HDAppsSupportTreeSignature(src, YES, &sourceExists, error);
            if (!sourceState) { ok = NO; break; }
            sourceStates[part] = sourceState;
            NSString *stagedPart = [staging stringByAppendingPathComponent:part];
            NSUInteger omitted = 0;
            if (lenient ? !hd_copy_contents(src, stagedPart, error)
                        : !hd_copy_part_and_verify_noting(src, stagedPart, &omitted, &changed, error)) { ok = NO; break; }
            if (omitted) omittedSpecial[part] = @(omitted);
            BOOL stagedExists = NO;
            NSMutableDictionary<NSString *, NSString *> *listing = [NSMutableDictionary new];
            NSString *contentHash = HDAppsSupportTreeContentSignatureListing(stagedPart, &stagedExists, listing, error);
            if (!contentHash || !stagedExists) {
                ok = NO;
                if (error && !*error) *error = HDLocalized(@"Cannot hash the staged backup part");
                break;
            }
            partHashes[part] = contentHash;
            partListings[part] = listing;
            [parts addObject:part];
        }
        if (ok && lenient) {
            takenWhileChanging = YES;
            hd_log(@"app backup %@: taken while the data was changing; files written during the copy may be incomplete", bundleID);
            break;
        }
        if (ok) {
            for (NSString *part in backupParts) {
                NSString *src = hd_part_path(container, part);
                BOOL sourceExists = NO;
                NSString *sourceState = HDAppsSupportTreeSignature(src, YES, &sourceExists, error);
                NSString *before = sourceStates[part] ?: @"<missing>";
                if (!sourceState || ![before isEqualToString:sourceState]) {
                    ok = NO;
                    changed = sourceState != nil;
                    if (error && !*error) *error = HDLocalized(@"The app data changed while it was being backed up; no snapshot-consistent copy was made");
                    break;
                }
            }
        }
        if (ok || !changed) break;
        // Name what moved since the previous attempt failed the same way.
        NSMutableDictionary<NSString *, NSDictionary *> *now = [NSMutableDictionary new];
        for (NSString *part in backupParts) {
            NSDictionary *items = HDAppsSupportTreeIdentityItems(hd_part_path(container, part));
            if (items) now[part] = items;
        }
        if (changedState) {
            for (NSString *part in backupParts) {
                if (!changedState[part] || !now[part]) continue;
                NSUInteger total = 0;
                NSArray<NSString *> *lines = HDAppsSupportItemDifferences(changedState[part], now[part],
                                                                          @"removed", @"added", 10, &total);
                if (!total) continue;
                hd_log(@"app backup %@: %@ changed during the copy, %lu item(s):", bundleID, part, (unsigned long)total);
                for (NSString *line in lines) hd_log(@"  %@", line);
                if (total > lines.count) hd_log(@"  … and %lu more", (unsigned long)(total - lines.count));
            }
        }
        changedState = now;
        if (attempt < strictAttempts) {
            hd_log(@"app backup %@: the data changed during the copy (attempt %lu of %lu); trying again",
                   bundleID, (unsigned long)attempt, (unsigned long)strictAttempts);
            [NSThread sleepForTimeInterval:2.0 * attempt];
        } else if (attempt == strictAttempts) {
            if (tolerant) continue;   // one lenient pass follows
            if (keptChanging) *keptChanging = YES;
            if (error) *error = HDLocalized(@"The app kept changing its files while they were copied. Close it (swipe it away in the app switcher), wait a moment and try again");
        }
    }
    NSDate *created = NSDate.date;
    NSDateFormatter *fmt = [NSDateFormatter new];
    fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    fmt.dateFormat = @"yyyy-MM-dd HH.mm.ss";
    NSString *stamp = [fmt stringFromDate:created];
    NSString *final = [root stringByAppendingPathComponent:stamp];
    NSUInteger sequence = 1;
    for (NSUInteger n = 2; [fm fileExistsAtPath:final]; n++) {
        sequence = n;
        final = [root stringByAppendingPathComponent:[NSString stringWithFormat:@"%@ (%lu)", stamp, (unsigned long)n]];
    }
    NSMutableDictionary *manifest = [NSMutableDictionary dictionaryWithDictionary:extraManifest ?: @{}];
    [manifest addEntriesFromDictionary:@{ @"Complete": @YES, @"BundleID": bundleID, @"Created": created,
                                          @"Parts": parts, @"PartHashes": partHashes,
                                          @"Reason": reason ?: @"", @"Format": @1,
                                          @"Sequence": @(sequence) }];
    // Sockets, pipes and device files hold no data and are never copied.
    if (omittedSpecial.count) manifest[@"OmittedSpecialFiles"] = omittedSpecial;
    if (group) manifest[@"Kind"] = @"AppGroup";
    if (takenWhileChanging) manifest[kBackupTakenWhileChanging] = @YES;
    if (ok) {
        // Diagnostics only: a backup without its listing is still complete.
        NSError *listingError = nil;
        NSData *listingData = [NSPropertyListSerialization dataWithPropertyList:partListings
                                                                         format:NSPropertyListBinaryFormat_v1_0
                                                                        options:0 error:&listingError];
        if (!listingData || ![listingData writeToFile:[staging stringByAppendingPathComponent:kBackupListing]
                                              options:NSDataWritingAtomic error:&listingError])
            hd_log(@"app backup %@: file listing not written (%@)", bundleID, listingError.localizedDescription ?: @"?");
    }
    if (ok && ![manifest writeToFile:[staging stringByAppendingPathComponent:kBackupManifest] atomically:YES]) {
        ok = NO;
        if (error) *error = HDLocalized(@"Cannot write the backup manifest");
    }
    BOOL published = NO;
    if (ok) {
        if (stillValid && !stillValid(error)) ok = NO;
    }
    if (ok) {
        if (rename(staging.fileSystemRepresentation, final.fileSystemRepresentation) != 0) {
            ok = NO;
            if (error) *error = HDLocalizedFormat(@"Cannot finish the backup (errno %d)", errno);
        } else {
            published = YES;
            NSString *validationError = nil;
            if (!hd_validate_backup(final, bundleID, NO, NULL, NULL, NULL, &validationError) ||
                (stillValid && !stillValid(&validationError))) {
                ok = NO;
                if (error) *error = validationError ?: HDLocalized(@"The app container changed while the backup was being finalized");
            }
        }
    }
    if (!ok) {
        [fm removeItemAtPath:published ? final : staging error:nil];
        hd_log(@"app backup %@: FAILED (%@)", bundleID, error && *error ? *error : @"?");
        return nil;
    }
    hd_log(@"app backup %@ -> %@ (%@)", bundleID, final.lastPathComponent, [parts componentsJoinedByString:@", "]);
    return final;
}

#pragma mark - Import as Backup

static NSString *const kBackupReasonImported = @"Imported";

static NSString *hd_make_app_backup_tolerating(NSString *bundleID, NSString *container, dev_t expectedDevice,
                                               ino_t expectedInode, NSString *reason, BOOL tolerant,
                                               BOOL *keptChanging, NSString **error)
{
    return hd_make_backup_tolerating(bundleID, container, reason, nil, tolerant, keptChanging, ^BOOL(NSString **validationError) {
        return hd_validate_container(container, bundleID, expectedDevice, expectedInode, validationError);
    }, error);
}

static NSString *hd_make_app_backup(NSString *bundleID, NSString *container, dev_t expectedDevice,
                                    ino_t expectedInode, NSString *reason, NSString **error)
{
    return hd_make_app_backup_tolerating(bundleID, container, expectedDevice, expectedInode, reason, NO, NULL, error);
}

#pragma mark - App Groups

// An App Group folder as an item that backs up and restores like an app:
// nil unless the folder exists and still carries `groupID`. Measures it.
static HDAppItem *hd_group_item(NSString *folder, NSString *groupID)
{
    struct stat st;
    if (!hd_stat(folder, &st) && !(hd_grant(folder) && hd_stat(folder, &st))) return nil;
    if (!S_ISDIR(st.st_mode)) return nil;
    NSString *label = hd_container_label(folder);
    if (![label isEqualToString:groupID]) {
        if (label.length) hd_log(@"app groups: %@ is now %@, not %@; skipped", folder.lastPathComponent, label, groupID);
        return nil;
    }
    HDAppItem *group = [HDAppItem new];
    group.container = folder;
    group.bundleID = groupID;
    group.name = groupID;
    group.isGroup = YES;
    group.hasAccess = YES;
    group.hasIdentity = YES;
    group.containerDevice = st.st_dev;
    group.containerInode = st.st_ino;
    unsigned long long bytes = 0;
    group.sizeKnown = hd_measure_tree(folder, nil, &bytes) == HDMeasureResultKnown;
    group.bytes = bytes;
    group.backups = hd_app_backups(groupID);
    return group;
}

// The group identifiers whose names tie them to `bundleID`, from the apps'
// records (no folder is opened): closest first.
static NSArray<NSString *> *hd_group_ids_for_app(NSString *bundleID)
{
    NSMutableDictionary<NSString *, NSNumber *> *relations = [NSMutableDictionary new];
    for (NSString *groupID in hd_ls_group_folders().allValues) {
        NSInteger relation = HDAppsSupportGroupRelation(groupID, bundleID);
        if (relation > 0) relations[groupID] = @(relation);
    }
    return [relations.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        NSComparisonResult r = [relations[b] compare:relations[a]];
        return r != NSOrderedSame ? r : [a compare:b];
    }];
}

// The App Group folders for those identifiers that exist now. Off the main
// thread: it can read the LaunchServices database again, and measures.
static NSArray<HDAppItem *> *hd_group_items(NSArray<NSString *> *groupIDs)
{
    hd_load_display_names();
    NSDictionary<NSString *, NSString *> *folders = hd_ls_group_folders();
    NSMutableArray<HDAppItem *> *out = [NSMutableArray new];
    for (NSString *groupID in groupIDs) {
        for (NSString *folder in [folders keysOfEntriesPassingTest:^BOOL(NSString *__unused key, NSString *value, BOOL *__unused stop) {
                 return [value isEqualToString:groupID]; }].allObjects) {
            HDAppItem *group = hd_group_item(folder, groupID);
            if (!group) continue;
            [out addObject:group];
            break;
        }
    }
    return out;
}

#pragma mark - Shortcuts

static void hd_restore_backup(HDAppItem *app, NSString *backup, NSDictionary<NSString *, NSString *> *accepted,
                              BOOL tolerateChanging, BOOL *keptChanging,
                              BOOL *restored, NSString **title, NSString **message);
static NSDictionary<NSString *, NSString *> *hd_backup_edited_parts(NSString *backup, NSString *bundleID, NSDictionary **approved,
                                                                    NSDictionary<NSString *, NSString *> **details, NSString **error);

// The data container of an app, from the LaunchServices database (no scan:
// a shortcut may run with nobody there to answer the full-scan question).
// The identity read here pins the folder for the action that follows.
// `extensions`: also the container of an app extension, which the Cache
// Cleaner lists (and copies the identifier of) like an app.
static NSString *hd_shortcut_app_container(NSString *bundleID, BOOL extensions, dev_t *device, ino_t *inode, NSString **error)
{
    if (!HDAppsSupportBundleIDValid(bundleID)) {
        if (error) *error = HDLocalized(@"The app identifier is not a valid bundle identifier");
        return nil;
    }
    if ([bundleID isEqualToString:NSBundle.mainBundle.bundleIdentifier]) {
        if (error) *error = HDLocalized(@"HD Files' own data can't be cleaned or backed up with this action.");
        return nil;
    }
    if (!hd_display_names_loaded()) hd_load_display_names();
    NSString *home = [NSHomeDirectory() stringByResolvingSymlinksInPath];
    NSString *found = nil, *stale = nil;
    struct stat st;
    for (NSString *path in hd_ls_container_paths(nil)) {
        BOOL app = [path hasPrefix:@"/private/var/mobile/Containers/Data/Application/"];
        BOOL extension = extensions && [path hasPrefix:@"/private/var/mobile/Containers/Data/PluginKitPlugin/"];
        if (!app && !extension) continue;
        if (![hd_bundle_id_for_container(path) isEqualToString:bundleID]) continue;
        if ([[path stringByResolvingSymlinksInPath] isEqualToString:home]) continue;   // never HD Files itself
        // The database also remembers folders of earlier installs: the one
        // that still exists is the app's.
        if (hd_grant(path) && hd_stat(path, &st) && S_ISDIR(st.st_mode)) { found = path; break; }
        stale = path;
    }
    if (!found) {
        hd_log(@"shortcut: no data container for %@ (%@)", bundleID,
               stale ? [@"gone or not accessible: " stringByAppendingString:stale] : @"not in the app database");
        if (error) *error = stale ? HDLocalized(@"The app container no longer exists or is not a directory")
                                  : HDLocalized(@"No app with this identifier was found. Use Copy Bundle ID in Apps or Cache Cleaner to get it.");
        return nil;
    }
    *device = st.st_dev;
    *inode = st.st_ino;
    // The folder's own identifier has to agree with the database.
    return hd_validate_container(found, bundleID, st.st_dev, st.st_ino, error) ? found : nil;
}

HDShortcutResult *hd_shortcut_clean_caches(NSString *bundleID)
{
    HDShortcutResult *refusal = hd_shortcut_refusal(YES);
    if (refusal) return refusal;
    return hd_shortcut_perform([@"clean caches of " stringByAppendingString:bundleID ?: @"?"], HDShortcutGateDelete, ^HDShortcutResult *{
        dev_t device = 0;
        ino_t inode = 0;
        NSString *error = nil;
        NSString *container = hd_shortcut_app_container(bundleID, YES, &device, &inode, &error);
        if (!container) return hd_shortcut_failure(error);
        unsigned long long freed = 0;
        BOOL allRemoved = YES;
        // What the Cache Cleaner clears for an app: Library/Caches and tmp.
        for (NSString *relative in @[@"Library/Caches", @"tmp"]) {
            // Again before each folder: the app may have been removed meanwhile.
            if (!hd_validate_container(container, bundleID, device, inode, &error)) return hd_shortcut_failure(error);
            if (!hd_purge_contents([container stringByAppendingPathComponent:relative], &freed)) allRemoved = NO;
        }
        if (!allRemoved) hd_log(@"shortcut: some cache items of %@ could not be removed", bundleID);
        // Nothing freed and something refused: not a success. A partly
        // cleaned cache is one (files an app holds open stay, as in the app).
        if (!allRemoved && !freed) return hd_shortcut_failure(HDLocalized(@"Some items could not be removed (see Log)"));
        HDShortcutResult *result = [HDShortcutResult new];
        result.ok = YES;
        result.path = container;
        result.bytes = freed;
        return result;
    });
}

HDShortcutResult *hd_shortcut_backup_app(NSString *bundleID)
{
    HDShortcutResult *refusal = hd_shortcut_refusal(NO);
    if (refusal) return refusal;
    return hd_shortcut_perform([@"back up " stringByAppendingString:bundleID ?: @"?"], HDShortcutGateChange, ^HDShortcutResult *{
        dev_t device = 0;
        ino_t inode = 0;
        NSString *error = nil;
        NSString *container = hd_shortcut_app_container(bundleID, NO, &device, &inode, &error);
        if (!container) return hd_shortcut_failure(error);
        NSString *backup = hd_make_app_backup(bundleID, container, device, inode, nil, &error);
        if (!backup) return hd_shortcut_failure(error);
        HDShortcutResult *result = [HDShortcutResult new];
        result.ok = YES;
        result.path = backup;
        return result;
    });
}

// The folder that carries `groupID` now, from the LaunchServices database (no
// scan, and nothing is measured: a shortcut should not wait for that).
static NSString *hd_shortcut_group_folder(NSString *groupID, dev_t *device, ino_t *inode, NSString **error)
{
    if (!HDAppsSupportIsGroupID(groupID)) {
        if (error) *error = HDLocalized(@"This is not an App Group identifier. Group identifiers start with group., for example group.com.example.app.");
        return nil;
    }
    hd_load_display_names();
    NSDictionary<NSString *, NSString *> *folders = hd_ls_group_folders();
    for (NSString *folder in [folders.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        if (![folders[folder] isEqualToString:groupID]) continue;
        struct stat st;
        if (!(hd_grant(folder) && hd_stat(folder, &st)) || !S_ISDIR(st.st_mode)) continue;
        // The folder's own identifier has to agree with the database.
        if (![hd_container_label(folder) isEqualToString:groupID]) continue;
        *device = st.st_dev;
        *inode = st.st_ino;
        return folder;
    }
    hd_log(@"shortcut: no folder for the App Group %@", groupID);
    if (error) *error = HDLocalized(@"No App Group with this identifier was found. Use Copy Identifier in Apps → App Groups… to get it.");
    return nil;
}

HDShortcutResult *hd_shortcut_backup_group(NSString *groupID)
{
    HDShortcutResult *refusal = hd_shortcut_refusal(NO);
    if (refusal) return refusal;
    return hd_shortcut_perform([@"back up " stringByAppendingString:groupID ?: @"?"], HDShortcutGateChange, ^HDShortcutResult *{
        dev_t device = 0;
        ino_t inode = 0;
        NSString *error = nil;
        NSString *folder = hd_shortcut_group_folder(groupID, &device, &inode, &error);
        if (!folder) return hd_shortcut_failure(error);
        NSString *backup = hd_make_app_backup(groupID, folder, device, inode, nil, &error);
        if (!backup) return hd_shortcut_failure(error);
        HDShortcutResult *result = [HDShortcutResult new];
        result.ok = YES;
        result.path = backup;
        return result;
    });
}

// Restores one of HD Files' own backups, named by its folder (as List App
// Backups gives it), into the app or App Group it belongs to. The same restore
// as in the app, with its safety backup and rollback. What the app asks about
// first, a shortcut can't answer: such a backup is refused here.
HDShortcutResult *hd_shortcut_restore_backup(NSString *backupPath)
{
    HDShortcutResult *refusal = hd_shortcut_refusal(NO);
    if (refusal) return refusal;
    NSString *backup = [backupPath isKindOfClass:NSString.class] ? backupPath.stringByStandardizingPath : @"";
    return hd_shortcut_perform([@"restore backup " stringByAppendingString:backup], HDShortcutGateChange, ^HDShortcutResult *{
        // AppBackups/<identifier>/<backup>: the identifier is the folder above.
        NSString *identifier = backup.stringByDeletingLastPathComponent.lastPathComponent;
        if (!backup.isAbsolutePath || !HDAppsSupportBundleIDValid(identifier) || !hd_backup_root_child(backup, identifier))
            return hd_shortcut_failure(HDLocalized(@"This is not the folder of an app backup. List App Backups gives the folders that can be restored."));
        NSString *error = nil;
        BOOL verified = NO;
        if (!hd_validate_backup(backup, identifier, YES, NULL, NULL, &verified, &error))
            return hd_shortcut_failure(HDLocalizedFormat(@"The backup is not safe to restore (%@). Nothing was changed.", error ?: HDLocalized(@"invalid manifest")));
        NSDictionary *approved = nil;
        NSDictionary *edited = verified ? hd_backup_edited_parts(backup, identifier, &approved, NULL, &error) : nil;
        if (verified && !edited)
            return hd_shortcut_failure(HDLocalizedFormat(@"The backup is not safe to restore (%@). Nothing was changed.", error ?: HDLocalized(@"see Log")));
        if (!verified || edited.count) {
            hd_log(@"shortcut: backup %@ of %@ is %@; left to the app", backup.lastPathComponent, identifier,
                   verified ? @"edited" : @"unverified");
            return hd_shortcut_failure(HDLocalized(@"This backup is unverified or was changed after it was made. Restore it in HD Files, which shows what is different and asks first."));
        }
        BOOL group = HDAppsSupportIsGroupID(identifier);
        dev_t device = 0;
        ino_t inode = 0;
        NSString *container = group ? hd_shortcut_group_folder(identifier, &device, &inode, &error)
                                    : hd_shortcut_app_container(identifier, NO, &device, &inode, &error);
        if (!container) return hd_shortcut_failure(error);
        HDAppItem *app = [HDAppItem new];
        app.container = container;
        app.bundleID = identifier;
        app.name = group ? identifier : (hd_display_name(identifier) ?: identifier);
        app.isGroup = group;
        app.hasAccess = YES;
        app.hasIdentity = YES;
        app.containerDevice = device;
        app.containerInode = inode;
        app.backups = @[];
        BOOL restored = NO;
        NSString *title = nil, *message = nil;
        // Nobody is there to confirm a copy taken while the app writes: strict.
        hd_restore_backup(app, backup, nil, NO, NULL, &restored, &title, &message);
        if (!restored) return hd_shortcut_failure(message ?: title);
        HDShortcutResult *result = [HDShortcutResult new];
        result.ok = YES;
        result.path = container;
        return result;
    });
}

HDShortcutResult *hd_shortcut_list_backups(NSString *identifier)
{
    return hd_shortcut_perform([@"list backups of " stringByAppendingString:identifier ?: @"?"], HDShortcutGateRead, ^HDShortcutResult *{
        // An app's or a group's identifier; the app need not be installed.
        if (!HDAppsSupportBundleIDValid(identifier))
            return hd_shortcut_failure(HDLocalized(@"The app identifier is not a valid bundle identifier"));
        NSMutableArray<NSString *> *paths = [NSMutableArray new];
        for (NSDictionary *backup in hd_app_backups(identifier))   // newest first, as the app lists them
            if ([backup[@"path"] isKindOfClass:NSString.class]) [paths addObject:backup[@"path"]];
        HDShortcutResult *result = [HDShortcutResult new];
        result.ok = YES;
        result.paths = paths;
        return result;
    });
}

static BOOL hd_dir_size_cancellable(NSString *dir, NSString *taskID, HDScanCancellation *cancellation,
                                     unsigned long long *sizeOut, BOOL *completeOut)
{
    if (completeOut) *completeOut = NO;
    if (sizeOut) *sizeOut = 0;
    if (cancellation.isCancelled) return NO;
    unsigned long long total = 0;
    HDMeasureResult result = hd_measure_tree_resumable(dir, @"apps", taskID, cancellation, &total, ^(void (^work)(void)) { hd_scan_read(work); });
    if (result == HDMeasureResultCancelled) return NO;
    if (sizeOut) *sizeOut = total;
    if (completeOut) *completeOut = result != HDMeasureResultLimited;
    return YES;
}


- (NSDictionary *)snapshotRows:(NSArray<HDAppItem *> *)rows note:(NSString *)note
{
    NSMutableArray *saved = [NSMutableArray new];
    for (HDAppItem *item in rows) {
        NSMutableDictionary *encoded = [HDScanEncode(item, @[@"container", @"bundleID", @"name", @"bytes", @"sizeKnown", @"hasAccess", @"hasIdentity", @"containerDevice", @"containerInode", @"installState"]) mutableCopy];
        [saved addObject:encoded];
    }
    return @{@"rows": saved, @"note": note ?: @""};
}

- (void)storeIconsChanged:(NSNotification *)note { (void)note; hd_reload_visible_rows(self.tableView); }

- (void)scanTaskChanged:(NSNotification *__unused)notification
{
    if (_busy && !_scanning && !_scanTask.running) return; // preserve mutation progress
    NSDictionary *result = _scanTask.result;
    BOOL resultChanged = result && result != _shownScanResult;
    if (resultChanged) {
        // The result rows carry no backups. Keep the ones the list already
        // knew until refreshBackups reads them again: otherwise the Backed Up
        // filter empties the list after every rescan and fills it again.
        NSMutableDictionary<NSString *, NSArray *> *knownBackups = [NSMutableDictionary new];
        for (HDAppItem *old in _apps)
            if (old.bundleID.length && old.backups.count) knownBackups[old.bundleID] = old.backups;
        NSMutableArray *rows = [NSMutableArray new];
        for (id encoded in [result[@"rows"] isKindOfClass:NSArray.class] ? result[@"rows"] : @[]) {
            if (![encoded isKindOfClass:NSDictionary.class]) continue;
            HDAppItem *item = [HDAppItem new];
            HDScanDecode(item, encoded, @[@"container", @"bundleID", @"name"], @[@"bytes", @"sizeKnown", @"hasAccess", @"hasIdentity", @"containerDevice", @"containerInode", @"installState"]);
            item.backups = (item.bundleID.length ? knownBackups[item.bundleID] : nil) ?: @[];
            [rows addObject:item];
        }
        _apps = rows;
        _shownScanResult = result;
        [self rebuildVisibleApps];
    }
    _scanning = _scanTask.running;
    _fraction = _scanning && !_scanTask.paused ? _scanTask.fraction : -1;
    _status = _scanning ? (_scanTask.paused ? HDLocalized(@"Scan paused") :
        (_scanTask.status.length ? HDLocalized(_scanTask.status) : HDLocalized(@"Scan queued; previous results kept"))) :
        (_scanTask.status.length ? HDLocalized(_scanTask.status) : ([result[@"note"] isKindOfClass:NSString.class] ? result[@"note"] : nil));
    NSString *prompt = nil;
    if (_scanTask.finishedAt) {
        NSString *date = [NSDateFormatter localizedStringFromDate:_scanTask.finishedAt dateStyle:NSDateFormatterShortStyle timeStyle:NSDateFormatterShortStyle];
        prompt = HDLocalizedFormat(@"Last scanned %@ · Pull to refresh", date);
    }
    _busy = _scanning;
    if (_scanTask.persistenceFailed) prompt = HDLocalized(@"Could not save scan state. Keep HD Files open.");
    // The iPad's tab bar sits where the prompt is drawn: the list shows it then.
    BOOL covered = hd_tab_bar_covers_prompt(self);
    if (covered) self.navigationItem.prompt = nil;
    else if (prompt) self.navigationItem.prompt = prompt;
    _listNote = covered ? prompt : nil;
    if (!_scanning) [self.refreshControl endRefreshing];
    [self.tableView reloadData];
    NSMutableArray *buttons = [NSMutableArray arrayWithObject:[self sortButton]];
    if (_scanTask.running || _scanTask.userPaused) {
        [buttons insertObject:[[UIBarButtonItem alloc] initWithTitle:HDLocalized(_scanTask.running ? @"Pause Scan" : @"Resume Scan")
            style:UIBarButtonItemStylePlain target:self action:@selector(toggleScan)] atIndex:0];
    }
    self.navigationItem.rightBarButtonItems = buttons;
    if (self.navigationController) hd_set_tab_busy(self.navigationController, HDLocalizedNullable(@"Apps"), !_scanTask.running ? HDTabBusyNone : hd_scan_task_waiting(_scanTask) ? HDTabBusyWaiting : HDTabBusyRunning);
    if (resultChanged && !_scanning && (self.view.window || _restoreBundleID)) [self refreshBackups];
}

- (void)toggleScan
{
    if (_scanTask.running) [_scanTask pause];
    else { _resumeScan = YES; [self scan]; }
}

- (void)dealloc
{
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    _fraction = -1;
    self.title = HDLocalizedNullable(@"Apps");
    if (hd_prism_enabled()) {
        hd_prism_install_background(self);
        self.tableView.backgroundColor = [UIColor clearColor];
    }
    UISearchController *search = [[UISearchController alloc] initWithSearchResultsController:nil];
    search.searchResultsUpdater = self;
    search.obscuresBackgroundDuringPresentation = NO;
    search.searchBar.placeholder = HDLocalizedNullable(@"Search apps");
    self.navigationItem.rightBarButtonItem = [self sortButton];
    self.navigationItem.searchController = search;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;
    self.tableView.tableHeaderView = hd_device_header(self.view.bounds.size.width);
    self.tableView.sectionHeaderTopPadding = 0;   // the device header already leaves space
    self.refreshControl = [UIRefreshControl new];
    [self.refreshControl addTarget:self action:@selector(userRefresh) forControlEvents:UIControlEventValueChanged];
    _scanTask = [HDScanTask taskNamed:@"apps"];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(scanTaskChanged:) name:HDScanTaskChangedNotification object:_scanTask];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(storeIconsChanged:) name:HDStoreIconsChangedNotification object:nil];
    // A resized iPad window moves the tab bar between top and bottom, and
    // with it the place for the "Last scanned" line.
    [self registerForTraitChanges:@[UITraitHorizontalSizeClass.class]
                      withHandler:^(__kindof id<UITraitEnvironment> environment, UITraitCollection *__unused previous) {
        [environment scanTaskChanged:nil];
    }];
    [self scanTaskChanged:nil];
    if (!_scanTask.running && !_scanTask.userPaused && (!_scanTask.result || _scanTask.interrupted)) {
        _resumeScan = _scanTask.interrupted;
        [self scan];
    }
}

// Pull to refresh: rescan the containers instead of reusing the shared scan,
// and look for the app name database again if it wasn't found before.
- (void)userRefresh
{
    hd_enumerate_invalidate();
    hd_display_names_reset_miss();
    [self scan];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self scanTaskChanged:nil];
    // A kept or restored list older than 10 minutes rescans on its own (the
    // old list stays visible meanwhile); pull to refresh rescans any time.
    NSDate *finished = _scanTask.finishedAt;
    if (!_scanning && !_busy && !_scanTask.running && !_scanTask.userPaused && finished && -finished.timeIntervalSinceNow > 600.0) {
        [self scan];
        return;
    }
    if (!_scanning && _apps) [self refreshBackups];
}


- (void)refreshBackups
{
    _refreshingBackups = YES;
    NSArray<HDAppItem *> *apps = _apps;
    NSUInteger generation = _scanGeneration;
    dispatch_async(hd_io(), ^{
        NSMutableArray *lists = [NSMutableArray arrayWithCapacity:apps.count];
        for (HDAppItem *app in apps) [lists addObject:app.bundleID.length ? hd_app_backups(app.bundleID) : @[]];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self->_scanGeneration || self->_scanning) return;
            self->_refreshingBackups = NO;
            BOOL changed = NO;
            for (NSUInteger i = 0; i < apps.count; i++) {
                if ([apps[i].backups isEqualToArray:lists[i]]) continue;
                apps[i].backups = lists[i];
                changed = YES;
            }
            if (changed) {
                [self rebuildVisibleApps];
                [self.tableView reloadData];
            }
            [self offerPendingRestore];
        });
    });
}

- (void)setBusy:(BOOL)busy status:(NSString *)status
{
    _busy = busy;
    _status = status;
    _fraction = -1;
    [self.tableView reloadData];
}

// Watchdog for the app scan: each step records what it's doing; a timer logs
// any step that stays unchanged for 10 s, so a hang shows up in the Log.
static NSObject *gAppScanStepLock;
static NSString *gAppScanStep;
static CFAbsoluteTime gAppScanStepAt;
static NSUInteger gAppScanStepSerial;

static void HDAppScanStep(NSString *step)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gAppScanStepLock = [NSObject new]; });
    @synchronized (gAppScanStepLock) {
        gAppScanStep = [step copy];
        gAppScanStepAt = CFAbsoluteTimeGetCurrent();
        gAppScanStepSerial++;
    }
}

static void HDAppScanWatch(HDScanCancellation *cancellation, NSUInteger lastSerial, NSUInteger reported)
{
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *step = nil;
        NSUInteger serial = 0;
        double age = 0;
        @synchronized (gAppScanStepLock) {
            step = gAppScanStep;
            serial = gAppScanStepSerial;
            age = CFAbsoluteTimeGetCurrent() - gAppScanStepAt;
        }
        if (!step) return;   // scan finished
        NSUInteger nowReported = serial == lastSerial ? reported : 0;
        if (age >= 10 && nowReported < 6) {
            hd_log(@"app scan: still %@ after %.0f s%@", step, age, cancellation.isCancelled ? @" (screen left)" : @"");
            nowReported++;
        }
        HDAppScanWatch(cancellation, serial, nowReported);
    });
}

- (void)scan
{
    // Refresh supersedes a scan; navigating away does not cancel it.
    HDScanCancellation *cancellation = [HDScanCancellation new];
    NSUInteger taskGeneration = [_scanTask beginFresh:!_resumeScan cancel:^{ [cancellation cancel]; }];
    _resumeScan = NO;
    if (!taskGeneration) return;
    NSString *taskID = _scanTask.identifier;
    _scanCancellation = cancellation;
    NSUInteger generation = ++_scanGeneration;
    _scanning = YES;
    _refreshingBackups = NO;
    [self setBusy:YES status:HDLocalizedNullable(@"Scan queued; previous results kept")];
    NSString *home = [NSHomeDirectory() stringByResolvingSymlinksInPath];
    dispatch_async(hd_scan_queue(), ^{
        if (cancellation.isCancelled) return;
        HDAppScanStep(@"finding app containers");
        HDAppScanWatch(cancellation, 0, 0);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self->_scanTask progress:HDLocalized(@"Finding apps…") generation:taskGeneration];
        });
        CFAbsoluteTime scanStarted = CFAbsoluteTimeGetCurrent();
        NSArray *containers = hd_enumerate(@"/private/var/mobile/Containers/Data/Application", 0, cancellation,
            ^(int64_t done, int64_t total, NSUInteger __unused f) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (generation != self->_scanGeneration || cancellation.isCancelled) return;
                    self->_status = HDLocalizedFormat(@"Finding apps… %lld%%", total ? (long long)(done * 100 / total) : 0);
                    [self->_scanTask progress:self->_status fraction:total ? (float)((double)done / (double)total) : 0 generation:taskGeneration];
                [self.tableView reloadData];
                });
            });
        if (!cancellation.isCancelled && !hd_display_names_loaded()) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (generation != self->_scanGeneration || cancellation.isCancelled) return;
                self->_status = HDLocalized(@"Reading app names…");
                [self->_scanTask progress:self->_status generation:taskGeneration];
                [self.tableView reloadData];
            });
            HDAppScanStep(@"reading app names");
            CFAbsoluteTime namesStarted = CFAbsoluteTimeGetCurrent();
            hd_load_display_names();
            hd_log(@"app scan: app names %@ in %.1f s", hd_display_names_loaded() ? @"loaded" : @"not loaded",
                   CFAbsoluteTimeGetCurrent() - namesStarted);
        }
        if (containers) hd_log(@"app scan: %lu containers found in %.1f s; measuring", (unsigned long)containers.count,
                               CFAbsoluteTimeGetCurrent() - scanStarted);
        if (!containers && !cancellation.isCancelled) hd_log(@"app scan: container enumeration failed; see the preceding enumerate log");
        else if (containers && containers.count == 0) hd_log(@"app scan: enumeration returned no container paths; check the base path and inode bound");
        NSMutableArray<HDAppItem *> *apps = [NSMutableArray new];
        NSMutableArray<NSString *> *refused = [NSMutableArray new];
        NSUInteger i = 0, missingLabels = 0, limited = 0, sizeLimited = 0;
        NSUInteger installCounts[3] = {0}, installNotes = 0;
        NSMutableDictionary<NSString *, NSNumber *> *installReasons = [NSMutableDictionary new];
        NSMutableArray<HDAppItem *> *refusedBundles = [NSMutableArray new];
        for (NSString *c in containers) {
            if (cancellation.isCancelled) { HDAppScanStep(nil); return; }
            i++;
            if ([[c stringByResolvingSymlinksInPath] isEqualToString:home]) continue;  // ourselves
            dispatch_async(dispatch_get_main_queue(), ^{
                if (generation != self->_scanGeneration || cancellation.isCancelled) return;
                self->_status = HDLocalizedFormat(@"Measuring %lu/%lu…", (unsigned long)i, (unsigned long)containers.count);
                [self->_scanTask progress:self->_status fraction:(float)((double)i / (double)containers.count) generation:taskGeneration];
                [self.tableView reloadData];
            });
            NSString *shortName = c.lastPathComponent;
            HDAppScanStep([NSString stringWithFormat:@"getting access to %@ (%lu/%lu)", shortName, (unsigned long)i, (unsigned long)containers.count]);
            BOOL granted = hd_grant(c);
            if (!granted) {
                [refused addObject:[NSString stringWithFormat:@"%@ (%@)", c.lastPathComponent,
                                    hd_bundle_id_for_container(c) ?: @"unknown app"]];
            }
            HDAppScanStep([NSString stringWithFormat:@"reading the identifier of %@", shortName]);
            NSString *bid = hd_container_label(c);
            if (!bid.length) {
                missingLabels++;
                if (missingLabels <= 3) hd_log(@"app scan: no container identifier for %@", c);
            }
            struct stat identity;
            BOOL validBundle = HDAppsSupportBundleIDValid(bid);
            BOOL hasIdentity = validBundle && hd_stat(c, &identity) && S_ISDIR(identity.st_mode);
            if (!granted || !validBundle || !hasIdentity) limited++;
            HDAppItem *app = [HDAppItem new];
            app.container = c;
            app.bundleID = bid;
            app.hasAccess = granted;
            app.hasIdentity = hasIdentity;
            app.containerDevice = hasIdentity ? identity.st_dev : 0;
            app.containerInode = hasIdentity ? identity.st_ino : 0;
            if (bid.length) (void)hd_app_icon(bid);   // warm the icon off the main thread
            app.name = bid.length ? (hd_display_name(bid) ?: bid)
                                  : HDLocalizedFormat(@"Unknown container (%@)", c.lastPathComponent);
            app.bytes = 0;
            app.sizeKnown = NO;
            unsigned long long appSize = 0;
            BOOL sizeKnown = NO;
            HDAppScanStep([NSString stringWithFormat:@"measuring %@ (%@)", shortName, bid ?: @"no identifier"]);
            if (granted && hasIdentity && !hd_dir_size_cancellable(c, taskID, cancellation, &appSize, &sizeKnown)) { HDAppScanStep(nil); return; }
            app.bytes = appSize;
            app.sizeKnown = sizeKnown;
            if (granted && hasIdentity && !sizeKnown) sizeLimited++;
            // Not read here: the result rows don't carry backups, and
            // refreshBackups reads them for the list once the scan is shown.
            app.backups = @[];
            NSString *why = nil;
            app.installState = bid.length ? hd_app_install_state(bid, &why) : HDInstallUnknown;
            installCounts[app.installState]++;
            NSString *reasonKind = [why componentsSeparatedByString:@":"].firstObject ?: @"no identifier";
            if ([reasonKind isEqualToString:@"refused"]) [refusedBundles addObject:app];
            installReasons[reasonKind] = @([installReasons[reasonKind] unsignedIntegerValue] + 1);
            // Every offloaded app (there are few, and they're the claim to check),
            // and a few of the unknown ones.
            if (app.installState == HDInstallOffloaded || (app.installState == HDInstallUnknown && installNotes < 6)) {
                if (app.installState == HDInstallUnknown) installNotes++;
                hd_log(@"install state: %@: %@", bid ?: c.lastPathComponent, why ?: @"no identifier");
            }
            [apps addObject:app];
        }
        HDAppScanStep(nil);
        if (cancellation.isCancelled) return;
        // Offloaded apps' placeholder bundles can be read while installed
        // apps' bundles refuse: once a placeholder was read on this device, a
        // refused bundle is an installed app.
        if (installCounts[HDInstallOffloaded] && refusedBundles.count) {
            for (HDAppItem *app in refusedBundles) app.installState = HDInstallInstalled;
            installCounts[HDInstallInstalled] += refusedBundles.count;
            installCounts[HDInstallUnknown] -= refusedBundles.count;
            hd_log(@"install state: %lu refused bundles counted as installed (offloaded placeholders are readable here)",
                   (unsigned long)refusedBundles.count);
        }
        hd_log(@"app scan: %lu apps measured in %.1f s", (unsigned long)apps.count, CFAbsoluteTimeGetCurrent() - scanStarted);
        hd_log(@"app scan: %lu installed, %lu offloaded, %lu unknown", (unsigned long)installCounts[HDInstallInstalled],
               (unsigned long)installCounts[HDInstallOffloaded], (unsigned long)installCounts[HDInstallUnknown]);
        NSMutableArray *reasonParts = [NSMutableArray new];
        for (NSString *kind in [installReasons keysSortedByValueUsingSelector:@selector(compare:)].reverseObjectEnumerator)
            [reasonParts addObject:[NSString stringWithFormat:@"%@ %@", installReasons[kind], kind]];
        if (reasonParts.count) hd_log(@"install state by reason: %@", [reasonParts componentsJoinedByString:@", "]);
        if (refused.count) hd_log(@"app scan: %lu containers refused access: %@", (unsigned long)refused.count,
                                  [refused componentsJoinedByString:@", "]);
        [apps sortUsingComparator:^NSComparisonResult(HDAppItem *a, HDAppItem *b) {
            return a.bytes > b.bytes ? NSOrderedAscending : (a.bytes < b.bytes ? NSOrderedDescending : NSOrderedSame);
        }];
        NSString *note = nil;
        if (!hd_engine_available()) note = HDLocalized(@"The bookmark service didn't answer, so HD Files can't open other apps' folders. See Log for the reason.");
        else if (!containers && hd_full_scan_was_declined()) note = HDLocalized(@"Apps aren't listed yet: this needs a scan of all files. Pull down to start it.");
        else if (!containers) note = HDLocalized(@"Container enumeration failed. See Log for the statfs/inode reason.");
        else if (!containers.count) note = HDLocalized(@"No app containers were found. Refresh, and check Log for the enumeration reason.");
        else if (limited || sizeLimited) note = HDLocalizedFormat(@"%lu containers · %lu with limited access, identity, size, or no identifier. See Log.", (unsigned long)apps.count, (unsigned long)(limited + sizeLimited));
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self->_scanGeneration || cancellation.isCancelled) return;
            NSMutableDictionary *snapshot = [[self snapshotRows:apps note:note] mutableCopy];
            snapshot[@"complete"] = @(containers != nil);
            [self->_scanTask finish:snapshot generation:taskGeneration];
            [self offerPendingRestore];
        });
    });
}

- (NSArray<HDAppItem *> *)visibleApps
{
    return _visibleApps ?: @[];
}

- (void)rebuildVisibleApps
{
    NSArray<HDAppItem *> *shown = _apps ?: @[];
    NSInteger filter = [NSUserDefaults.standardUserDefaults integerForKey:kHDAppsFilterPref];
    if (filter > 0) {
        shown = [shown filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(HDAppItem *a, NSDictionary *__unused b) {
            if (filter == 1) return hd_app_is_apple(a);
            if (filter == 2) return !hd_app_is_apple(a);
            if (filter == 4) return a.installState == HDInstallInstalled;
            if (filter == 5) return a.installState == HDInstallOffloaded;
            return a.backups.count > 0;
        }]];
    }
    if (_query.length) {
        shown = [shown filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(HDAppItem *a, NSDictionary *__unused b) {
            return [a.name localizedCaseInsensitiveContainsString:self->_query] ||
                   [a.bundleID localizedCaseInsensitiveContainsString:self->_query];
        }]];
    }
    BOOL byName = [NSUserDefaults.standardUserDefaults boolForKey:kHDAppsSortByNamePref];
    _visibleApps = [shown sortedArrayUsingComparator:^NSComparisonResult(HDAppItem *a, HDAppItem *b) {
        NSComparisonResult names = [(a.name ?: @"") localizedStandardCompare:(b.name ?: @"")];
        if (byName || a.bytes == b.bytes) return names;
        return a.bytes > b.bytes ? NSOrderedAscending : NSOrderedDescending;
    }];
    // Alphabet sidebar when sorted by name.
    NSMutableArray *titles = [NSMutableArray new];
    NSMutableDictionary *rows = [NSMutableDictionary new];
    if (byName && _visibleApps.count >= 25) {
        [_visibleApps enumerateObjectsUsingBlock:^(HDAppItem *app, NSUInteger row, BOOL *__unused stop) {
            NSString *letter = hd_apps_index_letter(app.name);
            if (!rows[letter]) { rows[letter] = @(row); [titles addObject:letter]; }
        }];
    }
    _indexTitles = titles.count > 1 ? titles : nil;
    _indexRows = rows;
}

- (NSArray<NSString *> *)sectionIndexTitlesForTableView:(UITableView *)tableView
{
    return (_busy && !_apps.count) ? nil : _indexTitles;
}

- (NSInteger)tableView:(UITableView *)tableView sectionForSectionIndexTitle:(NSString *)title atIndex:(NSInteger)index
{
    NSNumber *row = _indexRows[title];
    if (row && row.unsignedIntegerValue < self.visibleApps.count)
        [tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:row.integerValue inSection:0]
                         atScrollPosition:UITableViewScrollPositionTop animated:NO];
    return -1;   // already scrolled to the row; the list has one section
}

- (UIBarButtonItem *)sortButton
{
    __weak typeof(self) weakSelf = self;
    UIDeferredMenuElement *items = [UIDeferredMenuElement elementWithUncachedProvider:^(void (^completion)(NSArray<UIMenuElement *> *)) {
        BOOL byName = [NSUserDefaults.standardUserDefaults boolForKey:kHDAppsSortByNamePref];
        UIAction *size = [UIAction actionWithTitle:HDLocalizedNullable(@"Size") image:nil identifier:nil handler:^(UIAction *__unused a) {
            [NSUserDefaults.standardUserDefaults setBool:NO forKey:kHDAppsSortByNamePref];
            [weakSelf resortApps];
        }];
        UIAction *name = [UIAction actionWithTitle:HDLocalizedNullable(@"Name") image:nil identifier:nil handler:^(UIAction *__unused a) {
            [NSUserDefaults.standardUserDefaults setBool:YES forKey:kHDAppsSortByNamePref];
            [weakSelf resortApps];
        }];
        size.state = byName ? UIMenuElementStateOff : UIMenuElementStateOn;
        name.state = byName ? UIMenuElementStateOn : UIMenuElementStateOff;
        size.subtitle = HDLocalized(@"Largest first");
        name.subtitle = HDLocalized(@"A–Z");
        UIMenu *sort = [UIMenu menuWithTitle:HDLocalizedNullable(@"Sort By") image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[size, name]];
        NSInteger current = [NSUserDefaults.standardUserDefaults integerForKey:kHDAppsFilterPref];
        NSArray *titles = @[HDLocalized(@"All Apps"), HDLocalized(@"Apple Apps"), HDLocalized(@"Other Apps"), HDLocalized(@"Backed Up"),
                            HDLocalized(@"Installed"), HDLocalized(@"Offloaded")];
        // Installed/Offloaded only where bundles could be checked (not on iOS 26).
        HDAppsViewController *strongSelf = weakSelf;
        // Only offer Installed/Offloaded when nearly every app's state is
        // known; otherwise those filters would quietly hide the unknown ones.
        NSArray<HDAppItem *> *all = strongSelf ? strongSelf->_apps : @[];
        NSUInteger unknown = 0;
        for (HDAppItem *app in all) if (app.installState == HDInstallUnknown) unknown++;
        BOOL installKnown = all.count > 0 && unknown * 10 <= all.count;
        NSMutableArray *filters = [NSMutableArray new];
        for (NSInteger i = 0; i < (NSInteger)titles.count; i++) {
            if (i >= 4 && !installKnown && i != current) continue;
            UIAction *f = [UIAction actionWithTitle:HDLocalizedNullable(titles[(NSUInteger)i]) image:nil identifier:nil handler:^(UIAction *__unused a) {
                [NSUserDefaults.standardUserDefaults setInteger:i forKey:kHDAppsFilterPref];
                [weakSelf resortApps];
            }];
            f.state = i == current ? UIMenuElementStateOn : UIMenuElementStateOff;
            [filters addObject:f];
        }
        UIMenu *show = [UIMenu menuWithTitle:HDLocalizedNullable(@"Show") image:nil identifier:nil options:UIMenuOptionsDisplayInline children:filters];
        completion(@[sort, show]);
    }];
    return [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"line.3.horizontal.decrease.circle"]
                                             menu:[UIMenu menuWithChildren:@[items]]];
}

- (void)resortApps
{
    [self rebuildVisibleApps];
    [self.tableView reloadData];
    [self.tableView reloadSectionIndexTitles];
}

// Long-press: copy the bundle ID or container path, open the data folder.
- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath point:(CGPoint)point
{
    if (_busy || (NSUInteger)indexPath.row >= self.visibleApps.count) return nil;
    HDAppItem *app = self.visibleApps[(NSUInteger)indexPath.row];
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil
        actionProvider:^UIMenu *(NSArray<UIMenuElement *> *__unused suggested) {
        NSMutableArray *actions = [NSMutableArray new];
        if (app.bundleID.length) {
            [actions addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Copy Bundle ID") image:[UIImage systemImageNamed:@"tag"] identifier:nil
                                                  handler:^(UIAction *__unused a) { UIPasteboard.generalPasteboard.string = app.bundleID; }]];
        }
        [actions addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Copy Container Path") image:[UIImage systemImageNamed:@"doc.on.doc"] identifier:nil
                                              handler:^(UIAction *__unused a) { UIPasteboard.generalPasteboard.string = app.container; }]];
        if (app.hasAccess) {
            [actions addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Open Data Folder") image:[UIImage systemImageNamed:@"folder"] identifier:nil
                                                  handler:^(UIAction *__unused a) {
                [weakSelf.navigationController pushViewController:[[HDDirViewController alloc] initWithPath:app.container title:app.name]
                                                         animated:YES];
            }]];
        }
        if (app.bundleID.length && !app.isGroup) {
            [actions addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Choose Icon…") image:[UIImage systemImageNamed:@"photo.badge.plus"] identifier:nil
                                                  handler:^(UIAction *__unused a) {
                HDIconPickerViewController *picker = [[HDIconPickerViewController alloc] initWithBundleID:app.bundleID name:app.name ?: app.bundleID];
                UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:picker];
                [weakSelf presentViewController:nav animated:YES completion:nil];
            }]];
            if (hd_has_chosen_icon(app.bundleID)) {
                [actions addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Reset Icon") image:[UIImage systemImageNamed:@"arrow.uturn.backward"] identifier:nil
                                                      handler:^(UIAction *__unused a) {
                    hd_set_chosen_icon(app.bundleID, nil, ^(BOOL saved) {
                        if (!saved && weakSelf) hd_alert(weakSelf, HDLocalized(@"Save failed"), nil);
                    });
                }]];
            }
        }
        // Only where bundle containers open (see the startup check).
        NSString *bundlePath = app.bundleID.length && hd_app_bundles_reachable() && hd_display_names_loaded()
            ? hd_bundle_path_for_id(app.bundleID) : nil;
        if (bundlePath.length) {
            [actions addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Open App Bundle") image:[UIImage systemImageNamed:@"app.badge"] identifier:nil
                                                  handler:^(UIAction *__unused a) {
                [weakSelf.navigationController pushViewController:[[HDDirViewController alloc] initWithPath:bundlePath title:app.name]
                                                         animated:YES];
            }]];
        }
        return [UIMenu menuWithChildren:actions];
    }];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController
{
    _query = [searchController.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    [self rebuildVisibleApps];
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return (_busy && !_apps.count) ? 1 : (NSInteger)self.visibleApps.count;
}

// Always our own header view: iOS 27 draws the plain-style title header as an
// empty band (no text), which left a blank gap above the list.
- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section
{
    HDProgressHeaderView *header = [tableView dequeueReusableHeaderFooterViewWithIdentifier:@"progress"]
        ?: [[HDProgressHeaderView alloc] initWithReuseIdentifier:@"progress"];
    [header setText:[self headerText] fraction:_status ? _fraction : -1];
    return header;
}

- (NSString *)headerText
{
    NSString *text = [self countsText];
    return _listNote.length ? [NSString stringWithFormat:@"%@\n%@", text, _listNote] : text;
}

- (NSString *)countsText
{
    if (_status) return _status;
    unsigned long long total = 0;
    for (HDAppItem *a in _apps) total += a.bytes;
    if (_query.length || [NSUserDefaults.standardUserDefaults integerForKey:kHDAppsFilterPref] > 0)
        return HDLocalizedFormat(@"%lu of %lu apps", (unsigned long)self.visibleApps.count, (unsigned long)_apps.count);
    return HDLocalizedFormat(@"%lu apps · %@ of app data", (unsigned long)_apps.count, hd_size_text(total));
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    return HDLocalized(@"Tap an app to back up, restore or clear its Documents and Library. Close the app first (swipe it away in the app switcher); operations are not snapshot-consistent while it runs. Backups are stored in HDFiles/AppBackups and are visible in the Files app. tmp is cleared when requested but is not backed up or restored.");
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"app"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"app"];
    UIListContentConfiguration *c = cell.defaultContentConfiguration;
    if (_busy && !_apps.count) {
        c.text = HDLocalizedNullable(@"Scanning…");
        cell.contentConfiguration = c;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }
    HDAppItem *app = self.visibleApps[(NSUInteger)indexPath.row];
    c.text = app.name;
    NSString *identifier = app.bundleID.length ? app.bundleID : app.container.lastPathComponent;
    BOOL hasBackup = app.backups.count > 0;
    if (!app.hasAccess) {
        c.secondaryText = HDLocalizedFormat(@"Access unavailable · %@", identifier);
    } else if (!app.bundleID.length) {
        c.secondaryText = HDLocalizedFormat(@"%@ · %@ · no identifier", hd_size_text(app.bytes), identifier);
    } else if (!app.hasIdentity) {
        c.secondaryText = HDLocalizedFormat(@"%@ · %@ · container identity unavailable", hd_size_text(app.bytes), app.bundleID);
    } else if (!app.sizeKnown) {
        c.secondaryText = HDLocalizedFormat(@"size unavailable · %@%@", app.bundleID, hasBackup ? HDLocalized(@" · backed up") : @"");
    } else {
        c.secondaryText = HDLocalizedFormat(@"%@ · %@%@", hd_size_text(app.bytes), app.bundleID, hasBackup ? HDLocalized(@" · backed up") : @"");
    }
    if (app.installState == HDInstallOffloaded) c.secondaryText = [c.secondaryText stringByAppendingString:HDLocalized(@" · offloaded")];
    c.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    c.image = hd_app_icon(app.bundleID) ?: [UIImage systemImageNamed:@"app.dashed"];
    c.imageProperties.maximumSize = CGSizeMake(36, 36);
    cell.contentConfiguration = c;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (_busy || !self.visibleApps.count) return;
    // With the search keyboard up, the app's menu (a popover on the row) was
    // laid out around the keyboard and broke when it went away. Put the
    // keyboard away first and open the menu once it's gone.
    UISearchBar *searchBar = self.navigationItem.searchController.searchBar;
    if (searchBar.isFirstResponder) {
        HDAppItem *tapped = self.visibleApps[(NSUInteger)indexPath.row];
        [searchBar resignFirstResponder];
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            // An active search counts as presented; anything else means
            // something opened meanwhile.
            UIViewController *presented = strongSelf.presentedViewController;
            if (presented && presented != strongSelf.navigationItem.searchController) return;
            NSUInteger row = [strongSelf.visibleApps indexOfObjectIdenticalTo:tapped];
            if (row == NSNotFound) return;
            NSIndexPath *again = [NSIndexPath indexPathForRow:(NSInteger)row inSection:indexPath.section];
            [strongSelf.tableView scrollToRowAtIndexPath:again atScrollPosition:UITableViewScrollPositionNone animated:NO];
            [strongSelf tableView:strongSelf.tableView didSelectRowAtIndexPath:again];
        });
        return;
    }
    HDAppItem *app = self.visibleApps[(NSUInteger)indexPath.row];
    if (!app.hasAccess || !app.bundleID.length || !app.hasIdentity) {
        NSString *why = app.hasAccess && app.bundleID.length && !app.hasIdentity
            ? HDLocalized(@"The container identity is unavailable or changed. Backup, restore and clear are disabled for this entry.")
            : app.hasAccess
            ? HDLocalized(@"The container identifier is unavailable. Backup, restore and clear are disabled for this entry.")
            : HDLocalized(@"Sandbox access is unavailable. Check the Log; only the container path can be copied.");
        UIAlertController *sheet = hd_alert_controller(HDVerbatim(app.name), HDVerbatim([NSString stringWithFormat:@"%@\n\n%@", app.container, why]), UIAlertControllerStyleActionSheet);
        if (app.hasAccess) {
            [sheet addAction:hd_alert_action(HDLocalized(@"Open Data Folder"), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
                [self.navigationController pushViewController:[[HDDirViewController alloc] initWithPath:app.container title:app.name] animated:YES];
            })];
        }
        [sheet addAction:hd_alert_action(HDLocalized(@"Copy Container Path"), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
            UIPasteboard.generalPasteboard.string = app.container;
        })];
        [sheet addAction:hd_alert_action(HDLocalized(@"Cancel"), UIAlertActionStyleCancel, nil)];
        UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
        sheet.popoverPresentationController.sourceView = cell ?: self.view;
        sheet.popoverPresentationController.sourceRect = (cell ?: self.view).bounds;
        [self presentViewController:sheet animated:YES completion:nil];
        return;
    }
    UIAlertController *sheet = hd_alert_controller(HDVerbatim(app.name), [NSString stringWithFormat:@"%@\n%@", app.bundleID,
                 app.sizeKnown ? HDLocalizedFormat(@"%@ of data", hd_size_text(app.bytes)) : HDLocalized(@"size unavailable")], UIAlertControllerStyleActionSheet);
    [sheet addAction:hd_alert_action(HDLocalized(@"Back Up Data"), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        [self backUp:app then:nil];
    })];
    [sheet addAction:hd_alert_action(HDLocalized(@"Import as Backup…"), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        [self pickImportFor:app from:[tableView cellForRowAtIndexPath:indexPath]];
    })];
    NSUInteger groupCount = hd_group_ids_for_app(app.bundleID).count;
    if (groupCount) {
        [sheet addAction:hd_alert_action(HDLocalizedFormat(@"App Groups… (%lu)", (unsigned long)groupCount), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
            [self showGroupsFor:app from:[tableView cellForRowAtIndexPath:indexPath] ?: self.view];
        })];
    }
    NSArray *backups = app.backups;
    NSString *latest = backups.firstObject[@"path"];
    if (latest) {
        NSString *title = backups.count == 1 ? HDLocalizedFormat(@"Restore Backup (%@)", hd_backup_label(backups.firstObject))
                                             : HDLocalizedFormat(@"Restore a Backup… (%lu)", (unsigned long)backups.count);
        [sheet addAction:hd_alert_action(title, UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
            [self pickBackupToRestore:app from:[tableView cellForRowAtIndexPath:indexPath]];
        })];
        [sheet addAction:hd_alert_action([self shareBackupTitle:app], UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
            [self pickBackupToShare:app from:[tableView cellForRowAtIndexPath:indexPath]];
        })];
    }
    if (hd_deleting_allowed()) {
        [sheet addAction:hd_alert_action(HDLocalized(@"Clear Data…"), UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
            [self confirmClear:app];
        })];
    }
    [sheet addAction:hd_alert_action(HDLocalized(@"Open Data Folder"), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        [self.navigationController pushViewController:[[HDDirViewController alloc] initWithPath:app.container title:app.name] animated:YES];
    })];
    [sheet addAction:hd_alert_action(HDLocalized(@"Copy Bundle ID"), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        UIPasteboard.generalPasteboard.string = app.bundleID;
    })];
    [sheet addAction:hd_alert_action(HDLocalized(@"Cancel"), UIAlertActionStyleCancel, nil)];
    UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
    sheet.popoverPresentationController.sourceView = cell ?: self.view;
    sheet.popoverPresentationController.sourceRect = (cell ?: self.view).bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)finish:(NSString *)title message:(NSString *)message
{
    [self setBusy:NO status:nil];
    hd_alert(self, title, message);
    [self scan];
}

// Import as Backup: a folder or ZIP with Documents and/or Library (from the
// Files app, another device's shared backup or another tool, such as an Apps
// Manager .adbk) becomes a normal, verified backup of this app, ready to restore.
- (void)pickImportFor:(HDAppItem *)app from:(UIView *)source
{
    // Files and folders are asked for separately: one picker for both left
    // nothing selectable on some devices (issue #72).
    UIAlertController *ask = hd_alert_controller(HDLocalized(@"Import as Backup…"),
        app.isGroup ? HDLocalized(@"Choose an App Group backup shared from HD Files: its ZIP file, or the unpacked folder.")
                    : HDLocalized(@"Choose a ZIP or Apps Manager .adbk file, or a folder that holds Documents or Library."),
        UIAlertControllerStyleActionSheet);
    [ask addAction:hd_alert_action(HDLocalized(@"File"), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        [self presentImportPickerFor:app folder:NO];
    })];
    [ask addAction:hd_alert_action(HDLocalized(@"Folder"), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        [self presentImportPickerFor:app folder:YES];
    })];
    [ask addAction:hd_alert_action(HDLocalized(@"Cancel"), UIAlertActionStyleCancel, nil)];
    ask.popoverPresentationController.sourceView = source ?: self.view;
    ask.popoverPresentationController.sourceRect = (source ?: self.view).bounds;
    [self presentViewController:ask animated:YES completion:nil];
}

- (void)presentImportPickerFor:(HDAppItem *)app folder:(BOOL)folder
{
    _importApp = app;
    UIDocumentPickerViewController *picker;
    if (folder) {
        // A folder can't be handed over as a copy; it is read in place.
        picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeFolder] asCopy:NO];
    } else {
        // Info.plist imports .adbk as a ZIP. Any other file can be chosen
        // too, so a file iOS gives another type on this device isn't locked
        // out; one that is no ZIP is refused by the import.
        NSMutableArray<UTType *> *types = [NSMutableArray arrayWithObject:UTTypeZIP];
        UTType *adbk = [UTType typeWithFilenameExtension:@"adbk"];
        if (adbk && ![types containsObject:adbk]) [types addObject:adbk];
        [types addObject:UTTypeData];
        picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    }
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    hd_log(@"import backup %@: asking for a %@", app.bundleID, folder ? @"folder" : @"file");
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls
{
    HDAppItem *app = _importApp;
    _importApp = nil;
    hd_log(@"import backup %@: the picker returned %@", app.bundleID ?: @"(no app)", urls.firstObject.lastPathComponent ?: @"nothing");
    if (app && urls.firstObject) [self importBackupFrom:urls.firstObject for:app confirmedDeclarations:nil];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller
{
    hd_log(@"import backup %@: the picker was cancelled", _importApp.bundleID ?: @"(no app)");
    _importApp = nil;
}

// A picked file arrives as a copy in the temporary folder, and a backup ZIP
// can be large: the copy goes as soon as the import is settled. A folder is
// read in place and never touched.
static void hd_import_discard_copy(NSURL *url)
{
    NSString *tmp = NSTemporaryDirectory().stringByStandardizingPath;
    NSString *path = url.path.stringByStandardizingPath;
    if (!tmp.length || ![path hasPrefix:[tmp stringByAppendingString:@"/"]]) return;
    BOOL isDir = NO;
    if ([NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir] && !isDir)
        [NSFileManager.defaultManager removeItemAtPath:path error:nil];
}

// `confirmed`: the declared bundle IDs the user already agreed to import
// anyway; the import asks again if the data now declares anything else.
- (void)importBackupFrom:(NSURL *)url for:(HDAppItem *)app confirmedDeclarations:(NSArray<NSString *> *)confirmed
{
    [self setBusy:YES status:HDLocalizedFormat(@"Importing a backup of %@…", app.name)];
    NSString *bundleID = app.bundleID;
    BOOL group = app.isGroup;
    dispatch_async(hd_io(), ^{
        BOOL scoped = [url startAccessingSecurityScopedResource];
        __block NSString *error = nil, *dest = nil;
        __block NSArray<NSString *> *declared = @[];
        __block NSArray *ignored = @[], *adbkGroups = @[];
        __block BOOL adbkKeychain = NO;
        __block NSUInteger skippedLinks = 0;
        NSString *work = [NSTemporaryDirectory() stringByAppendingPathComponent:
                          [@"wq-import-" stringByAppendingString:NSUUID.UUID.UUIDString]];
        NSFileManager *fm = NSFileManager.defaultManager;
        NSError *coordinationError = nil;
        // Coordinated, so a folder in iCloud Drive is downloaded first.
        [[NSFileCoordinator new] coordinateReadingItemAtURL:url options:NSFileCoordinatorReadingWithoutChanges
                                                      error:&coordinationError byAccessor:^(NSURL *readURL) {
            NSString *source = readURL.path;
            BOOL isDir = NO;
            [fm fileExistsAtPath:source isDirectory:&isDir];
            if (!isDir) {
                // A ZIP: unpack it locally first, with the usual safety checks.
                struct statfs fs;
                unsigned long long available = statfs(NSTemporaryDirectory().fileSystemRepresentation, &fs) == 0
                    ? (unsigned long long)fs.f_bavail * fs.f_bsize : 0;
                unsigned long long reserve = 256ull * 1024 * 1024;
                unsigned long long limit = available > reserve ? (available - reserve) / 2 : 0;
                [fm createDirectoryAtPath:work withIntermediateDirectories:YES attributes:nil error:nil];
                NSUInteger files = 0, skipped = 0;
                if (!hd_zip_extract(source, work, hd_archive_posix_io(), limit, nil, nil, &files, &skipped, &error)) {
                    error = HDLocalizedFormat(@"The ZIP couldn't be unpacked: %@", error ?: HDLocalized(@"unknown error"));
                    return;
                }
                skippedLinks = skipped;
                source = work;
            }
            // An App Group backup keeps the group's files in its Group folder.
            NSString *root = group ? HDAppsSupportGroupImportRoot(source, &error) : HDAppsSupportImportRoot(source, &error);
            if (!root) return;
            // Every identity declaration counts: a manifest naming this app
            // must not hide container metadata naming another one.
            NSString *invalid = nil;
            declared = HDAppsSupportImportDeclaredBundlesIn(source, root, &invalid);
            if (invalid) {
                error = HDLocalizedFormat(@"The data names an invalid app identifier (%@).", invalid);
                return;
            }
            BOOL foreign = declared.count > 1 || (declared.count == 1 && ![declared.firstObject isEqualToString:bundleID]);
            if (foreign && ![[NSSet setWithArray:confirmed ?: @[]] isEqualToSet:[NSSet setWithArray:declared]]) return;   // ask first
            if (!group) ignored = HDAppsSupportImportIgnored(root);
            NSString *adbkDir = group ? nil : HDAppsSupportADBKDir(source, root);
            if (adbkDir) {
                adbkGroups = HDAppsSupportADBKGroups(adbkDir);
                adbkKeychain = HDAppsSupportADBKHasKeychain(adbkDir);
            }
            NSDictionary *extra = foreign ? @{ @"ImportDeclaredBundleIDs": declared } : nil;
            dest = hd_make_backup_from(bundleID, group ? [root stringByAppendingPathComponent:kHDGroupBackupPart] : root,
                                       kBackupReasonImported, extra, nil, &error);
        }];
        if (coordinationError && !error && !dest) error = coordinationError.localizedDescription;
        if (scoped) [url stopAccessingSecurityScopedResource];
        [fm removeItemAtPath:work error:nil];
        if (dest || error || !declared.count) hd_import_discard_copy(url);   // otherwise the question below decides
        hd_log(@"import backup %@ from %@ (declares %@): %@%@", bundleID, url.lastPathComponent,
               declared.count ? [declared componentsJoinedByString:@", "] : @"nothing",
               dest ? dest.lastPathComponent : (error ?: @"needs confirmation"),
               ignored.count ? [NSString stringWithFormat:@" (left out: %@)", [ignored componentsJoinedByString:@", "]] : @"");
        if (dest && skippedLinks)
            hd_log(@"import backup %@: %lu symbolic links in the ZIP were left out", bundleID, (unsigned long)skippedLinks);
        // An import may hold one part only; restoring it leaves the other alone.
        NSMutableArray<NSString *> *absent = [NSMutableArray new];
        for (NSString *part in kAppBackupParts())
            if (dest && !group && ![fm fileExistsAtPath:[dest stringByAppendingPathComponent:part]]) [absent addObject:part];
        if (adbkGroups.count || adbkKeychain)
            hd_log(@"import backup %@: Apps Manager backup; App Groups not imported: %@; keychain items: %@", bundleID,
                   adbkGroups.count ? [adbkGroups componentsJoinedByString:@", "] : @"none", adbkKeychain ? @"not imported" : @"none");
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setBusy:NO status:nil];
            if (!dest && !error && declared.count) {
                NSString *names = [declared componentsJoinedByString:@", "];
                NSString *text = declared.count == 1
                    ? HDLocalizedFormat(@"This data says it belongs to %@, not %@ (%@). Importing it as a backup of %@ and restoring it can break the app.",
                                        names, app.name, bundleID, app.name)
                    : HDLocalizedFormat(@"This data names more than one app (%@). Importing it as a backup of %@ (%@) and restoring it can break the app.",
                                        names, app.name, bundleID);
                UIAlertController *ask = hd_alert_controller(@"Different app?", text, UIAlertControllerStyleAlert);
                [ask addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, ^(UIAlertAction *__unused a) {
                    dispatch_async(hd_io(), ^{ hd_import_discard_copy(url); });
                })];
                [ask addAction:hd_alert_action(@"Import Anyway", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
                    [self importBackupFrom:url for:app confirmedDeclarations:declared];
                })];
                [self presentViewController:ask animated:YES completion:nil];
                return;
            }
            if (!dest) {
                hd_alert(self, @"Not imported", HDLocalizedFormat(@"%@ Nothing was changed.", error ?: HDLocalized(@"The import failed.")));
                return;
            }
            NSMutableString *notes = [NSMutableString new];
            if (ignored.count)
                [notes appendString:HDLocalizedFormat(@"\n\nLeft out (only Documents and Library are backed up): %@.",
                                                      [ignored componentsJoinedByString:@", "])];
            if (adbkGroups.count)
                [notes appendString:HDLocalizedFormat(@"\n\nThe Apps Manager backup also holds App Group data (%@). It isn't imported: a backup holds the app's own data folder only.",
                                                      [adbkGroups componentsJoinedByString:@", "])];
            if (adbkKeychain)
                [notes appendString:HDLocalized(@"\n\nIts keychain items are encrypted by Apps Manager and can't be imported.")];
            if (skippedLinks)
                [notes appendString:HDLocalizedFormat(@"\n\nSymbolic links in the ZIP that were left out: %lu.", (unsigned long)skippedLinks)];
            if (absent.count == 1)
                [notes appendString:HDLocalizedFormat(@"\n\nThis data holds no %@ folder. Restoring it leaves the app's %@ as it is.",
                                                      absent.firstObject, absent.firstObject)];
            NSString *message = HDLocalizedFormat(@"Saved as backup %@ of %@. It's verified like any other backup and can be restored from Apps.%@",
                dest.lastPathComponent, app.name, notes);
            UIAlertController *done = hd_alert_controller(@"Imported", message, UIAlertControllerStyleAlert);
            [done addAction:hd_alert_action(@"Done", UIAlertActionStyleCancel, ^(UIAlertAction *__unused a) {
                [self scan];
            })];
            [done addAction:hd_alert_action(@"Restore Now…", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
                self->_restoreBundleID = bundleID;   // offered once the list is read again
                [self scan];
            })];
            [self presentViewController:done animated:YES completion:nil];
        });
    });
}

- (void)backUp:(HDAppItem *)app then:(void (^)(BOOL ok))next
{
    [self setBusy:YES status:HDLocalizedFormat(@"Backing up %@…", app.name)];
    dispatch_async(hd_io(), ^{
        NSString *error = nil;
        NSString *dest = hd_make_app_backup(app.bundleID, app.container, app.containerDevice,
                                             app.containerInode, nil, &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (next) { next(dest != nil); return; }
            [self finish:dest ? HDLocalized(@"Backed up") : HDLocalized(@"Backup failed")
                 message:dest ? HDLocalizedFormat(@"Saved to AppBackups/%@/%@", app.bundleID, dest.lastPathComponent)
                              : HDLocalizedFormat(@"Nothing was saved: %@", error ?: @"see Log")];
        });
    });
}

- (void)clear:(HDAppItem *)app
{
    // Checked again here: "Back Up, Then Clear" can run long, and Allow
    // Deleting may have been turned off meanwhile (review DR-21).
    if (!hd_deleting_allowed()) {
        [self finish:HDLocalized(@"Not cleared") message:HDLocalized(@"Allow Deleting was turned off, so nothing was deleted.")];
        return;
    }
    [self setBusy:YES status:HDLocalizedFormat(@"Clearing %@…", app.name)];
    dispatch_async(hd_io(), ^{
        unsigned long long freed = 0;
        NSString *error = nil;
        BOOL ok = hd_validate_container(app.container, app.bundleID, app.containerDevice, app.containerInode, &error);
        for (NSString *part in kAppDataParts()) {
            if (!ok) break;
            if (!hd_validate_container(app.container, app.bundleID, app.containerDevice, app.containerInode, &error) ||
                !hd_purge_and_verify([app.container stringByAppendingPathComponent:part], &freed, &error)) ok = NO;
        }
        if (ok && !hd_validate_container(app.container, app.bundleID, app.containerDevice, app.containerInode, &error)) ok = NO;
        hd_log(@"clear data: %@ freed %llu ok=%d", app.bundleID, freed, ok);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self finish:ok ? HDLocalized(@"Data cleared") : HDLocalized(@"Partly cleared")
                 message:HDLocalizedFormat(@"Freed about %@.%@ Open %@ to start fresh.", hd_size_text(freed),
                          ok ? @"" : HDLocalizedFormat(@" %@. Keep the app closed and try again.", error ?: HDLocalized(@"Some items could not be removed (see Log)")), app.name)];
        });
    });
}

- (void)confirmClear:(HDAppItem *)app
{
    if (hd_refuse_if_deleting_off(self)) return;
    UIAlertController *alert = hd_alert_controller(HDLocalizedFormat(@"Clear %@?", app.name),
        @"Deletes everything in the app's Documents, Library and tmp, like a fresh install. "
                "The optional backup covers Documents and Library only; tmp is discarded and cannot be restored. "
                "Logins, settings and offline content are lost. Close the app first.", UIAlertControllerStyleAlert);
    [alert addAction:hd_alert_action(HDLocalized(@"Back Up, Then Clear"), UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
        [self backUp:app then:^(BOOL ok) {
            if (ok) [self clear:app];
            else [self finish:HDLocalized(@"Not cleared") message:HDLocalized(@"The backup did not complete, so nothing was deleted.")];
        }];
    })];
    [alert addAction:hd_alert_action(HDLocalized(@"Clear Without Backup"), UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
        [self clear:app];
    })];
    [alert addAction:hd_alert_action(HDLocalized(@"Cancel"), UIAlertActionStyleCancel, nil)];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - App Group backups

// The installed apps whose identifiers tie them to `groupID` (they may all
// use it), for the restore warning.
- (NSString *)appsUsingGroup:(NSString *)groupID
{
    NSMutableArray<NSString *> *names = [NSMutableArray new];
    for (HDAppItem *app in _apps)
        if (app.bundleID.length && HDAppsSupportGroupRelation(groupID, app.bundleID) > 0) [names addObject:app.name ?: app.bundleID];
    [names sortUsingSelector:@selector(localizedStandardCompare:)];
    return [names componentsJoinedByString:@", "];
}

- (void)showGroupsFor:(HDAppItem *)app from:(UIView *)source
{
    NSArray<NSString *> *groupIDs = hd_group_ids_for_app(app.bundleID);
    [self setBusy:YES status:HDLocalized(@"Looking at App Groups…")];
    dispatch_async(hd_io(), ^{
        NSArray<HDAppItem *> *groups = hd_group_items(groupIDs);
        hd_log(@"app groups for %@: %lu named, %lu found", app.bundleID, (unsigned long)groupIDs.count, (unsigned long)groups.count);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setBusy:NO status:nil];
            if (!groups.count) {
                hd_alert(self, @"No App Groups", HDLocalizedFormat(@"HD Files found no App Group folder for %@ that it can open.", app.name));
                return;
            }
            UIAlertController *sheet = hd_alert_controller(HDLocalizedFormat(@"App Groups of %@", app.name),
                HDLocalized(@"iOS doesn't say which app a group belongs to: these are the groups whose names match this app. Other apps from the same developer can share them."),
                UIAlertControllerStyleActionSheet);
            for (HDAppItem *group in groups) {
                NSString *title = group.sizeKnown ? [NSString stringWithFormat:@"%@ (%@)", group.bundleID, hd_size_text(group.bytes)] : group.bundleID;
                [sheet addAction:hd_alert_action(HDVerbatim(title), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
                    [self showGroup:group from:source];
                })];
            }
            if (groups.count > 1) {
                [sheet addAction:hd_alert_action(HDLocalizedFormat(@"Back Up All (%lu)", (unsigned long)groups.count), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
                    [self backUpGroups:groups];
                })];
            }
            [sheet addAction:hd_alert_action(HDLocalized(@"Cancel"), UIAlertActionStyleCancel, nil)];
            sheet.popoverPresentationController.sourceView = source ?: self.view;
            sheet.popoverPresentationController.sourceRect = (source ?: self.view).bounds;
            [self presentViewController:sheet animated:YES completion:nil];
        });
    });
}

- (void)showGroup:(HDAppItem *)group from:(UIView *)source
{
    NSString *users = [self appsUsingGroup:group.bundleID];
    NSString *message = group.sizeKnown ? HDLocalizedFormat(@"%@ of data", hd_size_text(group.bytes)) : HDLocalized(@"size unavailable");
    if (users.length) message = [message stringByAppendingFormat:@"\n%@", HDLocalizedFormat(@"Probably used by: %@", users)];
    UIAlertController *sheet = hd_alert_controller(HDVerbatim(group.bundleID), HDVerbatim(message), UIAlertControllerStyleActionSheet);
    [sheet addAction:hd_alert_action(HDLocalized(@"Back Up Data"), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        [self backUp:group then:nil];
    })];
    NSArray *backups = group.backups;
    NSString *latest = backups.firstObject[@"path"];
    if (latest) {
        NSString *title = backups.count == 1 ? HDLocalizedFormat(@"Restore Backup (%@)", hd_backup_label(backups.firstObject))
                                             : HDLocalizedFormat(@"Restore a Backup… (%lu)", (unsigned long)backups.count);
        [sheet addAction:hd_alert_action(title, UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
            [self pickBackupToRestore:group from:source];
        })];
        [sheet addAction:hd_alert_action([self shareBackupTitle:group], UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
            [self pickBackupToShare:group from:source];
        })];
    }
    // The way in for a group backup shared from another device.
    [sheet addAction:hd_alert_action(HDLocalized(@"Import as Backup…"), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        [self pickImportFor:group from:source];
    })];
    [sheet addAction:hd_alert_action(HDLocalized(@"Open Data Folder"), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        [self.navigationController pushViewController:[[HDDirViewController alloc] initWithPath:group.container title:group.bundleID] animated:YES];
    })];
    [sheet addAction:hd_alert_action(HDLocalized(@"Copy Identifier"), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        UIPasteboard.generalPasteboard.string = group.bundleID;
    })];
    [sheet addAction:hd_alert_action(HDLocalized(@"Cancel"), UIAlertActionStyleCancel, nil)];
    sheet.popoverPresentationController.sourceView = source ?: self.view;
    sheet.popoverPresentationController.sourceRect = (source ?: self.view).bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)backUpGroups:(NSArray<HDAppItem *> *)groups
{
    [self setBusy:YES status:HDLocalized(@"Backing up App Groups…")];
    dispatch_async(hd_io(), ^{
        NSMutableArray<NSString *> *lines = [NSMutableArray new];
        BOOL all = YES;
        for (HDAppItem *group in groups) {
            NSString *error = nil;
            NSString *dest = hd_make_app_backup(group.bundleID, group.container, group.containerDevice,
                                                 group.containerInode, nil, &error);
            if (!dest) all = NO;
            [lines addObject:[NSString stringWithFormat:@"%@: %@", group.bundleID,
                              dest ? dest.lastPathComponent : HDLocalizedFormat(@"Nothing was saved: %@", error ?: @"see Log")]];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [self finish:all ? HDLocalized(@"Backed up") : HDLocalized(@"Backup failed")
                 message:[lines componentsJoinedByString:@"\n"]];
        });
    });
}

// From App Backups: a group's backup is restored into the group folder that
// carries its identifier now.
- (void)offerGroupRestore:(NSString *)groupID
{
    [self setBusy:YES status:HDLocalized(@"Looking at App Groups…")];
    dispatch_async(hd_io(), ^{
        HDAppItem *group = hd_group_items(@[groupID]).firstObject;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setBusy:NO status:nil];
            if (!group) {
                hd_alert(self, @"App Group not found", HDLocalizedFormat(@"HD Files can't find the App Group %@ on this device. A group backup can only be restored into the group: install an app that uses it, open it once, then try again.", groupID));
            } else if (!group.backups.count) {
                hd_alert(self, @"No backup", HDLocalizedFormat(@"There is no complete backup of %@ to restore.", groupID));
            } else {
                [self pickBackupToRestore:group from:nil];
            }
        });
    });
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    if (_apps && !_scanning) [self offerPendingRestore];   // the list was read before the push finished
}

- (void)offerPendingRestore
{
    NSString *bid = _restoreBundleID;
    if (!bid || _refreshingBackups || !self.view.window || self.presentedViewController) return;
    if (self.navigationController && self.navigationController.topViewController != self) return;
    if (self.tabBarController && self.tabBarController.selectedViewController != self.navigationController) return;
    for (UIViewController *parent = self.parentViewController; parent; parent = parent.parentViewController)
        if (parent.presentedViewController) return;
    _restoreBundleID = nil;
    if (HDAppsSupportIsGroupID(bid)) { [self offerGroupRestore:bid]; return; }
    HDAppItem *app = nil;
    for (HDAppItem *candidate in _apps) if ([candidate.bundleID isEqualToString:bid]) { app = candidate; break; }
    if (!app) {
        hd_alert(self, @"App not found", HDLocalizedFormat(@"%@ isn't installed, or HD Files can't reach its data. "
                 "A backup can only be restored into the installed app: install it, open it once, then try again.", bid));
    } else if (!app.backups.count) {
        hd_alert(self, @"No backup", HDLocalizedFormat(@"There is no complete backup of %@ to restore.", app.name));
    } else {
        [self pickBackupToRestore:app from:nil];
    }
}

- (void)pickBackupToRestore:(HDAppItem *)app from:(UIView *)source
{
    NSArray *backups = app.backups;
    if (backups.count == 1) { [self confirmRestore:app from:backups.firstObject]; return; }
    UIAlertController *sheet = hd_alert_controller(HDLocalized(@"Restore which backup?"), HDVerbatim(app.name), UIAlertControllerStyleActionSheet);
    for (NSDictionary *__unused b in backups) {
        [sheet addAction:hd_alert_action(hd_backup_label(b), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) { [self confirmRestore:app from:b]; })];
    }
    [sheet addAction:hd_alert_action(HDLocalized(@"Cancel"), UIAlertActionStyleCancel, nil)];
    sheet.popoverPresentationController.sourceView = source ?: self.view;
    sheet.popoverPresentationController.sourceRect = (source ?: self.view).bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

// Sharing: the newest backup when there is one, otherwise any of them. The
// ZIP is what Import as Backup takes on another device.
- (NSString *)shareBackupTitle:(HDAppItem *)app
{
    return app.backups.count > 1 ? HDLocalizedFormat(@"Share a Backup… (%lu)", (unsigned long)app.backups.count)
                                 : HDLocalized(@"Share Latest Backup (AirDrop…)");
}

- (void)pickBackupToShare:(HDAppItem *)app from:(UIView *)source
{
    NSArray *backups = app.backups;
    NSString *name = app.isGroup ? app.bundleID : app.name;
    void (^share)(NSDictionary *) = ^(NSDictionary *backup) {
        NSString *path = backup[@"path"];
        hd_share_folder(self, path, [NSString stringWithFormat:@"%@ %@", name, path.lastPathComponent], source);
    };
    if (backups.count <= 1) { if (backups.firstObject) share(backups.firstObject); return; }
    UIAlertController *sheet = hd_alert_controller(HDLocalized(@"Share which backup?"), HDVerbatim(name), UIAlertControllerStyleActionSheet);
    for (NSDictionary *b in backups)
        [sheet addAction:hd_alert_action(hd_backup_label(b), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) { share(b); })];
    [sheet addAction:hd_alert_action(HDLocalized(@"Cancel"), UIAlertActionStyleCancel, nil)];
    sheet.popoverPresentationController.sourceView = source ?: self.view;
    sheet.popoverPresentationController.sourceRect = (source ?: self.view).bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (NSString *)groupRestoreBody:(HDAppItem *)group label:(NSString *)label warning:(NSString *)warning
{
    NSString *body = HDLocalizedFormat(@"Replaces everything in the App Group %@ with the backup from %@. The current contents are backed up first, and put back if anything fails. Every app that uses this group sees the change: close them first.", group.bundleID, label);
    if (!hd_keep_before_restore())
        body = [body stringByAppendingFormat:@" %@", HDLocalized(@"After a successful restore that backup is deleted (Keep Data Before Restore is off).")];
    NSString *users = [self appsUsingGroup:group.bundleID];
    if (users.length) body = [body stringByAppendingFormat:@"\n\n%@", HDLocalizedFormat(@"Probably used by: %@", users)];
    return [body stringByAppendingString:warning];
}

- (void)confirmRestore:(HDAppItem *)app from:(NSDictionary *)backup
{
    NSString *path = backup[@"path"];
    NSString *warning = [backup[@"verified"] boolValue] ? @""
        : HDLocalizedFormat(@"\n\nThis backup is unverified (%@). HD Files will re-check its parts before changing anything.", backup[@"reason"] ?: HDLocalized(@"no typed manifest"));
    NSString *body = app.isGroup ? [self groupRestoreBody:app label:hd_backup_label(backup) warning:warning]
        : hd_keep_before_restore()
        ? HDLocalizedFormat(@"Replaces the app's current Documents and Library with the backup from %@; tmp is left untouched. The current data is backed up first, and put back if anything fails. Close the app first: a running app can make the operation non-snapshot-consistent.%@", hd_backup_label(backup), warning)
        : HDLocalizedFormat(@"Replaces the app's current Documents and Library with the backup from %@; tmp is left untouched. The current data is backed up first, and put back if anything fails; after a successful restore that backup is deleted (Keep Data Before Restore is off). Close the app first: a running app can make the operation non-snapshot-consistent.%@", hd_backup_label(backup), warning);
    UIAlertController *alert = hd_alert_controller(HDLocalizedFormat(@"Restore %@?", app.name), body, UIAlertControllerStyleAlert);
    [alert addAction:hd_alert_action(HDLocalized(@"Cancel"), UIAlertActionStyleCancel, nil)];
    [alert addAction:hd_alert_action(HDLocalized(@"Compare with Current Data…"), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        [self compare:app with:backup];
    })];
    [alert addAction:hd_alert_action(HDLocalized(@"Restore"), UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
        [self setBusy:YES status:HDLocalizedFormat(@"Restoring %@…", app.name)];
        dispatch_async(hd_io(), ^{
            // A backup whose files were swapped (e.g. from another backup
            // tool) no longer matches its manifest: ask before using it.
            NSString *checkError = nil;
            NSDictionary *approved = nil, *details = nil;
            NSDictionary *edited = [backup[@"verified"] boolValue] ? hd_backup_edited_parts(path, app.bundleID, &approved, &details, &checkError) : @{};
            if (!edited) {
                NSString *message = HDLocalizedFormat(@"The backup is not safe to restore (%@). Nothing was changed.",
                                                       checkError ?: HDLocalized(@"The selected backup changed before restore"));
                dispatch_async(dispatch_get_main_queue(), ^{ [self finish:HDLocalized(@"Not restored") message:message]; });
                return;
            }
            if (edited.count) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self setBusy:NO status:nil];
                    [self confirmEditedRestore:app from:path edited:edited details:details approved:approved];
                });
                return;
            }
            [self runRestore:app from:path accepting:nil tolerating:NO];
        });
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

// Shows what a restore would change, without changing anything. Restore…
// on that screen leads back to the question above.
- (void)compare:(HDAppItem *)app with:(NSDictionary *)backup
{
    NSString *path = backup[@"path"];
    NSString *name = app.name;
    [self setBusy:YES status:HDLocalizedFormat(@"Comparing %@ with the backup…", name)];
    __weak typeof(self) weakSelf = self;
    dispatch_async(hd_io(), ^{
        NSString *error = nil;
        __block CFAbsoluteTime lastShown = 0;
        NSDictionary<NSString *, NSArray<NSString *> *> *result = hd_compare_backup_with_live(path, app.bundleID, app.container,
            ^(NSString *part, NSUInteger done, NSUInteger total) {
                CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                if (now - lastShown < 0.3 || !total) return;
                lastShown = now;
                dispatch_async(dispatch_get_main_queue(), ^{
                    typeof(self) strongSelf = weakSelf;
                    if (!strongSelf || !strongSelf->_busy) return;
                    strongSelf->_status = HDLocalizedFormat(@"Comparing %@: %lu of %lu…", part, (unsigned long)done, (unsigned long)total);
                    strongSelf->_fraction = (float)((double)done / (double)total);
                    [strongSelf.tableView reloadData];
                });
            }, &error);
        // Every path goes to the Log; the screen shows the first few hundred.
        for (NSString *kind in @[@"changed", @"deleted", @"new", @"unreadable"])
            for (NSString *relative in result[kind]) hd_log(@"  %@: %@", kind, relative);
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf setBusy:NO status:nil];
            if (!result) {
                hd_alert(strongSelf, @"Not compared", HDLocalizedFormat(@"%@ Nothing was changed.", error ?: HDLocalized(@"The comparison failed.")));
                return;
            }
            HDBackupCompareViewController *screen = [[HDBackupCompareViewController alloc] initWithResult:result
                backupLabel:hd_backup_label(backup) restore:^{ [weakSelf confirmRestore:app from:backup]; }];
            [strongSelf.navigationController pushViewController:screen animated:YES];
        });
    });
}

- (void)confirmEditedRestore:(HDAppItem *)app from:(NSString *)path edited:(NSDictionary<NSString *, NSString *> *)edited
                  details:(NSDictionary<NSString *, NSString *> *)details
                 approved:(NSDictionary<NSString *, NSString *> *)approved
{
    NSArray<NSString *> *sorted = [edited.allKeys sortedArrayUsingSelector:@selector(compare:)];
    NSString *parts = [sorted componentsJoinedByString:@", "];
    NSMutableArray<NSString *> *lines = [NSMutableArray new];
    for (NSString *part in sorted)
        if (details[part]) [lines addObject:details[part]];
    NSString *what = [lines componentsJoinedByString:@"\n"];
    hd_log(@"restore %@: backup %@ was edited after it was made (%@)", app.bundleID, path.lastPathComponent,
           what.length ? what : parts);
    NSString *body = HDLocalizedFormat(@"The files in %@ of this backup changed after HD Files made it, for example because files from another backup were put in. Restore the backup as it is now? The app's current data is still backed up first.", parts);
    if (what.length) body = [body stringByAppendingFormat:@"\n\n%@", what];
    // Backups made before 0.9.31 have no file list, so there's nothing to name.
    if (lines.count < sorted.count)
        body = [body stringByAppendingFormat:@"\n\n%@", HDLocalized(@"This backup was made before HD Files 0.9.31, so it can't show which files changed. Newer backups list them here.")];
    UIAlertController *alert = hd_alert_controller(@"Backup was edited", body, UIAlertControllerStyleAlert);
    [alert addAction:hd_alert_action(HDLocalized(@"Cancel"), UIAlertActionStyleCancel, nil)];
    [alert addAction:hd_alert_action(HDLocalized(@"Restore Anyway"), UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
        [self setBusy:YES status:HDLocalizedFormat(@"Restoring %@…", app.name)];
        dispatch_async(hd_io(), ^{
            [self runRestore:app from:path accepting:approved tolerating:NO];
        });
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

// Puts the verified tree `src` in place of the live part `dst`.
// Strict (the normal case): `dst` must be empty after the purge and equal to
// `src` in shape after the copy. `lenient`: the user confirmed a restore
// although the app keeps writing, so the part can't be expected to hold still.
// What the app creates meanwhile stays, what can't be removed stays, and every
// item of `src` is put in place over anything of the same name. Refusing here
// would leave the part purged with nothing to fill it.
static BOOL hd_install_part(NSString *src, NSString *dst, BOOL lenient, NSString **error)
{
    unsigned long long ignored = 0;
    if (!lenient) return hd_purge_and_verify(dst, &ignored, error) && hd_copy_part_and_verify(src, dst, NULL, error);
    if (!hd_purge_contents_keeping_metadata(dst, &ignored))
        hd_log(@"restore: some items in %@ could not be removed; continuing (the app is writing)", dst);
    if (!hd_copy_contents(src, dst, error)) return NO;
    NSUInteger total = 0;
    NSArray<NSString *> *differences = HDAppsSupportTreeShapeDifferences(src, dst, 10, &total);
    if (total) {
        hd_log(@"restore: %@ differs from the backup in %lu item(s) right after the copy (the app is writing):", dst, (unsigned long)total);
        for (NSString *line in differences) hd_log(@"  %@", line);
    }
    return YES;
}

// Empties a live part the backup doesn't hold; see hd_install_part for `lenient`.
static BOOL hd_empty_part(NSString *dst, BOOL lenient, NSString **error)
{
    unsigned long long ignored = 0;
    if (!lenient) return hd_purge_and_verify(dst, &ignored, error);
    if (!hd_purge_contents_keeping_metadata(dst, &ignored))
        hd_log(@"restore: some items in %@ could not be removed; continuing (the app is writing)", dst);
    return YES;
}

// Replaces one part (Documents/Library) of the container with `src`.
static BOOL hd_replace_part(NSString *src, NSString *dst, BOOL lenient, NSString **error)
{
    // Stage the source before purging the live destination. If a named safety
    // part disappears or becomes unreadable, no live data may be purged first.
    NSString *staging = [NSTemporaryDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"HDAppsRestore-%@", NSUUID.UUID.UUIDString]];
    BOOL staged = hd_copy_part_and_verify(src, staging, NULL, error);
    if (!staged) {
        [NSFileManager.defaultManager removeItemAtPath:staging error:nil];
        return NO;
    }
    BOOL ok = hd_install_part(staging, dst, NO, error);
    if (!ok && lenient) {
        // The copy this comes from was taken while the app was writing, with
        // the user's consent: the app is probably still writing now, and
        // giving up here leaves the part purged or half filled.
        hd_log(@"restore: putting %@ back strictly failed (%@); trying again without requiring it to hold still",
               dst.lastPathComponent, error && *error ? *error : @"no reason");
        if (error) *error = nil;
        ok = hd_install_part(staging, dst, YES, error);
    }
    if (!ok && error && !*error) *error = [NSString stringWithFormat:@"Could not restore %@", dst.lastPathComponent];
    [NSFileManager.defaultManager removeItemAtPath:staging error:nil];
    return ok;
}

static NSString *hd_restore_journal_path(void)
{
    NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    return [support stringByAppendingPathComponent:@"active-restore.plist"];
}

static BOOL hd_read_restore_journal(NSMutableDictionary **journalOut, BOOL *existsOut, NSString **error)
{
    if (journalOut) *journalOut = nil;
    if (existsOut) *existsOut = NO;
    NSString *path = hd_restore_journal_path();
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) return YES;
    NSDictionary *journal = [NSDictionary dictionaryWithContentsOfFile:path];
    if (![journal isKindOfClass:NSDictionary.class]) {
        if (error) *error = @"The restore recovery journal is unreadable";
        return NO;
    }
    if (existsOut) *existsOut = YES;
    if (journalOut) *journalOut = [journal mutableCopy];
    return YES;
}

static BOOL hd_write_restore_journal(NSDictionary *journal, NSString **error)
{
    NSString *path = hd_restore_journal_path();
    if (![NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent
                                  withIntermediateDirectories:YES attributes:nil error:nil]) {
        if (error) *error = @"Cannot create the restore recovery folder";
        return NO;
    }
    if (![journal writeToFile:path atomically:YES]) {
        if (error) *error = @"Cannot write the restore recovery journal";
        return NO;
    }
    return YES;
}

static BOOL hd_remove_restore_journal(NSString **error);

// Whether an earlier restore's journal refuses a new restore. Asked before
// the safety backup is made, so a refusal costs no full copy of the app.
static BOOL hd_restore_journal_refuses(NSString **error)
{
    BOOL exists = NO;
    NSMutableDictionary *existing = nil;
    NSString *readError = nil;
    if (!hd_read_restore_journal(&existing, &exists, &readError)) {
        if (error) *error = readError;
        return YES;
    }
    if (!exists) return NO;
    NSString *policyError = nil;
    if (HDAppsSupportJournalAllowsNewRestore(HDAppsSupportJournalStateForDictionary(existing), &policyError)) return NO;
    if (error) *error = policyError ? HDLocalized(policyError) : nil;
    return YES;
}

static BOOL hd_begin_restore_journal(HDAppItem *app, NSString *backup, NSString *safety, NSString **error)
{
    if (!hd_backup_root_child(backup, app.bundleID) || !hd_backup_root_child(safety, app.bundleID)) {
        if (error) *error = HDLocalized(@"The restore paths are not inside this app's backup folder");
        return NO;
    }
    BOOL exists = NO;
    NSMutableDictionary *existing = nil;
    NSString *readError = nil;
    if (!hd_read_restore_journal(&existing, &exists, &readError)) {
        if (error) *error = readError;
        return NO;
    }
    if (exists) {
        HDAppsSupportJournalState state = HDAppsSupportJournalStateForDictionary(existing);
        NSString *policyError = nil;
        if (!HDAppsSupportJournalAllowsNewRestore(state, &policyError)) {
            if (error) *error = policyError ? HDLocalized(policyError) : nil;
            return NO;
        }
        if (state == HDAppsSupportJournalCommitted &&
            !hd_remove_restore_journal(&readError)) {
            if (error) *error = readError ?: @"Cannot remove the completed restore journal";
            return NO;
        }
    }
    NSDictionary *journal = @{ @"Format": @2, @"State": @"Active", @"BundleID": app.bundleID,
                               @"Container": app.container, @"Backup": backup, @"Safety": safety,
                               @"ContainerDevice": @(app.containerDevice), @"ContainerInode": @(app.containerInode),
                               @"Started": NSDate.date };
    return hd_write_restore_journal(journal, error);
}

// Marking committed is the point of no return for a completed restore. It is
// deliberately separate from removal: a committed journal must never cause a
// later rollback, even if the file itself cannot be deleted right now.
static BOOL hd_mark_restore_journal_committed(NSString **error)
{
    BOOL exists = NO;
    NSMutableDictionary *journal = nil;
    NSString *readError = nil;
    if (!hd_read_restore_journal(&journal, &exists, &readError)) {
        if (error) *error = readError;
        return NO;
    }
    if (!exists) return YES;
    journal[@"State"] = @"Committed";
    return hd_write_restore_journal(journal, error);
}

static BOOL hd_remove_restore_journal(NSString **error)
{
    NSString *path = hd_restore_journal_path();
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:path]) return YES;
    NSError *removeError = nil;
    if (![fm removeItemAtPath:path error:&removeError]) {
        if (error) *error = removeError.localizedDescription ?: @"Cannot remove the restore recovery journal";
        return NO;
    }
    return YES;
}

// A journal that can't be used is renamed, not deleted: it stops blocking
// restores, and the file is still there to look at.
static BOOL hd_set_restore_journal_aside(void)
{
    NSString *path = hd_restore_journal_path();
    NSString *aside = [path.stringByDeletingLastPathComponent stringByAppendingPathComponent:
                       [NSString stringWithFormat:@"restore-journal-set-aside-%@.plist", NSUUID.UUID.UUIDString]];
    BOOL moved = [NSFileManager.defaultManager moveItemAtPath:path toPath:aside error:nil];
    hd_log(@"restore recovery: unusable journal %@", moved ? [@"set aside as " stringByAppendingString:aside.lastPathComponent]
                                                           : @"could not be set aside");
    return moved;
}

static BOOL hd_finish_restore_journal(NSString **error)
{
    if (!hd_mark_restore_journal_committed(error)) return NO;
    return hd_remove_restore_journal(error);
}

// `accepted` (optional): part -> content hash the user confirmed for a backup
// that was edited after it was made (files swapped in from another backup).
// The backup must still match what was confirmed, so nothing changes unseen
// between the confirmation and the restore.
static BOOL hd_validate_backup_hashes_accepting(NSString *backup, NSArray<NSString *> *parts,
                                                NSDictionary *manifest, NSDictionary<NSString *, NSString *> *accepted,
                                                NSString **error)
{
    NSDictionary *hashes = manifest[@"PartHashes"];
    if (!hashes && !accepted) return YES;   // backups made before content hashes existed
    if (accepted && ![[NSSet setWithArray:accepted.allKeys] isEqualToSet:[NSSet setWithArray:parts]]) {
        if (error) *error = HDLocalized(@"The selected backup changed before restore");
        return NO;
    }
    for (NSString *part in parts) {
        NSString *expected = accepted[part] ?: hashes[part];
        if (![expected isKindOfClass:NSString.class] || !expected.length) {
            if (error) *error = HDLocalizedFormat(@"The backup has no hash for %@", part);
            return NO;
        }
        BOOL exists = NO;
        NSString *actual = HDAppsSupportTreeContentSignature([backup stringByAppendingPathComponent:part],
                                                              &exists, error);
        if (!actual || !exists || ![actual isEqualToString:expected]) {
            if (error) *error = HDLocalizedFormat(@"The backup's %@ contents changed after it was created", part);
            return NO;
        }
    }
    return YES;
}

static BOOL hd_validate_backup_hashes(NSString *backup, NSArray<NSString *> *parts,
                                      NSDictionary *manifest, NSString **error)
{
    return hd_validate_backup_hashes_accepting(backup, parts, manifest, nil, error);
}

// The listing a backup recorded for each part, or nil when it has none (made
// before listings existed) or it cannot be read.
static NSDictionary<NSString *, NSDictionary *> *hd_backup_listing(NSString *backup)
{
    struct stat st;
    NSString *path = [backup stringByAppendingPathComponent:kBackupListing];
    if (lstat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) return nil;
    NSData *data = [NSData dataWithContentsOfFile:path];
    id listing = data ? [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable
                                                                   format:NULL error:NULL] : nil;
    return [listing isKindOfClass:NSDictionary.class] ? listing : nil;
}

// Parts whose contents differ from the manifest (part -> current hash), or
// nil with an error. Empty when the backup is as it was made. `details`
// (optional) gets part -> a short summary of the files that differ, from the
// listing the backup recorded when it was made; a part without a listing (a
// backup made before 0.9.31) gets none.
static NSDictionary<NSString *, NSString *> *hd_backup_edited_parts(NSString *backup, NSString *bundleID, NSDictionary **approved,
                                                                    NSDictionary<NSString *, NSString *> **details, NSString **error)
{
    NSArray<NSString *> *parts = nil;
    NSDictionary *manifest = nil;
    if (details) *details = @{};
    if (!hd_validate_backup(backup, bundleID, YES, &parts, &manifest, NULL, error)) return nil;
    NSDictionary *hashes = manifest[@"PartHashes"];
    NSMutableDictionary *edited = [NSMutableDictionary new];
    NSMutableDictionary *current = [NSMutableDictionary new];
    if (![hashes isKindOfClass:NSDictionary.class]) return edited;
    NSDictionary *recorded = hd_backup_listing(backup);
    NSMutableDictionary<NSString *, NSString *> *summaries = [NSMutableDictionary new];
    for (NSString *part in parts) {
        BOOL exists = NO;
        id before = recorded[part];
        NSMutableDictionary<NSString *, NSString *> *listing = [before isKindOfClass:NSDictionary.class] ? [NSMutableDictionary new] : nil;
        NSString *actual = HDAppsSupportTreeContentSignatureListing([backup stringByAppendingPathComponent:part], &exists, listing, error);
        if (!actual || !exists) return nil;
        current[part] = actual;
        if ([actual isEqual:hashes[part]]) continue;
        edited[part] = actual;
        if (!listing) {
            hd_log(@"  %@: no file listing (backup made before 0.9.31)", part);
            continue;
        }
        NSDictionary *diff = HDAppsSupportListingDiff(before, listing);
        for (NSString *kind in @[@"changed", @"removed", @"added"])
            for (NSString *relative in diff[kind])
                hd_log(@"  %@ %@/%@: %@ -> %@", kind, part, relative,
                       before[relative] ?: @"-", listing[relative] ?: @"-");
        summaries[part] = HDAppsSupportListingDiffSummary(diff, part, 3);
    }
    *approved = [current copy];
    if (details) *details = [summaries copy];
    return edited;
}

// What a restore of `backup` would change in the live data: paths (with their
// part in front, e.g. "Library/Preferences/a.plist") that changed, are new or
// were deleted since the backup, and files that couldn't be read. Nothing is
// written. nil with *error when the backup or the live data can't be read.
static NSDictionary<NSString *, NSArray<NSString *> *> *hd_compare_backup_with_live(NSString *backup, NSString *bundleID, NSString *container,
                                                                                    void (^progress)(NSString *part, NSUInteger done, NSUInteger total),
                                                                                    NSString **error)
{
    NSArray<NSString *> *parts = nil;
    NSDictionary *manifest = nil;
    if (!hd_validate_backup(backup, bundleID, YES, &parts, &manifest, NULL, error)) return nil;
    hd_grant(container);
    if (!hd_list(container, NULL)) {
        if (error) *error = HDLocalized(@"HD Files has no access to the current data right now. Try again.");
        return nil;
    }
    NSDictionary *recordedParts = hd_backup_listing(backup);
    BOOL group = HDAppsSupportIsGroupID(bundleID);
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *all = [NSMutableDictionary new];
    for (NSString *kind in @[@"changed", @"new", @"deleted", @"unreadable"]) all[kind] = [NSMutableArray new];
    for (NSString *part in parts) {
        // A backup made before listings existed: take the listing from its files now.
        id recorded = recordedParts[part];
        if (![recorded isKindOfClass:NSDictionary.class]) {
            NSMutableDictionary<NSString *, NSString *> *fresh = [NSMutableDictionary new];
            BOOL exists = NO;
            if (!HDAppsSupportTreeContentSignatureListing([backup stringByAppendingPathComponent:part], &exists, fresh, error) || !exists) {
                if (error && !*error) *error = HDLocalizedFormat(@"Cannot access %@", part);
                return nil;
            }
            recorded = fresh;
        }
        NSString *live = hd_part_path(container, part);
        NSDictionary<NSString *, NSArray<NSString *> *> *diff = nil;
        struct stat st;
        if (!hd_stat(live, &st)) {
            // The app has no such folder now: everything in the backup's part is gone.
            diff = @{ @"deleted": [[recorded allKeys] sortedArrayUsingSelector:@selector(compare:)] };
        } else {
            diff = HDAppsSupportCompareListingWithTree(recorded, live, nil, ^(NSUInteger done, NSUInteger total) {
                if (progress) progress(part, done, total);
            });
            if (!diff) {
                if (error) *error = HDLocalizedFormat(@"Cannot access %@", part);
                return nil;
            }
        }
        for (NSString *kind in all)
            for (NSString *relative in diff[kind])
                [all[kind] addObject:group ? relative : [part stringByAppendingPathComponent:relative]];
    }
    // A part the backup doesn't hold: unless the backup was imported, the
    // restore empties it, so everything in it now is "new" (and would go).
    if (HDAppsSupportRestorePurgesMissingPart(manifest[@"Reason"])) {
        for (NSString *part in HDAppsSupportBackupParts(bundleID)) {
            if ([parts containsObject:part]) continue;
            NSString *live = hd_part_path(container, part);
            struct stat st;
            if (!hd_stat(live, &st)) continue;   // the app has none now either
            NSDictionary<NSString *, NSArray<NSString *> *> *diff = HDAppsSupportCompareListingWithTree(@{}, live, nil, ^(NSUInteger done, NSUInteger total) {
                if (progress) progress(part, done, total);
            });
            if (!diff) {
                if (error) *error = HDLocalizedFormat(@"Cannot access %@", part);
                return nil;
            }
            for (NSString *relative in diff[@"new"])
                [all[@"new"] addObject:group ? relative : [part stringByAppendingPathComponent:relative]];
        }
    }
    hd_log(@"compare %@ with backup %@: %lu changed, %lu new, %lu deleted, %lu unreadable", bundleID, backup.lastPathComponent,
           (unsigned long)all[@"changed"].count, (unsigned long)all[@"new"].count,
           (unsigned long)all[@"deleted"].count, (unsigned long)all[@"unreadable"].count);
    return all;
}

static BOOL hd_rollback_safety(NSString *container, NSString *bundleID, NSString *safety,
                               dev_t expectedDevice, ino_t expectedInode, NSString **error)
{
    NSArray<NSString *> *parts = nil;
    NSDictionary *safetyManifest = nil;
    if (!hd_validate_container(container, bundleID, expectedDevice, expectedInode, error) ||
        !hd_validate_backup(safety, bundleID, NO, &parts, &safetyManifest, NULL, error) ||
        !hd_validate_backup_hashes(safety, parts, safetyManifest, error)) return NO;
    // Revalidate everything immediately before the first mutation. In
    // particular, a missing named safety part is never interpreted as an
    // instruction to purge the live part.
    if (!hd_validate_container(container, bundleID, expectedDevice, expectedInode, error) ||
        !hd_validate_backup(safety, bundleID, NO, &parts, &safetyManifest, NULL, error) ||
        !hd_validate_backup_hashes(safety, parts, safetyManifest, error)) return NO;
    BOOL ok = YES;
    // A copy taken while the app was writing: the same app can't be expected
    // to hold still while its data is put back.
    BOOL lenient = [safetyManifest[kBackupTakenWhileChanging] isEqual:@YES];
    for (NSString *part in HDAppsSupportBackupParts(bundleID)) {
        NSString *saved = [safety stringByAppendingPathComponent:part];
        NSString *dst = hd_part_path(container, part);
        if (!hd_validate_container(container, bundleID, expectedDevice, expectedInode, error)) {
            ok = NO;
            break;
        }
        if ([parts containsObject:part]) {
            if (!hd_replace_part(saved, dst, lenient, error)) ok = NO;
        } else if (!hd_empty_part(dst, NO, error)) {
            // Strict first, as above; a part the copy doesn't hold was absent
            // (or appeared mid-copy) and is emptied as far as it goes.
            if (lenient) { if (error) *error = nil; ok = hd_empty_part(dst, YES, error); }
            else ok = NO;
        }
        if (!ok) break;
    }
    if (ok && !hd_validate_container(container, bundleID, expectedDevice, expectedInode, error)) ok = NO;
    return ok;
}

// Called on the serial I/O queue at launch. An active journal means termination
// may have left only some restored parts in place, so reapply the safety state.
NSString *hd_recover_interrupted_restore(void)
{
    NSString *path = hd_restore_journal_path();
    NSDictionary *journal = [NSDictionary dictionaryWithContentsOfFile:path];
    if (!journal) return nil;
    NSString *state = [journal[@"State"] isKindOfClass:NSString.class] ? journal[@"State"] : nil;
    if ([state isEqualToString:@"Committed"]) {
        NSString *removeError = nil;
        if (!hd_remove_restore_journal(&removeError)) {
            hd_log(@"restore recovery: committed journal cleanup failed: %@", removeError);
        }
        return nil;
    }
    if (![state isEqualToString:@"Active"]) {
        hd_log(@"restore recovery: unknown journal state at %@", path);
        hd_set_restore_journal_aside();
        return HDLocalized(@"An interrupted restore was found with an unknown recovery state. The journal was retained for manual recovery.");
    }
    NSString *bundleID = journal[@"BundleID"], *container = journal[@"Container"], *safety = journal[@"Safety"];
    NSString *backup = journal[@"Backup"];
    id deviceValue = journal[@"ContainerDevice"];
    id inodeValue = journal[@"ContainerInode"];
    NSString *journalError = nil;
    BOOL stringFields = [bundleID isKindOfClass:NSString.class] && [container isKindOfClass:NSString.class] &&
        [safety isKindOfClass:NSString.class] && [backup isKindOfClass:NSString.class];
    BOOL identityFields = HDAppsSupportIsInteger(deviceValue) && HDAppsSupportIsInteger(inodeValue) &&
        [deviceValue compare:@1] != NSOrderedAscending && [inodeValue compare:@1] != NSOrderedAscending;
    dev_t device = identityFields ? [deviceValue unsignedLongLongValue] : 0;
    ino_t inode = identityFields ? [inodeValue unsignedLongLongValue] : 0;
    BOOL fieldsValid = stringFields && HDAppsSupportIsInteger(journal[@"Format"]) && [journal[@"Format"] unsignedIntegerValue] == 2 &&
        identityFields && bundleID.length && container.length && safety.length && backup.length && device && inode &&
        hd_backup_root_child(backup, bundleID) && hd_backup_root_child(safety, bundleID);
    // Only definite answers count: ENOENT, or a folder with another identity.
    // A refusal (EPERM) may pass, so it keeps the journal for the next launch.
    struct stat containerStat, safetyStat;
    BOOL containerGone = NO, safetyMissing = NO;
    if (fieldsValid) {
        int rc = lstat(container.fileSystemRepresentation, &containerStat);
        // Without a token a folder that exists can be reported as missing
        // (see hd_make_backup_from): ask for access, then look again, before
        // "gone" closes the journal for good.
        if (rc != 0 && errno == ENOENT) {
            if (!hd_grant(container)) hd_grant(container.stringByDeletingLastPathComponent);
            rc = lstat(container.fileSystemRepresentation, &containerStat);
        }
        if (rc != 0) containerGone = errno == ENOENT;
        else containerGone = S_ISDIR(containerStat.st_mode) && (containerStat.st_dev != device || containerStat.st_ino != inode);
        safetyMissing = lstat(safety.fileSystemRepresentation, &safetyStat) != 0 && errno == ENOENT;
    }
    HDAppsSupportJournalFate fate = HDAppsSupportJournalFateFor(fieldsValid, containerGone, safetyMissing);
    if (fate == HDAppsSupportJournalCloseNoContainer || fate == HDAppsSupportJournalCloseNoSafety) {
        // Nothing can be rolled back any more, now or at any later launch.
        NSString *closeError = nil;
        if (hd_remove_restore_journal(&closeError)) {
            hd_log(@"restore recovery for %@: closed without a rollback (%@)", bundleID,
                   fate == HDAppsSupportJournalCloseNoContainer ? @"the container is gone or was replaced" : @"the safety backup is gone");
            return fate == HDAppsSupportJournalCloseNoContainer
                ? [NSString stringWithFormat:HDLocalized(@"An interrupted restore of %@ was closed because the app was removed or reinstalled since. The data from before the restore is kept as backup %@."),
                   bundleID, safety.lastPathComponent]
                : [NSString stringWithFormat:HDLocalized(@"An interrupted restore of %@ could not be undone because its safety backup %@ no longer exists. The recovery was closed; check the app's data and restore a backup if needed."),
                   bundleID, safety.lastPathComponent];
        }
        hd_log(@"restore recovery for %@: the journal could not be removed (%@)", bundleID, closeError);
    }
    if (fate == HDAppsSupportJournalSetAside) hd_set_restore_journal_aside();
    BOOL journalTyped = fieldsValid && hd_validate_container(container, bundleID, device, inode, &journalError);
    if (!journalTyped) {
        hd_log(@"restore recovery: invalid journal or incomplete safety backup at %@", path);
        return [NSString stringWithFormat:HDLocalized(@"An interrupted restore was found, but its recovery journal is invalid. The journal was retained for manual recovery%@."),
                journalError.length ? [NSString stringWithFormat:@" (%@)", journalError] : @""];
    }
    NSString *error = nil;
    if (!hd_rollback_safety(container, bundleID, safety, device, inode, &error)) {
        hd_log(@"restore recovery for %@: FAILED (%@)", bundleID, error);
        return [NSString stringWithFormat:HDLocalized(@"Automatic recovery of %@ failed: %@. The safety backup is %@; see Log."),
                bundleID, error ?: HDLocalized(@"unknown error"), safety.lastPathComponent];
    }
    NSString *commitError = nil;
    NSString *removeError = nil;
    if (!hd_mark_restore_journal_committed(&commitError)) {
        hd_log(@"restore recovery for %@: recovered, journal commit failed (%@)", bundleID, commitError);
        return [NSString stringWithFormat:HDLocalized(@"An interrupted restore of %@ was recovered, but its journal could not be committed (%@). It will be checked again at the next launch."),
                bundleID, commitError ?: HDLocalized(@"unknown error")];
    }
    if (!hd_remove_restore_journal(&removeError)) {
        hd_log(@"restore recovery for %@: recovered, cleanup pending (%@)", bundleID, removeError);
        return [NSString stringWithFormat:HDLocalized(@"An interrupted restore of %@ was recovered. Its committed journal will be cleaned up at the next launch (%@)."),
                bundleID, removeError ?: @"cleanup failed"];
    }
    hd_log(@"restore recovery for %@: OK", bundleID);
    return [NSString stringWithFormat:HDLocalized(@"An interrupted restore of %@ was recovered from its safety backup."), bundleID];
}

// Runs the restore (on the I/O queue) and shows its outcome. When the current
// data can't be copied first because the app keeps writing, nothing was
// changed yet: the user decides whether to go on with a copy taken as it comes.
- (void)runRestore:(HDAppItem *)app from:(NSString *)backup accepting:(NSDictionary<NSString *, NSString *> *)accepted
        tolerating:(BOOL)tolerate
{
    BOOL keptChanging = NO;
    NSString *title = nil, *message = nil;
    hd_restore_backup(app, backup, accepted, tolerate, &keptChanging, NULL, &title, &message);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!keptChanging || tolerate) { [self finish:title message:message]; return; }
        [self setBusy:NO status:nil];
        NSString *body = app.isGroup
            ? HDLocalizedFormat(@"The files in the App Group %@ kept changing, so HD Files could not make a clean copy of the current data before the restore. Nothing was changed.\n\nClose every app that uses the group and try again. Or restore anyway: the copy of the current data is then taken as it is, and files being written at that moment may be incomplete in it. That copy is only needed to put the current data back.", app.bundleID)
            : HDLocalizedFormat(@"%@ kept changing its files, so HD Files could not make a clean copy of the current data before the restore. Nothing was changed.\n\nClose the app (swipe it away in the app switcher), wait a moment and try again. Or restore anyway: the copy of the current data is then taken as it is, and files being written at that moment may be incomplete in it. That copy is only needed to put the current data back.", app.name);
        UIAlertController *ask = hd_alert_controller(@"Current Data Keeps Changing", body, UIAlertControllerStyleAlert);
        [ask addAction:hd_alert_action(HDLocalized(@"Cancel"), UIAlertActionStyleCancel, ^(UIAlertAction *__unused a) { [self scan]; })];
        [ask addAction:hd_alert_action(HDLocalized(@"Try Again"), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
            [self setBusy:YES status:HDLocalizedFormat(@"Restoring %@…", app.name)];
            dispatch_async(hd_io(), ^{ [self runRestore:app from:backup accepting:accepted tolerating:NO]; });
        })];
        [ask addAction:hd_alert_action(HDLocalized(@"Restore Anyway"), UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
            hd_log(@"restore %@: the user chose to restore although the current data keeps changing", app.bundleID);
            [self setBusy:YES status:HDLocalizedFormat(@"Restoring %@…", app.name)];
            dispatch_async(hd_io(), ^{ [self runRestore:app from:backup accepting:accepted tolerating:YES]; });
        })];
        [self presentViewController:ask animated:YES completion:nil];
    });
}

// The restore itself, for the app's own screens and the Shortcuts action.
// *restored (optional) says whether the app now holds the backup's data.
// *keptChanging (optional): nothing was changed, because the current data
// couldn't be copied while the app kept writing; `tolerateChanging` runs it
// again accepting such a copy, once the user agreed.
static void hd_restore_backup(HDAppItem *app, NSString *backup, NSDictionary<NSString *, NSString *> *accepted,
                              BOOL tolerateChanging, BOOL *keptChanging,
                              BOOL *restored, NSString **title, NSString **message)
{
    if (restored) *restored = NO;
    if (keptChanging) *keptChanging = NO;
    // 1. Validate all typed manifest fields and all required parts before any
    // safety backup, journal, purge, or replacement is allowed.
    NSArray<NSString *> *parts = nil;
    NSDictionary *manifest = nil;
    BOOL verified = NO;
    NSString *error = nil;
    if (!hd_validate_backup(backup, app.bundleID, YES, &parts, &manifest, &verified, &error)) {
        *title = HDLocalized(@"Not restored");
        *message = HDLocalizedFormat(@"The backup is not safe to restore (%@). Nothing was changed.", error ?: HDLocalized(@"invalid manifest"));
        return;
    }
    if (!parts.count) {
        // Restoring nothing would empty the app's Documents and Library.
        // Older versions could save such an empty backup when access failed.
        *title = HDLocalized(@"Not restored");
        *message = verified ? HDLocalized(@"This backup is empty (it was made while HD Files had no access to the app). Restoring it would delete the app's data, so nothing was changed.")
                            : HDLocalized(@"The legacy backup is empty. Nothing was changed.");
        return;
    }
    if (!hd_validate_container(app.container, app.bundleID, app.containerDevice, app.containerInode, &error)) {
        *title = HDLocalized(@"Not restored");
        *message = HDLocalizedFormat(@"The selected app container is no longer safe to use (%@). Nothing was changed.", error);
        return;
    }
    if (hd_restore_journal_refuses(&error)) {
        *title = HDLocalized(@"Not restored");
        *message = HDLocalizedFormat(@"The backup is not safe to restore (%@). Nothing was changed.", error ?: HDLocalized(@"see Log"));
        return;
    }
    // 2. Keep the current data and a durable recovery journal before touching
    // anything, so both ordinary failures and process termination are covered.
    BOOL sourceKeptChanging = NO;
    NSString *safety = hd_make_app_backup_tolerating(app.bundleID, app.container, app.containerDevice, app.containerInode,
                                                      kBackupReasonBeforeRestore, tolerateChanging, &sourceKeptChanging, &error);
    if (!safety) {
        if (keptChanging) *keptChanging = sourceKeptChanging;
        *title = HDLocalized(@"Not restored");
        *message = HDLocalizedFormat(@"The current data couldn't be backed up first (%@). Nothing was changed.", error ?: HDLocalized(@"see Log"));
        return;
    }
    // Copy every part into private staging and verify the exact copies that
    // will be installed before starting a journal or touching live data.
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *staging = [NSTemporaryDirectory() stringByAppendingPathComponent:
                         [@"HDAppsRestore-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSError *stageError = nil;
    BOOL staged = [fm createDirectoryAtPath:staging withIntermediateDirectories:NO attributes:nil error:&stageError];
    for (NSString *part in parts) {
        if (!staged) break;
        staged = hd_copy_part_and_verify([backup stringByAppendingPathComponent:part],
                                        [staging stringByAppendingPathComponent:part], NULL, &error);
    }
    if (!staged ||
        !hd_validate_backup_hashes_accepting(staging, parts, manifest, accepted, &error) ||
        !hd_validate_container(app.container, app.bundleID, app.containerDevice, app.containerInode, &error) ||
        !hd_begin_restore_journal(app, backup, safety, &error)) {
        [fm removeItemAtPath:staging error:nil];
        // Nothing was touched, so the copy just made is the same as the live
        // data: it is not left behind as a "Before restore" backup.
        NSString *unusedError = nil;
        if (!hd_delete_backup(safety, &unusedError))
            hd_log(@"restore %@: couldn't remove the unused before-restore backup %@ (%@)", app.bundleID,
                   safety.lastPathComponent, unusedError);
        *title = HDLocalized(@"Not restored");
        *message = HDLocalizedFormat(@"The backup is not safe to restore (%@). Nothing was changed.",
                                     error ?: stageError.localizedDescription ?: HDLocalized(@"The selected backup changed before restore"));
        return;
    }
    BOOL ok = YES;
    NSDictionary *restorePlan = app.isGroup ? @{ kHDGroupBackupPart: @YES }
        : HDRestorePlan([parts containsObject:@"Documents"], [parts containsObject:@"Library"]);
    BOOL purgeMissing = HDAppsSupportRestorePurgesMissingPart(manifest[@"Reason"]);
    for (NSString *part in HDAppsSupportBackupParts(app.bundleID)) {
        if (!ok) break;
        NSString *src = [staging stringByAppendingPathComponent:part];
        NSString *dst = hd_part_path(app.container, part);
        if (!hd_validate_container(app.container, app.bundleID, app.containerDevice, app.containerInode, &error)) {
            ok = NO;
            break;
        }
        if ([restorePlan[part] boolValue]) {
            // With the user's consent to restore while the app writes, a part
            // that doesn't hold still is not a failure (see hd_install_part).
            BOOL installed = hd_install_part(src, dst, NO, &error);
            if (!installed && tolerateChanging) {
                hd_log(@"restore %@: %@ did not hold still (%@); installing the backup over it", app.bundleID, part, error ?: @"no reason");
                error = nil;
                installed = hd_install_part(src, dst, YES, &error);
            }
            if (!installed) { ok = NO; break; }
        } else if (!purgeMissing) {
            hd_log(@"restore %@: the imported backup holds no %@; the app's %@ is left as it is", app.bundleID, part, part);
        } else if (!hd_empty_part(dst, NO, &error)) {
            if (!tolerateChanging) { ok = NO; break; }
            error = nil;
            (void)hd_empty_part(dst, YES, &error);
        }
    }
    [fm removeItemAtPath:staging error:nil];
    if (ok && !hd_validate_container(app.container, app.bundleID, app.containerDevice, app.containerInode, &error))
        ok = NO;
    if (ok) {
        NSString *commitError = nil;
        NSString *removeError = nil;
        if (hd_mark_restore_journal_committed(&commitError)) {
            BOOL removed = hd_remove_restore_journal(&removeError);
            if (!removed) hd_log(@"restore %@: journal cleanup pending (%@)", app.bundleID, removeError);
            hd_log(@"restore %@ from %@: OK", app.bundleID, backup.lastPathComponent);
            *title = HDLocalized(@"Restored");
            if (restored) *restored = YES;
            NSString *cleanup = removed ? @"" : HDLocalized(@" The recovery journal is committed and will be cleaned up at the next launch.");
            // Keep Data Before Restore off: the safety backup was only needed
            // while the restore could still fail. Kept while the journal still
            // points at it.
            NSString *discardError = nil;
            if (!hd_keep_before_restore() && removed) {
                if (hd_delete_backup(safety, &discardError)) {
                    hd_log(@"restore %@: removed the before-restore backup %@ (Keep Data Before Restore is off)",
                           app.bundleID, safety.lastPathComponent);
                    *message = app.isGroup
                        ? HDLocalizedFormat(@"The App Group %@ holds the backup's files again. The data from before was not kept (Keep Data Before Restore is off).", app.name)
                        : HDLocalizedFormat(@"Open %@ to use the restored Documents and Library; tmp was not changed. The data from before was not kept (Keep Data Before Restore is off).", app.name);
                    return;
                }
                hd_log(@"restore %@: couldn't remove the before-restore backup %@ (%@)", app.bundleID,
                       safety.lastPathComponent, discardError);
            }
            *message = app.isGroup
                ? HDLocalizedFormat(@"The App Group %@ holds the backup's files again. The data from before is kept as backup %@.%@", app.name, safety.lastPathComponent, cleanup)
                : HDLocalizedFormat(@"Open %@ to use the restored Documents and Library. The data from before is kept as backup %@; tmp was not changed. Keep the app closed during this operation.%@", app.name, safety.lastPathComponent, cleanup);
            return;
        }
        // The journal is still Active. Rolling back is the only safe outcome
        // if it cannot be marked committed, because a completed restore must
        // not be rolled back by the next launch.
        error = HDLocalizedFormat(@"The restore finished, but its recovery journal could not be committed (%@)", commitError);
    }
    hd_log(@"restore %@ from %@: FAILED (%@), rolling back", app.bundleID, backup.lastPathComponent, error);
    NSString *rollbackError = nil;
    BOOL rolledBack = hd_rollback_safety(app.container, app.bundleID, safety,
                                          app.containerDevice, app.containerInode, &rollbackError);
    // Keep the journal when the rollback failed, so the next launch tries the
    // recovery again instead of leaving the app half restored.
    NSString *cleanupError = nil;
    BOOL cleared = NO;
    if (rolledBack) cleared = hd_finish_restore_journal(&cleanupError);
    if (!rolledBack) cleanupError = @"kept for recovery at the next launch";
    hd_log(@"restore %@: rollback %@, journal %@", app.bundleID,
           rolledBack ? @"OK" : @"FAILED", cleared ? @"cleared" : cleanupError);
    *title = HDLocalized(@"Restore failed");
    *message = rolledBack
        ? [NSString stringWithFormat:@"%@. The previous data was put back.%@", error ?: HDLocalized(@"Some files couldn't be written"),
           cleared ? @"" : HDLocalized(@" Recovery will run again at the next launch because the journal could not be removed.")]
        : [NSString stringWithFormat:@"%@, and putting the previous data back also failed (%@). It is in backup %@; see the Log.%@",
           error ?: HDLocalized(@"Some files couldn't be written"), rollbackError ?: HDLocalized(@"see Log"), safety.lastPathComponent,
           cleared ? @"" : HDLocalized(@" Recovery will run again at the next launch.")];
}

@end
