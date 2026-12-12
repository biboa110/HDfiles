//
//  HDTrash.m
//  HD Files
//

#import "HDSQLiteSave.h"
#import "HDTrash.h"
#import "HDAccess.h"
#import "HDLocalization.h"
#import "HDAccessSafety.h"
#include <sys/stat.h>

@implementation HDDeletedItem
@end

NSDate *hd_backup_stamp_date(NSString *stamp)
{
    if (stamp.length < 15) return nil;
    static NSDateFormatter *format;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        format = [NSDateFormatter new];
        format.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        format.dateFormat = @"yyyyMMdd-HHmmss";
    });
    @synchronized (format) { return [format dateFromString:[stamp substringToIndex:15]]; }
}

typedef NS_ENUM(NSInteger, HDPathPresence) { HDPathPresent, HDPathMissing, HDPathUnknown };

static HDPathPresence hd_presence_lstat(NSString *path)
{
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) == 0) return HDPathPresent;
    return (errno == ENOENT || errno == ENOTDIR) ? HDPathMissing : HDPathUnknown;
}

#ifdef HD_ACCESS_TESTING
// Host doubles for sandbox presence and grants (token eviction tests).
static HDPathPresence (^hd_test_presence)(NSString *path);
static BOOL (^hd_test_trash_grant)(NSString *path);
static HDPathPresence hd_presence_once(NSString *path) { return hd_test_presence ? hd_test_presence(path) : hd_presence_lstat(path); }
static BOOL hd_trash_grant(NSString *path) { return hd_test_trash_grant ? hd_test_trash_grant(path) : hd_grant(path); }
#else
static HDPathPresence hd_presence_once(NSString *path) { return hd_presence_lstat(path); }
static BOOL hd_trash_grant(NSString *path) { return hd_grant(path); }
#endif

// Whether the original is still there. Other apps' folders may refuse a plain
// lstat; then a token for the parent settles it. Unknown counts as present,
// so nothing is listed as deleted unless it really is. The memo of granted
// parents is only a fast path: HDAccess may have released (evicted) that
// token since, so an lstat that is still unknown asks for it again.
static BOOL hd_original_missing(NSString *path, NSMutableDictionary<NSString *, NSNumber *> *grantedParents)
{
    HDPathPresence p = hd_presence_once(path);
    if (p != HDPathUnknown) return p == HDPathMissing;
    NSString *parent = path.stringByDeletingLastPathComponent;
    NSNumber *granted = grantedParents[parent];
    BOOL fresh = !granted;
    if (fresh) {
        granted = @(hd_trash_grant(parent));
        grantedParents[parent] = granted;
    }
    if (!granted.boolValue) {
        // No token: the parent itself may be gone (a deleted folder).
        return hd_presence_once(parent) == HDPathMissing;
    }
    p = hd_presence_once(path);
    if (p == HDPathUnknown && !fresh) {
        // The memoized token may have been evicted: reacquire it once.
        BOOL again = hd_trash_grant(parent);
        grantedParents[parent] = @(again);
        if (again) p = hd_presence_once(path);
        else return hd_presence_once(parent) == HDPathMissing;
    }
    return p == HDPathMissing;
}

