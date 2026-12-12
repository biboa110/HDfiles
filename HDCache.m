//
//  HDCache.m
//  HD Files cache cleaner
//  GPL-3.0-or-later.
//

#import "HDCache.h"
#import "HDDir.h"
#import "HDUI.h"
#import "HDScanTask.h"
#import "HDScanJournal.h"
#import "HDAccess.h"
#import "HDLaunchServices.h"
#import "HDCacheSafety.h"
#import "HDAccessSafety.h"

#import <errno.h>
#import <sys/stat.h>
#import <sys/xattr.h>

#pragma mark - Cache cleaner

// Where iOS keeps crash and diagnostic reports: mobile's Library (the paths
// in the OS's own code), and the osanalytics system group as a fallback.
// That folder doesn't exist on iOS 27.0.1, which made Crash Logs "limited".
static NSArray<NSString *> *HDCacheCrashLogCandidates(void)
{
    return @[@"/private/var/mobile/Library/Logs/CrashReporter",
             @"/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.osanalytics/Library/Logs/CrashReporter"];
}

@interface HDCacheTargetRecord : NSObject
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *relativePath;
@property (nonatomic) BOOL existed;
@property (nonatomic) BOOL identityKnown;
@property (nonatomic) dev_t device;
@property (nonatomic) ino_t inode;
@property (nonatomic) mode_t mode;
@end
@implementation HDCacheTargetRecord
@end

@interface HDCacheItem : NSObject
@property (nonatomic, copy) NSString *name;        // app name or "Crash Logs"
@property (nonatomic, copy) NSString *bundleID;    // for the icon; nil for logs
@property (nonatomic, copy) NSArray<NSString *> *targets;  // dirs to purge
@property (nonatomic) unsigned long long cacheBytes;
@property (nonatomic) unsigned long long tempBytes;
@property (nonatomic) BOOL cacheKnown;
@property (nonatomic) BOOL tempKnown;
@property (nonatomic) BOOL limited;
@property (nonatomic) BOOL crashLogs;
@property (nonatomic, copy) NSString *containerPath;
@property (nonatomic) BOOL containerIdentityKnown;
@property (nonatomic) dev_t containerDevice;
@property (nonatomic) ino_t containerInode;
@property (nonatomic) mode_t containerMode;
@property (nonatomic, copy) NSArray<HDCacheTargetRecord *> *targetRecords;
@property (nonatomic) BOOL selected;
@property (nonatomic, readonly) unsigned long long bytes;
// A folder/file added from the file browser: its path in the container.
@property (nonatomic, copy) NSString *customRelative;
@property (nonatomic) BOOL customIsFile;
@property (nonatomic) BOOL customAutoSelect;   // selected like caches
@end
@implementation HDCacheItem
- (unsigned long long)bytes { return self.cacheBytes + self.tempBytes; }
@end

static void HDCacheSelectionCategories(NSArray<HDCacheItem *> *items,
                                       BOOL *hasApps,
                                       BOOL *hasCrashLogs,
                                       NSUInteger *appCount)
{
    BOOL apps = NO, crashLogs = NO;
    NSUInteger count = 0;
    for (HDCacheItem *item in items) {
        if (item.crashLogs) {
            crashLogs = YES;
        } else {
            apps = YES;
            count++;
        }
    }
    if (hasApps) *hasApps = apps;
    if (hasCrashLogs) *hasCrashLogs = crashLogs;
    if (appCount) *appCount = count;
}

static NSString *HDCacheConfirmationScope(NSArray<HDCacheItem *> *items)
{
    BOOL hasApps = NO, hasCrashLogs = NO;
    NSUInteger appCount = 0;
    HDCacheSelectionCategories(items, &hasApps, &hasCrashLogs, &appCount);
    if (hasApps && hasCrashLogs) {
        return HDLocalizedFormat(appCount == 1
                ? @"Delete Library/Caches and tmp for %lu app, plus Crash Logs"
                : @"Delete Library/Caches and tmp for %lu apps, plus Crash Logs",
                (unsigned long)appCount);
    }
    if (hasApps) {
        return HDLocalizedFormat(appCount == 1
                ? @"Delete Library/Caches and tmp for %lu app"
                : @"Delete Library/Caches and tmp for %lu apps",
                (unsigned long)appCount);
    }
    if (hasCrashLogs) return HDLocalized(@"Delete Crash Logs");
    return HDLocalized(@"Delete the selected cache targets");
}

static NSString *HDCacheFooterScope(NSArray<HDCacheItem *> *items)
{
    BOOL hasApps = NO, hasCrashLogs = NO;
    HDCacheSelectionCategories(items, &hasApps, &hasCrashLogs, NULL);
    if (hasApps && hasCrashLogs) {
        return HDLocalized(@"Clears each selected app's Library/Caches and tmp, and deletes selected Crash Logs. Apps rebuild their caches as you use them; some keep offline content (music, maps, downloads) there and will download it again. No backup is kept.");
    }
    if (hasApps) {
        return HDLocalized(@"Clears each selected app's Library/Caches and tmp. Apps rebuild their caches as you use them; some keep offline content (music, maps, downloads) there and will download it again. No backup is kept.");
    }
    if (hasCrashLogs) return HDLocalized(@"Deletes selected Crash Logs. This cannot be undone. No backup is kept.");
    return HDLocalized(@"Select app caches or Crash Logs to see the deletion scope. No backup is kept.");
}

typedef NS_ENUM(NSInteger, HDCacheMeasurementState) {
    HDCacheMeasurementMissing,
    HDCacheMeasurementKnown,
    HDCacheMeasurementLimited,
    HDCacheMeasurementCancelled,
};

static HDCacheMeasurementState HDCacheMeasureDirectory(NSString *path, NSString *taskID,
                                                        HDScanCancellation *cancellation,
                                                        unsigned long long *bytes)
{
    unsigned long long total = 0;
    HDMeasureResult result = hd_measure_tree_resumable(path, @"clean", taskID, cancellation, &total, ^(void (^work)(void)) { hd_scan_read(work); });
    switch (result) {
        case HDMeasureResultMissing:
            return HDCacheMeasurementMissing;
        case HDMeasureResultKnown:
            if (bytes) *bytes = total;
            return HDCacheMeasurementKnown;
        case HDMeasureResultCancelled:
            return HDCacheMeasurementCancelled;
        case HDMeasureResultLimited:
            hd_log(@"cache scan: limited tree measurement for %@", path);
            return HDCacheMeasurementLimited;
    }
    return HDCacheMeasurementLimited;
}

typedef NS_ENUM(NSInteger, HDCachePathState) {
    HDCachePathMissing,
    HDCachePathExisting,
    HDCachePathInaccessible,
};

static HDCachePathState HDCacheInspectPath(NSString *path, struct stat *st)
{
    if (hd_stat(path, st)) return HDCachePathExisting;
    struct stat direct = {0};
    if (lstat(path.fileSystemRepresentation, &direct) == 0) {
        if (st) *st = direct;
        return HDCachePathExisting;
    }
    if (errno == ENOENT || errno == ENOTDIR) return HDCachePathMissing;
    return HDCachePathInaccessible;
}

static HDCacheTargetRecord *HDCacheTargetRecordForPath(NSString *path, NSString *relativePath)
{
    HDCacheTargetRecord *record = [HDCacheTargetRecord new];
    record.path = path;
    record.relativePath = relativePath;
    struct stat st = {0};
    HDCachePathState state = HDCacheInspectPath(path, &st);
    if (state == HDCachePathExisting) {
        record.existed = YES;
        record.identityKnown = YES;
        record.device = st.st_dev;
        record.inode = st.st_ino;
        record.mode = st.st_mode & S_IFMT;
    }
    return record;
}

static void HDCacheCaptureContainerIdentity(HDCacheItem *item)
{
    struct stat st = {0};
    if (item.containerPath.length && hd_stat(item.containerPath, &st) && S_ISDIR(st.st_mode)) {
        item.containerIdentityKnown = YES;
        item.containerDevice = st.st_dev;
        item.containerInode = st.st_ino;
        item.containerMode = st.st_mode & S_IFMT;
    }
}

static BOOL HDCacheRecordIdentityMatches(HDCacheTargetRecord *record, NSString **reason)
{
    struct stat st = {0};
    HDCachePathState state = HDCacheInspectPath(record.path, &st);
    if (!record.existed) {
        if (state == HDCachePathMissing) return YES;
        if (reason) *reason = [NSString stringWithFormat:@"%@ appeared after the scan", record.path];
        return NO;
    }
    if (state != HDCachePathExisting || !record.identityKnown ||
        st.st_dev != record.device || st.st_ino != record.inode ||
        (st.st_mode & S_IFMT) != record.mode) {
        if (reason) *reason = [NSString stringWithFormat:@"%@ changed after the scan", record.path];
        return NO;
    }
    return YES;
}

