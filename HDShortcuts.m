//
//  HDShortcuts.m
//  HD Files
//
//  GPL-3.0-or-later.
//

#import "HDShortcuts.h"
#import "HDAccess.h"
#import "HDAccessSafety.h"
#import "HDLocalization.h"
#import "HDUI.h"
#import <sys/stat.h>

@implementation HDShortcutResult
@end

static NSString *const kHDShortcutsChangePref = @"HDShortcutsMayChangeFiles";
static NSString *const kHDShortcutsReadPref = @"HDShortcutsMayReadFiles";
// Inside the "HDShare-" family, so the launch sweep covers these too.
static NSString *const kHDShortcutExportPrefix = @"HDShare-Shortcut-";

BOOL hd_shortcuts_may_change(void)
{
    return [NSUserDefaults.standardUserDefaults boolForKey:kHDShortcutsChangePref];
}

void hd_set_shortcuts_may_change(BOOL allowed)
{
    [NSUserDefaults.standardUserDefaults setBool:allowed forKey:kHDShortcutsChangePref];
}

// Off by default (#85): reading runs without opening HD Files or asking, so an
// imported shortcut could otherwise read any app's data and send it on.
BOOL hd_shortcuts_may_read(void)
{
    return [NSUserDefaults.standardUserDefaults boolForKey:kHDShortcutsReadPref];
}

void hd_set_shortcuts_may_read(BOOL allowed)
{
    [NSUserDefaults.standardUserDefaults setBool:allowed forKey:kHDShortcutsReadPref];
}

HDShortcutResult *hd_shortcut_failure(NSString *message)
{
    HDShortcutResult *result = [HDShortcutResult new];
    result.message = message.length ? message : HDLocalized(@"unknown error");
    return result;
}

static HDShortcutResult *hd_shortcut_done(NSString *path)
{
    HDShortcutResult *result = [HDShortcutResult new];
    result.ok = YES;
    result.path = path;
    return result;
}

HDShortcutResult *hd_shortcut_refusal(BOOL deleting)
{
    if (!hd_shortcuts_may_change())
        return hd_shortcut_failure(HDLocalized(@"Shortcuts may not change files. Turn on Allow Shortcuts to Change Files in the settings of HD Files."));
    if (deleting && !hd_deleting_allowed())
        return hd_shortcut_failure(HDLocalized(@"Turn on Allow Deleting on the start screen of HD Files to delete, clear or clean."));
    return nil;
}

