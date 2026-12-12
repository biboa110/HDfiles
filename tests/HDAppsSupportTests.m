#import <Foundation/Foundation.h>
#import "HDAppsSupport.h"

static int failures;

#define HDCheck(condition) do { \
    if (!(condition)) { \
        fprintf(stderr, "FAIL %s:%d: %s\n", __func__, __LINE__, #condition); \
        failures++; \
    } \
} while (0)

static NSDictionary *HDBaseManifest(void)
{
    return @{ @"Complete": @YES, @"Format": @1, @"BundleID": @"com.example.app",
              @"Created": [NSDate dateWithTimeIntervalSinceReferenceDate:100],
              @"Parts": @[@"Documents", @"Library"], @"Sequence": @1 };
}

static void TestManifestTypes(void)
{
    NSString *error = nil;
    NSArray *parts = nil;
    HDCheck(HDAppsSupportManifestFields(HDBaseManifest(), @"com.example.app", &parts, &error));
    BOOL canonicalParts = [parts isEqualToArray:@[@"Documents", @"Library"]];
    HDCheck(canonicalParts);

    NSMutableDictionary *wrongBundle = [HDBaseManifest() mutableCopy];
    wrongBundle[@"BundleID"] = @"com.other.app";
    HDCheck(!HDAppsSupportManifestFields(wrongBundle, @"com.example.app", NULL, &error));

    NSMutableDictionary *wrongFormat = [HDBaseManifest() mutableCopy];
    wrongFormat[@"Format"] = @2;
    HDCheck(!HDAppsSupportManifestFields(wrongFormat, @"com.example.app", NULL, &error));

    NSMutableDictionary *missingTimestamp = [HDBaseManifest() mutableCopy];
    [missingTimestamp removeObjectForKey:@"Created"];
    HDCheck(!HDAppsSupportManifestFields(missingTimestamp, @"com.example.app", NULL, &error));

    NSMutableDictionary *duplicatePart = [HDBaseManifest() mutableCopy];
    duplicatePart[@"Parts"] = @[@"Documents", @"Documents"];
    HDCheck(!HDAppsSupportManifestFields(duplicatePart, @"com.example.app", NULL, &error));

    NSMutableDictionary *unexpectedPart = [HDBaseManifest() mutableCopy];
    unexpectedPart[@"Parts"] = @[@"Documents", @"tmp"];
    HDCheck(!HDAppsSupportManifestFields(unexpectedPart, @"com.example.app", NULL, &error));

    NSMutableDictionary *missingParts = [HDBaseManifest() mutableCopy];
    [missingParts removeObjectForKey:@"Parts"];
    HDCheck(!HDAppsSupportManifestFields(missingParts, @"com.example.app", NULL, &error));

    NSMutableDictionary *malformedReason = [HDBaseManifest() mutableCopy];
    malformedReason[@"Reason"] = @[@"not", @"text"];
    HDCheck(!HDAppsSupportManifestFields(malformedReason, @"com.example.app", NULL, &error));

    NSMutableDictionary *malformedSequence = [HDBaseManifest() mutableCopy];
    malformedSequence[@"Sequence"] = @0;
    HDCheck(!HDAppsSupportManifestFields(malformedSequence, @"com.example.app", NULL, &error));

    NSMutableDictionary *stringSequence = [HDBaseManifest() mutableCopy];
    stringSequence[@"Sequence"] = @"10";
    HDCheck(!HDAppsSupportManifestFields(stringSequence, @"com.example.app", NULL, &error));

    NSMutableDictionary *partialManifest = [HDBaseManifest() mutableCopy];
    partialManifest[@"Parts"] = @[@"Library"];
    parts = nil;
    HDCheck(HDAppsSupportManifestFields(partialManifest, @"com.example.app", &parts, &error));
    HDCheck([parts isEqualToArray:@[@"Library"]]);

    NSMutableDictionary *typedComplete = [HDBaseManifest() mutableCopy];
    typedComplete[@"Complete"] = @1;
    HDCheck(!HDAppsSupportManifestFields(typedComplete, @"com.example.app", NULL, &error));

    NSMutableDictionary *hashes = [HDBaseManifest() mutableCopy];
    hashes[@"PartHashes"] = @{ @"Documents": @"aa", @"Library": @"bb" };
    HDCheck(HDAppsSupportManifestFields(hashes, @"com.example.app", NULL, &error));
    NSMutableDictionary *missingHash = [hashes mutableCopy];
    missingHash[@"PartHashes"] = @{ @"Documents": @"aa" };
    HDCheck(!HDAppsSupportManifestFields(missingHash, @"com.example.app", NULL, &error));
    NSMutableDictionary *extraHash = [hashes mutableCopy];
    extraHash[@"PartHashes"] = @{ @"Documents": @"aa", @"Library": @"bb", @"tmp": @"cc" };
    HDCheck(!HDAppsSupportManifestFields(extraHash, @"com.example.app", NULL, &error));
    NSMutableDictionary *badHash = [hashes mutableCopy];
    badHash[@"PartHashes"] = @{ @"Documents": @1, @"Library": @"bb" };
    HDCheck(!HDAppsSupportManifestFields(badHash, @"com.example.app", NULL, &error));
}