// One of the known crash log folders, spelled exactly, with no link on the
// way and resolving to itself. (Compared without stringByStandardizingPath:
// that drops "/private" only when it can check the path, so the comparison
// with realpath's spelling depended on access.)
static BOOL HDCacheCrashPathIsSafe(NSString *path)
{
    return [HDCacheCrashLogCandidates() containsObject:path] &&
           HDCacheSafetyHasNoSymlinkAncestry(path, YES) &&
           [HDCacheSafetyCanonicalPath(path) isEqualToString:path];
}

// Why the crash-log path check failed, for the Log: the first ancestor that
// can't be checked or is a link, or the canonical spelling it resolves to.
static NSString *HDCacheCrashPathProblem(NSString *path)
{
    NSString *prefix = @"/";
    for (NSString *part in [path.pathComponents subarrayWithRange:NSMakeRange(1, path.pathComponents.count - 1)]) {
        prefix = [prefix stringByAppendingPathComponent:part];
        struct stat st = {0};
        if (lstat(prefix.fileSystemRepresentation, &st) != 0)
            return [NSString stringWithFormat:@"lstat %@: %s (errno %d)", prefix, strerror(errno), errno];
        if (S_ISLNK(st.st_mode)) return [NSString stringWithFormat:@"%@ is a symbolic link", prefix];
    }
    return [NSString stringWithFormat:@"resolves to %@", HDCacheSafetyCanonicalPath(path)];
}

#pragma mark Custom targets

static NSString *const kHDCacheCustomTargetsPref = @"HDCleanerCustomTargets";

static NSArray<NSDictionary *> *hd_cache_custom_targets(void)
{
    NSMutableArray *out = [NSMutableArray new];
    id stored = [NSUserDefaults.standardUserDefaults objectForKey:kHDCacheCustomTargetsPref];
    if (![stored isKindOfClass:NSArray.class]) return out;
    for (id t in stored)
        if ([t isKindOfClass:NSDictionary.class] && [t[@"bundle"] isKindOfClass:NSString.class] &&
            [(NSString *)t[@"bundle"] length] && HDCacheCustomRelativeValid(t[@"path"])) [out addObject:t];
    return out;
}

BOOL hd_cache_custom_target_contains(NSString *bundleID, NSString *relative)
{
    for (NSDictionary *t in hd_cache_custom_targets())
        if ([t[@"bundle"] isEqualToString:bundleID] && [t[@"path"] isEqualToString:relative]) return YES;
    return NO;
}

NSDictionary *hd_cache_custom_target_for_path(NSString *path)
{
    NSString *container = nil;
    NSString *relative = HDCacheCustomRelativeForPath(path, &container);
    if (!relative) return nil;
    NSArray<NSDictionary *> *sameRelative = [hd_cache_custom_targets() filteredArrayUsingPredicate:
        [NSPredicate predicateWithBlock:^BOOL(NSDictionary *t, NSDictionary *__unused b) { return [t[@"path"] isEqualToString:relative]; }]];
    for (NSDictionary *t in sameRelative)
        if ([t[@"container"] isEqual:container]) return t;
    if (!sameRelative.count) return nil;
    // A reinstalled app has a new folder: the entry is the app's, so it is
    // found by the app's identifier (as the scan does). Called for menus on
    // the main thread: only what answers at once, no access request.
    char buf[512];
    ssize_t len = getxattr(container.fileSystemRepresentation, "com.apple.containermanager.identifier", buf, sizeof(buf) - 1, 0, 0);
    NSString *bundle = nil;
    if (len > 0) { buf[len] = 0; bundle = [NSString stringWithUTF8String:buf]; }
    if (!bundle.length && hd_display_names_loaded()) bundle = hd_bundle_id_for_container(container);
    if (!bundle.length) return nil;
    for (NSDictionary *t in sameRelative)
        if ([t[@"bundle"] isEqualToString:bundle]) return t;
    return nil;
}

void hd_cache_custom_target_add(NSString *bundleID, NSString *appName, NSString *container, NSString *relative, BOOL isFile,
                                BOOL autoSelect)
{
    if (!bundleID.length || !HDCacheCustomRelativeValid(relative) || hd_cache_custom_target_contains(bundleID, relative)) return;
    NSMutableArray *targets = [hd_cache_custom_targets() mutableCopy];
    [targets addObject:@{@"bundle": bundleID, @"app": appName ?: bundleID, @"container": container ?: @"",
                         @"path": relative, @"file": @(isFile), @"auto": @(autoSelect)}];
    [NSUserDefaults.standardUserDefaults setObject:targets forKey:kHDCacheCustomTargetsPref];
    hd_log(@"cache cleaner: added %@ of %@", relative, bundleID);
}

void hd_cache_custom_target_set_auto_select(NSString *bundleID, NSString *relative, BOOL autoSelect)
{
    NSMutableArray *targets = [NSMutableArray new];
    for (NSDictionary *t in hd_cache_custom_targets()) {
        if ([t[@"bundle"] isEqualToString:bundleID] && [t[@"path"] isEqualToString:relative]) {
            NSMutableDictionary *changed = [t mutableCopy];
            changed[@"auto"] = @(autoSelect);
            [targets addObject:changed];
        } else [targets addObject:t];
    }
    [NSUserDefaults.standardUserDefaults setObject:targets forKey:kHDCacheCustomTargetsPref];
}

void hd_cache_custom_target_remove(NSString *bundleID, NSString *relative)
{
    NSMutableArray *targets = [NSMutableArray new];
    for (NSDictionary *t in hd_cache_custom_targets())
        if (!([t[@"bundle"] isEqualToString:bundleID] && [t[@"path"] isEqualToString:relative])) [targets addObject:t];
    [NSUserDefaults.standardUserDefaults setObject:targets forKey:kHDCacheCustomTargetsPref];
}

// Deletes the scanned file of a custom target: through its no-follow parent,
// only while it is still the same regular file.
static BOOL HDCacheDeleteCustomFile(HDCacheTargetRecord *record, unsigned long long *freed)
{
    if (!record.existed) return YES;
    int parent = HDOpenDirectoryNoLinks(record.path.stringByDeletingLastPathComponent);
    if (parent < 0) return errno == ENOENT;
    const char *name = record.path.lastPathComponent.fileSystemRepresentation;
    struct stat st = {0};
    BOOL ok = YES;
    if (fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) == 0) {
        if (!S_ISREG(st.st_mode) || st.st_dev != record.device || st.st_ino != record.inode) ok = NO;
        else if (unlinkat(parent, name, 0) == 0) { if (freed) *freed += (unsigned long long)st.st_size; }
        else ok = NO;
    } else ok = errno == ENOENT;
    close(parent);
    return ok;
}

static BOOL HDCacheValidateItem(HDCacheItem *item, NSString **reason)
{
    if (item.limited) {
        if (reason) *reason = HDLocalized(@"the scan had limited access");
        return NO;
    }
    if (item.crashLogs) {
        BOOL safe = HDCacheCrashPathIsSafe(item.targets.firstObject) ||
            (hd_grant(item.targets.firstObject) && HDCacheCrashPathIsSafe(item.targets.firstObject));
        if (item.targetRecords.count != 1 || !safe) {
            if (reason) *reason = HDLocalized(@"the crash-log target is not the expected canonical directory");
            return NO;
        }
        return HDCacheRecordIdentityMatches(item.targetRecords.firstObject, reason);
    }
    if (item.customRelative) {
        if (!HDCacheCustomRelativeValid(item.customRelative) || item.targetRecords.count != 1 || item.targets.count != 1 ||
            ![item.targets[0] isEqualToString:item.targetRecords[0].path] ||
            ![item.targetRecords[0].relativePath isEqualToString:item.customRelative]) {
            if (reason) *reason = HDLocalized(@"the scanned cache targets are incomplete");
            return NO;
        }
    } else if (item.targetRecords.count != 2 || item.targets.count != 2 ||
        ![item.targets[0] isEqualToString:item.targetRecords[0].path] ||
        ![item.targets[1] isEqualToString:item.targetRecords[1].path]) {
        if (reason) *reason = HDLocalized(@"the scanned cache targets are incomplete");
        return NO;
    }
    if (!item.containerIdentityKnown || !HDCacheSafetyHasNoSymlinkAncestry(item.containerPath, NO)) {
        if (reason) *reason = HDLocalized(@"the app container identity or ancestry is unavailable");
        return NO;
    }
    struct stat container = {0};
    if (HDCacheInspectPath(item.containerPath, &container) != HDCachePathExisting ||
        !S_ISDIR(container.st_mode) || container.st_dev != item.containerDevice ||
        container.st_ino != item.containerInode || (container.st_mode & S_IFMT) != item.containerMode) {
        if (reason) *reason = [NSString stringWithFormat:@"%@ changed after the scan", item.name];
        return NO;
    }
    NSString *label = hd_container_label(item.containerPath);
    if (!item.bundleID.length || ![label isEqualToString:item.bundleID]) {
        if (reason) *reason = [NSString stringWithFormat:@"%@ no longer has the scanned container identity", item.name];
        return NO;
    }
    for (HDCacheTargetRecord *record in item.targetRecords) {
        if (!HDCacheSafetyTargetMatchesContainer(record.path, item.containerPath, record.relativePath)) {
            if (reason) *reason = [NSString stringWithFormat:@"%@ has unsafe path ancestry", record.path];
            return NO;
        }
        if (!HDCacheRecordIdentityMatches(record, reason)) return NO;
    }
    return YES;
}

