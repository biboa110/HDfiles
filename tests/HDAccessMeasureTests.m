// Measures a temp tree through the real implementation, including unreadable
// subtrees and cancellation. Fixtures are disposable and under $TMPDIR.
#define HD_ACCESS_TESTING 1
#import "../HDAccess.m"
#include <stdlib.h>
#include <sys/stat.h>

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
static void mkdirs(NSString *path) { check([NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil], @"create temp tree"); }

int main(void)
{
    @autoreleasepool {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *base = [HDCanonicalVarPath(NSTemporaryDirectory().stringByResolvingSymlinksInPath) stringByAppendingPathComponent:
                          [@"HDAccessMeasureTests-" stringByAppendingString:NSUUID.UUID.UUIDString]];
        mkdirs(base);
        @try {
            mkdirs([base stringByAppendingPathComponent:@"nested"]);
            put([base stringByAppendingPathComponent:@"one"], @"12345");
            put([base stringByAppendingPathComponent:@"nested/two"], @"1234567");
            put([base stringByAppendingPathComponent:@"nested/empty"], @"");
            check(symlink([base stringByAppendingPathComponent:@"one"].fileSystemRepresentation,
                          [base stringByAppendingPathComponent:@"link"].fileSystemRepresentation) == 0, @"create symlink fixture");
            unsigned long long size = 0;
            check(hd_measure_tree(base, nil, &size) == HDMeasureResultKnown && size == 12,
                  @"known tree sums regular file sizes without following links");
            check(hd_measure_tree([base stringByAppendingPathComponent:@"absent"], nil, &size) == HDMeasureResultMissing,
                  @"missing tree is distinct from an empty one");
            HDScanCancellation *cancellation = [HDScanCancellation new];
            [cancellation cancel];
            check(hd_measure_tree(base, cancellation, &size) == HDMeasureResultCancelled,
                  @"cancelled measurement is explicit");

            NSString *secret = [base stringByAppendingPathComponent:@"secret"];
            mkdirs(secret);
            put([secret stringByAppendingPathComponent:@"hidden"], @"1234567890");
            check(chmod(secret.fileSystemRepresentation, 0000) == 0, @"make subtree unreadable");
            @try {
                size = 0;
                check(hd_measure_tree(base, nil, &size) == HDMeasureResultLimited,
                      @"unreadable subtree marks the whole measurement limited");
                check(size == 12, @"limited measurement still reports the readable bytes");
            } @finally {
                chmod(secret.fileSystemRepresentation, 0700);
            }
            // Both directory readers (the bulk call, and readdir for a volume
            // without it) give the same answers, also for a folder too large
            // for one bulk call and for names that need more than ASCII.
            NSString *many = [base stringByAppendingPathComponent:@"many"];
            mkdirs([many stringByAppendingPathComponent:@"sub/deeper"]);
            unsigned long long expected = 0;
            for (int i = 0; i < 4000; i++) {
                NSString *name = [NSString stringWithFormat:@"file-with-a-fairly-long-name-to-fill-the-buffer-%04d-äöü-文件.dat", i];
                NSString *text = [@"" stringByPaddingToLength:(NSUInteger)(i % 7) withString:@"x" startingAtIndex:0];
                check([bytes(text) writeToFile:[many stringByAppendingPathComponent:name] atomically:NO], @"write one of many files");
                expected += (unsigned long long)(i % 7);
            }
            put([many stringByAppendingPathComponent:@"sub/deeper/last"], @"123");
            expected += 3;
            check(symlink("sub", [many stringByAppendingPathComponent:@"link-to-folder"].fileSystemRepresentation) == 0, @"create folder link");
            check(mkfifo([many stringByAppendingPathComponent:@"pipe"].fileSystemRepresentation, 0600) == 0, @"create pipe");
            // Readers 2 and 3: the bulk call fails, for the whole folder after
            // its first batch or for single entries (0.9.40 showed "size
            // unavailable" for Alipay); the stat fallback gives the same totals.
            for (int reader = 0; reader < 4; reader++) {
                hd_test_measure_without_bulk = reader == 1;
                hd_test_measure_bulk_failure = reader >= 2 ? reader - 1 : 0;
                NSString *which = @[@"bulk reader", @"readdir reader", @"bulk call failing halfway", @"bulk entries failing"][reader];
                size = 0;
                check(hd_measure_tree(many, nil, &size) == HDMeasureResultKnown && size == expected,
                      [which stringByAppendingString:@": 4000 files, a subfolder, a folder link and a pipe"]);
                size = 0;
                check(hd_measure_tree(base, nil, &size) == HDMeasureResultKnown && size == expected + 22,
                      [which stringByAppendingString:@": the whole tree"]);
                unsigned long long resumable = 0;
                check(hd_measure_tree_resumable(many, @"measure-test", NSUUID.UUID.UUIDString, nil, &resumable,
                                                ^(void (^work)(void)) { work(); }) == HDMeasureResultKnown && resumable == expected,
                      [which stringByAppendingString:@": the resumable measurement agrees"]);
                check(chmod(secret.fileSystemRepresentation, 0000) == 0, @"make subtree unreadable again");
                size = 0;
                HDMeasureResult limitedResult = hd_measure_tree(base, nil, &size);
                chmod(secret.fileSystemRepresentation, 0700);
                check(limitedResult == HDMeasureResultLimited && size == expected + 12,
                      [which stringByAppendingString:@": an unreadable subfolder limits the result and the rest is counted"]);
            }
            hd_test_measure_without_bulk = NO;
            hd_test_measure_bulk_failure = 0;
            // A folder link is never measured as a folder, also as the root.
            check(hd_measure_tree([many stringByAppendingPathComponent:@"link-to-folder"], nil, &size) == HDMeasureResultLimited,
                  @"a link as the root is not followed");
            check(hd_measure_tree([base stringByAppendingPathComponent:@"one"], nil, &size) == HDMeasureResultLimited,
                  @"a file as the root is not a tree");
        } @finally {
            [fm removeItemAtPath:base error:nil];
        }
        // The in-memory log is bounded: the oldest lines go, whole lines only.
        for (int i = 0; i < 2000; i++) hd_log(@"bounded log line %04d", i);
        NSString *logText = hd_log_text();
        check(logText.length < kHDLogMaxLength * 2 && [logText hasPrefix:@"("] && [logText containsString:@"earlier lines left out)\nbounded log line "] &&
              [logText hasSuffix:@"bounded log line 1999\n"] && ![logText containsString:@"bounded log line 0000"],
              @"log keeps the newest lines and says how many were left out");
        puts("All HDAccess measure regression tests passed.");
    }
    return 0;
}
