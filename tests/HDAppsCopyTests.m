#include <sys/stat.h>
// Compile the real copy implementation against a temporary tree and verify the
// same source-stability plus destination-shape checks used by app backups.
#define HD_ACCESS_TESTING 1
#import "../HDAccess.m"
#import "HDAppsSupport.h"
#include <stdlib.h>

SecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator) { (void)allocator; return NULL; }
CFTypeRef SecTaskCopyValueForEntitlement(SecTaskRef task, CFStringRef entitlement, CFErrorRef *error)
{ (void)task; (void)entitlement; (void)error; return NULL; }

static int failures;

#define HDCheck(condition) do { \
    if (!(condition)) { \
        fprintf(stderr, "FAIL %s:%d: %s\n", __func__, __LINE__, #condition); \
        failures++; \
    } \
} while (0)

static void Put(NSString *path, NSString *text)
{
    HDCheck([[text dataUsingEncoding:NSUTF8StringEncoding] writeToFile:path atomically:YES]);
}

int main(void)
{
    @autoreleasepool {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *base = [HDCanonicalVarPath(NSTemporaryDirectory().stringByResolvingSymlinksInPath)
                          stringByAppendingPathComponent:
                          [@"HDAppsCopyTests-" stringByAppendingString:NSUUID.UUID.UUIDString]];
        NSString *src = [base stringByAppendingPathComponent:@"src"];
        NSString *dst = [base stringByAppendingPathComponent:@"dst"];
        @try {
            HDCheck([fm createDirectoryAtPath:[src stringByAppendingPathComponent:@"nested"]
                  withIntermediateDirectories:YES attributes:nil error:nil]);
            Put([src stringByAppendingPathComponent:@"file"], @"original bytes");
            Put([src stringByAppendingPathComponent:@"nested/child"], @"nested bytes");
            HDCheck(symlink([src stringByAppendingPathComponent:@"file"].fileSystemRepresentation,
                            [src stringByAppendingPathComponent:@"link"].fileSystemRepresentation) == 0);

            NSString *error = nil;
            BOOL exists = NO;
            NSString *sourceBefore = HDAppsSupportTreeSignature(src, YES, &exists, &error);
            HDCheck(sourceBefore.length > 0 && exists);
            HDCheck(hd_copy_contents(src, dst, &error));
            NSString *sourceAfter = HDAppsSupportTreeSignature(src, YES, &exists, &error);
            NSString *sourceShape = HDAppsSupportTreeSignature(src, NO, &exists, &error);
            NSString *destinationShape = HDAppsSupportTreeSignature(dst, NO, &exists, &error);
            HDCheck(sourceAfter && sourceShape && destinationShape);
            HDCheck([sourceBefore isEqualToString:sourceAfter]);
            HDCheck([sourceShape isEqualToString:destinationShape]);

            // The empty-tree case is also a valid copy.
            NSString *emptySrc = [base stringByAppendingPathComponent:@"empty-src"];
            NSString *emptyDst = [base stringByAppendingPathComponent:@"empty-dst"];
            HDCheck([fm createDirectoryAtPath:emptySrc withIntermediateDirectories:YES attributes:nil error:nil]);
            HDCheck(hd_copy_contents(emptySrc, emptyDst, &error));
            NSString *emptyShape = HDAppsSupportTreeSignature(emptyDst, NO, &exists, &error);
            HDCheck(emptyShape && ![emptyShape isEqualToString:@"<missing>"] && exists);

            // Mutating the source after the copy changes the source shape.
            Put([src stringByAppendingPathComponent:@"file"], @"different bytes!");
            NSString *changedShape = HDAppsSupportTreeSignature(src, NO, &exists, &error);
            HDCheck(![changedShape isEqualToString:destinationShape]);

            // Content hashing detects a same-size byte change that the shape hash cannot.
            NSString *contentBefore = HDAppsSupportTreeContentSignature(dst, &exists, &error);
            HDCheck(contentBefore && exists);
            Put([dst stringByAppendingPathComponent:@"file"], @"ORIGINAL BYTES");
            NSString *contentAfter = HDAppsSupportTreeContentSignature(dst, &exists, &error);
            HDCheck(contentAfter && ![contentAfter isEqualToString:contentBefore]);

            // Sockets and FIFOs (shown as 0 KB files, issue #48) are left
            // out instead of failing the whole backup.
            NSString *specialSrc = [base stringByAppendingPathComponent:@"special-src"];
            NSString *specialDst = [base stringByAppendingPathComponent:@"special-dst"];
            HDCheck([fm createDirectoryAtPath:[specialSrc stringByAppendingPathComponent:@"tmp"]
                  withIntermediateDirectories:YES attributes:nil error:nil]);
            Put([specialSrc stringByAppendingPathComponent:@"tmp/empty.dat"], @"");
            Put([specialSrc stringByAppendingPathComponent:@"data.txt"], @"keep me");
            HDCheck(mkfifo([specialSrc stringByAppendingPathComponent:@"tmp/pipe"].fileSystemRepresentation, 0600) == 0);
            HDCheck(mkfifo([specialSrc stringByAppendingPathComponent:@"toplevel-pipe"].fileSystemRepresentation, 0600) == 0);
            HDCheck(hd_copy_contents(specialSrc, specialDst, &error));
            HDCheck([[NSString stringWithContentsOfFile:[specialDst stringByAppendingPathComponent:@"data.txt"]
                                               encoding:NSUTF8StringEncoding error:nil] isEqualToString:@"keep me"]);
            HDCheck([fm fileExistsAtPath:[specialDst stringByAppendingPathComponent:@"tmp/empty.dat"]]);
            HDCheck(![fm fileExistsAtPath:[specialDst stringByAppendingPathComponent:@"tmp/pipe"]]);
            HDCheck(![fm fileExistsAtPath:[specialDst stringByAppendingPathComponent:@"toplevel-pipe"]]);
            // CR-07: the app-backup verification sees the same supported tree on both sides.
            NSUInteger omitted = 0;
            NSString *specialShape = HDAppsSupportTreeSignatureOmitting(specialSrc, NO, &exists, &omitted, &error);
            NSString *copiedShape = HDAppsSupportTreeSignature(specialDst, NO, &exists, &error);
            HDCheck(specialShape && [specialShape isEqualToString:copiedShape] && omitted == 2);

            // An App Group folder: its metadata file (iOS's own, which iOS
            // won't let anyone create) is never copied, and emptying the
            // folder for a restore leaves it in place.
            NSString *groupSrc = [base stringByAppendingPathComponent:@"group-src"];
            NSString *groupDst = [base stringByAppendingPathComponent:@"group-dst"];
            NSString *metadata = @".com.apple.mobile_container_manager.metadata.plist";
            HDCheck([fm createDirectoryAtPath:[groupSrc stringByAppendingPathComponent:@"Library"]
                  withIntermediateDirectories:YES attributes:nil error:nil]);
            Put([groupSrc stringByAppendingPathComponent:metadata], @"identity");
            Put([groupSrc stringByAppendingPathComponent:@"ChatStorage.sqlite"], @"chats");
            Put([groupSrc stringByAppendingPathComponent:@"Library/prefs"], @"prefs");
            HDCheck(hd_copy_contents(groupSrc, groupDst, &error));
            HDCheck(![fm fileExistsAtPath:[groupDst stringByAppendingPathComponent:metadata]]);
            HDCheck([fm fileExistsAtPath:[groupDst stringByAppendingPathComponent:@"ChatStorage.sqlite"]]);
            HDCheck([HDAppsSupportTreeSignature(groupSrc, NO, &exists, &error)
                     isEqualToString:HDAppsSupportTreeSignature(groupDst, NO, &exists, &error)]);
            unsigned long long freed = 0;
            HDCheck(hd_purge_contents_keeping_metadata(groupSrc, &freed));
            NSArray *left = [fm contentsOfDirectoryAtPath:groupSrc error:nil];
            HDCheck([left isEqualToArray:@[metadata]]);
            // Restoring into it: the backup's files go back next to it.
            HDCheck(hd_copy_contents(groupDst, groupSrc, &error));
            HDCheck([[NSString stringWithContentsOfFile:[groupSrc stringByAppendingPathComponent:metadata]
                                               encoding:NSUTF8StringEncoding error:nil] isEqualToString:@"identity"]);
            HDCheck([fm fileExistsAtPath:[groupSrc stringByAppendingPathComponent:@"Library/prefs"]]);
            // The ordinary purge still empties everything.
            HDCheck(hd_purge_contents(groupSrc, &freed));
            HDCheck([fm contentsOfDirectoryAtPath:groupSrc error:nil].count == 0);

            // A copy failure must not leave a published destination.
            NSString *missing = [base stringByAppendingPathComponent:@"missing"];
            HDCheck(!hd_copy_contents(missing, [base stringByAppendingPathComponent:@"never"], &error));
        } @finally {
            [fm removeItemAtPath:base error:nil];
        }
        if (failures) {
            fprintf(stderr, "%d app copy regression check(s) failed\n", failures);
            return 1;
        }
        puts("All Apps copy regression tests passed.");
    }
    return 0;
}