// Row: selection circle, icon, name with "cache · temp" below, size in a
// fixed right-hand column so long names never push it out.
@interface HDCleanerCell : UITableViewCell
@property (nonatomic, strong) UIImageView *checkView, *iconView;
@property (nonatomic, strong) UILabel *nameLabel, *detailLabel, *sizeLabel;
@end

@implementation HDCleanerCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier
{
    if ((self = [super initWithStyle:style reuseIdentifier:reuseIdentifier])) {
        _checkView = [UIImageView new];
        _checkView.contentMode = UIViewContentModeScaleAspectFit;
        _iconView = [UIImageView new];
        _iconView.contentMode = UIViewContentModeScaleAspectFit;
        _iconView.layer.cornerRadius = 8;
        _iconView.layer.cornerCurve = kCACornerCurveContinuous;
        _iconView.clipsToBounds = YES;
        _nameLabel = [UILabel new];
        _nameLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
        _nameLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        _detailLabel = [UILabel new];
        _detailLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        _detailLabel.textColor = UIColor.secondaryLabelColor;
        _detailLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        _sizeLabel = [UILabel new];
        _sizeLabel.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightSemibold];
        // Trailing edge in both layout directions.
        _sizeLabel.textAlignment = [UIView userInterfaceLayoutDirectionForSemanticContentAttribute:self.semanticContentAttribute]
            == UIUserInterfaceLayoutDirectionRightToLeft ? NSTextAlignmentLeft : NSTextAlignmentRight;
        for (UIView *v in @[_checkView, _iconView, _nameLabel, _detailLabel, _sizeLabel]) {
            v.translatesAutoresizingMaskIntoConstraints = NO;
            [self.contentView addSubview:v];
        }
        [_sizeLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [_sizeLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        UILayoutGuide *m = self.contentView.layoutMarginsGuide;
        [NSLayoutConstraint activateConstraints:@[
            [_checkView.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
            [_checkView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_checkView.widthAnchor constraintEqualToConstant:24],
            [_checkView.heightAnchor constraintEqualToConstant:24],
            [_iconView.leadingAnchor constraintEqualToAnchor:_checkView.trailingAnchor constant:12],
            [_iconView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_iconView.widthAnchor constraintEqualToConstant:36],
            [_iconView.heightAnchor constraintEqualToConstant:36],
            [_sizeLabel.trailingAnchor constraintEqualToAnchor:m.trailingAnchor],
            [_sizeLabel.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_sizeLabel.widthAnchor constraintGreaterThanOrEqualToConstant:76],
            [_nameLabel.leadingAnchor constraintEqualToAnchor:_iconView.trailingAnchor constant:12],
            [_nameLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_sizeLabel.leadingAnchor constant:-8],
            [_nameLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:11],
            [_detailLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.leadingAnchor],
            [_detailLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_sizeLabel.leadingAnchor constant:-8],
            [_detailLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:2],
            [_detailLabel.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-11],
        ]];
    }
    return self;
}

@end

// Summary card: reclaimable total, a bar for the selected share, status.
@interface HDSummaryCell : UITableViewCell
@property (nonatomic, strong) UILabel *captionLabel, *totalLabel, *statusLabel;
@property (nonatomic, strong) UIProgressView *bar;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@end

@implementation HDSummaryCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier
{
    if ((self = [super initWithStyle:style reuseIdentifier:reuseIdentifier])) {
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        _captionLabel = [UILabel new];
        _captionLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        _captionLabel.textColor = UIColor.secondaryLabelColor;
        _totalLabel = [UILabel new];
        _totalLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleLargeTitle]
                            scaledFontForFont:[UIFont systemFontOfSize:34 weight:UIFontWeightBold]];
        _totalLabel.adjustsFontForContentSizeCategory = YES;
        _bar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        _bar.progressTintColor = UIColor.systemBlueColor;
        _statusLabel = [UILabel new];
        _statusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        _statusLabel.textColor = UIColor.secondaryLabelColor;
        _statusLabel.numberOfLines = 0;
        _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        _spinner.hidesWhenStopped = YES;
        UIStackView *captionRow = [[UIStackView alloc] initWithArrangedSubviews:@[_captionLabel, _spinner]];
        captionRow.spacing = 8;
        captionRow.alignment = UIStackViewAlignmentCenter;
        UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[captionRow, _totalLabel, _bar, _statusLabel]];
        stack.axis = UILayoutConstraintAxisVertical;
        stack.spacing = 6;
        [stack setCustomSpacing:10 afterView:_totalLabel];
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        [self.contentView addSubview:stack];
        UILayoutGuide *m = self.contentView.layoutMarginsGuide;
        [NSLayoutConstraint activateConstraints:@[
            [stack.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
            [stack.trailingAnchor constraintEqualToAnchor:m.trailingAnchor],
            [stack.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:14],
            [stack.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-14],
        ]];
    }
    return self;
}

@end

// Names a row across scans (the items themselves are rebuilt each time).
static NSString *HDCacheSelectionKey(HDCacheItem *item)
{
    return [NSString stringWithFormat:@"%@\n%@\n%@\n%d", item.containerPath ?: @"", item.bundleID ?: @"",
            item.customRelative ?: @"", (int)item.crashLogs];
}

@implementation HDCacheCleanerViewController {
    HDScanTask *_scanTask;
    NSDictionary *_shownScanResult;
    BOOL _selectNextResult;   // the scan finishing right now ran on this screen
    // Rows the user unchecked by hand. A rescan that starts on its own (after
    // 10 minutes, after cleaning) must not check them again; a pull to
    // refresh starts over.
    NSMutableSet<NSString *> *_handDeselected;
    BOOL _resumeScan;

    NSArray<HDCacheItem *> *_items;
    NSArray<HDCacheItem *> *_visibleItems;
    NSString *_query;
    NSString *_status;   // scan / clean progress, nil when idle
    NSString *_listNote; // what the navigation prompt would say, where the tab bar covers it
    NSString *_result;   // last clean result
    BOOL _scanning, _cleaning, _scanLimited, _cleanRequiresRescan;
    // A refresh asked for while cleaning runs once the cleaning has ended:
    // a scan must not replace the list (or the Stop button) under it.
    BOOL _refreshAfterClean, _rescanAfterClean;
    HDScanCancellation *_scanCancellation;
    HDScanCancellation *_cleanCancellation;
    NSUInteger _scanGeneration;
    float _scanProgress;   // 0…1 while scanning
    unsigned long long _scanBytes;   // found so far while scanning
}

- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }


- (NSDictionary *)snapshotRows:(NSArray<HDCacheItem *> *)rows note:(NSString *)note
{
    NSMutableArray *saved = [NSMutableArray new];
    for (HDCacheItem *item in rows) {
        NSMutableDictionary *encoded = [HDScanEncode(item, @[@"name", @"bundleID", @"containerPath", @"cacheBytes", @"tempBytes", @"cacheKnown", @"tempKnown", @"limited", @"crashLogs", @"containerIdentityKnown", @"containerDevice", @"containerInode", @"containerMode", @"customRelative", @"customIsFile", @"customAutoSelect"]) mutableCopy];
        NSMutableArray *records = [NSMutableArray new];
        for (HDCacheTargetRecord *record in item.targetRecords)
            [records addObject:HDScanEncode(record, @[@"path", @"relativePath", @"existed", @"identityKnown", @"device", @"inode", @"mode"])];
        encoded[@"records"] = records;
        [saved addObject:encoded];
    }
    return @{@"rows": saved, @"note": note ?: @""};
}

