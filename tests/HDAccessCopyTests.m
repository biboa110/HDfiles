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
static BOOL has(NSString *path, NSString *text) { return [[NSData dataWithContentsOfFile:path] isEqual:bytes(text)]; }
static void put(NSString *path, NSString *text) { check([bytes(text) writeToFile:path atomically:YES], @"write temp file"); }
static void mkdirs(NSString *path) { check([NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil], @"create temp tree"); }
int main(void)
{
    @autoreleasepool {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *base = [HDCanonicalVarPath(NSTemporaryDirectory().stringByResolvingSymlinksInPath) stringByAppendingPathComponent:
                          [@"HDAccessCopyTests-" stringByAppendingString:NSUUID.UUID.UUIDString]];
        mkdirs(base);
        hd_test_backup_root = [base stringByAppendingPathComponent:@"Backups"];
        @try {
            NSString *file = [base stringByAppendingPathComponent:@"source-file"];
            NSString *dest = [base stringByAppendingPathComponent:@"destination-file"];
            NSString *error = nil;
            put(file, @"source bytes");
            check(!hd_copy_to_local(file, file, &error) && has(file, @"source bytes"), @"identical-path copy preserves source");
            check(link(file.fileSystemRepresentation, dest.fileSystemRepresentation) == 0, @"create hardlink alias");
            check(!hd_copy_to_local(file, dest, &error) && has(file, @"source bytes") && has(dest, @"source bytes"), @"hardlink self-copy preserves both links");
            check(unlink(dest.fileSystemRepresentation) == 0 && symlink(file.fileSystemRepresentation, dest.fileSystemRepresentation) == 0, @"create symlink alias");
            check(!hd_copy_to_local(file, dest, &error) && has(file, @"source bytes"), @"symlink destination alias self-copy refused");
            check(!hd_copy_to_local(dest, file, &error) && has(file, @"source bytes"), @"symlink source refused safely");
            check(unlink(dest.fileSystemRepresentation) == 0, @"remove alias fixture");
            put(dest, @"old bytes");
            check(hd_copy_to_local(file, dest, &error) && has(dest, @"source bytes"), @"normal staged local copy replaces destination");
            NSDictionary *approved = hd_file_version(dest);
            put(dest, @"new destination bytes");
            check(!hd_write_from_file_if_unchanged(dest, file, approved, &error) &&
                  has(dest, @"new destination bytes"), @"streamed replacement refuses a changed destination");
            check(hd_write_from_file_if_unchanged(dest, file, hd_file_version(dest), &error) &&
                  has(dest, @"source bytes"), @"streamed replacement accepts the approved version");
            NSString *directory = [base stringByAppendingPathComponent:@"directory"];
            mkdirs(directory); put([directory stringByAppendingPathComponent:@"sentinel"], @"directory bytes");
            check(!hd_copy_to_local(file, directory, &error) && has([directory stringByAppendingPathComponent:@"sentinel"], @"directory bytes"), @"directory destination is preserved");
            NSString *fifo = [base stringByAppendingPathComponent:@"fifo"];
            check(mkfifo(fifo.fileSystemRepresentation, 0600) == 0, @"create FIFO copy source");
            check(!hd_copy_to_local(fifo, dest, &error) && has(dest, @"source bytes"), @"special-file copy fails without blocking or removing destination");

            NSString *srcDir = [base stringByAppendingPathComponent:@"src"];
            NSString *dstDir = [base stringByAppendingPathComponent:@"dst"];
            mkdirs(srcDir); mkdirs(dstDir);
            NSString *src = [srcDir stringByAppendingPathComponent:@"child"];
            NSString *dst = [dstDir stringByAppendingPathComponent:@"child"];
            put(src, @"replacement"); put(dst, @"old destination");
            NSString *savedSource = [base stringByAppendingPathComponent:@"saved-source"];
            hd_test_tree_hook = ^(NSString *stage, NSString *path) {
                if ([stage isEqual:@"copyReady"]) {
                    check(has(dst, @"old destination"), @"old destination exists before copy attempt");
                    check(rename(path.fileSystemRepresentation, savedSource.fileSystemRepresentation) == 0, @"inject copy failure by removing source");
                }
            };
            check(!hd_copy_contents(srcDir, dstDir, &error) && has(dst, @"old destination"), @"failed child copy keeps previous destination");
            hd_test_tree_hook = nil;
            check(rename(savedSource.fileSystemRepresentation, src.fileSystemRepresentation) == 0, @"restore fixture source");
            hd_test_tree_hook = ^(NSString *stage, NSString *path) {
                if ([stage isEqual:@"copyStaged"]) check(has(path, @"old destination"), @"old destination survives until completed staging");
            };
            check(hd_copy_contents(srcDir, dstDir, &error) && has(dst, @"replacement"), @"completed child atomically replaces old destination");
            hd_test_tree_hook = nil;
            [fm removeItemAtPath:src error:nil]; [fm removeItemAtPath:dst error:nil];
            mkdirs([src stringByAppendingPathComponent:@"nested"]);
            put([src stringByAppendingPathComponent:@"nested/new"], @"new subtree");
            mkdirs([dst stringByAppendingPathComponent:@"old"]);
            put([dst stringByAppendingPathComponent:@"old/old"], @"old subtree");
            check(hd_copy_contents(srcDir, dstDir, &error) && has([dst stringByAppendingPathComponent:@"nested/new"], @"new subtree") && ![fm fileExistsAtPath:[dst stringByAppendingPathComponent:@"old"]], @"directory replacement installs complete subtree rather than merging");
            check([fm contentsOfDirectoryAtPath:dstDir error:nil].count == 1, @"successful copy removes private staging artifacts");
            check(!hd_copy_contents(srcDir, srcDir, &error), @"same-tree copy refused");
            check(!hd_copy_contents(srcDir, [srcDir stringByAppendingPathComponent:@"descendant"], &error), @"descendant copy refused before recursive staging");
            NSString *linkChild = [srcDir stringByAppendingPathComponent:@"link-child"];
            check(symlink(file.fileSystemRepresentation, linkChild.fileSystemRepresentation) == 0, @"create tree symlink child");
            check(hd_copy_contents(srcDir, dstDir, &error), @"tree copy preserves symlink item without following it");
            struct stat st;
            check(lstat([dstDir stringByAppendingPathComponent:@"link-child"].fileSystemRepresentation, &st) == 0 && S_ISLNK(st.st_mode), @"copied symlink remains a symlink");

            // CR-05: hd_copy_tree_new never replaces and publishes all or nothing.
            NSString *treeSrc = [base stringByAppendingPathComponent:@"tree-src"];
            mkdirs([treeSrc stringByAppendingPathComponent:@"sub"]);
            put([treeSrc stringByAppendingPathComponent:@"a"], @"A");
            put([treeSrc stringByAppendingPathComponent:@"sub/b"], @"B");
            NSString *(^stagesIn)(void) = ^NSString *{
                for (NSString *n in [fm contentsOfDirectoryAtPath:base error:nil]) if ([n hasPrefix:@".hd-new-"]) return n;
                return nil;
            };
            NSString *published = [base stringByAppendingPathComponent:@"published"];
            check(hd_copy_tree_new(treeSrc, published, nil, &error) && has([published stringByAppendingPathComponent:@"sub/b"], @"B") &&
                  has([published stringByAppendingPathComponent:@"a"], @"A") && !stagesIn(), @"tree copy publishes the complete folder");
            // A competing child appearing in the staging folder before installation survives; the copy fails.
            NSString *raced = [base stringByAppendingPathComponent:@"raced"];
            __block NSString *competitor = nil;
            hd_test_tree_hook = ^(NSString *stage, NSString *path) {
                if ([stage isEqual:@"copyStaged"] && [path.lastPathComponent isEqual:@"a"] && !competitor) {
                    competitor = path;
                    put(path, @"competitor");
                }
            };
            error = nil;
            BOOL racedOk = hd_copy_tree_new(treeSrc, raced, nil, &error);
            hd_test_tree_hook = nil;
            check(!racedOk && competitor && ![fm fileExistsAtPath:raced], @"competing child fails the copy and nothing is published");
            check(!stagesIn(), @"failed tree copy removes its private staging folder");
            // A competitor at the final name is never replaced.
            NSString *taken = [base stringByAppendingPathComponent:@"taken"];
            hd_test_tree_hook = ^(NSString *stage, NSString *path) {
                if ([stage isEqual:@"publishReady"]) { mkdirs(path); put([path stringByAppendingPathComponent:@"theirs"], @"theirs"); }
            };
            BOOL takenOk = hd_copy_tree_new(treeSrc, taken, nil, &error);
            hd_test_tree_hook = nil;
            check(!takenOk && has([taken stringByAppendingPathComponent:@"theirs"], @"theirs") &&
                  ![fm fileExistsAtPath:[taken stringByAppendingPathComponent:@"a"]] && !stagesIn(),
                  @"publication never replaces an item that appeared at the destination");
            check(!hd_copy_tree_new(treeSrc, taken, nil, &error), @"existing destination refused up front");
            // Cancellation before publication leaves nothing.
            NSString *cancelledDest = [base stringByAppendingPathComponent:@"cancelled"];
            __block NSUInteger polls = 0;
            BOOL cancelOk = hd_copy_tree_new(treeSrc, cancelledDest, ^BOOL { return ++polls > 1; }, &error);
            check(!cancelOk && [error isEqual:@"Cancelled"] && ![fm fileExistsAtPath:cancelledDest] && !stagesIn(),
                  @"cancelled tree copy publishes nothing and cleans up");
            BOOL lateCancel = hd_copy_tree_new(treeSrc, [base stringByAppendingPathComponent:@"late"], ^BOOL { return NO; }, &error);
            check(lateCancel, @"uncancelled tree copy with a cancel check succeeds");
            // hd_copy_contents keeps replacing for restore callers (checked above).
        } @finally {
            hd_test_tree_hook = nil;
            [fm removeItemAtPath:base error:nil];
        }
    }
    return 0;
}