static void TestNumericOrdering(void)
{
    NSDate *sameTime = [NSDate dateWithTimeIntervalSinceReferenceDate:100];
    HDCheck(HDAppsSupportBackupSequence(@"2026-11-09 20.00.00") == 1);
    HDCheck(HDAppsSupportBackupSequence(@"2026-11-09 20.00.00 (9)") == 9);
    HDCheck(HDAppsSupportBackupSequence(@"2026-11-09 20.00.00 (10)") == 10);
    HDCheck(HDAppsSupportCompareBackupMetadata(sameTime, 10, @"stamp (10)",
                                                sameTime, 9, @"stamp (9)") == NSOrderedDescending);
    HDCheck(HDAppsSupportCompareBackupMetadata(sameTime, 9, @"stamp (9)",
                                                sameTime, 10, @"stamp (10)") == NSOrderedAscending);
    NSDate *newer = [NSDate dateWithTimeIntervalSinceReferenceDate:101];
    HDCheck(HDAppsSupportCompareBackupMetadata(newer, 1, @"newer",
                                                sameTime, 99, @"older") == NSOrderedDescending);
}

static void TestBundleIdentifiers(void)
{
    HDCheck(HDAppsSupportBundleIDValid(@"com.example.app"));
    HDCheck(HDAppsSupportBundleIDValid(@"com.example-app_1"));
    HDCheck(!HDAppsSupportBundleIDValid(@""));
    HDCheck(HDAppsSupportBundleIDValid(@"pinterest"));   // real one-word bundle ids
    HDCheck(HDAppsSupportBundleIDValid(@"ifengNews"));
    HDCheck(!HDAppsSupportBundleIDValid(@"ab"));
    HDCheck(!HDAppsSupportBundleIDValid(@"..."));
    HDCheck(!HDAppsSupportBundleIDValid(@"com/example"));
    HDCheck(!HDAppsSupportBundleIDValid(@"com..example"));
    HDCheck(!HDAppsSupportBundleIDValid(@".com.example"));
    HDCheck(!HDAppsSupportBundleIDValid(@"com.example."));
    HDCheck(!HDAppsSupportBundleIDValid(@"com example.app"));
    HDCheck(!HDAppsSupportBundleIDValid(@"../escape"));
}

static void TestJournalStates(void)
{
    HDCheck(HDAppsSupportJournalStateForDictionary(@{ @"State": @"Active" }) == HDAppsSupportJournalActive);
    HDCheck(HDAppsSupportJournalStateForDictionary(@{ @"State": @"Committed" }) == HDAppsSupportJournalCommitted);
    HDCheck(HDAppsSupportJournalStateForDictionary(@{ @"State": @"Other" }) == HDAppsSupportJournalUnknown);
    HDCheck(HDAppsSupportJournalStateForDictionary(@{}) == HDAppsSupportJournalUnknown);
    HDCheck(HDAppsSupportJournalStateForDictionary(nil) == HDAppsSupportJournalMissing);
    NSString *error = nil;
    HDCheck(!HDAppsSupportJournalAllowsNewRestore(HDAppsSupportJournalActive, &error) && error.length > 0);
    error = nil;
    HDCheck(!HDAppsSupportJournalAllowsNewRestore(HDAppsSupportJournalUnknown, &error) && error.length > 0);
    HDCheck(HDAppsSupportJournalAllowsNewRestore(HDAppsSupportJournalMissing, NULL));
    HDCheck(HDAppsSupportJournalAllowsNewRestore(HDAppsSupportJournalCommitted, NULL));
    // A journal that can never be recovered is not kept: it would refuse every restore.
    HDCheck(HDAppsSupportJournalFateFor(YES, NO, NO) == HDAppsSupportJournalRecover);
    HDCheck(HDAppsSupportJournalFateFor(NO, NO, NO) == HDAppsSupportJournalSetAside);
    HDCheck(HDAppsSupportJournalFateFor(NO, YES, YES) == HDAppsSupportJournalSetAside);
    HDCheck(HDAppsSupportJournalFateFor(YES, YES, NO) == HDAppsSupportJournalCloseNoContainer);
    HDCheck(HDAppsSupportJournalFateFor(YES, YES, YES) == HDAppsSupportJournalCloseNoContainer);
    HDCheck(HDAppsSupportJournalFateFor(YES, NO, YES) == HDAppsSupportJournalCloseNoSafety);
    // Only HD Files' own backups empty a part they don't hold.
    HDCheck(HDAppsSupportRestorePurgesMissingPart(@"Before restore"));
    HDCheck(HDAppsSupportRestorePurgesMissingPart(@""));
    HDCheck(HDAppsSupportRestorePurgesMissingPart(nil));
    HDCheck(!HDAppsSupportRestorePurgesMissingPart(@"Imported"));
}