- (void)storeIconsChanged:(NSNotification *)note { (void)note; hd_reload_visible_rows(self.tableView); }

- (void)scanTaskChanged:(NSNotification *__unused)notification
{
    if (_cleaning) return;
    NSDictionary *result = _scanTask.result;
    if (result && result != _shownScanResult) {
        NSMutableArray *rows = [NSMutableArray new];
        for (id encoded in [result[@"rows"] isKindOfClass:NSArray.class] ? result[@"rows"] : @[]) {
            if (![encoded isKindOfClass:NSDictionary.class]) continue;
            HDCacheItem *item = [HDCacheItem new];
            HDScanDecode(item, encoded, @[@"name", @"bundleID", @"containerPath", @"customRelative"], @[@"cacheBytes", @"tempBytes", @"cacheKnown", @"tempKnown", @"limited", @"crashLogs", @"containerIdentityKnown", @"containerDevice", @"containerInode", @"containerMode", @"customIsFile", @"customAutoSelect"]);
            NSMutableArray *records = [NSMutableArray new], *targets = [NSMutableArray new];
            for (id entry in [encoded[@"records"] isKindOfClass:NSArray.class] ? encoded[@"records"] : @[]) {
                if (![entry isKindOfClass:NSDictionary.class] || ![entry[@"path"] isKindOfClass:NSString.class]) continue;
                HDCacheTargetRecord *record = [HDCacheTargetRecord new];
                HDScanDecode(record, entry, @[@"path", @"relativePath"], @[@"existed", @"identityKnown", @"device", @"inode", @"mode"]);
                [records addObject:record]; [targets addObject:record.path];
            }
            item.targetRecords = records;
            item.targets = targets;
            // A scan that just finished here selects what can be cleaned, as
            // up to 0.9.10 (#67); historical results (restored after a
            // restart, or finished elsewhere) never restore a destructive
            // selection implicitly.
            item.selected = _selectNextResult && !item.limited && (!item.customRelative || item.customAutoSelect) &&
                ![_handDeselected containsObject:HDCacheSelectionKey(item)];
            [rows addObject:item];
        }
        _items = rows;
        _shownScanResult = result;
        _selectNextResult = NO;
        [self rebuildVisibleItems];
    }
    _scanning = _scanTask.running;
    _status = _scanning ? (_scanTask.paused ? HDLocalized(@"Scan paused") :
        (_scanTask.status.length ? HDLocalized(_scanTask.status) : HDLocalized(@"Scan queued; previous results kept"))) :
        (_scanTask.status.length ? HDLocalized(_scanTask.status) : ([result[@"note"] isKindOfClass:NSString.class] ? result[@"note"] : nil));
    NSString *prompt = nil;
    if (_scanTask.finishedAt) {
        NSString *date = [NSDateFormatter localizedStringFromDate:_scanTask.finishedAt dateStyle:NSDateFormatterShortStyle timeStyle:NSDateFormatterShortStyle];
        prompt = HDLocalizedFormat(@"Last scanned %@ · Pull to refresh", date);
    }
    if (_scanTask.persistenceFailed) prompt = HDLocalized(@"Could not save scan state. Keep HD Files open.");
    // The iPad's tab bar sits where the prompt is drawn: the list shows it then.
    BOOL covered = hd_tab_bar_covers_prompt(self);
    if (covered) self.navigationItem.prompt = nil;
    else if (prompt) self.navigationItem.prompt = prompt;
    _listNote = covered ? prompt : nil;
    if (!_scanning) [self.refreshControl endRefreshing];
    [self.tableView reloadData];
    [self updateButtons];
    if (self.navigationController) hd_set_tab_busy(self.navigationController, HDLocalizedNullable(@"Clean"), !_scanTask.running ? HDTabBusyNone : hd_scan_task_waiting(_scanTask) ? HDTabBusyWaiting : HDTabBusyRunning);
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
    self.title = HDLocalizedNullable(@"Cache Cleaner");
    self.tabBarItem.title = HDLocalizedNullable(@"Clean");
    if (hd_prism_enabled()) {
        hd_prism_install_background(self);
        self.tableView.backgroundColor = [UIColor clearColor];
    }
    self.tableView.tableHeaderView = hd_device_header(self.view.bounds.size.width);
    UISearchController *search = [[UISearchController alloc] initWithSearchResultsController:nil];
    search.searchResultsUpdater = self;
    search.obscuresBackgroundDuringPresentation = NO;
    search.searchBar.placeholder = HDLocalizedNullable(@"Search apps");
    self.navigationItem.searchController = search;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;
    self.refreshControl = [UIRefreshControl new];
    [self.refreshControl addTarget:self action:@selector(userRefresh) forControlEvents:UIControlEventValueChanged];
    _scanTask = [HDScanTask taskNamed:@"clean"];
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

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self scanTaskChanged:nil];
    // Sizes older than 10 minutes are measured again on their own (the old
    // result stays visible meanwhile); pull to refresh any time.
    NSDate *finished = _scanTask.finishedAt;
    if (!_scanning && !_cleaning && !_scanTask.running && !_scanTask.userPaused && finished && -finished.timeIntervalSinceNow > 600.0)
        [self scan];
}


- (void)viewWillDisappear:(BOOL)animated
{
    [super viewWillDisappear:animated];
    // Read-only scanning survives navigation; destructive cleaning still stops.
    if (_cleaning) [_cleanCancellation cancel];
}

- (NSArray<HDCacheItem *> *)visibleItems
{
    return _visibleItems ?: @[];
}

- (void)rebuildVisibleItems
{
    if (!_query.length) {
        _visibleItems = _items;
        return;
    }
    _visibleItems = [_items filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(HDCacheItem *it, NSDictionary *__unused b) {
        return [it.name localizedCaseInsensitiveContainsString:self->_query] ||
               (it.bundleID && [it.bundleID localizedCaseInsensitiveContainsString:self->_query]);
    }]];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController
{
    _query = [searchController.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    [self rebuildVisibleItems];
    [self.tableView reloadData];
    [self updateButtons];
}

// While scanning, the bar shows how far the scan is; otherwise how much of
// the reclaimable space is selected.
- (void)setStatus:(NSString *)status progress:(float)progress
{
    _scanProgress = MAX(_scanProgress, MIN(1.0f, progress));
    [self setStatus:status];
}

- (void)setStatus:(NSString *)status
{
    if (_scanning && !_cleaning) [_scanTask progress:status generation:_scanTask.generation];
    _status = status;
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:0] withRowAnimation:UITableViewRowAnimationNone];
}

