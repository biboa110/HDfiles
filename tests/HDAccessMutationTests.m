// Compile the real implementation with temp-only backup storage and test barriers.
// Entitlement stubs guarantee that these fixtures cannot issue sandbox tokens.
#define HD_ACCESS_TESTING 1
#import "../HDAccess.m"
#include <stdlib.h>
SecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator) { (void)allocator; return NULL; }
CFTypeRef SecTaskCopyValueForEntitlement(SecTaskRef task, CFStringRef entitlement, CFErrorRef *error)
{ (void)task; (void)entitlement; (void)error; return NULL; }

static void check(BOOL ok, NSString *name)
{
    if (!ok) { fprintf(stderr, "FAIL: %s (errno %d)\n", name.UTF8String, errno); exit(1); }
    printf("PASS: %s\n", name.UTF8String);
}
static NSData *bytes(NSString *text) { return [text dataUsingEncoding:NSUTF8StringEncoding]; }
static void put(NSString *path, NSString *text) { check([bytes(text) writeToFile:path atomically:YES], @"write temp file"); }
static BOOL has(NSString *path, NSString *text) { return [[NSData dataWithContentsOfFile:path] isEqual:bytes(text)]; }
static NSArray<NSString *> *backups(void)
{
    NSMutableArray *result = [NSMutableArray new];
    for (NSString *rel in [NSFileManager.defaultManager enumeratorAtPath:hd_test_backup_root]) {
        NSString *path = [hd_test_backup_root stringByAppendingPathComponent:rel];
        struct stat st;
        if (lstat(path.fileSystemRepresentation, &st) == 0 && S_ISREG(st.st_mode)) [result addObject:path];
    }
    return result;
}

