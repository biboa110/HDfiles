//
//  HDHealth.m
//  HD Files
//

#import "HDHealth.h"
#import "HDAccess.h"
#import "HDAppsSupport.h"
#import "HDLaunchServices.h"
#import "HDLocalization.h"
#import "HDAccessSafety.h"
#import "HDEngine.h"
#include <sys/stat.h>
#include <sys/sysctl.h>

@implementation HDHealthCheck
@end

static HDHealthCheck *hd_check(NSString *title, HDHealthState state, NSString *detail)
{
    HDHealthCheck *c = [HDHealthCheck new];
    c.title = HDLocalized(title);
    c.key = title;
    c.state = state;
    c.detail = detail ?: @"";
    return c;
}

static BOOL gBundlesReachable;
BOOL hd_app_bundles_reachable(void) { return gBundlesReachable; }

HDHealthState hd_health_worst(NSArray<HDHealthCheck *> *checks)
{
    HDHealthState worst = HDHealthOK;
    for (HDHealthCheck *c in checks) if (c.state > worst) worst = c.state;
    return worst;
}

HDHealthState hd_health_access_state(NSUInteger opened, NSUInteger sampled)
{
    if (!sampled) return HDHealthSkipped;
    if (!opened) return HDHealthFailed;
    // Some apps' folders refuse for their own reasons; most must open.
    return opened * 2 >= sampled ? HDHealthOK : HDHealthWarning;
}

HDHealthState hd_health_names_state(BOOL namesLoaded, BOOL knownName, NSUInteger labeled, NSUInteger sampled)
{
    if (!namesLoaded || !knownName) return HDHealthWarning;
    if (sampled && labeled * 2 < sampled) return HDHealthWarning;
    return HDHealthOK;
}

// Up to `count` folders spread over the list, not HD Files' own.
static NSArray<NSString *> *hd_health_sample(NSArray<NSString *> *containers, NSString *home, NSUInteger count)
{
    NSMutableArray *others = [NSMutableArray new];
    for (NSString *c in containers)
        if (![[c stringByResolvingSymlinksInPath] isEqualToString:home]) [others addObject:c];
    if (others.count <= count) return others;
    NSMutableArray *picked = [NSMutableArray new];
    for (NSUInteger i = 0; i < count; i++) [picked addObject:others[i * others.count / count]];
    return picked;
}

static NSString *hd_health_build(void)
{
#if TARGET_OS_SIMULATOR
    // The simulator reports the Mac's build (e.g. 26B131), not an iOS one.
    return @"";
#endif
    char build[32] = {0};
    size_t len = sizeof build - 1;
    return sysctlbyname("kern.osversion", build, &len, NULL, 0) == 0 ? @(build) : @"";
}

BOOL hd_technique_patched(void)
{
    // hotd0g is a different bug from worse_query's: siriactionsd's bookmark
    // resolver does not consult the VCAccessSpecifier. No iOS build is known
    // to close it; a future one goes here by build prefix.
    static NSString *const patched[] = { nil };
    NSString *build = hd_health_build();
    for (int i = 0; patched[i]; i++) if ([build hasPrefix:patched[i]]) return YES;
    return NO;
}

