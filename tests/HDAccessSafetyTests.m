#import "HDAccessSafety.h"
#include <stdlib.h>

static void check(BOOL ok, NSString *name)
{
    if (!ok) { fprintf(stderr, "FAIL: %s (errno %d)\n", name.UTF8String, errno); exit(1); }
    printf("PASS: %s\n", name.UTF8String);
}

int main(void)
{
    @autoreleasepool {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *lcReal = @"/private/var/mobile/Containers/Shared/AppGroup/B1E3527C-AA70-4F5C-A443-410B7D47ABBE";
        check([HDGroupRootForPath([lcReal stringByAppendingString:@"/LiveContainer/Data/AppGroup/group.com.rileytestut.AltStore.X"]) isEqualToString:lcReal], @"LiveContainer stand-in maps to the real group");
        check([HDGroupRootForPath(@"/var/mobile/Containers/Shared/AppGroup/ABC/LiveContainer/Data/AppGroup/g") isEqualToString:@"/var/mobile/Containers/Shared/AppGroup/ABC"], @"/var alias accepted");
        check([HDGroupRootForPath(lcReal) isEqualToString:lcReal], @"plain group path unchanged");
        check([HDGroupRootForPath(@"/private/var/mobile/Containers/Data/Application/X/LiveContainer/Data/AppGroup/g") hasSuffix:@"/g"], @"stand-in outside Shared/AppGroup unchanged");
        check([HDGroupRootForPath(@"/private/var/mobile/Containers/Shared/AppGroup/A/B/LiveContainer/Data/AppGroup/g") hasSuffix:@"/g"], @"nested real group unchanged");
        check(HDGroupRootForPath(nil) == nil, @"nil path");

        // The no-follow walk must not need to enumerate an ancestor.
        NSString *base = [NSTemporaryDirectory().stringByResolvingSymlinksInPath stringByAppendingPathComponent:
                          [@"HDAccessSafetyTests-" stringByAppendingString:NSUUID.UUID.UUIDString]];
        NSString *restricted = [base stringByAppendingPathComponent:@"search-only/child"];
        check([fm createDirectoryAtPath:restricted withIntermediateDirectories:YES attributes:nil error:nil], @"create traversal fixture");
        NSString *parent = restricted.stringByDeletingLastPathComponent;
        check(chmod(parent.fileSystemRepresentation, 0111) == 0, @"set traversal-only ancestor permissions");
        @try {
            int child = HDOpenDirectoryNoLinks(restricted);
            check(child >= 0, @"no-follow walk does not require ancestor enumeration");
            close(child);
        } @finally {
            chmod(parent.fileSystemRepresentation, 0700);
            [fm removeItemAtPath:base error:nil];
        }
    }
    printf("HDAccessSafetyTests: all checks passed\n");
    return 0;
}