// Shortcuts hands over text: an absolute path without "." or ".." parts and
// without a trailing slash, or nil.
static NSString *hd_shortcut_path(NSString *text)
{
    // Line breaks only (a text field or file can add one): a space at the
    // end can be part of a name.
    NSString *path = [text stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
    while (path.length > 1 && [path hasSuffix:@"/"]) path = [path substringToIndex:path.length - 1];
    if (![path hasPrefix:@"/"] || path.length < 2) return nil;
    for (NSString *part in [[path substringFromIndex:1] componentsSeparatedByString:@"/"])
        if (!part.length || [part isEqualToString:@"."] || [part isEqualToString:@".."]) return nil;
    return path;
}

// HD Files' own container outside Documents: its temporary folder (which the
// launch sweep empties without a backup, so moving a file there deleted it
// while Allow Deleting was off), its preferences (where the Shortcuts
// switches live) and its inspectors. No action changes anything there, or
// takes anything from there. Documents stays open: the backups are in it.
static BOOL hd_shortcut_is_private(NSString *path)
{
    NSString *home = HDCanonicalVarPath(NSHomeDirectory().stringByResolvingSymlinksInPath);
    NSString *given = HDCanonicalVarPath(path);
    if (!home.length || !given.length) return NO;
    if ([given isEqualToString:home]) return YES;
    if (![given hasPrefix:[home stringByAppendingString:@"/"]]) return NO;
    NSString *documents = [home stringByAppendingPathComponent:@"Documents"];
    BOOL allowed = [given isEqualToString:documents] || [given hasPrefix:[documents stringByAppendingString:@"/"]];
    if (!allowed) hd_log(@"shortcut: %@ is inside HD Files' own container; refused", given);
    return !allowed;
}

static BOOL hd_shortcut_name_ok(NSString *name)
{
    return name.length && ![name containsString:@"/"] && ![name isEqualToString:@"."] && ![name isEqualToString:@".."] &&
        [name rangeOfString:@"\0"].location == NSNotFound;
}

// A name in `folder` that nothing uses yet: "Name", "Name 2", … (keeps the extension).
static NSString *hd_shortcut_free_name(NSString *folder, NSString *name)
{
    NSString *ext = name.pathExtension, *stem = name.stringByDeletingPathExtension;
    if (!stem.length) { stem = name; ext = @""; }
    for (NSUInteger n = 1; n < 10000; n++) {
        NSString *candidate = n == 1 ? name : [NSString stringWithFormat:@"%@ %lu", stem, (unsigned long)n];
        if (n > 1 && ext.length) candidate = [candidate stringByAppendingPathExtension:ext];
        struct stat st;
        if (!hd_stat([folder stringByAppendingPathComponent:candidate], &st)) return candidate;
    }
    return nil;
}

// Runs `work` on the app's serial I/O queue, like every file action in the
// app, so a shortcut and the app never change the same folder at once.
// A changing action that waited long behind the app's own work (a backup, a
// restore) is not run any more: Shortcuts has given up on it by then, and a
// delete or move must not happen after it was reported as failed. The
// settings are read again once it is its turn, so switching them off while
// it waits counts.
static const CFTimeInterval kHDShortcutMaxWait = 20;

HDShortcutResult *hd_shortcut_perform(NSString *what, HDShortcutGate gate, HDShortcutResult *(^work)(void))
{
    __block HDShortcutResult *result = nil;
    CFAbsoluteTime queued = CFAbsoluteTimeGetCurrent();
    dispatch_sync(hd_io(), ^{ @autoreleasepool {
        if (gate == HDShortcutGateRead) {
            if (!hd_shortcuts_may_read())
                result = hd_shortcut_failure(HDLocalized(@"Shortcuts may not read files. Turn on Allow Shortcuts to Read Files in the settings of HD Files."));
            if (result) return;
        } else {
            result = hd_shortcut_refusal(gate == HDShortcutGateDelete);
            if (!result && CFAbsoluteTimeGetCurrent() - queued > kHDShortcutMaxWait)
                result = hd_shortcut_failure(HDLocalized(@"HD Files was busy for too long, so the action was not run. Try again."));
            if (result) return;
        }
        result = work();
    } });
    hd_log(@"shortcut: %@: %@", what, result.ok ? @"OK" : (result.message ?: @"failed"));
    return result;
}

static HDShortcutResult *hd_shortcut_bad_name(void)
{
    return hd_shortcut_failure(HDLocalized(@"Invalid name"));
}

// Get File copies of this process that Shortcuts has long finished with
// (an automation can ask for many large files without HD Files ever being
// relaunched, and the launch sweep only runs then).
static void hd_shortcut_sweep_exports(void)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *tmp = NSTemporaryDirectory();
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-10 * 60];
    for (NSString *name in [fm contentsOfDirectoryAtPath:tmp error:nil] ?: @[]) {
        if (![name hasPrefix:kHDShortcutExportPrefix]) continue;
        NSString *dir = [tmp stringByAppendingPathComponent:name];
        NSDate *made = [fm attributesOfItemAtPath:dir error:nil][NSFileCreationDate];
        if (made && [made compare:cutoff] == NSOrderedAscending) [fm removeItemAtPath:dir error:nil];
    }
}

// Copy and Move take data out of the place it was in, also into a folder the
// Files app shows: with reading off, that was a way to read it anyway (#85).
// So they need both switches. Checked again on the I/O queue, like the gates
// in hd_shortcut_perform: a switch can be turned off while an action waits.
static HDShortcutResult *hd_shortcut_read_refusal(void)
{
    if (hd_shortcuts_may_read()) return nil;
    return hd_shortcut_failure(HDLocalized(@"Shortcuts may not read files. Turn on Allow Shortcuts to Read Files in the settings of HD Files."));
}

static HDShortcutResult *hd_shortcut_bad_path(void)
{
    return hd_shortcut_failure(HDLocalized(@"Invalid file path"));
}