- (void)updateButtons
{
    // Stop stays while cleaning, whatever else happens.
    if (_cleaning) {
        UIBarButtonItem *stop = [[UIBarButtonItem alloc] initWithTitle:HDLocalizedNullable(@"Stop") style:UIBarButtonItemStylePlain
                                                                 target:self action:@selector(stopClean)];
        self.navigationItem.rightBarButtonItems = @[stop];
        return;
    }
    if (_scanning || _scanTask.userPaused) {
        self.navigationItem.rightBarButtonItems = @[[[UIBarButtonItem alloc] initWithTitle:HDLocalized(_scanning ? @"Pause Scan" : @"Resume Scan")
            style:UIBarButtonItemStylePlain target:self action:@selector(toggleScan)]];
        return;
    }
    NSUInteger n = 0;
    for (HDCacheItem *it in _items) if (it.selected) n++;
    UIBarButtonItem *clean = [[UIBarButtonItem alloc] initWithTitle:HDLocalizedNullable(@"Clean") style:hd_primary_button_style()
                                                             target:self action:@selector(confirmClean)];
    clean.enabled = n > 0 && !_cleanRequiresRescan;
    NSArray *visible = self.visibleItems;
    BOOL hasEligible = NO, allVisible = YES;
    for (HDCacheItem *it in visible) {
        if (it.limited || (it.customRelative && !it.customAutoSelect)) continue;
        hasEligible = YES;
        if (!it.selected) allVisible = NO;
    }
    __weak typeof(self) weakSelf = self;
    UIAction *__unused all = [UIAction actionWithTitle:HDLocalizedNullable(@"Select All") image:[UIImage systemImageNamed:@"checkmark.circle"]
                                   identifier:nil handler:^(UIAction *__unused a) { [weakSelf selectWhere:^BOOL(HDCacheItem *__unused it) { return YES; }]; }];
    UIAction *none = [UIAction actionWithTitle:HDLocalizedNullable(@"Select None") image:[UIImage systemImageNamed:@"circle"]
                                    identifier:nil handler:^(UIAction *__unused a) { [weakSelf clearSelection]; }];
    UIAction *invert = [UIAction actionWithTitle:HDLocalizedNullable(@"Invert Selection") image:[UIImage systemImageNamed:@"circle.lefthalf.filled"]
                                    identifier:nil handler:^(UIAction *__unused a) { [weakSelf selectWhere:^BOOL(HDCacheItem *it) { return !it.selected; }]; }];
    if (!hasEligible) invert.attributes = all.attributes = UIMenuElementAttributesDisabled;
    if (!n) none.attributes = UIMenuElementAttributesDisabled;
    UIAction *large = [UIAction actionWithTitle:HDLocalizedNullable(@"Select Large Caches (50 MB+)") image:[UIImage systemImageNamed:@"arrow.up.circle"]
                                     identifier:nil handler:^(UIAction *__unused a) {
        [weakSelf selectWhere:^BOOL(HDCacheItem *__unused it) { return it.bytes >= 50ull * 1000 * 1000; }];
    }];
    all.state = hasEligible && allVisible ? UIMenuElementStateOn : UIMenuElementStateOff;
    UIBarButtonItem *select = [[UIBarButtonItem alloc] initWithTitle:HDLocalizedNullable(@"Select")
                                                                menu:[UIMenu menuWithChildren:@[all, invert, none, large]]];
    select.enabled = visible.count > 0 || n > 0;
    self.navigationItem.rightBarButtonItems = @[clean, select];
}

// Pull to refresh: rescan the containers instead of reusing the shared scan,
// and look for the app name database again if it wasn't found before.
- (void)userRefresh
{
    if (_cleaning) {
        _refreshAfterClean = YES;
        [self.refreshControl endRefreshing];
        return;
    }
    hd_enumerate_invalidate();
    hd_display_names_reset_miss();
    [_handDeselected removeAllObjects];
    [self scan];
}

- (void)noteSelectionByHand:(HDCacheItem *)item
{
    if (!_handDeselected) _handDeselected = [NSMutableSet new];
    if (item.selected) [_handDeselected removeObject:HDCacheSelectionKey(item)];
    else [_handDeselected addObject:HDCacheSelectionKey(item)];
}

// The one refresh after cleaning: the pull to refresh that came in during
// it, a rescan asked for meanwhile, or the rescan the result needs. YES when
// a scan was started.
- (BOOL)rescanAfterClean:(BOOL)needed
{
    BOOL user = _refreshAfterClean, queued = _rescanAfterClean;
    _refreshAfterClean = NO;
    _rescanAfterClean = NO;
    if (!needed && !user && !queued) return NO;
    if (user) {
        hd_enumerate_invalidate();
        hd_display_names_reset_miss();
    }
    [self scan];
    return YES;
}

