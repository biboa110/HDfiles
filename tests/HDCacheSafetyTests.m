#import "../HDCacheSafety.h"
#import <stdio.h>
#import <stdlib.h>

static void HDRequire(BOOL condition, NSString *message)
{
    if (!condition) {
        fprintf(stderr, "FAIL: %s\n", message.UTF8String);
        exit(1);
    }
}

int main(void)
{
    // Custom targets: which paths may be added.
    HDRequire(HDCacheCustomRelativeValid(@"Library/Application Support/Instagram/VideoUpload"), @"custom: app folder allowed");
    HDRequire(HDCacheCustomRelativeValid(@"Documents/drafts.db"), @"custom: Documents file allowed");
    HDRequire(!HDCacheCustomRelativeValid(@"Library") && !HDCacheCustomRelativeValid(@"Documents"), @"custom: top folders refused");
    HDRequire(!HDCacheCustomRelativeValid(@"Library/Preferences") && !HDCacheCustomRelativeValid(@"Library/Preferences/a.plist"),
              @"custom: settings refused");
    HDRequire(!HDCacheCustomRelativeValid(@"Library/../tmp/x") && !HDCacheCustomRelativeValid(@"/Library/x") &&
              !HDCacheCustomRelativeValid(@"SystemData/x"), @"custom: escapes and other folders refused");
    NSString *customContainer = nil;
    NSString *uuid = @"68DE34E0-0D38-483C-84A5-EC2D585F7DDB";
    NSString *rel = HDCacheCustomRelativeForPath([NSString stringWithFormat:@"/var/mobile/Containers/Data/Application/%@/Library/Application Support/Instagram/VideoUpload", uuid], &customContainer);
    HDRequire([rel isEqualToString:@"Library/Application Support/Instagram/VideoUpload"] &&
              [customContainer isEqualToString:[@"/private/var/mobile/Containers/Data/Application/" stringByAppendingString:uuid]],
              @"custom: path split into container and relative path");
    HDRequire(!HDCacheCustomRelativeForPath([NSString stringWithFormat:@"/private/var/mobile/Containers/Data/Application/%@", uuid], NULL) &&
              !HDCacheCustomRelativeForPath(@"/private/var/mobile/Containers/Data/Application/not-a-uuid/Library/x/y", NULL) &&
              !HDCacheCustomRelativeForPath(@"/private/var/mobile/Containers/Shared/AppGroup/X/Library/x", NULL),
              @"custom: container itself, non-UUID and other areas refused");

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *root = [HDCacheSafetyCanonicalPath(NSTemporaryDirectory()) stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"wq-cache-safety-%u", arc4random()]];
    NSString *container = [root stringByAppendingPathComponent:@"container"];
    NSString *library = [container stringByAppendingPathComponent:@"Library"];
    NSString *caches = [library stringByAppendingPathComponent:@"Caches"];
    NSString *outside = [root stringByAppendingPathComponent:@"outside"];
    NSString *outsideCaches = [outside stringByAppendingPathComponent:@"Caches"];
    NSError *error = nil;
    HDRequire([fm createDirectoryAtPath:caches withIntermediateDirectories:YES attributes:nil error:&error],
              [NSString stringWithFormat:@"create fixture: %@", error]);
    HDRequire([fm createDirectoryAtPath:outsideCaches withIntermediateDirectories:YES attributes:nil error:&error],
              [NSString stringWithFormat:@"create outside fixture: %@", error]);

    HDRequire(HDCacheSafetyHasNoSymlinkAncestry(container, NO), @"ordinary container ancestry accepted");
    HDRequire(HDCacheSafetyTargetMatchesContainer(caches, container, @"Library/Caches"),
              @"ordinary target matches container");
    NSString *dotTarget = [container stringByAppendingPathComponent:@"Library/../Library/Caches"];
    HDRequire(!HDCacheSafetyHasNoSymlinkAncestry(dotTarget, YES), @"dot-directory traversal rejected");
    HDRequire(!HDCacheSafetyTargetMatchesContainer(dotTarget, container, @"Library/Caches"),
              @"dot-directory target rejected");

    HDRequire([fm removeItemAtPath:library error:&error], @"remove ordinary Library");
    HDRequire([fm createSymbolicLinkAtPath:library withDestinationPath:outside error:&error],
              [NSString stringWithFormat:@"create intermediate symlink: %@", error]);
    HDRequire(!HDCacheSafetyHasNoSymlinkAncestry(caches, YES), @"intermediate symlink rejected");
    HDRequire(!HDCacheSafetyTargetMatchesContainer(caches, container, @"Library/Caches"),
              @"intermediate symlink target rejected");

    HDRequire([fm removeItemAtPath:library error:&error], @"remove intermediate symlink");
    HDRequire([fm createDirectoryAtPath:library withIntermediateDirectories:YES attributes:nil error:&error],
              @"restore Library");
    HDRequire([fm createSymbolicLinkAtPath:caches withDestinationPath:outsideCaches error:&error],
              [NSString stringWithFormat:@"create final symlink: %@", error]);
    HDRequire(!HDCacheSafetyHasNoSymlinkAncestry(caches, YES), @"final symlink rejected");
    HDRequire(!HDCacheSafetyTargetMatchesContainer(caches, container, @"Library/Caches"),
              @"final symlink target rejected");

    HDRequire([fm removeItemAtPath:caches error:&error], @"remove final symlink");
    HDRequire(HDCacheSafetyHasNoSymlinkAncestry(caches, YES), @"missing final target allowed");
    HDRequire(HDCacheSafetyTargetMatchesContainer(caches, container, @"Library/Caches"),
              @"missing final target retains expected canonical shape");

    HDRequire([fm removeItemAtPath:library error:&error], @"remove missing ancestor");
    HDRequire(!HDCacheSafetyHasNoSymlinkAncestry(caches, YES), @"missing ancestor rejected");
    HDRequire(!HDCacheSafetyTargetMatchesContainer(caches, container, @"Library/Caches"),
              @"missing ancestor target rejected");

    [fm removeItemAtPath:root error:nil];
    printf("HDCacheSafetyTests: passed\n");
    return 0;
}