HDShortcutResult *hd_shortcut_list(NSString *folderText)
{
    NSString *folder = hd_shortcut_path(folderText);
    if (!folder) return hd_shortcut_bad_path();
    return hd_shortcut_perform([@"list " stringByAppendingString:folder], HDShortcutGateRead, ^HDShortcutResult *{
        NSString *error = nil;
        NSArray<NSString *> *names = hd_list(folder, &error);
        if (!names) return hd_shortcut_failure(error);
        NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithCapacity:names.count];
        for (NSString *name in [names sortedArrayUsingSelector:@selector(localizedStandardCompare:)])
            [paths addObject:[folder stringByAppendingPathComponent:name]];
        HDShortcutResult *result = hd_shortcut_done(folder);
        result.paths = paths;
        return result;
    });
}

HDShortcutResult *hd_shortcut_export(NSString *pathText)
{
    NSString *path = hd_shortcut_path(pathText);
    if (!path) return hd_shortcut_bad_path();
    return hd_shortcut_perform([@"get " stringByAppendingString:path], HDShortcutGateRead, ^HDShortcutResult *{
        struct stat st;
        if (!hd_stat(path, &st)) return hd_shortcut_failure(HDLocalized(@"Not found."));
        if (!S_ISREG(st.st_mode)) return hd_shortcut_failure(HDLocalized(@"HD Files can't open this file."));
        // Earlier copies go after ten minutes; what a quit leaves is swept at
        // launch once it is an hour old (hd_share_sweep_stale_exports).
        hd_shortcut_sweep_exports();
        NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:[kHDShortcutExportPrefix stringByAppendingString:NSUUID.UUID.UUIDString]];
        if (![NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil])
            return hd_shortcut_failure(nil);
        NSString *local = [dir stringByAppendingPathComponent:path.lastPathComponent];
        NSString *error = nil;
        if (!hd_copy_to_local(path, local, &error)) {
            [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
            return hd_shortcut_failure(error);
        }
        return hd_shortcut_done(local);
    });
}

HDShortcutResult *hd_shortcut_copy(NSString *pathText, NSString *folderText)
{
    HDShortcutResult *refusal = hd_shortcut_refusal(NO) ?: hd_shortcut_read_refusal();
    if (refusal) return refusal;
    NSString *path = hd_shortcut_path(pathText), *folder = hd_shortcut_path(folderText);
    if (!path || !folder || hd_shortcut_is_private(path) || hd_shortcut_is_private(folder)) return hd_shortcut_bad_path();
    return hd_shortcut_perform([NSString stringWithFormat:@"copy %@ to %@", path, folder], HDShortcutGateChange, ^HDShortcutResult *{
        HDShortcutResult *noReading = hd_shortcut_read_refusal();
        if (noReading) return noReading;
        struct stat st;
        if (!hd_stat(path, &st)) return hd_shortcut_failure(HDLocalized(@"Not found."));
        // A same-named item there is kept; the copy gets "Name 2".
        NSString *name = hd_shortcut_free_name(folder, path.lastPathComponent);
        if (!name) return hd_shortcut_failure(HDLocalized(@"No free name in this folder"));
        NSString *destination = [folder stringByAppendingPathComponent:name];
        NSString *error = nil;
        BOOL ok = S_ISDIR(st.st_mode) ? hd_copy_tree_new(path, destination, nil, &error)
                                      : hd_create_file_from(destination, path, &error);
        return ok ? hd_shortcut_done(destination) : hd_shortcut_failure(error);
    });
}

HDShortcutResult *hd_shortcut_move(NSString *pathText, NSString *folderText)
{
    HDShortcutResult *refusal = hd_shortcut_refusal(NO) ?: hd_shortcut_read_refusal();
    if (refusal) return refusal;
    NSString *path = hd_shortcut_path(pathText), *folder = hd_shortcut_path(folderText);
    if (!path || !folder || hd_shortcut_is_private(path) || hd_shortcut_is_private(folder)) return hd_shortcut_bad_path();
    return hd_shortcut_perform([NSString stringWithFormat:@"move %@ to %@", path, folder], HDShortcutGateChange, ^HDShortcutResult *{
        HDShortcutResult *noReading = hd_shortcut_read_refusal();
        if (noReading) return noReading;
        NSString *error = nil;
        // Never replaces an item of the same name there.
        if (!hd_move(path, folder, &error)) return hd_shortcut_failure(error);
        return hd_shortcut_done([folder stringByAppendingPathComponent:path.lastPathComponent]);
    });
}