- (void)scan
{
    if (_cleaning) {
        _rescanAfterClean = YES;
        [self.refreshControl endRefreshing];
        return;
    }
    HDScanCancellation *cancellation = [HDScanCancellation new];
    NSUInteger taskGeneration = [_scanTask beginFresh:!_resumeScan cancel:^{ [cancellation cancel]; }];
    _resumeScan = NO;
    if (!taskGeneration) return;
    NSString *taskID = _scanTask.identifier;
    _scanCancellation = cancellation;
    NSUInteger generation = ++_scanGeneration;
    _scanning = YES;
    _scanProgress = 0;
    _scanBytes = 0;
    _scanLimited = NO;
    _cleanRequiresRescan = NO;
    _result = nil;
    [self updateButtons];
    [self setStatus:HDLocalizedNullable(@"Scan queued; previous results kept")];
    dispatch_async(hd_scan_queue(), ^{
        if (cancellation.isCancelled) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self->_scanTask progress:HDLocalized(@"Finding apps…") generation:taskGeneration];
        });
        NSMutableArray<HDCacheItem *> *items = [NSMutableArray new];
        NSMutableArray<NSString *> *emptyRoots = [NSMutableArray new];
        BOOL scanLimited = NO;
        NSUInteger failedEnumerations = 0;
        NSUInteger limitedContainers = 0;
        NSUInteger limitedMeasurements = 0;
        NSUInteger missingIdentities = 0;
        NSUInteger checkedContainers = 0;
        __block unsigned long long foundBytes = 0;
        NSArray<NSDictionary *> *customTargets = hd_cache_custom_targets();
        NSArray *roots = @[@"/private/var/mobile/Containers/Data/Application",
                           @"/private/var/mobile/Containers/Data/PluginKitPlugin"];
        for (NSString *root in roots) {
            if (cancellation.isCancelled) return;
            float share = 1.0f / (float)roots.count, base = (float)[roots indexOfObject:root] * share;
            NSString *kind = [root.lastPathComponent isEqualToString:@"Application"] ? @"apps" : @"extensions";
            BOOL isAppRoot = [root.lastPathComponent isEqualToString:@"Application"];
            NSArray *containers = hd_enumerate(root, 0, cancellation, ^(int64_t done, int64_t total, NSUInteger __unused f) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (generation != self->_scanGeneration || cancellation.isCancelled) return;
                    [self setStatus:HDLocalizedFormat(@"Finding %@… %lld%%", kind, (long long)(done * 100 / total))
                           progress:base + share * 0.1f * (total ? (float)done / (float)total : 0)];
                });
            });
            if (!containers) {
                if (cancellation.isCancelled) return;
                scanLimited = YES;
                failedEnumerations++;
                hd_log(@"cache scan: %@ container enumeration failed", kind);
                continue;
            }
            if (!cancellation.isCancelled && !hd_display_names_loaded()) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (generation != self->_scanGeneration || cancellation.isCancelled) return;
                [self setStatus:HDLocalizedNullable(@"Reading app names…")];
            });
            hd_load_display_names();
        }
            if (!containers.count) [emptyRoots addObject:kind];
            NSUInteger idx = 0;
            checkedContainers += containers.count;
            for (NSString *c in containers) {
                if (cancellation.isCancelled) return;
                idx++;
                if (idx % 10 == 0 || idx == containers.count) {
                    unsigned long long soFar = foundBytes;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (generation != self->_scanGeneration || cancellation.isCancelled) return;
                        self->_scanBytes = soFar;
                        [self setStatus:HDLocalizedFormat(@"Measuring %@ %lu of %lu…", kind,
                                         (unsigned long)idx, (unsigned long)containers.count)
                               progress:base + share * (0.1f + 0.9f * (float)idx / (float)containers.count)];
                    });
                }
                BOOL safeContainer = HDCacheSafetyHasNoSymlinkAncestry(c, NO);
                BOOL granted = safeContainer && hd_grant(c);  // one token for the whole container
                NSString *caches = [c stringByAppendingPathComponent:@"Library/Caches"];
                NSString *tmp = [c stringByAppendingPathComponent:@"tmp"];
                unsigned long long cacheBytes = 0, tempBytes = 0;
                BOOL safeCaches = safeContainer &&
                    HDCacheSafetyTargetMatchesContainer(caches, c, @"Library/Caches");
                BOOL safeTmp = safeContainer &&
                    HDCacheSafetyTargetMatchesContainer(tmp, c, @"tmp");
                HDCacheMeasurementState cacheState = granted && safeCaches
                    ? HDCacheMeasureDirectory(caches, taskID, cancellation, &cacheBytes)
                    : HDCacheMeasurementLimited;
                if (cacheState == HDCacheMeasurementCancelled) return;
                HDCacheMeasurementState tempState = granted && safeTmp
                    ? HDCacheMeasureDirectory(tmp, taskID, cancellation, &tempBytes)
                    : HDCacheMeasurementLimited;
                if (tempState == HDCacheMeasurementCancelled) return;
                if (!granted || !safeContainer) {
                    scanLimited = YES;
                    limitedContainers++;
                    hd_log(@"cache scan: %@ (%@) %@", c.lastPathComponent, hd_bundle_id_for_container(c) ?: @"unknown app",
                           safeContainer ? @"refused access" : @"failed the path safety check");
                }
                if (cacheState == HDCacheMeasurementLimited || tempState == HDCacheMeasurementLimited) {
                    scanLimited = YES;
                    limitedMeasurements++;
                }
                BOOL cacheKnown = cacheState != HDCacheMeasurementLimited;
                BOOL tempKnown = tempState != HDCacheMeasurementLimited;
                foundBytes += cacheBytes + tempBytes;
                // Folders/files the user added for this app (never pre-selected).
                if (customTargets.count && isAppRoot && granted && safeContainer) {
                    NSString *cbid = hd_container_label(c);
                    for (NSDictionary *t in customTargets) {
                        if (!cbid.length || ![t[@"bundle"] isEqualToString:cbid]) continue;
                        NSString *relative = t[@"path"];
                        BOOL isFile = [t[@"file"] boolValue];
                        NSString *full = [c stringByAppendingPathComponent:relative];
                        HDCacheItem *custom = [HDCacheItem new];
                        custom.bundleID = cbid;
                        custom.name = hd_display_name(cbid) ?: t[@"app"] ?: cbid;
                        custom.customRelative = relative;
                        custom.customIsFile = isFile;
                        custom.customAutoSelect = [t[@"auto"] boolValue];
                        custom.containerPath = c;
                        custom.targets = @[full];
                        custom.targetRecords = @[HDCacheTargetRecordForPath(full, relative)];
                        unsigned long long bytes = 0;
                        HDCacheMeasurementState state = HDCacheMeasurementLimited;
                        if (HDCacheSafetyTargetMatchesContainer(full, c, relative)) {
                            if (isFile) {
                                struct stat fst;
                                if (lstat(full.fileSystemRepresentation, &fst) == 0 && S_ISREG(fst.st_mode)) {
                                    bytes = (unsigned long long)fst.st_size;
                                    state = HDCacheMeasurementKnown;
                                } else if (errno == ENOENT) state = HDCacheMeasurementMissing;
                            } else {
                                state = HDCacheMeasureDirectory(full, taskID, cancellation, &bytes);
                                if (state == HDCacheMeasurementCancelled) return;
                            }
                        }
                        custom.cacheBytes = bytes;
                        custom.cacheKnown = state != HDCacheMeasurementLimited;
                        custom.tempKnown = YES;
                        custom.limited = !custom.cacheKnown;
                        HDCacheCaptureContainerIdentity(custom);
                        if (!custom.containerIdentityKnown) custom.limited = YES;
                        custom.selected = custom.customAutoSelect && !custom.limited;
                        foundBytes += bytes;
                        [items addObject:custom];
                    }
                }
                if (cacheKnown && tempKnown && cacheBytes + tempBytes < 64 * 1024) continue;
                HDCacheItem *item = [HDCacheItem new];
                NSString *bid = granted ? hd_container_label(c) : nil;
                item.bundleID = bid;
                if (bid) (void)hd_app_icon(bid);   // warm the icon off the main thread
                item.name = hd_display_name(bid) ?: bid ?: c.lastPathComponent;
                item.targets = @[caches, tmp];
                item.cacheBytes = cacheBytes;
                item.tempBytes = tempBytes;
                item.cacheKnown = cacheKnown;
                item.tempKnown = tempKnown;
                item.limited = !cacheKnown || !tempKnown;
                item.containerPath = c;
                item.targetRecords = @[
                    HDCacheTargetRecordForPath(caches, @"Library/Caches"),
                    HDCacheTargetRecordForPath(tmp, @"tmp"),
                ];
                HDCacheCaptureContainerIdentity(item);
                if (!bid.length || !item.containerIdentityKnown) {
                    item.limited = YES;
                    scanLimited = YES;
                    missingIdentities++;
                }
                item.selected = !item.limited;
                [items addObject:item];
            }
        }
        if (cancellation.isCancelled) return;
        unsigned long long crash = 0;
        // The first crash log folder that exists. worse_query reaches these on
        // iOS 27; where none can be reached (iOS 26) or none exists, the
        // section is left out instead of reported as limited.
        NSString *crashPath = nil;
        BOOL crashBlocked = NO;
        for (NSString *candidate in HDCacheCrashLogCandidates()) {
            struct stat cst;
            if (lstat(candidate.fileSystemRepresentation, &cst) != 0 && (errno == EPERM || errno == EACCES)) hd_grant(candidate);
            if (lstat(candidate.fileSystemRepresentation, &cst) == 0) { crashPath = candidate; break; }
            if (errno != ENOENT && errno != ENOTDIR) crashBlocked = YES;
        }
        BOOL crashReachable = crashPath != nil;
        if (!crashPath) hd_log(@"cache scan: no crash log folder %@", crashBlocked ? @"could be reached" : @"exists");
        BOOL safeCrashPath = crashReachable && HDCacheCrashPathIsSafe(crashPath);
        // The path check reads every ancestor, which can need the folder's
        // sandbox token first.
        if (crashReachable && !safeCrashPath && hd_grant(crashPath))
            safeCrashPath = HDCacheCrashPathIsSafe(crashPath);
        if (crashReachable && !safeCrashPath)
            hd_log(@"cache scan: Crash Logs path check failed: %@", HDCacheCrashPathProblem(crashPath));
        // The folder must also open for reading. On iOS 27.0.1 worse_query
        // doesn't reach mobile's Library/Logs (EPERM even with a token): then
        // HD Files can neither measure nor clean it, and the section is left
        // out instead of showing as "can't be fully measured" on every scan.
        if (safeCrashPath) {
            int fd = open(crashPath.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            int err = fd < 0 ? errno : 0;
            // errno is kept from the open itself: a failed grant leaves its
            // own (it logged ENOENT for a folder that exists).
            if (fd < 0 && (err == EPERM || err == EACCES) && hd_grant(crashPath)) {
                fd = open(crashPath.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
                if (fd < 0) err = errno;
            }
            if (fd >= 0) close(fd);
            else {
                hd_log(@"cache scan: Crash Logs can't be read on this device (%@: %s, errno %d); left out",
                       crashPath, strerror(err), err);
                crashReachable = NO;
            }
        }
        HDCacheMeasurementState crashState = !crashReachable ? HDCacheMeasurementMissing
            : safeCrashPath ? HDCacheMeasureDirectory(crashPath, taskID, cancellation, &crash)
                            : HDCacheMeasurementLimited;
        if (crashState == HDCacheMeasurementCancelled) return;
        BOOL crashLimited = crashState == HDCacheMeasurementLimited;
        if (crashLimited) scanLimited = YES;
        if (crashState == HDCacheMeasurementLimited || crash > 0) {
            HDCacheItem *logs = [HDCacheItem new];
            logs.name = HDLocalized(@"Crash Logs");
            logs.targets = @[crashPath];
            logs.cacheBytes = crash;
            logs.cacheKnown = crashState != HDCacheMeasurementLimited;
            logs.crashLogs = YES;
            logs.limited = crashState == HDCacheMeasurementLimited;
            logs.targetRecords = @[HDCacheTargetRecordForPath(crashPath, nil)];
            logs.selected = !logs.limited;
            [items addObject:logs];
        }
        [items sortUsingComparator:^NSComparisonResult(HDCacheItem *a, HDCacheItem *b) {
            return a.bytes > b.bytes ? NSOrderedAscending : (a.bytes < b.bytes ? NSOrderedDescending : NSOrderedSame);
        }];
        NSMutableArray<NSString *> *notes = [NSMutableArray new];
        if (failedEnumerations) {
            [notes addObject:HDLocalizedFormat(failedEnumerations == 1
                ? @"%lu container enumeration failed" : @"%lu container enumerations failed",
                (unsigned long)failedEnumerations)];
        }
        if (limitedContainers) {
            [notes addObject:HDLocalizedFormat(limitedContainers == 1
                ? @"%lu container had limited access" : @"%lu containers had limited access",
                (unsigned long)limitedContainers)];
        }
        if (limitedMeasurements) {
            [notes addObject:HDLocalizedFormat(limitedMeasurements == 1
                ? @"%lu cache tree measurement was limited" : @"%lu cache tree measurements were limited",
                (unsigned long)limitedMeasurements)];
        }
        if (missingIdentities) {
            [notes addObject:HDLocalizedFormat(missingIdentities == 1
                ? @"%lu container had no identifier or identity" : @"%lu containers had no identifier or identity",
                (unsigned long)missingIdentities)];
        }
        NSString *note = nil;
        // No containers at all matters more than one limited measurement.
        if (scanLimited && emptyRoots.count) {
            NSString *empty = HDLocalizedFormat(emptyRoots.count == 1 ? @"No %@ container found." : @"No %@ containers found.",
                                                [emptyRoots componentsJoinedByString:@" or "]);
            [notes insertObject:[empty stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@".。"]] atIndex:0];
        }
        // Only app and extension problems make the scan incomplete; Crash
        // Logs that can't be measured get their own sentence. A list without
        // app rows says how many were checked (everything was already clean
        // looked like a broken scan).
        NSUInteger appRows = 0;
        for (HDCacheItem *item in items) if (!item.crashLogs) appRows++;
        NSMutableArray<NSString *> *sentences = [NSMutableArray new];
        if (!appRows && checkedContainers && !failedEnumerations && !limitedContainers)
            [sentences addObject:HDLocalizedFormat(@"%lu apps and extensions checked: none has 64 KB or more in its caches and temporary files.",
                                                   (unsigned long)checkedContainers)];
        if (notes.count) {
            [notes addObject:HDLocalized(@"limited rows are excluded; the remaining rows can still be cleaned")];
            [sentences addObject:HDLocalizedFormat(@"Scan incomplete: %@. See Log.", [notes componentsJoinedByString:@"; "])];
        } else if (emptyRoots.count) {
            [sentences addObject:HDLocalizedFormat(emptyRoots.count == 1 ? @"No %@ container found." : @"No %@ containers found.",
                                                   [emptyRoots componentsJoinedByString:@" or "])];
        }
        if (crashLimited) [sentences addObject:HDLocalized(@"Crash Logs can't be fully measured on this device.")];
        if (sentences.count) note = [sentences componentsJoinedByString:@" "];
        hd_log(@"cache scan: %lu containers checked, %lu rows, %@ found%@", (unsigned long)checkedContainers, (unsigned long)appRows,
               hd_size_text(foundBytes), crashLimited ? @", Crash Logs limited" : @"");
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self->_scanGeneration || cancellation.isCancelled) return;
            NSMutableDictionary *snapshot = [[self snapshotRows:items note:note] mutableCopy];
            snapshot[@"complete"] = @(failedEnumerations == 0);
            // Shown synchronously through the task's change notification.
            self->_selectNextResult = YES;
            [self->_scanTask finish:snapshot generation:taskGeneration];
            self->_selectNextResult = NO;

        });
    });
}