static void TestTreeSignatures(void)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *base = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [@"HDAppsTree-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSString *src = [base stringByAppendingPathComponent:@"src"];
    NSString *dst = [base stringByAppendingPathComponent:@"dst"];
    @try {
        HDCheck([fm createDirectoryAtPath:[src stringByAppendingPathComponent:@"nested"]
              withIntermediateDirectories:YES attributes:nil error:nil]);
        NSString *file = [src stringByAppendingPathComponent:@"file"];
        HDCheck([[@"original" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:file atomically:YES]);
        HDCheck(symlink(file.fileSystemRepresentation,
                        [src stringByAppendingPathComponent:@"link"].fileSystemRepresentation) == 0);

        NSString *error = nil;
        BOOL exists = NO;
        NSString *before = HDAppsSupportTreeSignature(src, YES, &exists, &error);
        NSString *shape = HDAppsSupportTreeSignature(src, NO, &exists, &error);
        HDCheck(before.length > 0 && shape.length > 0 && exists);

        HDCheck([fm copyItemAtPath:src toPath:dst error:nil]);
        NSString *sourceAfter = HDAppsSupportTreeSignature(src, YES, &exists, &error);
        NSString *sourceShape = HDAppsSupportTreeSignature(src, NO, &exists, &error);
        NSString *destinationShape = HDAppsSupportTreeSignature(dst, NO, &exists, &error);
        HDCheck([before isEqualToString:sourceAfter]);       // source did not change
        HDCheck([sourceShape isEqualToString:destinationShape]); // copy has the same shape
        NSString *destinationIdentity = HDAppsSupportTreeSignature(dst, YES, &exists, &error);
        HDCheck(destinationIdentity && ![before isEqualToString:destinationIdentity]);

        // CR-07: unsupported special entries are left out of both variants and counted.
        NSString *fifo = [src stringByAppendingPathComponent:@"nested/pipe"];
        HDCheck(mkfifo(fifo.fileSystemRepresentation, 0600) == 0);
        NSUInteger omitted = 0;
        HDCheck([HDAppsSupportTreeSignatureOmitting(src, NO, &exists, &omitted, &error) isEqualToString:destinationShape] && omitted == 1);
        HDCheck(HDAppsSupportTreeSignatureOmitting(src, YES, &exists, &omitted, &error).length > 0 && omitted == 1);
        HDCheck(unlink(fifo.fileSystemRepresentation) == 0);

        // A source mutation after the signature was captured must be visible.
        HDCheck([[@"original plus more" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:file atomically:YES]);
        NSString *changed = HDAppsSupportTreeSignature(src, YES, &exists, &error);
        HDCheck(![before isEqualToString:changed]);
    } @finally {
        [fm removeItemAtPath:base error:nil];
    }
}


// A copy that doesn't match names each difference, by the signature's rules.
static void TestTreeShapeDifferences(void)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *base = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [@"HDAppsDiff-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSString *src = [base stringByAppendingPathComponent:@"src"];
    NSString *dst = [base stringByAppendingPathComponent:@"dst"];
    @try {
        HDCheck([fm createDirectoryAtPath:[src stringByAppendingPathComponent:@"Caches"] withIntermediateDirectories:YES attributes:nil error:nil]);
        NSData *data = [@"abc" dataUsingEncoding:NSUTF8StringEncoding];
        HDCheck([data writeToFile:[src stringByAppendingPathComponent:@"Caches/a"] atomically:NO]);
        HDCheck([data writeToFile:[src stringByAppendingPathComponent:@"b"] atomically:NO]);
        HDCheck([fm copyItemAtPath:src toPath:dst error:nil]);
        NSUInteger total = 99;
        HDCheck(HDAppsSupportTreeShapeDifferences(src, dst, 20, &total).count == 0 && total == 0);

        HDCheck([fm removeItemAtPath:[dst stringByAppendingPathComponent:@"Caches/a"] error:nil]);
        HDCheck([[@"abcd" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:[dst stringByAppendingPathComponent:@"b"] atomically:NO]);
        HDCheck(chmod([dst stringByAppendingPathComponent:@"Caches"].fileSystemRepresentation, 0700) == 0);
        HDCheck([data writeToFile:[dst stringByAppendingPathComponent:@"extra"] atomically:NO]);
        // The container metadata file is never compared.
        HDCheck([data writeToFile:[dst stringByAppendingPathComponent:@".com.apple.mobile_container_manager.metadata.plist"] atomically:NO]);
        NSArray *lines = HDAppsSupportTreeShapeDifferences(src, dst, 20, &total);
        HDCheck(total == 4 && lines.count == 4);
        HDCheck([lines[0] hasPrefix:@"Caches: folder 0755 -> folder 0700"]);
        HDCheck([lines[1] hasPrefix:@"Caches/a: missing in the copy (file "]);
        HDCheck([lines[2] isEqualToString:@"b: file 0644 3 bytes -> file 0644 4 bytes"]);
        HDCheck([lines[3] hasPrefix:@"extra: only in the copy"]);
        HDCheck(HDAppsSupportTreeShapeDifferences(src, dst, 1, &total).count == 1 && total == 4);
        // The signature and the listing agree on what counts as a difference.
        NSString *error = nil;
        HDCheck(![HDAppsSupportTreeSignature(src, NO, NULL, &error) isEqualToString:HDAppsSupportTreeSignature(dst, NO, NULL, &error)]);
    } @finally {
        [fm removeItemAtPath:base error:nil];
    }
}

// Two identity maps of one tree show what was written in between.
static void TestTreeIdentityChanges(void)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *base = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [@"HDAppsIdentity-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    @try {
        HDCheck([fm createDirectoryAtPath:[base stringByAppendingPathComponent:@"Caches"] withIntermediateDirectories:YES attributes:nil error:nil]);
        NSData *data = [@"abc" dataUsingEncoding:NSUTF8StringEncoding];
        HDCheck([data writeToFile:[base stringByAppendingPathComponent:@"keep"] atomically:NO]);
        HDCheck([data writeToFile:[base stringByAppendingPathComponent:@"Caches/old"] atomically:NO]);
        NSDictionary *before = HDAppsSupportTreeIdentityItems(base);
        NSUInteger total = 99;
        HDCheck(HDAppsSupportItemDifferences(before, HDAppsSupportTreeIdentityItems(base), @"removed", @"added", 10, &total).count == 0 && total == 0);
        HDCheck([fm removeItemAtPath:[base stringByAppendingPathComponent:@"Caches/old"] error:nil]);
        HDCheck([data writeToFile:[base stringByAppendingPathComponent:@"Caches/new"] atomically:NO]);
        NSArray *lines = HDAppsSupportItemDifferences(before, HDAppsSupportTreeIdentityItems(base), @"removed", @"added", 10, &total);
        // Caches itself changed (its entries), one file went, one came; "keep" didn't.
        HDCheck(total == 3 && lines.count == 3);
        HDCheck([lines[0] hasPrefix:@"Caches: folder "]);
        HDCheck([lines[1] hasPrefix:@"Caches/new: added (file 3 bytes"]);
        HDCheck([lines[2] hasPrefix:@"Caches/old: removed (file 3 bytes"]);
    } @finally {
        [fm removeItemAtPath:base error:nil];
    }
}

// Comparing a backup's recorded listing with the live data.
static void TestCompareListingWithTree(void)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *base = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [@"HDCompare-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSString *root = [base stringByAppendingPathComponent:@"Library"];
    void (^write)(NSString *, NSString *) = ^(NSString *relative, NSString *text) {
        NSString *path = [root stringByAppendingPathComponent:relative];
        [fm createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        [[text dataUsingEncoding:NSUTF8StringEncoding] writeToFile:path atomically:NO];
    };
    write(@"Preferences/app.plist", @"one");
    write(@"Preferences/same-size.plist", @"aaaa");
    write(@"Caches/gone.db", @"database");
    write(@"keep.txt", @"keep");
    [fm createDirectoryAtPath:[root stringByAppendingPathComponent:@"Empty"] withIntermediateDirectories:YES attributes:nil error:nil];
    symlink("keep.txt", [root stringByAppendingPathComponent:@"link"].fileSystemRepresentation);
    symlink("keep.txt", [root stringByAppendingPathComponent:@"relink"].fileSystemRepresentation);

    // The listing as a backup records it.
    NSMutableDictionary<NSString *, NSString *> *recorded = [NSMutableDictionary new];
    BOOL exists = NO;
    NSString *error = nil;
    HDCheck(HDAppsSupportTreeContentSignatureListing(root, &exists, recorded, &error) != nil && exists);
    // The per-item entry is the same one, item for item: the comparison
    // depends on the two never drifting apart.
    for (NSString *relative in recorded) {
        struct stat st;
        HDCheck(lstat([root stringByAppendingPathComponent:relative].fileSystemRepresentation, &st) == 0);
        HDCheck([HDAppsSupportItemListingEntry(root, relative, &st) isEqualToString:recorded[relative]]);
    }
    NSDictionary *same = HDAppsSupportCompareListingWithTree(recorded, root, nil, nil);
    HDCheck(same && [same[@"changed"] count] == 0 && [same[@"new"] count] == 0 &&
            [same[@"deleted"] count] == 0 && [same[@"unreadable"] count] == 0);

    // The app goes on living.
    write(@"Preferences/app.plist", @"one and more");               // other size
    write(@"Preferences/same-size.plist", @"bbbb");                 // same size, other bytes
    [fm removeItemAtPath:[root stringByAppendingPathComponent:@"Caches"] error:nil];   // a folder and its file
    write(@"Documents/new.txt", @"new");                            // a new folder and file
    unlink([root stringByAppendingPathComponent:@"relink"].fileSystemRepresentation);
    symlink("Empty", [root stringByAppendingPathComponent:@"relink"].fileSystemRepresentation);   // same length, other target
    [fm removeItemAtPath:[root stringByAppendingPathComponent:@"Empty"] error:nil];
    write(@"Empty", @"now a file");                                 // a folder became a file
    mkfifo([root stringByAppendingPathComponent:@"pipe"].fileSystemRepresentation, 0600);         // never in a backup
    write(@"secret.bin", @"keep");
    NSMutableDictionary *withSecret = [recorded mutableCopy];
    struct stat secret;
    lstat([root stringByAppendingPathComponent:@"secret.bin"].fileSystemRepresentation, &secret);
    withSecret[@"secret.bin"] = HDAppsSupportItemListingEntry(root, @"secret.bin", &secret);
    chmod([root stringByAppendingPathComponent:@"secret.bin"].fileSystemRepresentation, 0000);

    __block NSUInteger lastDone = 0, lastTotal = 0;
    NSDictionary *diff = HDAppsSupportCompareListingWithTree(withSecret, root, nil, ^(NSUInteger done, NSUInteger total) {
        lastDone = done; lastTotal = total;
    });
    HDCheck([diff[@"changed"] isEqualToArray:(@[@"Empty", @"Preferences/app.plist", @"Preferences/same-size.plist", @"relink"])]);
    HDCheck([diff[@"new"] isEqualToArray:(@[@"Documents", @"Documents/new.txt"])]);
    HDCheck([diff[@"deleted"] isEqualToArray:(@[@"Caches", @"Caches/gone.db"])]);
    // An unreadable file of the same size is unknown, not "changed" (root reads it anyway).
    if (geteuid() != 0) HDCheck([diff[@"unreadable"] isEqualToArray:(@[@"secret.bin"])]);
    HDCheck(lastTotal > 0 && lastDone == lastTotal);

    HDCheck(HDAppsSupportCompareListingWithTree(recorded, root, ^BOOL { return YES; }, nil) == nil);            // cancelled
    HDCheck(HDAppsSupportCompareListingWithTree(recorded, [base stringByAppendingPathComponent:@"none"], nil, nil) == nil);
    chmod([root stringByAppendingPathComponent:@"secret.bin"].fileSystemRepresentation, 0600);
    [fm removeItemAtPath:base error:nil];
}

// An App Group backup shared from HD Files, as Import as Backup finds it.
static void TestGroupImportRoot(void)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *base = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [@"HDGroupImportRoot-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    void (^mk)(NSString *) = ^(NSString *rel) {
        [fm createDirectoryAtPath:[base stringByAppendingPathComponent:rel] withIntermediateDirectories:YES attributes:nil error:nil];
    };
    void (^checklist)(NSString *, NSString *) = ^(NSString *rel, NSString *groupID) {
        [@{@"BundleID": groupID, @"Kind": @"AppGroup"} writeToFile:[[base stringByAppendingPathComponent:rel]
                                                                   stringByAppendingPathComponent:@".wqbackup.plist"] atomically:YES];
    };
    NSString *error = nil;
    // The backup folder itself.
    mk(@"direct/Group/Library");
    checklist(@"direct", @"group.com.example.app");
    NSString *direct = [base stringByAppendingPathComponent:@"direct"];
    HDCheck([HDAppsSupportGroupImportRoot(direct, &error) isEqualToString:direct]);
    HDCheck([HDAppsSupportImportDeclaredBundle(direct) isEqualToString:@"group.com.example.app"]);
    // Wrapped in the folder a shared ZIP unpacks to.
    mk(@"zip/group.com.example.app 2026-12-04/Group");
    mk(@"zip/__MACOSX/x/Group");
    checklist(@"zip/group.com.example.app 2026-12-04", @"group.com.example.app");
    HDCheck([HDAppsSupportGroupImportRoot([base stringByAppendingPathComponent:@"zip"], &error)
             isEqualToString:[base stringByAppendingPathComponent:@"zip/group.com.example.app 2026-12-04"]]);
    // A folder named Group without a checklist is someone's own folder; an
    // app backup is not a group backup.
    mk(@"plain/Group/files");
    error = nil;
    HDCheck(HDAppsSupportGroupImportRoot([base stringByAppendingPathComponent:@"plain"], &error) == nil && error.length);
    mk(@"app/Documents"); mk(@"app/Library");
    checklist(@"app", @"com.example.app");
    error = nil;
    HDCheck(HDAppsSupportGroupImportRoot([base stringByAppendingPathComponent:@"app"], &error) == nil && error.length);
    // And the other way round: the group's own Library is not an app's.
    error = nil;
    HDCheck(HDAppsSupportImportRoot(direct, &error) == nil && [error containsString:@"App Group"]);
    error = nil;
    HDCheck(HDAppsSupportImportRoot([base stringByAppendingPathComponent:@"zip"], &error) == nil && [error containsString:@"App Group"]);
    // Two backups side by side: the caller has to pick one.
    mk(@"two/a/Group"); mk(@"two/b/Group");
    checklist(@"two/a", @"group.com.example.app"); checklist(@"two/b", @"group.com.example.other");
    error = nil;
    HDCheck(HDAppsSupportGroupImportRoot([base stringByAppendingPathComponent:@"two"], &error) == nil);
    HDCheck([error containsString:@"a, b"]);
    // A checklist that is a folder, or a Group that is a file, is not a backup.
    mk(@"odd/.wqbackup.plist"); mk(@"odd/Group");
    HDCheck(HDAppsSupportGroupImportRoot([base stringByAppendingPathComponent:@"odd"], NULL) == nil);
    [fm removeItemAtPath:base error:nil];
}

static void TestImportRoot(void)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *base = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [@"HDImportRoot-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    void (^mk)(NSString *) = ^(NSString *rel) {
        [fm createDirectoryAtPath:[base stringByAppendingPathComponent:rel] withIntermediateDirectories:YES attributes:nil error:nil];
    };
    void (^file)(NSString *, id) = ^(NSString *rel, id plist) {
        NSString *path = [base stringByAppendingPathComponent:rel];
        [fm createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        if ([plist isKindOfClass:NSDictionary.class]) [plist writeToFile:path atomically:YES];
        else [[@"x" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:path atomically:YES];
    };
    NSString *error = nil;
    // Documents/Library directly in the picked folder.
    mk(@"direct/Documents"); mk(@"direct/tmp"); file(@"direct/.DS_Store", nil); file(@"direct/notes.txt", nil);
    NSString *direct = [base stringByAppendingPathComponent:@"direct"];
    HDCheck([HDAppsSupportImportRoot(direct, &error) isEqualToString:direct]);
    HDCheck([HDAppsSupportImportIgnored(direct) isEqualToArray:(@[@"notes.txt", @"tmp"])]);
    // Wrapped (a shared backup ZIP) with a HD Files checklist.
    mk(@"wrapped/Telegram 2026-11-11/Library");
    file(@"wrapped/Telegram 2026-11-11/.wqbackup.plist", @{@"BundleID": @"ph.telegra.Telegraph"});
    mk(@"wrapped/__MACOSX/x/Documents");
    NSString *wrapped = [base stringByAppendingPathComponent:@"wrapped/Telegram 2026-11-11"];
    HDCheck([HDAppsSupportImportRoot([base stringByAppendingPathComponent:@"wrapped"], &error) isEqualToString:wrapped]);
    HDCheck([HDAppsSupportImportDeclaredBundle(wrapped) isEqualToString:@"ph.telegra.Telegraph"]);
    HDCheck(HDAppsSupportImportIgnored(wrapped).count == 0);
    // A container copy, two levels down, identified by its metadata file.
    mk(@"deep/export/Container/Documents");
    file(@"deep/export/Container/.com.apple.mobile_container_manager.metadata.plist", @{@"MCMMetadataIdentifier": @"com.example.app"});
    NSString *deep = [base stringByAppendingPathComponent:@"deep/export/Container"];
    HDCheck([HDAppsSupportImportRoot([base stringByAppendingPathComponent:@"deep"], &error) isEqualToString:deep]);
    HDCheck([HDAppsSupportImportDeclaredBundle(deep) isEqualToString:@"com.example.app"]);
    HDCheck(HDAppsSupportImportDeclaredBundle(direct) == nil);
    // Issue #72: metadata unpacked from a ZIP carries the stand-in name and
    // still declares the app; it isn't listed as left out.
    mk(@"standin/Documents");
    file([@"standin" stringByAppendingPathComponent:kHDContainerMetadataStandIn], @{@"MCMMetadataIdentifier": @"com.example.other"});
    NSString *standin = [base stringByAppendingPathComponent:@"standin"];
    HDCheck([HDAppsSupportImportDeclaredBundle(standin) isEqualToString:@"com.example.other"]);
    HDCheck(HDAppsSupportImportIgnored(standin).count == 0);
    // CR-06: every declaration counts; conflicts and invalid IDs are visible.
    mk(@"both/Documents");
    file(@"both/.wqbackup.plist", @{@"BundleID": @"com.example.a"});
    file(@"both/.com.apple.mobile_container_manager.metadata.plist", @{@"MCMMetadataIdentifier": @"com.example.b"});
    NSString *both = [base stringByAppendingPathComponent:@"both"];
    NSString *invalid = nil;
    HDCheck([HDAppsSupportImportDeclaredBundles(both, &invalid) isEqualToArray:(@[@"com.example.a", @"com.example.b"])] && !invalid);
    mk(@"same/Documents");
    file(@"same/.wqbackup.plist", @{@"BundleID": @"com.example.a"});
    file(@"same/.com.apple.mobile_container_manager.metadata.plist", @{@"MCMMetadataIdentifier": @"com.example.a"});
    HDCheck([HDAppsSupportImportDeclaredBundles([base stringByAppendingPathComponent:@"same"], &invalid) isEqualToArray:(@[@"com.example.a"])] && !invalid);
    mk(@"bad/Documents");
    file(@"bad/.wqbackup.plist", @{@"BundleID": @"../evil"});
    file(@"bad/.com.apple.mobile_container_manager.metadata.plist", @{@"MCMMetadataIdentifier": @"com.example.b"});
    NSArray *badIDs = HDAppsSupportImportDeclaredBundles([base stringByAppendingPathComponent:@"bad"], &invalid);
    HDCheck([badIDs isEqualToArray:(@[@"com.example.b"])] && [invalid isEqualToString:@"../evil"]);
    mk(@"nonstring/Documents");
    file(@"nonstring/.wqbackup.plist", @{@"BundleID": @42});
    HDCheck(HDAppsSupportImportDeclaredBundles([base stringByAppendingPathComponent:@"nonstring"], &invalid).count == 0 && [invalid isEqualToString:@"42"]);
    HDCheck(HDAppsSupportImportDeclaredBundles(direct, &invalid).count == 0 && !invalid);
    // Two apps side by side: ambiguous.
    mk(@"two/A/Documents"); mk(@"two/B/Library");
    error = nil;
    HDCheck(HDAppsSupportImportRoot([base stringByAppendingPathComponent:@"two"], &error) == nil && [error containsString:@"A, B"]);
    // Nothing usable; a symlinked Documents doesn't count.
    mk(@"none/Pictures");
    [fm createSymbolicLinkAtPath:[base stringByAppendingPathComponent:@"none/Documents"] withDestinationPath:@"/tmp" error:nil];
    error = nil;
    HDCheck(HDAppsSupportImportRoot([base stringByAppendingPathComponent:@"none"], &error) == nil && error.length > 0);

    // An Apps Manager backup (.adbk, unpacked; issue #19). Its App Group
    // folder has a Library too and sits deeper, so it must never be chosen.
    mk(@"adbk/com.example.app/Documents"); mk(@"adbk/com.example.app/Library/Preferences");
    mk(@"adbk/com.example.app/tmp"); mk(@"adbk/com.example.app/StoreKit");
    file(@"adbk/com.example.app/.com.apple.mobile_container_manager.metadata.plist", @{@"MCMMetadataIdentifier": @"com.example.app"});
    mk(@"adbk/___groups___/group.com.example.app/Library");
    mk(@"adbk/__pasteboards__");
    file(@"adbk/Binfo.plist", (@{@"id": @"com.example.app", @"displayName": @"Example", @"date": NSDate.date}));
    file(@"adbk/__private_info", nil);
    file(@"adbk/com.example.app.plist", @{});
    NSString *adbkTop = [base stringByAppendingPathComponent:@"adbk"];
    NSString *adbkRoot = [adbkTop stringByAppendingPathComponent:@"com.example.app"];
    error = nil;
    HDCheck([HDAppsSupportImportRoot(adbkTop, &error) isEqualToString:adbkRoot]);
    HDCheck([HDAppsSupportADBKBundle(adbkTop, &invalid) isEqualToString:@"com.example.app"] && !invalid);
    HDCheck([HDAppsSupportImportDeclaredBundlesIn(adbkTop, adbkRoot, &invalid) isEqualToArray:(@[@"com.example.app"])] && !invalid);
    HDCheck([HDAppsSupportADBKDir(adbkTop, adbkRoot) isEqualToString:adbkTop]);
    HDCheck([HDAppsSupportADBKGroups(adbkTop) isEqualToArray:(@[@"group.com.example.app"])]);
    HDCheck(HDAppsSupportADBKHasKeychain(adbkTop));
    HDCheck([HDAppsSupportImportIgnored(adbkRoot) isEqualToArray:(@[@"StoreKit", @"tmp"])]);
    // Binfo.plist naming another app than the container metadata: both count.
    mk(@"adbk-other/com.example.app/Documents");
    file(@"adbk-other/com.example.app/.com.apple.mobile_container_manager.metadata.plist", @{@"MCMMetadataIdentifier": @"com.example.app"});
    file(@"adbk-other/Binfo.plist", @{@"id": @"com.example.other"});
    mk(@"adbk-other/com.example.other/Library");
    NSString *otherTop = [base stringByAppendingPathComponent:@"adbk-other"];
    NSString *otherRoot = HDAppsSupportImportRoot(otherTop, &error);
    HDCheck([otherRoot isEqualToString:[otherTop stringByAppendingPathComponent:@"com.example.other"]]);
    HDCheck([HDAppsSupportImportDeclaredBundlesIn(otherTop, [otherTop stringByAppendingPathComponent:@"com.example.app"], &invalid)
             isEqualToArray:(@[@"com.example.app", @"com.example.other"])] && !invalid);
    // The named folder has no Documents/Library: refused, not the App Group's Library.
    mk(@"adbk-empty/com.example.app/tmp");
    mk(@"adbk-empty/___groups___/group.com.example.app/Library");
    file(@"adbk-empty/Binfo.plist", @{@"id": @"com.example.app"});
    error = nil;
    HDCheck(HDAppsSupportImportRoot([base stringByAppendingPathComponent:@"adbk-empty"], &error) == nil &&
            [error containsString:@"com.example.app"]);
    // An invalid id is never used as a folder name and is reported.
    mk(@"adbk-bad/data/Documents");
    file(@"adbk-bad/Binfo.plist", @{@"id": @"../evil"});
    NSString *badTop = [base stringByAppendingPathComponent:@"adbk-bad"];
    NSString *badRoot = HDAppsSupportImportRoot(badTop, &error);
    HDCheck([badRoot isEqualToString:[badTop stringByAppendingPathComponent:@"data"]]);
    HDCheck(HDAppsSupportImportDeclaredBundlesIn(badTop, badRoot, &invalid).count == 0 && [invalid isEqualToString:@"../evil"]);
    // Other imports: no Apps Manager data, same declarations as before.
    HDCheck(HDAppsSupportADBKDir([base stringByAppendingPathComponent:@"deep"], deep) == nil);
    HDCheck(HDAppsSupportADBKDir(direct, direct) == nil);
    HDCheck([HDAppsSupportImportDeclaredBundlesIn([base stringByAppendingPathComponent:@"deep"], deep, &invalid)
             isEqualToArray:(@[@"com.example.app"])] && !invalid);
    [fm removeItemAtPath:base error:nil];
}

static void TestContentListing(void)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *base = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"HDAppsListing-%@", NSUUID.UUID.UUIDString]];
    NSString *part = [base stringByAppendingPathComponent:@"Library"];
    void (^write)(NSString *, NSString *) = ^(NSString *relative, NSString *text) {
        NSString *path = [part stringByAppendingPathComponent:relative];
        [fm createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        [[text dataUsingEncoding:NSUTF8StringEncoding] writeToFile:path atomically:NO];
    };
    write(@"Preferences/app.plist", @"prefs");
    write(@"Caches/a.db", @"aaaa");
    write(@"Caches/b.db", @"bbbb");
    write(@"Caches/c.db", @"cccc");

    BOOL exists = NO;
    NSString *error = nil;
    NSMutableDictionary *before = [NSMutableDictionary new];
    NSString *plain = HDAppsSupportTreeContentSignature(part, &exists, &error);
    NSString *listed = HDAppsSupportTreeContentSignatureListing(part, &exists, before, &error);
    // Recording a listing never changes the part digest stored in manifests.
    HDCheck(plain && [plain isEqualToString:listed]);
    HDCheck(before.count == 6);
    HDCheck([before[@"Caches/a.db"] hasPrefix:@"f 4 "]);
    HDCheck([before[@"Caches"] hasPrefix:@"d "]);
    NSDictionary *same = HDAppsSupportListingDiff(before, before);
    HDCheck([same[@"added"] count] == 0 && [same[@"removed"] count] == 0 && [same[@"changed"] count] == 0);

    write(@"Caches/a.db", @"aaab");                 // same size, other bytes
    [fm removeItemAtPath:[part stringByAppendingPathComponent:@"Caches/b.db"] error:nil];
    write(@"Caches/new/d.db", @"d");
    NSMutableDictionary *after = [NSMutableDictionary new];
    NSString *edited = HDAppsSupportTreeContentSignatureListing(part, &exists, after, &error);
    HDCheck(edited && ![edited isEqualToString:plain]);
    NSDictionary *diff = HDAppsSupportListingDiff(before, after);
    HDCheck([diff[@"changed"] isEqualToArray:@[@"Caches/a.db"]]);   // Caches itself is left out
    HDCheck([diff[@"removed"] isEqualToArray:@[@"Caches/b.db"]]);
    BOOL addedBoth = [diff[@"added"] isEqualToArray:(@[@"Caches/new", @"Caches/new/d.db"])];
    HDCheck(addedBoth);

    NSString *summary = HDAppsSupportListingDiffSummary(diff, @"Library", 2);
    HDCheck([summary isEqualToString:@"Library: 1 changed, 1 removed, 2 added "
                                     @"(Library/Caches/a.db changed, Library/Caches/b.db removed, and 2 more)"]);
    // A directory that changed on its own (here: its mode) is still named.
    NSDictionary *modeOnly = HDAppsSupportListingDiff(@{ @"Caches": @"d 96 00" }, @{ @"Caches": @"d 96 11" });
    HDCheck([modeOnly[@"changed"] isEqualToArray:@[@"Caches"]]);
    HDCheck([HDAppsSupportListingDiffSummary(@{}, @"Library", 3) hasPrefix:@"Library: no file differs"]);
    [fm removeItemAtPath:base error:nil];
}

static void TestAppGroups(void)
{
    HDCheck(HDAppsSupportIsGroupID(@"group.net.whatsapp.WhatsApp.shared"));
    HDCheck(!HDAppsSupportIsGroupID(@"net.whatsapp.WhatsApp"));
    HDCheck(!HDAppsSupportIsGroupID(@"group."));
    HDCheck(!HDAppsSupportIsGroupID(@"group.../x"));
    HDCheck([HDAppsSupportBackupParts(@"group.com.example") isEqualToArray:@[@"Group"]]);
    HDCheck([HDAppsSupportBackupParts(@"com.example.app") isEqualToArray:(@[@"Documents", @"Library"])]);

    // The name ties a group to its app; a shared developer prefix is weaker,
    // and Apple's own prefix ties nothing together.
    HDCheck(HDAppsSupportGroupRelation(@"group.net.whatsapp.WhatsApp.shared", @"net.whatsapp.WhatsApp") == 2);
    HDCheck(HDAppsSupportGroupRelation(@"group.ph.telegra.Telegraph", @"ph.telegra.Telegraph") == 2);
    HDCheck(HDAppsSupportGroupRelation(@"group.com.Example", @"com.example.app") == 2);
    HDCheck(HDAppsSupportGroupRelation(@"group.com.google.common", @"com.google.Translate") == 1);
    HDCheck(HDAppsSupportGroupRelation(@"group.com.apple.notes", @"com.apple.mobilesafari") == 0);
    HDCheck(HDAppsSupportGroupRelation(@"group.org.other.app", @"com.example.app") == 0);
    HDCheck(HDAppsSupportGroupRelation(@"com.example.app", @"com.example.app") == 0);

    // A group backup has exactly the Group part and says it is one; an app
    // backup can't claim to be a group's, and the reverse.
    NSString *error = nil;
    NSArray *parts = nil;
    NSDictionary *group = @{ @"Complete": @YES, @"Format": @1, @"BundleID": @"group.com.example",
                             @"Created": [NSDate dateWithTimeIntervalSinceReferenceDate:100],
                             @"Parts": @[@"Group"], @"PartHashes": @{ @"Group": @"aa" }, @"Kind": @"AppGroup" };
    HDCheck(HDAppsSupportManifestFields(group, @"group.com.example", &parts, &error));
    HDCheck([parts isEqualToArray:@[@"Group"]]);
    NSMutableDictionary *noKind = [group mutableCopy];
    [noKind removeObjectForKey:@"Kind"];
    HDCheck(!HDAppsSupportManifestFields(noKind, @"group.com.example", NULL, &error));
    NSMutableDictionary *appParts = [group mutableCopy];
    appParts[@"Parts"] = @[@"Documents"];
    appParts[@"PartHashes"] = @{ @"Documents": @"aa" };
    HDCheck(!HDAppsSupportManifestFields(appParts, @"group.com.example", NULL, &error));
    NSMutableDictionary *appClaimsGroup = [HDBaseManifest() mutableCopy];
    appClaimsGroup[@"Kind"] = @"AppGroup";
    HDCheck(!HDAppsSupportManifestFields(appClaimsGroup, @"com.example.app", NULL, &error));
    NSMutableDictionary *appWithGroupPart = [HDBaseManifest() mutableCopy];
    appWithGroupPart[@"Parts"] = @[@"Group"];
    HDCheck(!HDAppsSupportManifestFields(appWithGroupPart, @"com.example.app", NULL, &error));

    // A container's metadata file at the top of a tree is iOS's: it is not
    // part of the hashes, so a group folder and its backup compare equal.
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *base = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [@"HDAppGroupTests-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSString *live = [base stringByAppendingPathComponent:@"live"], *copy = [base stringByAppendingPathComponent:@"copy"];
    for (NSString *dir in @[live, copy]) {
        HDCheck([fm createDirectoryAtPath:[dir stringByAppendingPathComponent:@"Library"] withIntermediateDirectories:YES attributes:nil error:nil]);
        HDCheck([[@"chat" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:[dir stringByAppendingPathComponent:@"ChatStorage.sqlite"] atomically:YES]);
    }
    HDCheck([[@"meta" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:[live stringByAppendingPathComponent:kHDContainerMetadataName] atomically:YES]);
    BOOL exists = NO;
    NSString *liveContent = HDAppsSupportTreeContentSignature(live, &exists, &error);
    NSString *copyContent = HDAppsSupportTreeContentSignature(copy, &exists, &error);
    HDCheck(liveContent && [liveContent isEqualToString:copyContent]);
    HDCheck([HDAppsSupportTreeSignature(live, NO, &exists, &error) isEqualToString:HDAppsSupportTreeSignature(copy, NO, &exists, &error)]);
    // Deeper down, a file with that name is ordinary content.
    HDCheck([[@"meta" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:[[live stringByAppendingPathComponent:@"Library"] stringByAppendingPathComponent:kHDContainerMetadataName] atomically:YES]);
    HDCheck(![HDAppsSupportTreeContentSignature(live, &exists, &error) isEqualToString:copyContent]);
    [fm removeItemAtPath:base error:nil];
}

int main(void)
{
    @autoreleasepool {
        TestManifestTypes();
        TestNumericOrdering();
        TestBundleIdentifiers();
        TestJournalStates();
        TestTreeSignatures();
        TestTreeShapeDifferences();
        TestTreeIdentityChanges();
        TestContentListing();
        TestImportRoot();
        TestGroupImportRoot();
        TestCompareListingWithTree();
        TestAppGroups();
        if (failures) {
            fprintf(stderr, "%d Apps regression check(s) failed\n", failures);
            return 1;
        }
        puts("All Apps manifest/order/tree regression tests passed.");
    }
    return 0;
}
