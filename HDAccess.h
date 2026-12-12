//
//  HDAccess.h
//  HD Files
//
//  File access outside the sandbox through the hotd0g technique by lostfnm,
//  https://github.com/lostfnm/hotd0g, GPL-3.0-or-later, on the file manager
//  of WQ Files by kolbicz. GPL-3.0-or-later as well.
//

#import <Foundation/Foundation.h>
#import "HDLaunchServices.h"
#import <sys/stat.h>

NS_ASSUME_NONNULL_BEGIN

// Log shared with the UI.
void hd_log(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
NSString *hd_log_text(void);
// Writes a whole file, granting its path first. Returns NO with a message in
// errorText when the grant, the open or the write is refused.
BOOL hd_write_file(NSString *path, NSData *data, NSString *_Nullable *_Nullable errorText);

// One ready-made line; Swift cannot call the variadic hd_log.
void hd_log_line(NSString *line);

// Empties the in-memory log. The file on disk is not touched.
void hd_log_clear(void);

// Picks the app group the signer actually gave us. Nil when there is none.
NSString *_Nullable hd_app_group(void);

// Asks for a sandbox extension covering path (once per path). Returns YES
// when one is held for it.
BOOL hd_grant(NSString *path);
// Whether the bookmark service the engine talks to answers. Replaces the
// App Group check of the worse_query port: hotd0g needs no App Group.
BOOL hd_engine_available(void);
// Non-blocking snapshot for the UI: no connection attempt, so it is safe on
// the main thread.
BOOL hd_engine_connected(void);
// Repairs the token cache (App Group Library/Caches) when another app sharing
// the App Group, or an interrupted run, left it in a state token requests
// refuse. Renames, never deletes. Logs what it did.
BOOL hd_reset_access_cache(NSString *_Nullable *_Nullable errorText);

// Direct children of `dir` found by walking file ids (fsgetpath), for folders
// whose readdir is refused. Bounded by `seconds`; nil when nothing is found.
NSArray<NSString *> *_Nullable hd_sweep_children(NSString *dir, double seconds);

// Releases every cached grant and empties the cache — the diagnostics use it
// so one folder's test cannot inherit another's token.
void hd_grant_cache_purge(void);

// Structured probes for the diagnostics screen: one line per field, so a
// device log answers "what is this object" and "where did it refuse".
NSString *hd_diag_path(NSString *path);
NSString *hd_diag_selftest(void);
// Write capability per readable root: open(dir, O_WRONLY|O_DIRECTORY) tells the
// sandbox decision (EISDIR = allowed, EPERM = denied) without creating files.
NSString *hd_diag_write_matrix(void);

// Reversible write probe: creates a directory and a file inside `dir`, writes,
// reads back, then removes both. Returns the per-step result. Refuses anything
// outside Documents and the app's own container.
NSString *hd_diag_write(void);

// Library, Documents, Downloads, tmp and Applications side by side: attributes,
// xattrs, ACL, bookmark semantics, stage probes, per-item tokens, call stack.
NSString *hd_diag_compare(void);

// The mobile root cannot be readdir'd and its symlinks (tmp, Downloads,
// Applications) are not resolvable by inode either. This probes the known
// top-level names, follows a symlink's target when the link itself refuses,
// and returns { name, path, ok } — ok=0 means the folder exists and is listed
// as unavailable, which is what the probes confirmed for those three.
NSArray<NSDictionary<NSString *, NSString *> *> *_Nullable hd_mobile_root_entries(NSString *_Nullable *_Nullable failureText);

// The target of a symlink, without following it. Nil when it cannot be read.
NSString *_Nullable hd_symlink_target(NSString *path);

// 'd', 'f' or 'l' from the parent directory's dirent: names a folder or file
// the sandbox refuses to lstat, without asking for another token. 0 = unknown.
char hd_entry_type(NSString *path);

// Directory listing; asks for access when the plain call is refused. On
// failure errno holds the reason (EACCES/EPERM for a refusal).
NSArray<NSString *> *_Nullable hd_list(NSString *dir, NSString *_Nullable *_Nullable errorText);

// Reads a whole file (up to maxBytes; 0 = no limit).
NSData *_Nullable hd_read(NSString *path, NSUInteger maxBytes, NSString *_Nullable *_Nullable errorText);

// A file's identity, size and change timestamps, for optimistic concurrency.
NSDictionary<NSString *, NSNumber *> *_Nullable hd_file_version(NSString *path);

// Overwrites a file in place (same inode, owner and xattrs). The previous
// contents are backed up first, and a failed write attempts to roll back.
// Mutation/backup/rollback use one verified regular-file descriptor and an
// advisory lock where supported. The _if_unchanged forms reject a stale expected
// version before mutation; nil keeps the legacy unconditional behavior. This is
// not an atomic transaction against uncooperative external writers or crashes.
// Backup-storage files cannot be overwritten/deleted through these generic APIs.
BOOL hd_write(NSString *path, NSData *data, NSString *_Nullable *_Nullable errorText);
BOOL hd_write_if_unchanged(NSString *path, NSData *data, NSDictionary<NSString *, NSNumber *> *_Nullable expected,
                           NSString *_Nullable *_Nullable errorText);
// Verifies saved bytes against the intended contents while the descriptor stays
// locked, returning that descriptor's version (never a later pathname sample).
// The returned snapshot still detects later external changes on the next save.
BOOL hd_write_if_unchanged_get_version(NSString *path, NSData *data,
    NSDictionary<NSString *, NSNumber *> *_Nullable expected,
    NSDictionary<NSString *, NSNumber *> *_Nullable *_Nullable savedVersion,
    NSString *_Nullable *_Nullable errorText);

// Same as hd_write / hd_create_file, but streamed from a local file (for large
// files; nothing is held in memory). A failed create leaves no partial file.
BOOL hd_write_from_file(NSString *path, NSString *source, NSString *_Nullable *_Nullable errorText);
// As hd_write_from_file; *backupUnit gets the backup folder (Backups/<stamp>)
// holding the previous contents, so a caller may remove it after success.
BOOL hd_write_from_file_if_unchanged(NSString *path, NSString *source,
                                     NSDictionary<NSString *, NSNumber *> *expected,
                                     NSString *_Nullable *_Nullable errorText);
BOOL hd_write_from_file_with_backup(NSString *path, NSString *source, NSString *_Nullable *_Nullable backupUnit,
                                    NSString *_Nullable *_Nullable errorText);
// Stores the local file `source` in Backups as the previous version of
// `originalPath` (nothing at `originalPath` is touched), inside the unit
// *backupUnit, or a new unit when *backupUnit is nil. For saves whose correct
// "previous version" is not one file's raw bytes: an SQLite database with its
// -wal checkpointed into it, so restoring the unit loses no committed rows.
BOOL hd_backup_local_copy(NSString *originalPath, NSString *source, NSString *_Nullable *_Nonnull backupUnit,
                          NSString *_Nullable *_Nullable errorText);
BOOL hd_create_file_from(NSString *path, NSString *source, NSString *_Nullable *_Nullable errorText);
// Wi-Fi Sharing's Replace Existing Files: overwrites the regular file at path
// with source as hd_write_from_file_if_unchanged does (same inode, owner and
// xattrs; the previous contents go to File Backups). Refuses a database with
// pending -wal/-journal changes. NO with *replaceable = NO when there is no
// regular file at path (nothing, a folder, a link): the caller saves the
// upload under a new name instead.
BOOL hd_replace_file_from(NSString *path, NSString *source, BOOL *replaceable, NSString *_Nullable *_Nullable errorText);
// Streams a regular file into a staged local path, then replaces the destination.
// Same-file aliases are refused; failed streaming leaves the destination intact.
BOOL hd_copy_to_local(NSString *path, NSString *dest, NSString *_Nullable *_Nullable errorText);

// When Unix permissions (not the sandbox) keep this app out of `path`: an
// explanation for the user; nil if the owner and mode allow it.
NSString *_Nullable hd_permission_hint(NSString *path, BOOL forWriting);

// Whether the owner, group and mode of `st` let this app (uid, gid and its
// supplementary groups) read the item; for folders, read and search. The
// folder lists use it to dim what can't be opened (issue #57).
BOOL hd_stat_readable(const struct stat *st);

// Reads `length` bytes at `offset` (fewer at the end of the file).
NSData *_Nullable hd_read_range(NSString *path, unsigned long long offset, NSUInteger length,
                                NSString *_Nullable *_Nullable errorText);
// Overwrites bytes in place: offset -> replacement bytes. The file keeps its
// size; it is backed up first, and flush/close errors are reported.
BOOL hd_patch(NSString *path, NSDictionary<NSNumber *, NSData *> *runs, NSString *_Nullable *_Nullable errorText);
BOOL hd_patch_if_unchanged(NSString *path, NSDictionary<NSNumber *, NSData *> *runs,
                           NSDictionary<NSString *, NSNumber *> *_Nullable expected, NSString *_Nullable *_Nullable errorText);
BOOL hd_patch_if_unchanged_get_version(NSString *path, NSDictionary<NSNumber *, NSData *> *runs,
    NSDictionary<NSString *, NSNumber *> *_Nullable expected,
    NSDictionary<NSString *, NSNumber *> *_Nullable *_Nullable savedVersion,
    NSString *_Nullable *_Nullable errorText);

// Creates a new file or folder inside dir.
BOOL hd_create_file(NSString *path, NSData *data, NSString *_Nullable *_Nullable errorText);
BOOL hd_create_dir(NSString *path, NSString *_Nullable *_Nullable errorText);

// An item's identity: device, inode and file type, without following a final
// link. Capture it when the user selects an item; the _expecting forms below
// fail with a "changed" error when the path no longer names that object.
NSDictionary<NSString *, NSNumber *> *_Nullable hd_item_identity(NSString *path);
NSDictionary<NSString *, NSNumber *> *hd_identity_for_stat(const struct stat *st);

// SQLite database sets: "x", "x-wal", "x-shm" and "x-journal" belong together.
// An app with the database open locks x and x-shm but not x-wal, so changing
// any one of them alone while it runs loses data. Writes, replaces and deletes
// refuse every file of a set another process has locked (a readable reason).
// Limits: only a held lock is seen. In WAL mode an open database holds one;
// with a rollback journal it is locked only during a transaction, so an app
// that has it open but idle is not noticed. Sets go by name alone: any file
// ending in -wal, -shm or -journal counts as part of one.
// The base name of a set ("x" for x, x-wal, x-shm, x-journal).
NSString *hd_sqlite_family_base(NSString *name);
BOOL hd_sqlite_is_companion(NSString *name);
// Indices into `paths`: every database before the -wal/-shm/-journal files,
// otherwise in the given order, so a batch can skip the rest of a set whose
// database failed.
NSArray<NSNumber *> *hd_sqlite_family_order(NSArray<NSString *> *paths);
// The name of the first file of path's set (in its folder) that another
// process holds a lock on; nil when none does.
NSString *_Nullable hd_sqlite_family_locked_member(NSString *path);
// Why `name` is not changed when `lockedName` of its set is in use; nil
// when lockedName is nil.
NSString *_Nullable hd_sqlite_family_refusal_text(NSString *name, NSString *_Nullable lockedName);
NSString *_Nullable hd_sqlite_family_refusal(NSString *path);
NSString *_Nullable hd_sqlite_family_pending_refusal(NSString *path);
// Why a file is skipped after `failedName` of its set could not be changed.
NSString *hd_sqlite_family_skipped_text(NSString *failedName);

// Deletes a file (backed up first) or an empty folder.
BOOL hd_delete(NSString *path, NSString *_Nullable *_Nullable errorText);
BOOL hd_delete_expecting(NSString *path, NSDictionary<NSString *, NSNumber *> *_Nullable identity,
                         NSString *_Nullable *_Nullable errorText);
// Deletes a file or a whole folder. Every regular file is backed up first, all
// into one backup unit (*backupUnit), so Recently Deleted can restore them;
// links and special files are removed without a backup. The folder is walked
// through pinned descriptors: when the selected folder (or one inside it) is
// moved or replaced meanwhile, deleting stops and the new item is not touched.
// Refuses container roots and the folders above them. Stops at the first error
// (what was deleted stays in Backups). Call off the main thread.
BOOL hd_delete_tree(NSString *path, BOOL (^_Nullable cancelled)(void), void (^_Nullable progress)(NSUInteger deleted),
                    NSUInteger *_Nullable deleted, NSString *_Nullable *_Nullable backupUnit, NSString *_Nullable *_Nullable errorText);
BOOL hd_delete_tree_expecting(NSString *path, NSDictionary<NSString *, NSNumber *> *_Nullable identity,
                              BOOL (^_Nullable cancelled)(void), void (^_Nullable progress)(NSUInteger deleted),
                              NSUInteger *_Nullable deleted, NSString *_Nullable *_Nullable backupUnit,
                              NSString *_Nullable *_Nullable errorText);
// Whether a folder delete refuses this path (container roots and above).
BOOL hd_is_protected_folder(NSString *path);
typedef NS_ENUM(NSInteger, HDTreeCountState) {
    HDTreeCountExact,        // everything was counted
    HDTreeCountLimited,      // counting stopped at the limit
    HDTreeCountUnreadable,   // some folder or item could not be read
};
typedef struct {
    NSUInteger regular;          // regular files: backed up before deletion
    NSUInteger other;            // links, pipes, sockets, devices: removed without a backup
    unsigned long long bytes;    // size of the regular files
    HDTreeCountState state;
} HDTreeCount;
// What a delete of path would remove (path itself when it is not a folder;
// folders are not counted). Counting stops at `limit` items.
HDTreeCount hd_tree_count(NSString *path, NSUInteger limit);
// YES for a folder that represents one backup unit: a stamp directly under
// the file backup root, or a bundle/date folder directly under the app backup
// root. Used by the backup browser's multi-selection.
BOOL hd_backup_unit_deletable(NSString *path);
// Explicit, user-confirmed removal of one backup unit. Unlike hd_delete, this
// is allowed inside a backup store and removes the whole subtree. No safety
// copy is made.
BOOL hd_delete_backup(NSString *path, NSString *_Nullable *_Nullable errorText);
BOOL hd_rename(NSString *path, NSString *newName, NSString *_Nullable *_Nullable errorText);
BOOL hd_rename_expecting(NSString *path, NSString *newName, NSDictionary<NSString *, NSNumber *> *_Nullable identity,
                         NSString *_Nullable *_Nullable errorText);
// Sets the rwx bits (mode & 0777) of a file or folder; setuid, setgid and
// sticky stay. Links and special files are refused, as are backup storage,
// container roots and the folders above them. Only the item's owner (or root)
// may do this, so most system files fail with "Operation not permitted".
// With `identity`, fails when the path no longer names the selected item.
BOOL hd_chmod_expecting(NSString *path, mode_t mode, NSDictionary<NSString *, NSNumber *> *_Nullable identity,
                        NSString *_Nullable *_Nullable errorText);
// Moves a file or folder into destDir (same volume), keeping its name. Never
// replaces an existing item; refuses moves into itself and into backups.
BOOL hd_move(NSString *path, NSString *destDir, NSString *_Nullable *_Nullable errorText);
BOOL hd_move_expecting(NSString *path, NSString *destDir, NSDictionary<NSString *, NSNumber *> *_Nullable identity,
                       NSString *_Nullable *_Nullable errorText);
// As hd_move_expecting, for one file of a SQLite set whose main file and
// -wal/-journal are all being moved: committed -wal rows don't hold it back.
BOOL hd_move_set_member_expecting(NSString *path, NSString *destDir, NSDictionary<NSString *, NSNumber *> *_Nullable identity,
                                  NSString *_Nullable *_Nullable errorText);
// Read-only descriptor for a regular file (asks for access when refused), or -1.
int hd_open_for_reading(NSString *path);

// lstat with access retry. Returns NO if the item does not exist.
BOOL hd_stat(NSString *path, struct stat *st);

// Thread-safe cancellation for expensive filesystem scans.
@interface HDScanCancellation : NSObject
@property (atomic, readonly, getter=isCancelled) BOOL cancelled;
- (void)cancel;
@end

// Discovers direct children of dir by brute-forcing inode numbers with
// fsgetpath (not sandbox-gated), the way KAMUI/bad_query_list do. Needs no
// token on dir. maxInode bounds the scan (0 = up to the newest id on the
// volume); progress is called off the main thread, from several threads.
// Returns absolute child paths, sorted, or nil on failure/cancellation, including
// when the dynamic bound cannot be discovered. No implicit fixed-range fallback.
// With maxInode 0, the App Data, Extensions and Internal Daemons parents are
// scanned together in one pass, reused for 10 minutes (or until
// hd_enumerate_invalidate) and saved: later scans only check the ids created
// since the saved one (a full scan runs weekly). The scan keeps running when
// its caller cancels; concurrent callers wait for that one scan.
// Forget the shared container scan (App Data, Extensions, Internal Daemons),
// so the next hd_enumerate of those scans the ids created since. Call on a
// user's refresh.
void hd_enumerate_invalidate(void);
// Always NO in HD Files: /var/containers/Data/System and the system group
// parent are not mobile-owned, so the bookmark service has no token for them.
// The cards and rows that need it are hidden.
BOOL hd_system_areas_reachable(void);
NSArray<NSString *> *_Nullable hd_enumerate(NSString *dir, int64_t maxInode,
                                            HDScanCancellation *_Nullable cancellation,
                                            void (^_Nullable progress)(int64_t done, int64_t total, NSUInteger found));

typedef NS_ENUM(NSInteger, HDMeasureResult) {
    HDMeasureResultMissing,
    HDMeasureResultKnown,
    HDMeasureResultLimited,
    HDMeasureResultCancelled,
};

// Total byte size of regular files below dir. A missing directory is Missing
// (size 0); an unreadable subtree makes the result Limited instead of silently
// undercounting. Grants access when the root cannot be listed.
HDMeasureResult hd_measure_tree(NSString *dir, HDScanCancellation *_Nullable cancellation,
                                unsigned long long *_Nullable bytes);

// Deletes every item *inside* dir (dir itself stays). No backup — for caches.
// Adds freed bytes to *freed. A missing dir counts as done; NO if dir cannot
// be read or listed, ancestry contains links (except canonical /var), the target
// changes, or some items could not be removed. Child links are not followed.
BOOL hd_purge_contents(NSString *dir, unsigned long long *freed);
// Cancellable variant for long cache cleans; returns NO when cancelled.
BOOL hd_purge_contents_cancellable(NSString *dir, unsigned long long *freed,
                                   HDScanCancellation *_Nullable cancellation);
// As hd_purge_contents_cancellable, only when the folder opened at `dir` is
// the object (device, inode) that was scanned; otherwise nothing is removed.
BOOL hd_purge_contents_expecting(NSString *dir, dev_t device, ino_t inode, unsigned long long *_Nullable freed,
                                 HDScanCancellation *_Nullable cancellation);
// Like hd_purge_contents, but leaves a container's own metadata file
// (.com.apple.mobile_container_manager.metadata.plist) directly inside dir in
// place: for emptying an App Group folder, whose identity that file holds.
BOOL hd_purge_contents_keeping_metadata(NSString *dir, unsigned long long *freed);

// Copies every item inside srcDir into dstDir (replacing same-named items).
// Each child is staged/flushed before installation; old children survive failed
// copies. This is not an all-children transaction: callers still own tree rollback.
// Either side may be another app's container. Returns NO if anything failed.
// A container's own metadata file directly inside srcDir is never copied: iOS
// owns it and refuses to create a file with that name.
BOOL hd_copy_contents(NSString *srcDir, NSString *dstDir, NSString *_Nullable *_Nullable errorText);
// Creates the new folder dstDir as a copy of srcDir's contents, all or
// nothing: the items are copied into a private sibling first (never replacing
// anything there), which is renamed to dstDir only when complete and never
// over an existing item. `cancelled` (optional) is checked between items and
// right before publication; a failed or cancelled copy removes the sibling and
// leaves nothing at dstDir. Once it returns YES the copy is published.
BOOL hd_copy_tree_new(NSString *srcDir, NSString *dstDir, BOOL (^_Nullable cancelled)(void),
                      NSString *_Nullable *_Nullable errorText);

// MCM container identifier (bundle or group id) of a container folder.
NSString *_Nullable hd_container_label(NSString *dir);
// Extra source for hd_container_label, tried after the identifier attribute and
// the container-manager table: path (/private/var/...) -> identifier or nil.
// iOS 26: where a full scan takes far too long, the App Data and Extensions
// lists come from this provider (the LaunchServices database). storeHint is a
// database path the scan found, or nil for the remembered one.
// Full scans (every file id; minutes on a well-used device) only start after
// `confirm` returns YES; it's called on a background thread with what is being
// listed, the number of ids and a rough duration. `progress` reports a running
// full scan and its end (finished = YES). Without these hooks no full scan runs.
void hd_set_full_scan_ui(BOOL (*_Nullable confirm)(NSString *what, int64_t ids, double seconds),
                         void (*_Nullable progress)(int64_t done, int64_t total, BOOL finished));
// Stops the running full scan (the scan window's Stop button).
void hd_full_scan_stop(void);
// Whether the last listing failed because a full scan wasn't confirmed.
BOOL hd_full_scan_was_declined(void);
void hd_set_container_list_provider(NSArray<NSString *> *_Nullable (*_Nullable provider)(NSString *_Nullable storeHint));
void hd_set_container_label_resolver(NSString *_Nullable (*_Nullable resolver)(NSString *path));
// App Group folder -> group id, consulted after the metadata plist.
void hd_set_group_label_resolver(NSString *_Nullable (*_Nullable resolver)(NSString *path));

// Backups of overwritten or deleted files, mirrored by original path.
NSString *hd_backup_root(void);
// App backups live in Documents/AppBackups, a sibling of file backups.
NSString *hd_app_backup_root(void);
// YES inside either backup store. Generic create/write/delete/rename must be
// refused there so a backup cannot be recursively backed up or silently
// turned into a different restore source.
BOOL hd_is_backup_storage_path(NSString *path);
NSString *_Nullable hd_backup_original_path(NSString *backupPath);



// Durable directory-by-directory measurement for user-started scan tasks.
// scope is stable (Apps/Clean); taskID changes only for an explicit fresh scan.
// performIO serializes one directory with foreground mutations, yielding between
// directories. Restored byte counts describe measurements taken over time.
HDMeasureResult hd_measure_tree_resumable(NSString *dir, NSString *scope, NSString *taskID,
    HDScanCancellation *_Nullable cancellation, unsigned long long *_Nullable bytes,
    void (^performIO)(void (^work)(void)));

// Cooperative suspension at scan boundaries; never waits on the mutation queue.
void hd_scan_set_paused(BOOL paused);
BOOL hd_scan_wait(HDScanCancellation *_Nullable cancellation);

NS_ASSUME_NONNULL_END