#pragma mark Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return section == 0 ? 1 : (NSInteger)self.visibleItems.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    if (section == 0 || !_items.count) return nil;
    NSUInteger shown = self.visibleItems.count;
    NSUInteger appCount = 0;
    for (HDCacheItem *item in _items) if (!item.crashLogs) appCount++;
    if (!appCount) return HDLocalized(@"Crash Logs");
    return _query.length ? HDLocalizedFormat(@"%lu of %lu", (unsigned long)shown, (unsigned long)_items.count)
                         : HDLocalizedFormat(@"%lu apps and extensions", (unsigned long)appCount);
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    if (section == 0) return _listNote;   // under the summary
    if (!_items.count) return nil;
    NSArray<HDCacheItem *> *selected = [_items filteredArrayUsingPredicate:
        [NSPredicate predicateWithFormat:@"selected == YES"]];
    return [HDCacheFooterScope(selected) stringByAppendingString:HDLocalized(@" Close running apps first.")];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    if (indexPath.section == 0) {
        HDSummaryCell *cell = [tableView dequeueReusableCellWithIdentifier:@"summary"]
            ?: [[HDSummaryCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"summary"];
        unsigned long long total = 0, selected = 0;
        NSUInteger n = 0;
        for (HDCacheItem *it in _items) { total += it.bytes; if (it.selected) { selected += it.bytes; n++; } }
        BOOL busy = _scanning || _cleaning;
        cell.captionLabel.text = busy ? (_cleaning ? HDLocalized(@"Cleaning") : HDLocalized(@"Scanning")) : HDLocalized(@"Reclaimable");
        if (busy) [cell.spinner startAnimating]; else [cell.spinner stopAnimating];
        // While the first scan runs, the total found so far counts up.
        cell.totalLabel.text = hd_size_text((_scanning && !_items.count) ? _scanBytes : total);
        cell.bar.progress = _scanning ? _scanProgress : total ? (float)((double)selected / (double)total) : 0;
        cell.bar.hidden = NO;
        cell.statusLabel.text = _status ?: _result
            ?: HDLocalizedFormat(n == 1 ? @"%@ selected in %lu item" : @"%@ selected in %lu items",
                                 hd_size_text(selected), (unsigned long)n);
        return cell;
    }
    HDCleanerCell *cell = [tableView dequeueReusableCellWithIdentifier:@"item"]
        ?: [[HDCleanerCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"item"];
    HDCacheItem *item = self.visibleItems[(NSUInteger)indexPath.row];
    cell.nameLabel.text = item.name;
    if (item.customRelative) {
        cell.detailLabel.text = [HDLocalizedFormat(@"Added by you · %@", HDVerbatim(item.customRelative))
                                 stringByAppendingString:item.limited ? HDLocalized(@" · access limited") : @""];
    } else if (item.crashLogs) {
        cell.detailLabel.text = item.cacheKnown ? HDVerbatim([NSString stringWithFormat:@"%@ · CrashReporter", HDLocalized(@"Crash Logs")]) : HDLocalized(@"Crash Logs · access limited");
    } else {
        NSString *cache = item.cacheKnown ? hd_size_text(item.cacheBytes) : HDLocalized(@"unknown");
        NSString *temp = item.tempKnown ? hd_size_text(item.tempBytes) : HDLocalized(@"unknown");
        cell.detailLabel.text = HDLocalizedFormat(@"cache %@ · temp %@%@", cache, temp,
                                 item.limited ? HDLocalized(@" · access limited") : @"");
    }
    cell.sizeLabel.text = hd_size_text(item.bytes);
    cell.iconView.image = hd_app_icon(item.bundleID)
        ?: [UIImage systemImageNamed:item.bundleID ? @"app.dashed" : @"exclamationmark.triangle"];
    cell.iconView.tintColor = UIColor.secondaryLabelColor;
    cell.checkView.image = [UIImage systemImageNamed:item.selected ? @"checkmark.circle.fill" : @"circle"];
    cell.checkView.tintColor = item.selected ? UIColor.systemBlueColor : UIColor.tertiaryLabelColor;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0 || _scanning || _cleaning) return;
    HDCacheItem *item = self.visibleItems[(NSUInteger)indexPath.row];
    if (item.limited) {
        hd_alert(self, @"Not cleanable",
                 @"This row has incomplete access or identity information. Scan again while the app is closed, or use its file browser entry to inspect it.");
        return;
    }
    item.selected = !item.selected;
    [self noteSelectionByHand:item];
    [tableView reloadRowsAtIndexPaths:@[indexPath, [NSIndexPath indexPathForRow:0 inSection:0]]
                     withRowAnimation:UITableViewRowAnimationNone];
    [self updateButtons];
}