NSArray<HDDeletedItem *> *hd_recently_deleted_checked(NSString **problem)
{
    if (problem) *problem = nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *root = hd_backup_root();
    NSError *listError = nil;
    NSArray<NSString *> *units = [fm contentsOfDirectoryAtPath:root error:&listError];
    if (!units) {
        struct stat st;
        if (lstat(root.fileSystemRepresentation, &st) != 0 && errno == ENOENT) return @[];   // no backups yet
        hd_log(@"recently deleted: cannot list %@: %@", root, listError.localizedDescription ?: @"unknown error");
        if (problem) *problem = HDLocalizedFormat(@"Backups could not be read: %@",
                                                  listError.localizedDescription ?: HDLocalized(@"unknown error"));
        return nil;
    }
    __block BOOL incomplete = NO;
    NSMutableDictionary<NSString *, HDDeletedItem *> *newest = [NSMutableDictionary new];
    for (NSString *unitName in units) {
        if ([unitName hasPrefix:@"."]) continue;
        NSDate *date = hd_backup_stamp_date(unitName);
        if (!date || !HDBackupStampValid(unitName)) continue;
        NSString *unit = [root stringByAppendingPathComponent:unitName];
        NSMutableArray<NSString *> *files = [NSMutableArray new];
        NSDirectoryEnumerator *walk = [fm enumeratorAtURL:[NSURL fileURLWithPath:unit]
                               includingPropertiesForKeys:@[NSURLIsRegularFileKey, NSURLIsSymbolicLinkKey] options:0
                                             errorHandler:^BOOL(NSURL *url, NSError *error) {
            incomplete = YES;
            hd_log(@"recently deleted: cannot read %@: %@", url.path, error.localizedDescription ?: @"unknown error");
            return YES;
        }];
        if (!walk) { incomplete = YES; continue; }
        for (NSURL *url in walk) {
            NSNumber *regular = nil, *link = nil;
            [url getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nil];
            [url getResourceValue:&link forKey:NSURLIsSymbolicLinkKey error:nil];
            if (regular.boolValue && !link.boolValue) [files addObject:url.path];
        }
        for (NSString *file in files) {
            NSString *original = hd_backup_original_path(file);
            if (!original) continue;
            // Chronological, not directory or text order: "-10" is newer than "-9".
            HDDeletedItem *known = newest[original];
            if (known && HDBackupStampCompare(known.unitPath.lastPathComponent, unitName) != NSOrderedAscending) continue;
            HDDeletedItem *item = known ?: [HDDeletedItem new];
            item.backupPath = file;
            item.originalPath = original;
            item.unitPath = unit;
            item.unitFileCount = files.count;
            item.date = date;
            struct stat st;
            item.size = lstat(file.fileSystemRepresentation, &st) == 0 ? (unsigned long long)st.st_size : 0;
            newest[original] = item;
        }
    }
    NSMutableDictionary *grantedParents = [NSMutableDictionary new];
    NSMutableArray<HDDeletedItem *> *deleted = [NSMutableArray new];
    for (HDDeletedItem *item in newest.allValues)
        if (hd_original_missing(item.originalPath, grantedParents)) [deleted addObject:item];
    [deleted sortUsingComparator:^NSComparisonResult(HDDeletedItem *a, HDDeletedItem *b) {
        NSComparisonResult byStamp = HDBackupStampCompare(b.unitPath.lastPathComponent, a.unitPath.lastPathComponent);
        return byStamp != NSOrderedSame ? byStamp : [a.originalPath compare:b.originalPath];
    }];
    if (incomplete && problem) *problem = HDLocalized(@"Some backups could not be read, so this list may be incomplete.");
    return deleted;
}

NSArray<HDDeletedItem *> *hd_recently_deleted(void)
{
    return hd_recently_deleted_checked(NULL) ?: @[];
}

BOOL hd_restore_deleted(HDDeletedItem *item, NSString **errorText)
{
    // Recreate missing parent folders, outermost first.
    NSMutableArray<NSString *> *missing = [NSMutableArray new];
    NSString *dir = item.originalPath.stringByDeletingLastPathComponent;
    while (dir.length > 1) {
        struct stat st;
        if (hd_stat(dir, &st)) {
            if (!S_ISDIR(st.st_mode)) {
                if (errorText) *errorText = HDLocalizedFormat(@"%@ is not a folder anymore.", dir);
                return NO;
            }
            break;
        }
        [missing insertObject:dir atIndex:0];
        dir = dir.stringByDeletingLastPathComponent;
    }
    // Folders this call created, with their identity, so a failed restore
    // removes only those (and only while they are still empty and the same).
    NSMutableArray<NSString *> *created = [NSMutableArray new];
    NSMutableArray<NSDictionary *> *identities = [NSMutableArray new];
    BOOL ok = YES;
    for (NSString *folder in missing) {
        if (!hd_create_dir(folder, errorText)) { ok = NO; break; }
        NSDictionary *identity = hd_item_identity(folder);
        if (!identity) break;   // cannot verify it later: leave it in place
        [created addObject:folder];
        [identities addObject:identity];
    }
    // All or nothing for a SQLite database: what can be known to fail is
    // checked first, and a database already put back is taken out again when
    // its -wal/-shm can't be reset (it would open with data that isn't its).
    if (ok) ok = hd_sqlite_restore_sidecars_possible(item.originalPath, item.backupPath, errorText);
    NSDictionary *published = nil;
    if (ok) {
        ok = hd_create_file_from(item.originalPath, item.backupPath, errorText);
        if (ok) published = hd_item_identity(item.originalPath);
    }
    // A deleted SQLite database whose -wal/-shm stayed behind would reopen
    // with them; they're kept in Backups and replaced or emptied.
    if (ok && !hd_sqlite_restore_sidecars(item.originalPath, item.backupPath, nil, errorText)) {
        ok = NO;
        NSString *undoError = nil;
        BOOL undone = published && hd_delete_expecting(item.originalPath, published, &undoError);
        hd_log(@"recently deleted: %@ was taken out again after its -wal/-shm could not be reset: %@",
               item.originalPath, undone ? @"OK (it is in Recently Deleted)" : (undoError ?: @"FAILED; the restored file is still there"));
    }
    if (!ok) {
        for (NSUInteger i = created.count; i-- > 0; ) {
            if (!hd_delete_expecting(created[i], identities[i], NULL)) break;   // not empty or not ours: stop there
        }
    }
    hd_log(@"recently deleted: restore %@ from %@: %@", item.originalPath, item.unitPath.lastPathComponent,
           ok ? @"OK" : (errorText && *errorText ? *errorText : @"failed"));
    return ok;
}
