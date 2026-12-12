// Host fixture for the pure part of the engine: a path to the FileProvider
// item the PhotosFileProvider route needs. No daemon, no token, no device.
#import "HDEngine.h"
#include <stdlib.h>

static void check(BOOL ok, NSString *name)
{
    if (!ok) { fprintf(stderr, "FAIL: %s\n", name.UTF8String); exit(1); }
    printf("PASS: %s\n", name.UTF8String);
}

int main(void)
{
    @autoreleasepool {
        NSString *containers = @"/private/var/mobile/Containers";
        NSString *media = @"/private/var/mobile/Media";

        check([HDEnginePhotosItemForPath(containers) isEqualToString:@"../../../.."],
              @"containers root climbs four levels");
        check([HDEnginePhotosItemForPath([containers stringByAppendingString:@"/Data/Application/ABC-1"])
               isEqualToString:@"../../../../Data/Application/ABC-1"],
              @"app container keeps the relative path under the four dots");
        check([HDEnginePhotosItemForPath([containers stringByAppendingString:@"/Shared/AppGroup/G"])
               isEqualToString:@"../../../../Shared/AppGroup/G"],
              @"app group container");
        check([HDEnginePhotosItemForPath(media) isEqualToString:@"../../../../../Media"],
              @"media root climbs five levels and names Media");
        check([HDEnginePhotosItemForPath([media stringByAppendingString:@"/DCIM/100APPLE"])
               isEqualToString:@"../../../../../Media/DCIM/100APPLE"],
              @"media subpath keeps the relative path");
        check(HDEnginePhotosItemForPath(@"/var/mobile/Media/DCIM") != nil,
              @"/var spelling is canonicalised before matching");
        check([HDEnginePhotosItemForPath(@"/var/mobile/Media/DCIM") isEqualToString:@"../../../../../Media/DCIM"],
              @"same item for the /var spelling");
        check([HDEnginePhotosItemForPath(@"/private/var/mobile/Library/SMS")
               isEqualToString:@"../../../../../Library/SMS"],
              @"Library is on the generic route now");
        check(HDEnginePhotosItemForPath(@"/private/var/containers/Data/System") == nil,
              @"Apple-only containers are not on the traversal route");
        check([HDEnginePhotosItemForPath(@"/private/var/mobile/ContainersX")
               isEqualToString:@"../../../../../ContainersX"],
              @"a prefix that is not a path component takes the generic route");
        check([HDEnginePhotosItemForPath(@"/private/var/mobile")
               isEqualToString:@"../../../../.."],
              @"the mobile root climbs five levels");
        check(HDEnginePhotosItemForPath(@"") == nil, @"empty path");
    }
    printf("HDEngineTests: all checks passed\n");
    return 0;
}