- (void)openFolder:(NSString *)path title:(NSString *)title
{
    [self.navigationController pushViewController:[[HDDirViewController alloc] initWithPath:path title:title] animated:YES];
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath point:(CGPoint)point
{
    // Not during a scan or clean: the browser would show a tree that changes underneath it.
    if (indexPath.section == 0 || _scanning || _cleaning) return nil;
    HDCacheItem *item = self.visibleItems[(NSUInteger)indexPath.row];
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil
                                                    actionProvider:^UIMenu *(NSArray<UIMenuElement *> *__unused suggested) {
        NSMutableArray *actions = [NSMutableArray new];
        if (item.customRelative) {
            NSString *full = item.targets.firstObject;
            NSString *folder = item.customIsFile ? full.stringByDeletingLastPathComponent : full;
            [actions addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Show in File Browser") image:[UIImage systemImageNamed:@"folder"]
                                              identifier:nil handler:^(UIAction *__unused a) { [weakSelf openFolder:folder title:item.name]; }]];
            UIAction *autoSelect = [UIAction actionWithTitle:HDLocalizedNullable(@"Select Automatically") image:[UIImage systemImageNamed:@"checkmark.circle"]
                                                  identifier:nil handler:^(UIAction *__unused a) { [weakSelf toggleAutoSelect:item]; }];
            autoSelect.state = item.customAutoSelect ? UIMenuElementStateOn : UIMenuElementStateOff;
            [actions addObject:autoSelect];
            UIAction *remove = [UIAction actionWithTitle:HDLocalizedNullable(@"Remove from Cache Cleaner") image:[UIImage systemImageNamed:@"minus.circle"]
                                              identifier:nil handler:^(UIAction *__unused a) { [weakSelf removeCustomItem:item]; }];
            remove.attributes = UIMenuElementAttributesDestructive;
            [actions addObject:remove];
        } else if (item.crashLogs) {
            NSString *root = item.targets.firstObject;
            [actions addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Show Crash Logs in File Browser") image:[UIImage systemImageNamed:@"folder"]
                                              identifier:nil handler:^(UIAction *__unused a) { [weakSelf openFolder:root title:HDLocalizedNullable(@"Crash Logs")]; }]];
        } else {
            NSString *caches = item.targets[0], *tmp = item.targets[1];
            [actions addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Show Caches in File Browser") image:[UIImage systemImageNamed:@"folder"]
                                              identifier:nil handler:^(UIAction *__unused a) {
                [weakSelf openFolder:caches title:[item.name stringByAppendingString:HDLocalized(@" · Caches")]];
            }]];
            if (item.tempBytes > 0)
                [actions addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Show tmp in File Browser") image:[UIImage systemImageNamed:@"folder"]
                                                  identifier:nil handler:^(UIAction *__unused a) {
                    [weakSelf openFolder:tmp title:[item.name stringByAppendingString:HDLocalized(@" · tmp")]];
                }]];
            [actions addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Show App Data in File Browser") image:[UIImage systemImageNamed:@"folder.badge.gearshape"]
                                              identifier:nil handler:^(UIAction *__unused a) {
                [weakSelf openFolder:caches.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent title:item.name];
            }]];
        }
        if (item.bundleID.length) {
            NSString *bundleID = item.bundleID;
            [actions insertObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Copy Bundle ID") image:[UIImage systemImageNamed:@"tag"]
                                                 identifier:nil handler:^(UIAction *__unused a) { UIPasteboard.generalPasteboard.string = bundleID; }]
                          atIndex:0];
        }
        return [UIMenu menuWithTitle:item.name children:actions];
    }];
}

#pragma mark Actions

// Select Automatically on/off for an added folder/file; on also selects it now.
- (void)toggleAutoSelect:(HDCacheItem *)item
{
    item.customAutoSelect = !item.customAutoSelect;
    hd_cache_custom_target_set_auto_select(item.bundleID ?: @"", item.customRelative ?: @"", item.customAutoSelect);
    if (item.customAutoSelect && !item.limited) item.selected = YES;
    [self.tableView reloadData];
    [self updateButtons];
}

// Takes an added folder/file off the list (nothing is deleted).
- (void)removeCustomItem:(HDCacheItem *)item
{
    hd_cache_custom_target_remove(item.bundleID ?: @"", item.customRelative ?: @"");
    NSMutableArray *kept = [_items mutableCopy];
    [kept removeObjectIdenticalTo:item];
    _items = kept;
    [self rebuildVisibleItems];
    [self.tableView reloadData];
    [self updateButtons];
}

// Applies to the rows the current search shows. Added folders/files set to
// "by hand" are left as they are.
- (void)selectWhere:(BOOL (^)(HDCacheItem *item))rule
{
    for (HDCacheItem *it in self.visibleItems)
        if (!it.customRelative || it.customAutoSelect) {
            it.selected = !it.limited && rule(it);
            if (!it.limited) [self noteSelectionByHand:it];
        }
    [self.tableView reloadData];
    [self updateButtons];
}

- (void)clearSelection
{
    for (HDCacheItem *item in _items) {
        item.selected = NO;
        if (!item.limited) [self noteSelectionByHand:item];
    }
    [self.tableView reloadData];
    [self updateButtons];
}

- (void)stopClean
{
    [_cleanCancellation cancel];
    [self setStatus:HDLocalizedNullable(@"Stopping after the current item…")];
}

- (void)confirmClean
{
    if (hd_refuse_if_deleting_off(self)) return;
    NSMutableArray<HDCacheItem *> *selected = [NSMutableArray new];
    unsigned long long sel = 0;
    for (HDCacheItem *item in _items) {
        if (!item.selected) continue;
        [selected addObject:item];
        sel += item.bytes;
    }
    if (!selected.count) return;
    NSString *msg = HDLocalizedFormat(@"%@, about %@? This cannot be undone. Close the selected apps first; you can stop between items.", HDCacheConfirmationScope(selected), hd_size_text(sel));
    UIAlertController *alert = hd_alert_controller(@"Clean caches?", msg, UIAlertControllerStyleAlert);
    [alert addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [alert addAction:hd_alert_action(@"Clean", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
        [self clean];
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)clean
{
    if (_scanning || _cleaning) return;
    NSArray<HDCacheItem *> *selected = [_items filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"selected == YES"]];
    HDScanCancellation *cancellation = [HDScanCancellation new];
    _cleanCancellation = cancellation;
    _cleaning = YES;
    [self updateButtons];
    [self setStatus:HDLocalizedNullable(@"Cleaning…")];
    dispatch_async(hd_io(), ^{
        unsigned long long freed = 0;
        BOOL allOk = YES;
        BOOL cancelled = NO;
        NSString *validationFailure = nil;
        for (HDCacheItem *item in selected) {
            if (cancellation.isCancelled) { cancelled = YES; break; }
            NSString *reason = nil;
            if (!HDCacheValidateItem(item, &reason)) {
                allOk = NO;
                validationFailure = validationFailure ?: [NSString stringWithFormat:@"%@ (%@)", item.name, reason ?: @"identity changed"];
                hd_log(@"clean: refusing %@ because %@", item.name, reason ?: @"identity validation failed");
            }
        }
        if (validationFailure) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_cleaning = NO;
                self->_cleanCancellation = nil;
                self->_scanLimited = YES;
                self->_cleanRequiresRescan = YES;
                self->_status = nil;
                BOOL rescanned = [self rescanAfterClean:NO];
                self->_result = HDLocalizedFormat(@"Clean cancelled: %@. Scan again before retrying.", validationFailure);
                if (rescanned) return;
                [self.tableView reloadData];
                [self updateButtons];
            });
            return;
        }
        NSUInteger i = 0;
        for (HDCacheItem *item in selected) {
            if (cancellation.isCancelled) { cancelled = YES; break; }
            i++;
            dispatch_async(dispatch_get_main_queue(), ^{
                [self setStatus:HDLocalizedFormat(@"Cleaning %lu of %lu: %@", (unsigned long)i, (unsigned long)selected.count, item.name)];
            });
            for (HDCacheTargetRecord *record in item.targetRecords) {
                if (cancellation.isCancelled) { cancelled = YES; break; }
                NSString *reason = nil;
                if (!HDCacheValidateItem(item, &reason)) {
                    allOk = NO;
                    validationFailure = [NSString stringWithFormat:@"%@ (%@)", item.name, reason ?: @"identity changed"];
                    hd_log(@"clean: stopped before %@ because %@", record.path, reason ?: @"identity validation failed");
                    break;
                }
                if (item.customIsFile) {
                    if (!HDCacheDeleteCustomFile(record, &freed)) allOk = NO;
                } else if (!(record.identityKnown
                               ? hd_purge_contents_expecting(record.path, record.device, record.inode, &freed, cancellation)
                               : hd_purge_contents_cancellable(record.path, &freed, cancellation))) {
                    allOk = NO;
                    if (cancellation.isCancelled) { cancelled = YES; break; }
                }
            }
            if (validationFailure || cancelled) break;
        }
        hd_log(@"clean: freed %llu bytes, allOk=%d cancelled=%d", freed, allOk, cancelled);
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_cleaning = NO;
            self->_cleanCancellation = nil;
            if (cancelled) {
                self->_status = nil;
                [self rescanAfterClean:YES];
                self->_result = HDLocalizedFormat(@"Stopped. Freed %@.%@", hd_size_text(freed),
                                 allOk ? @"" : HDLocalized(@" Some items could not be removed (see Log)."));
                return;
            }
            if (validationFailure) {
                self->_scanLimited = YES;
                self->_cleanRequiresRescan = YES;
                self->_status = nil;
                BOOL rescanned = [self rescanAfterClean:NO];
                self->_result = HDLocalizedFormat(@"Clean stopped: %@. Scan again before retrying.", validationFailure);
                if (rescanned) return;
                [self.tableView reloadData];
                [self updateButtons];
            } else {
                self->_status = nil;
                [self rescanAfterClean:YES];
                self->_result = HDLocalizedFormat(@"Freed %@.%@", hd_size_text(freed),
                                 allOk ? @"" : HDLocalized(@" Some items could not be removed (see Log)."));
            }
        });
    });
}

@end