HDShortcutResult *hd_shortcut_rename(NSString *pathText, NSString *newName)
{
    HDShortcutResult *refusal = hd_shortcut_refusal(NO);
    if (refusal) return refusal;
    NSString *path = hd_shortcut_path(pathText);
    if (!path || hd_shortcut_is_private(path)) return hd_shortcut_bad_path();
    if (!hd_shortcut_name_ok(newName)) return hd_shortcut_bad_name();
    return hd_shortcut_perform([NSString stringWithFormat:@"rename %@ to %@", path, newName], HDShortcutGateChange, ^HDShortcutResult *{
        NSString *error = nil;
        if (!hd_rename(path, newName, &error)) return hd_shortcut_failure(error);
        return hd_shortcut_done([path.stringByDeletingLastPathComponent stringByAppendingPathComponent:newName]);
    });
}

HDShortcutResult *hd_shortcut_new_folder(NSString *folderText, NSString *name)
{
    HDShortcutResult *refusal = hd_shortcut_refusal(NO);
    if (refusal) return refusal;
    NSString *folder = hd_shortcut_path(folderText);
    if (!folder || hd_shortcut_is_private(folder)) return hd_shortcut_bad_path();
    if (!hd_shortcut_name_ok(name)) return hd_shortcut_bad_name();
    return hd_shortcut_perform([NSString stringWithFormat:@"new folder %@ in %@", name, folder], HDShortcutGateChange, ^HDShortcutResult *{
        NSString *created = [folder stringByAppendingPathComponent:name];
        NSString *error = nil;
        return hd_create_dir(created, &error) ? hd_shortcut_done(created) : hd_shortcut_failure(error);
    });
}

HDShortcutResult *hd_shortcut_save(NSString *localFile, NSString *folderText, NSString *name, BOOL replace)
{
    HDShortcutResult *refusal = hd_shortcut_refusal(NO);
    if (refusal) return refusal;
    NSString *folder = hd_shortcut_path(folderText);
    if (!folder || !localFile.length || hd_shortcut_is_private(folder)) return hd_shortcut_bad_path();
    if (!hd_shortcut_name_ok(name)) return hd_shortcut_bad_name();
    return hd_shortcut_perform([NSString stringWithFormat:@"save %@ in %@%@", name, folder, replace ? @" (replacing)" : @""], HDShortcutGateChange, ^HDShortcutResult *{
        NSString *wanted = [folder stringByAppendingPathComponent:name];
        struct stat st;
        NSString *error = nil;
        if (replace && hd_stat(wanted, &st)) {
            if (!S_ISREG(st.st_mode)) return hd_shortcut_failure(HDLocalized(@"HD Files can't open this file."));
            // The file from before is kept in Backups first, as when the app replaces one.
            return hd_write_from_file(wanted, localFile, &error) ? hd_shortcut_done(wanted) : hd_shortcut_failure(error);
        }
        NSString *free = hd_shortcut_free_name(folder, name);
        if (!free) return hd_shortcut_failure(HDLocalized(@"No free name in this folder"));
        NSString *destination = [folder stringByAppendingPathComponent:free];
        return hd_create_file_from(destination, localFile, &error) ? hd_shortcut_done(destination) : hd_shortcut_failure(error);
    });
}

HDShortcutResult *hd_shortcut_delete(NSString *pathText)
{
    HDShortcutResult *refusal = hd_shortcut_refusal(YES);
    if (refusal) return refusal;
    NSString *path = hd_shortcut_path(pathText);
    if (!path || hd_shortcut_is_private(path)) return hd_shortcut_bad_path();
    return hd_shortcut_perform([@"delete " stringByAppendingString:path], HDShortcutGateDelete, ^HDShortcutResult *{
        struct stat st;
        if (!hd_stat(path, &st)) return hd_shortcut_failure(HDLocalized(@"Not found."));
        NSString *error = nil;
        // Folders: container roots and the folders above them are refused,
        // and every file is backed up first (one unit in Recently Deleted).
        BOOL ok = S_ISDIR(st.st_mode) ? hd_delete_tree(path, nil, nil, NULL, NULL, &error) : hd_delete(path, &error);
        return ok ? hd_shortcut_done(path) : hd_shortcut_failure(error);
    });
}