NSArray<HDHealthCheck *> *hd_health_run(void (^stage)(NSString *))
{
    NSMutableArray<HDHealthCheck *> *checks = [NSMutableArray new];
    NSOperatingSystemVersion os = NSProcessInfo.processInfo.operatingSystemVersion;
    NSString *osText = [NSString stringWithFormat:@"%ld.%ld.%ld", (long)os.majorVersion, (long)os.minorVersion, (long)os.patchVersion];
    NSString *build = hd_health_build();
    BOOL patched = hd_technique_patched();
    if (patched) hd_log(@"health: build %@ is listed as patched for the bookmark resolver", build);

    // 1. Engine: without the daemon no token can be asked for.
    if (stage) stage(HDLocalized(@"Connecting to the bookmark service…"));
    NSError *engineError = nil;
    BOOL engine = HDEngineConnect(&engineError);
    [checks addObject:hd_check(@"Engine", engine ? HDHealthOK : HDHealthFailed,
        engine ? HDLocalized(@"siriactionsd answered and hands out sandbox tokens.")
               : (engineError.localizedDescription ?: HDLocalized(@"No answer from the bookmark service.")))];

    // 2. The carrier blob every forge needs. Without one, no folder opens and
    // the folders below would wait out a full scan for nothing.
    if (stage) stage(HDLocalized(@"Preparing the bookmark source…"));
    BOOL carrierReady = engine && HDEngineCarrierReady();
    NSString *carrierText = HDEngineCarrierDescription();
    hd_log(@"health: carrier %@ (%@)", carrierText, carrierReady ? @"ready" : @"missing");
    [checks addObject:hd_check(@"Bookmark source",
        !engine ? HDHealthSkipped : carrierReady ? HDHealthOK : HDHealthFailed,
        !engine ? HDLocalized(@"Needs the engine.")
        : carrierReady ? carrierText
        : HDLocalizedFormat(@"%@ Turn on iCloud Drive in Settings, open the Files app once, then tap Try Again.", carrierText))];

    // 3. Other apps' folders: one listing of the parent, not a full scan. The
    // scan of every file id takes over a minute and is what used to hold the
    // startup screen on "Checking access…".
    if (stage) stage(HDLocalized(@"Finding other apps' folders…"));
    NSString *home = [NSHomeDirectory() stringByResolvingSymlinksInPath];
    NSString *parentError = nil;
    NSArray<NSString *> *containers = nil;
    NSString *parent = @"/private/var/mobile/Containers/Data/Application";
    if (engine && carrierReady) {
        if (hd_grant(parent)) {
            // contentsOfDirectoryAtPath: answers with names; every later step
            // (grant, label, size) needs the full path.
            NSMutableArray<NSString *> *paths = [NSMutableArray array];
            for (NSString *name in hd_list(parent, &parentError) ?: @[]) {
                if ([name hasPrefix:@"."]) continue;
                [paths addObject:[parent stringByAppendingPathComponent:name]];
            }
            containers = paths;
        } else {
            parentError = @"no token for the container parent";
        }
    }
    NSArray<NSString *> *sample = hd_health_sample(containers ?: @[], home, 8);
    HDHealthCheck *folders;
    if (!engine) folders = hd_check(@"Other apps' folders", HDHealthSkipped, HDLocalized(@"Needs the engine."));
    else if (!containers && !carrierReady)
        folders = hd_check(@"Other apps' folders", HDHealthSkipped, HDLocalized(@"Needs a bookmark source."));
    else if (!containers)
        folders = hd_check(@"Other apps' folders", HDHealthFailed,
            parentError ? HDLocalizedFormat(@"The container parent can't be listed (%@).", parentError)
                        : HDLocalized(@"They can't be found on this device (see Log for the reason)."));
    else if (!sample.count)
        folders = hd_check(@"Other apps' folders", HDHealthFailed, HDLocalizedFormat(@"Only HD Files' own folder was found (%lu in total).", (unsigned long)containers.count));
    else
        folders = hd_check(@"Other apps' folders", HDHealthOK, HDLocalizedFormat(@"%lu found.", (unsigned long)containers.count));
    [checks addObject:folders];

    // 4. Sandbox access: tokens that really open those folders.
    if (stage) stage(HDLocalized(@"Checking access…"));
    NSUInteger opened = 0, labeled = 0;
    NSMutableArray *refused = [NSMutableArray new];
    for (NSString *c in sample) {
        NSString *error = nil;
        if (hd_grant(c) && hd_list(c, &error)) opened++;
        else [refused addObject:[NSString stringWithFormat:@"%@ (%@)", c.lastPathComponent, error ?: @"no token"]];
        NSString *label = hd_container_label(c);
        if (label && HDAppsSupportBundleIDValid(label)) labeled++;
    }
    HDHealthState access = hd_health_access_state(opened, sample.count);
    if (refused.count) hd_log(@"health: %lu of %lu sampled folders refused: %@", (unsigned long)refused.count,
                              (unsigned long)sample.count, [refused componentsJoinedByString:@", "]);
    [checks addObject:hd_check(@"Sandbox access", access,
        access == HDHealthSkipped ? HDLocalized(@"Nothing to check.")
        : access == HDHealthFailed && patched
            ? HDLocalizedFormat(@"None of %lu sampled app folders could be opened: this build (%@) is listed as fixed for the bookmark resolver.", (unsigned long)sample.count, build)
        : access == HDHealthFailed
            ? HDLocalizedFormat(@"None of %lu sampled app folders could be opened. The bookmark service answered, so the refusal is in the folders themselves: check the Log, then tap Try Again.", (unsigned long)sample.count)
        : HDLocalizedFormat(@"%lu of %lu sampled app folders open.", (unsigned long)opened, (unsigned long)sample.count))];

    // 5. App database: names and container labels (layout offsets).
    if (stage) stage(HDLocalized(@"Reading app names…"));
    if (engine && access != HDHealthFailed && !hd_display_names_loaded()) hd_load_display_names();
    BOOL namesLoaded = hd_display_names_loaded();
    BOOL knownName = namesLoaded && hd_display_name(@"com.apple.mobilesafari").length > 0;
    HDHealthState names = access == HDHealthFailed || !engine ? HDHealthSkipped
                        : hd_health_names_state(namesLoaded, knownName, labeled, sample.count);
    [checks addObject:hd_check(@"App names", names,
        names == HDHealthSkipped ? HDLocalized(@"Needs sandbox access.")
        : names == HDHealthOK ? HDLocalizedFormat(@"%lu of %lu sampled folders identified.", (unsigned long)labeled, (unsigned long)sample.count)
        : HDLocalizedFormat(@"The app database can't be read properly on iOS %@ (%lu of %lu sampled folders identified). Apps show folder IDs instead of names; backups and restores need the right app, so check before restoring.", osText, (unsigned long)labeled, (unsigned long)sample.count))];

    // /private/var/containers/Bundle is root-owned, so no token is issued for
    // it on any iOS: probing three of them used to cost a 20-second inode sweep
    // each and held the start screen on "Checking access…". App Bundles stay
    // hidden, which is what the engine can actually do.
    gBundlesReachable = NO;
    hd_log(@"health: app bundle folders are root-owned and stay hidden");

    // 6. iOS version.
    BOOL tested = os.majorVersion >= 15 && os.majorVersion <= 27 && !patched;
    [checks addObject:hd_check(@"iOS version", tested ? HDHealthOK : HDHealthWarning,
        tested ? osText
        : patched ? HDLocalizedFormat(@"iOS %@ (%@) is listed as fixed for the bookmark resolver; folders that still open may stop opening.", osText, build)
        : HDLocalizedFormat(@"iOS %@ hasn't been tested with this version of HD Files.", osText))];

    NSMutableArray *summary = [NSMutableArray new];
    for (HDHealthCheck *c in checks) [summary addObject:[NSString stringWithFormat:@"%@=%@", c.key,
        @[@"ok", @"skipped", @"warning", @"FAILED"][(NSUInteger)c.state]]];
    hd_log(@"health: iOS %@: %@", osText, [summary componentsJoinedByString:@", "]);
    return checks;
}