int main(void)
{
    @autoreleasepool {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *base = [HDCanonicalVarPath(NSTemporaryDirectory().stringByResolvingSymlinksInPath) stringByAppendingPathComponent:
                          [@"HDAccessMutationTests-" stringByAppendingString:NSUUID.UUID.UUIDString]];
        check([fm createDirectoryAtPath:base withIntermediateDirectories:YES attributes:nil error:nil], @"create temp fixture");
        hd_test_backup_root = [base stringByAppendingPathComponent:@"Backups"];
        hd_test_app_backup_root = [base stringByAppendingPathComponent:@"AppBackups"];
        @try {
            NSString *file = [base stringByAppendingPathComponent:@"file"];
            NSString *error = nil;
            put(file, @"original");
            NSDictionary *version = hd_file_version(file);
            struct stat identity;
            check(hd_stat(file, &identity), @"capture original identity");
            check(hd_write_if_unchanged(file, bytes(@"new"), version, &error), @"conditional write succeeds");
            check(has(file, @"new") && backups().count == 1, @"overwrite retains durable backup");
            NSString *backup = backups().firstObject;
            check(has(backup, @"original") && [hd_backup_original_path(backup) isEqual:file], @"backup maps to original and contains old bytes");
            struct stat after;
            check(hd_stat(file, &after) && HDSameObject(&identity, &after), @"write keeps inode");
            check(!hd_write_if_unchanged(file, bytes(@"stale"), version, &error) && has(file, @"new"), @"stale version rejects without truncation");
            check(hd_write_from_file(file, backup, &error) && has(file, @"original"), @"existing valid backup restores");
            check(!hd_write_from_file(file, file, &error) && has(file, @"original"), @"streamed self-write rejected");
            check(!hd_write(backup, bytes(@"bad"), &error) && has(backup, @"original"), @"backup storage overwrite refused without recursive backup");
            check(!hd_delete(backup, &error) && has(backup, @"original"), @"backup storage delete refused");
            check(hd_delete(file, &error) && ![fm fileExistsAtPath:file] && backups().count == 3, @"regular delete retains durable backup");

            // Restore without keeping the replaced data: the write reports its
            // backup unit, which can be deleted as a whole.
            NSString *restoreFile = [base stringByAppendingPathComponent:@"restore-target"];
            put(restoreFile, @"current");
            NSString *restoreSource = [base stringByAppendingPathComponent:@"restore-source"];
            put(restoreSource, @"from backup");
            NSUInteger before = backups().count;
            NSString *unit = nil;
            check(hd_write_from_file_with_backup(restoreFile, restoreSource, &unit, &error) && has(restoreFile, @"from backup"),
                  @"restore write succeeds");
            check(unit && [unit.stringByDeletingLastPathComponent isEqual:HDCanonicalVarPath(hd_test_backup_root)] &&
                  hd_backup_unit_deletable(unit) && backups().count == before + 1, @"restore write reports its backup unit");
            check(has([unit stringByAppendingString:HDCanonicalVarPath(restoreFile)], @"current"), @"backup unit holds the replaced contents");
            check(hd_delete_backup(unit, &error) && backups().count == before && has(restoreFile, @"from backup"),
                  @"backup unit of a restore can be removed");
            NSString *noUnit = @"unset";
            check(!hd_write_from_file_with_backup(restoreFile, restoreFile, &noUnit, &error) && noUnit == nil,
                  @"failed restore write reports no unit");

            check(hd_is_backup_storage_path(hd_test_backup_root), @"file backup root is protected");
            check(hd_is_backup_storage_path(hd_test_app_backup_root), @"app backup root is protected");
            NSString *appBackup = [[[hd_test_app_backup_root stringByAppendingPathComponent:@"com.example.app"]
                                    stringByAppendingPathComponent:@"2026-11-09 21.00.00"]
                                   stringByAppendingPathComponent:@"Documents/data"];
            check([fm createDirectoryAtPath:appBackup.stringByDeletingLastPathComponent
                  withIntermediateDirectories:YES attributes:nil error:nil], @"create app backup fixture");
            put(appBackup, @"app backup bytes");
            check(!hd_write(appBackup, bytes(@"bad"), &error) && has(appBackup, @"app backup bytes"), @"app backup overwrite refused");
            check(!hd_delete(appBackup, &error) && has(appBackup, @"app backup bytes"), @"app backup delete refused");
            check(!hd_rename(appBackup, @"renamed", &error) && has(appBackup, @"app backup bytes"), @"app backup rename refused");
            check(!hd_create_file([hd_test_app_backup_root stringByAppendingPathComponent:@"new"], bytes(@"x"), &error), @"app backup create refused");
            check(!hd_create_dir([hd_test_app_backup_root stringByAppendingPathComponent:@"newdir"], &error), @"app backup mkdir refused");
            NSString *appSource = [base stringByAppendingPathComponent:@"app-source"];
            put(appSource, @"source");
            check(!hd_create_file_from([hd_test_app_backup_root stringByAppendingPathComponent:@"copy"], appSource, &error), @"app backup streamed create refused");
            check(!hd_copy_to_local(appSource, [hd_test_app_backup_root stringByAppendingPathComponent:@"export"], &error), @"app backup local copy refused");
            NSString *fileBackupStamp = [hd_test_backup_root stringByAppendingPathComponent:@"2026-11-09 22.10.00"];
            check([fm createDirectoryAtPath:fileBackupStamp withIntermediateDirectories:YES attributes:nil error:nil], @"create file backup fixture");
            put([fileBackupStamp stringByAppendingPathComponent:@"sentinel"], @"backup");
            check(hd_backup_unit_deletable(fileBackupStamp), @"file backup stamp is a deletable unit");
            check(!hd_backup_unit_deletable(hd_test_backup_root), @"file backup root is not a unit");
            check(!hd_backup_unit_deletable([fileBackupStamp stringByAppendingPathComponent:@"sentinel"]), @"file backup contents are not units");
            NSString *fakeUnit = [hd_test_backup_root stringByAppendingPathComponent:@"2026-11-09 22.11.00"];
            put(fakeUnit, @"not a folder");
            check(!hd_backup_unit_deletable(fakeUnit) && !hd_delete_backup(fakeUnit, &error) && [fm fileExistsAtPath:fakeUnit],
                  @"a regular file with a unit name is not a unit (DR-07)");
            NSString *linkUnit = [hd_test_backup_root stringByAppendingPathComponent:@"2026-11-09 22.12.00"];
            check(symlink(fileBackupStamp.fileSystemRepresentation, linkUnit.fileSystemRepresentation) == 0, @"create link unit fixture");
            check(!hd_backup_unit_deletable(linkUnit), @"a link with a unit name is not a unit (DR-07)");
            unlink(linkUnit.fileSystemRepresentation); unlink(fakeUnit.fileSystemRepresentation);
            check(hd_delete_backup(fileBackupStamp, &error) && ![fm fileExistsAtPath:fileBackupStamp], @"explicit file backup deletion succeeds");
            NSString *backupBundle = [hd_test_app_backup_root stringByAppendingPathComponent:@"com.example.app"];
            NSString *backupDate = [backupBundle stringByAppendingPathComponent:@"2026-11-09 22.00.00"];
            check([fm createDirectoryAtPath:backupDate withIntermediateDirectories:YES attributes:nil error:nil], @"create backup date fixture");
            put([backupDate stringByAppendingPathComponent:@"sentinel"], @"backup");
            check(hd_backup_unit_deletable(backupDate), @"app backup date is a deletable unit");
            check(hd_backup_unit_deletable(backupBundle), @"app backup bundle is a deletable unit");
            check(!hd_delete_backup(hd_test_app_backup_root, &error), @"backup root cannot be deleted");
            check(!hd_delete_backup([backupDate stringByAppendingPathComponent:@"sentinel"], &error), @"individual backup files cannot be deleted as a backup");
            check(hd_delete_backup(backupDate, &error) && ![fm fileExistsAtPath:backupDate], @"explicit backup date deletion succeeds");
            check([fm createDirectoryAtPath:[backupBundle stringByAppendingPathComponent:@"2026-11-09 22.00.01"] withIntermediateDirectories:YES attributes:nil error:nil], @"create second backup date");
            check(hd_delete_backup(backupBundle, &error) && ![fm fileExistsAtPath:backupBundle], @"explicit bundle backup deletion succeeds");

            NSString *streamSource = [base stringByAppendingPathComponent:@"stream-source"];
            NSString *streamDest = [base stringByAppendingPathComponent:@"stream-dest"];
            put(streamSource, @"source bytes");
            put(streamDest, @"destination original");
            hd_test_stream_hook = ^(NSString *stage, NSString *path) {
                if ([stage isEqual:@"ready"] && [path isEqual:streamSource]) {
                    put(streamSource, @"source changed while streaming");
                }
            };
            check(!hd_write_from_file(streamDest, streamSource, &error) && has(streamDest, @"destination original"),
                  @"streamed write rejects a source that changes during the copy");
            hd_test_stream_hook = nil;
            put(streamSource, @"source bytes");
            NSString *streamNew = [base stringByAppendingPathComponent:@"stream-new"];
            hd_test_stream_hook = ^(NSString *stage, NSString *path) {
                if ([stage isEqual:@"ready"] && [path isEqual:streamSource]) {
                    put(streamSource, @"source changed while streaming");
                }
            };
            check(!hd_create_file_from(streamNew, streamSource, &error) && ![fm fileExistsAtPath:streamNew],
                  @"streamed create removes a partial destination when the source changes");
            hd_test_stream_hook = nil;

            NSString *savedBackupRoot = hd_test_backup_root;
            NSString *blockedBackupRoot = [base stringByAppendingPathComponent:@"blocked-backups"];
            put(blockedBackupRoot, @"not a directory");
            hd_test_backup_root = blockedBackupRoot;
            put(file, @"original");
            NSDictionary *blockedVersion = hd_file_version(file);
            error = nil;
            check(!hd_write_if_unchanged(file, bytes(@"new"), blockedVersion, &error) && has(file, @"original"),
                  @"backup I/O failure refuses the write");
            check([error containsString:@"Backup of the current file failed"], @"backup I/O failure reports a specific reason");
            hd_test_backup_root = savedBackupRoot;

            // Deterministic version change after descriptor verification, before backup.
            put(file, @"original");
            version = hd_file_version(file);
            hd_test_mutation_hook = ^(NSString *stage, NSString *path) {
                if ([stage isEqual:@"verified"]) put(path, @"concurrent");
            };
            check(!hd_write_if_unchanged(file, bytes(@"bad"), version, &error) && has(file, @"concurrent"), @"write rejects pathname replacement after verification");
            hd_test_mutation_hook = nil;
            put(file, @"original"); version = hd_file_version(file);
            hd_test_mutation_hook = ^(NSString *stage, NSString *path) {
                if ([stage isEqual:@"backedUp"]) {
                    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_TRUNC);
                    check(fd >= 0 && HDWriteBytes(fd, bytes(@"concurrent")), @"inject uncooperative same-inode write");
                    close(fd);
                }
            };
            check(!hd_patch_if_unchanged(file, @{ @0: bytes(@"bad") }, version, &error) && has(file, @"concurrent"), @"patch rejects same-inode change after backup");
            hd_test_mutation_hook = nil;
            put(file, @"original"); version = hd_file_version(file);
            NSString *detached = [base stringByAppendingPathComponent:@"detached"];
            hd_test_mutation_hook = ^(NSString *stage, NSString *path) {
                if ([stage isEqual:@"written"]) {
                    check(rename(path.fileSystemRepresentation, detached.fileSystemRepresentation) == 0, @"inject target rename during finish");
                    put(path, @"newer-target");
                }
            };
            check(!hd_write_if_unchanged(file, bytes(@"changed"), version, &error), @"target swap during finish reports failure");
            check(has(file, @"newer-target") && has(detached, @"original"), @"rollback restores only pinned inode, not replacement");
            hd_test_mutation_hook = nil;
            int locked = open(file.fileSystemRepresentation, O_RDWR);
            check(locked >= 0 && flock(locked, LOCK_EX | LOCK_NB) == 0, @"hold cooperating writer lock");
            check(!hd_write(file, bytes(@"bad"), &error) && has(file, @"newer-target"), @"mutation refuses another writer lock");
            close(locked);
            check(hd_patch(file, @{ @0: bytes(@"NEW") }, &error) && has(file, @"NEWer-target"), @"valid patch keeps size and remaining bytes");
            check(!hd_patch(file, @{ @999: bytes(@"bad") }, &error), @"out-of-range patch refused");
            NSString *large = [base stringByAppendingPathComponent:@"large-patch"];
            NSMutableData *largeData = [NSMutableData dataWithLength:300000];
            check([largeData writeToFile:large atomically:YES], @"write large patch fixture");
            check(hd_patch(large, @{ @299999: bytes(@"Z") }, &error), @"large patch verifies only its changed range");
            NSData *largeAfter = [NSData dataWithContentsOfFile:large];
            check(largeAfter.length == 300000 && ((const uint8_t *)largeAfter.bytes)[299999] == 'Z',
                  @"large patch keeps size and writes the final byte");

            NSString *fifo = [base stringByAppendingPathComponent:@"fifo"];
            check(mkfifo(fifo.fileSystemRepresentation, 0600) == 0, @"create temp FIFO");
            check(!hd_read(fifo, 0, &error) && !hd_read_range(fifo, 0, 10, &error), @"FIFO reads return without blocking");
            check(!hd_write(fifo, bytes(@"bad"), &error), @"FIFO write refused");
            check(!hd_read(base, 0, &error), @"directory read refused");
            NSString *link = [base stringByAppendingPathComponent:@"link"];
            check(symlink(file.fileSystemRepresentation, link.fileSystemRepresentation) == 0, @"create final symlink fixture");
            check(!hd_write(link, bytes(@"bad"), &error) && has(file, @"NEWer-target"), @"symlink mutation refused");

            NSString *restricted = [base stringByAppendingPathComponent:@"search-only-parent"];
            check([fm createDirectoryAtPath:restricted withIntermediateDirectories:YES attributes:nil error:nil], @"create search-only parent");
            NSString *restrictedFile = [restricted stringByAppendingPathComponent:@"file"];
            put(restrictedFile, @"restricted original");
            check(chmod(restricted.fileSystemRepresentation, 0111) == 0, @"remove ancestor enumeration permission");
            @try {
                check(hd_write(restrictedFile, bytes(@"restricted new"), &error) && has(restrictedFile, @"restricted new"), @"mutation needs search but not ancestor read-directory rights");
            } @finally { chmod(restricted.fileSystemRepresentation, 0700); }
            check(chmod(restrictedFile.fileSystemRepresentation, 0400) == 0, @"make disposable file read-only");
            check(hd_delete(restrictedFile, &error), @"read-only regular file delete still backs up and succeeds");

            for (NSString *stage in @[@"verified", @"backedUp"]) {
                for (NSNumber *patch in @[@NO, @YES]) {
                    for (NSNumber *replace in @[@NO, @YES]) {
                        put(file, @"original");
                        NSDictionary *snapshot = hd_file_version(file);
                        hd_test_mutation_hook = ^(NSString *point, NSString *path) {
                            if (![point isEqual:stage]) return;
                            if (replace.boolValue) put(path, @"newer");
                            else {
                                int fd = open(path.fileSystemRepresentation, O_WRONLY | O_TRUNC);
                                check(fd >= 0 && HDWriteBytes(fd, bytes(@"newer")), @"inject version-race matrix write");
                                close(fd);
                            }
                        };
                        BOOL changed = patch.boolValue ? hd_patch_if_unchanged(file, @{ @0: bytes(@"bad") }, snapshot, &error)
                                                       : hd_write_if_unchanged(file, bytes(@"bad"), snapshot, &error);
                        check(!changed && has(file, @"newer"), @"write/patch reject inode or version swap at both pre-write barriers");
                        hd_test_mutation_hook = nil;
                    }
                }
            }

            check(HDBackupStampValid(@"20261109-203000-123-11") && HDBackupStampValid(@"20261109-203000"), @"current and historical stamps accepted");
            for (NSString *stamp in @[@"garbage", @"20261109-203000\n", @"20261309-203000-123-1", @"20260230-203000-123-1", @"20261109-253000-123-1", @"20261109-203000-123-0", @"20261109-203000-123-01", @"20261109-203000-123-18446744073709551616"]) {
                check(!HDBackupStampValid(stamp), @"malformed stamp rejected");
            }
            check(!hd_backup_original_path([hd_test_backup_root stringByAppendingPathComponent:@"garbage/private/var/file"]), @"arbitrary stamp cannot supply restore path");
            check(!hd_backup_original_path([hd_test_backup_root stringByAppendingString:@"/20261109-203000-123-1/private/var/../file"]), @"raw traversal restore path rejected");

            NSDictionary *savedVersion = nil;
            put(file, @"original");
            check(hd_write_if_unchanged_get_version(file, bytes(@"first"), hd_file_version(file), &savedVersion, &error), @"verified write returns saved descriptor version");
            check([savedVersion isEqual:hd_file_version(file)] && has(file, @"first"), @"saved write version belongs to verified contents");
            check(hd_write_if_unchanged_get_version(file, bytes(@"second"), savedVersion, &savedVersion, &error), @"repeat write does not require reopening");
            check(hd_patch_if_unchanged_get_version(file, @{ @0: bytes(@"S") }, savedVersion, &savedVersion, &error) && has(file, @"Second"), @"verified patch returns reusable version");
            check(hd_patch_if_unchanged_get_version(file, @{ @1: bytes(@"E") }, savedVersion, &savedVersion, &error) && has(file, @"SEcond"), @"repeat patch does not require reopening");
            NSDictionary *oldSavedVersion = savedVersion;
            put(file, @"external later");
            check(!hd_write_if_unchanged_get_version(file, bytes(@"bad"), oldSavedVersion, &savedVersion, &error) && savedVersion == nil && has(file, @"external later"), @"later external edit rejects old result version");
            for (NSNumber *patch in @[@NO, @YES]) {
                put(file, @"original");
                NSDictionary *snapshot = hd_file_version(file);
                hd_test_mutation_hook = ^(NSString *stage, NSString *path) {
                    if ([stage isEqual:@"written"]) {
                        int fd = open(path.fileSystemRepresentation, O_WRONLY | O_TRUNC);
                        check(fd >= 0 && HDWriteBytes(fd, bytes(@"external")), @"inject post-write concurrent contents");
                        close(fd);
                    }
                };
                BOOL ok = patch.boolValue ? hd_patch_if_unchanged_get_version(file, @{ @0: bytes(@"X") }, snapshot, &savedVersion, &error)
                                         : hd_write_if_unchanged_get_version(file, bytes(@"intended"), snapshot, &savedVersion, &error);
                check(!ok && savedVersion == nil && has(file, @"external"), @"post-write interference is not adopted or rolled back over");
                hd_test_mutation_hook = nil;
            }
            NSString *created = [base stringByAppendingPathComponent:@"created"];
            check(hd_create_file(created, bytes(@"created"), &error) && has(created, @"created"), @"create_file succeeds through a parent descriptor");
            NSString *createdFrom = [base stringByAppendingPathComponent:@"created-from"];
            check(hd_create_file_from(createdFrom, streamSource, &error) && has(createdFrom, @"source changed while streaming"),
                  @"create_file_from succeeds when the source is stable");
            NSString *newDir = [base stringByAppendingPathComponent:@"new-dir"];
            check(hd_create_dir(newDir, &error) && [fm fileExistsAtPath:newDir], @"create_dir succeeds through a parent descriptor");
            put([newDir stringByAppendingPathComponent:@"child"], @"child");
            check(!hd_delete(newDir, &error), @"non-empty folder delete refused");
            check(hd_delete([newDir stringByAppendingPathComponent:@"child"], &error) && hd_delete(newDir, &error),
                  @"empty folder delete succeeds");
            NSString *realDir = [base stringByAppendingPathComponent:@"real-dir"];
            check(hd_create_dir(realDir, &error), @"create real directory fixture");
            NSString *linkDir = [base stringByAppendingPathComponent:@"link-dir"];
            check(symlink(realDir.fileSystemRepresentation, linkDir.fileSystemRepresentation) == 0, @"create symlinked parent fixture");
            check(!hd_create_file([linkDir stringByAppendingPathComponent:@"escaped"], bytes(@"x"), &error) &&
                  ![fm fileExistsAtPath:[realDir stringByAppendingPathComponent:@"escaped"]],
                  @"create_file refuses a symlinked parent");
            check(!hd_create_dir([linkDir stringByAppendingPathComponent:@"escaped-dir"], &error) &&
                  ![fm fileExistsAtPath:[realDir stringByAppendingPathComponent:@"escaped-dir"]],
                  @"create_dir refuses a symlinked parent");
            check(!hd_create_file([base stringByAppendingPathComponent:@"../escaped"], bytes(@"x"), &error),
                  @"create_file rejects traversal grammar");
            check(!hd_delete([base stringByAppendingPathComponent:@"../escaped"], &error),
                  @"delete rejects traversal grammar");
            NSString *targetDir = [base stringByAppendingPathComponent:@"symlink-target"];
            check(hd_create_dir(targetDir, &error), @"create symlink target directory");
            NSString *targetFile = [targetDir stringByAppendingPathComponent:@"target-file"];
            check(hd_create_file(targetFile, bytes(@"target"), &error), @"create symlink target file");
            NSString *dirLink = [base stringByAppendingPathComponent:@"dir-link"];
            check(symlink(targetDir.fileSystemRepresentation, dirLink.fileSystemRepresentation) == 0, @"create directory symlink");
            check(hd_delete(dirLink, &error) && [fm fileExistsAtPath:targetDir] && [fm fileExistsAtPath:targetFile],
                  @"deleting a directory symlink removes only the link");

            // SQLite sets: an app with the database open locks x and x-shm, not x-wal.
            check([hd_sqlite_family_base(@"a.sqlite-wal") isEqual:@"a.sqlite"] && [hd_sqlite_family_base(@"a.sqlite-shm") isEqual:@"a.sqlite"] &&
                  [hd_sqlite_family_base(@"a.db-journal") isEqual:@"a.db"] && [hd_sqlite_family_base(@"a.sqlite") isEqual:@"a.sqlite"] &&
                  [hd_sqlite_family_base(@"-wal") isEqual:@"-wal"], @"SQLite set base names");
            check([hd_sqlite_family_order(@[@"/d/a.sqlite-wal", @"/d/b.txt", @"/d/a.sqlite", @"/d/a.sqlite-shm"])
                   isEqual:@[@1, @2, @0, @3]], @"databases are ordered before their -wal/-shm");
            NSString *liveDir = [base stringByAppendingPathComponent:@"live-db"];
            check([fm createDirectoryAtPath:liveDir withIntermediateDirectories:NO attributes:nil error:nil], @"create SQLite set folder");
            NSString *db = [liveDir stringByAppendingPathComponent:@"analytics.sqlite"];
            NSString *wal = [db stringByAppendingString:@"-wal"], *shm = [db stringByAppendingString:@"-shm"];
            put(db, @"db"); put(wal, @"wal"); put(shm, @"shm");
            NSString *unrelated = [liveDir stringByAppendingPathComponent:@"other.sqlite-wal"];
            put(unrelated, @"other");
            check(hd_sqlite_family_locked_member(wal) == nil && hd_sqlite_family_refusal(db) == nil, @"idle SQLite set is not in use");
            int app = open(db.fileSystemRepresentation, O_RDWR);
            check(app >= 0 && flock(app, LOCK_EX | LOCK_NB) == 0, @"another process holds the database lock");
            check([hd_sqlite_family_locked_member(wal) isEqual:@"analytics.sqlite"], @"the locked member of the set is named");
            error = nil;
            check(!hd_delete(db, &error) && has(db, @"db") &&
                  [error isEqual:HDLocalized(@"Another app is using this file and has locked it. Quit that app and try again.")],
                  @"a locked database is refused with a readable reason, not errno 35");
            error = nil;
            check(!hd_delete(wal, &error) && has(wal, @"wal") && [error containsString:@"analytics.sqlite"] && ![error containsString:@"errno"],
                  @"the unlocked -wal of a database in use is not deleted");
            NSString *replacement = [base stringByAppendingPathComponent:@"replacement-wal"];
            put(replacement, @"new wal");
            check(!hd_write_from_file(wal, replacement, &error) && has(wal, @"wal"), @"the -wal of a database in use is not replaced");
            check(!hd_create_file_from([db stringByAppendingString:@"-journal"], replacement, &error) &&
                  ![fm fileExistsAtPath:[db stringByAppendingString:@"-journal"]], @"no -journal is created next to a database in use");
            error = nil;
            check(!hd_rename(db, @"renamed.sqlite", &error) && has(db, @"db") && error.length,
                  @"a database in use is not renamed away from its -wal");
            NSString *elsewhere = [base stringByAppendingPathComponent:@"live-db-elsewhere"];
            check([fm createDirectoryAtPath:elsewhere withIntermediateDirectories:NO attributes:nil error:nil], @"create move target");
            error = nil;
            check(!hd_move(wal, elsewhere, &error) && has(wal, @"wal") && [error containsString:@"analytics.sqlite"],
                  @"the -wal of a database in use is not moved away");
            check(hd_delete(unrelated, &error) && ![fm fileExistsAtPath:unrelated], @"other sets in the same folder are unaffected");
            check(!hd_delete_tree(liveDir, nil, nil, NULL, NULL, &error) && has(db, @"db") && has(wal, @"wal") && has(shm, @"shm"),
                  @"a folder delete stops before any file of a database in use");
            close(app);
            check(hd_sqlite_family_locked_member(wal) == nil, @"the set is free once the app lets go");
            // Idle, but its -wal still holds rows: neither file moves alone.
            error = nil;
            check(!hd_rename(db, @"renamed.sqlite", &error) && has(db, @"db") && [error containsString:@"analytics.sqlite-wal"],
                  @"an idle database is not renamed away from a nonempty -wal");
            error = nil;
            check(!hd_move(wal, elsewhere, &error) && has(wal, @"wal"), @"a nonempty -wal is not moved away from its database");
            check(hd_sqlite_family_pending_refusal(shm) == nil, @"-shm holds no rows and isn't held back");
            NSString *walCopy = [base stringByAppendingPathComponent:@"wal-copy"];
            [fm copyItemAtPath:wal toPath:walCopy error:nil];
            truncate(wal.fileSystemRepresentation, 0);
            NSString *renamedDb = [liveDir stringByAppendingPathComponent:@"renamed.sqlite"];
            check(hd_rename(db, @"renamed.sqlite", &error) && has(renamedDb, @"db"), @"with an empty -wal the database renames");
            check(hd_rename(renamedDb, @"analytics.sqlite", &error) && has(db, @"db"), @"... and back");
            [fm removeItemAtPath:wal error:nil];
            [fm moveItemAtPath:walCopy toPath:wal error:nil];
            check(hd_delete(wal, &error) && hd_delete(db, &error) && ![fm fileExistsAtPath:wal] && ![fm fileExistsAtPath:db],
                  @"an idle SQLite set is deleted normally");
            NSString *setDb = [liveDir stringByAppendingPathComponent:@"set.sqlite"];
            NSString *setWal = [setDb stringByAppendingString:@"-wal"];
            put(setDb, @"set db"); put(setWal, @"set wal");
            error = nil;
            check(hd_move_set_member_expecting(setDb, elsewhere, nil, &error) &&
                  hd_move_set_member_expecting(setWal, elsewhere, nil, &error) &&
                  has([elsewhere stringByAppendingPathComponent:@"set.sqlite"], @"set db") &&
                  has([elsewhere stringByAppendingPathComponent:@"set.sqlite-wal"], @"set wal"),
                  @"a whole SQLite set with rows in its -wal moves together");

            check(hd_enumerate([base stringByAppendingPathComponent:@"absent"], 1, nil, nil) == nil, @"missing enumeration base is failure, not empty success");
            hd_test_volume_limit = 0;
            check(hd_enumerate(base, 0, nil, nil) == nil, @"unavailable inode probe is failure, not silent fixed-range success");
            check(hd_enumerate(base, 1, nil, nil) != nil, @"explicit small bound still supports successful empty enumeration");
            check(hd_enumerate(base, INT64_MAX, nil, nil) == nil, @"overflowing scan bound is rejected before work dispatch");
            hd_test_volume_limit = -1;

            // Permissions: rwx bits only, on the selected file or folder.
            NSString *modeFile = [base stringByAppendingPathComponent:@"mode-file"];
            put(modeFile, @"mode");
            check(chmod(modeFile.fileSystemRepresentation, 0600) == 0, @"prepare mode fixture");
            struct stat modeStat;
            NSDictionary *modeIdentity = hd_item_identity(modeFile);
            check(hd_chmod_expecting(modeFile, 0644, modeIdentity, &error) &&
                  lstat(modeFile.fileSystemRepresentation, &modeStat) == 0 && (modeStat.st_mode & 07777) == 0644,
                  @"chmod sets the requested bits");
            check(has(modeFile, @"mode"), @"chmod leaves the contents alone");
            check(!hd_chmod_expecting(modeFile, 01644, nil, &error) && !hd_chmod_expecting(modeFile, 04755, nil, &error) &&
                  lstat(modeFile.fileSystemRepresentation, &modeStat) == 0 && (modeStat.st_mode & 07777) == 0644,
                  @"chmod refuses setuid/sticky requests");
            NSString *modeDir = [base stringByAppendingPathComponent:@"mode-dir"];
            check([fm createDirectoryAtPath:modeDir withIntermediateDirectories:NO attributes:nil error:nil], @"create mode folder");
            check(hd_chmod_expecting(modeDir, 0750, hd_item_identity(modeDir), &error) &&
                  lstat(modeDir.fileSystemRepresentation, &modeStat) == 0 && (modeStat.st_mode & 0777) == 0750,
                  @"chmod works on folders");
            check(chmod(modeDir.fileSystemRepresentation, 0755) == 0, @"reset mode folder");
            // A different file at the selected path is not touched.
            check([fm removeItemAtPath:modeFile error:nil], @"remove selected mode file");
            put(modeFile, @"other");
            check(chmod(modeFile.fileSystemRepresentation, 0600) == 0, @"prepare replacement mode file");
            error = nil;
            check(!hd_chmod_expecting(modeFile, 0666, modeIdentity, &error) && error.length &&
                  lstat(modeFile.fileSystemRepresentation, &modeStat) == 0 && (modeStat.st_mode & 0777) == 0600,
                  @"chmod refuses a replaced item");
            NSString *modeLink = [base stringByAppendingPathComponent:@"mode-link"];
            check(symlink(modeFile.fileSystemRepresentation, modeLink.fileSystemRepresentation) == 0, @"create mode link");
            check(!hd_chmod_expecting(modeLink, 0666, nil, &error) &&
                  lstat(modeFile.fileSystemRepresentation, &modeStat) == 0 && (modeStat.st_mode & 0777) == 0600,
                  @"chmod refuses links and never changes their target");
            NSString *storedBackup = backups().firstObject;
            if (storedBackup) {
                check(lstat(storedBackup.fileSystemRepresentation, &modeStat) == 0, @"inspect backup storage file");
                mode_t storedMode = modeStat.st_mode & 0777;
                check(!hd_chmod_expecting(storedBackup, 0777, nil, &error) &&
                      lstat(storedBackup.fileSystemRepresentation, &modeStat) == 0 && (modeStat.st_mode & 0777) == storedMode,
                      @"chmod refuses backup storage");
            }

            // Wi-Fi Sharing's Replace Existing Files.
            NSString *replaceDir = [base stringByAppendingPathComponent:@"replace"];
            check([fm createDirectoryAtPath:replaceDir withIntermediateDirectories:NO attributes:nil error:nil], @"create replace fixture");
            NSString *upload = [base stringByAppendingPathComponent:@"upload-bytes"];
            put(upload, @"uploaded");
            NSString *target = [replaceDir stringByAppendingPathComponent:@"notes.txt"];
            put(target, @"original");
            struct stat beforeReplace, afterReplace;
            check(lstat(target.fileSystemRepresentation, &beforeReplace) == 0, @"inspect replace target");
            NSUInteger backupsBefore = backups().count;
            BOOL replaceable = NO;
            error = nil;
            check(hd_replace_file_from(target, upload, &replaceable, &error) && replaceable && has(target, @"uploaded") &&
                  lstat(target.fileSystemRepresentation, &afterReplace) == 0 && afterReplace.st_ino == beforeReplace.st_ino,
                  @"replace overwrites the regular file in place");
            BOOL keptOld = NO;
            for (NSString *backup in backups()) keptOld = keptOld || has(backup, @"original");
            check(backups().count == backupsBefore + 1 && keptOld, @"replace keeps the old contents in File Backups");
            check(has(upload, @"uploaded"), @"replace leaves the upload's own bytes alone");

            NSString *absent = [replaceDir stringByAppendingPathComponent:@"new.txt"];
            check(!hd_replace_file_from(absent, upload, &replaceable, &error) && !replaceable &&
                  ![fm fileExistsAtPath:absent], @"replace with nothing there leaves the name to the caller");
            NSString *folder = [replaceDir stringByAppendingPathComponent:@"folder"];
            check([fm createDirectoryAtPath:folder withIntermediateDirectories:NO attributes:nil error:nil], @"create replace folder");
            put([folder stringByAppendingPathComponent:@"inside"], @"inside");
            check(!hd_replace_file_from(folder, upload, &replaceable, &error) && !replaceable &&
                  has([folder stringByAppendingPathComponent:@"inside"], @"inside"), @"replace never touches a folder");
            NSString *outside = [base stringByAppendingPathComponent:@"outside-target"];
            put(outside, @"outside");
            NSString *replaceLink = [replaceDir stringByAppendingPathComponent:@"link.txt"];
            check(symlink(outside.fileSystemRepresentation, replaceLink.fileSystemRepresentation) == 0, @"create replace link");
            check(!hd_replace_file_from(replaceLink, upload, &replaceable, &error) && !replaceable && has(outside, @"outside"),
                  @"replace never writes through a link");
            NSString *database = [replaceDir stringByAppendingPathComponent:@"data.sqlite"];
            put(database, @"db");
            put([database stringByAppendingString:@"-wal"], @"pending rows");
            error = nil;
            check(!hd_replace_file_from(database, upload, &replaceable, &error) && replaceable && error.length &&
                  has(database, @"db"), @"replace refuses a database with pending -wal changes");
        } @finally {
            hd_test_mutation_hook = nil;
            hd_test_stream_hook = nil;
            hd_test_backup_root = nil;
            hd_test_app_backup_root = nil;
            hd_test_volume_limit = -1;
            [fm removeItemAtPath:base error:nil];
        }
    }
    return 0;
}
