//
//  HDEngine.m
//  HD Files
//
//  Port of hotd0g by lostfnm, https://github.com/lostfnm/hotd0g,
//  GPL-3.0-or-later. See HDEngine.h for the mechanism.
//
//  Divergences from the PoC, all of them to make one grant usable by a file
//  manager instead of a button:
//  - the connection, the carrier bookmark and the resolved identifiers are
//    kept for the life of the process instead of per tap;
//  - a grant is verified with open() before it is handed out, and released
//    again when the path did not actually become reachable;
//  - paths outside the two trees PhotosFileProvider can walk into fall back to
//    the LocalStorage fid namespace, so /var/mobile/Library works too;
//  - every failure carries the stage that failed, for the Log.
//

#import "HDEngine.h"

#import <dirent.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <libkern/OSByteOrder.h>
#import <string.h>
#import <sys/syscall.h>
#import <unistd.h>

#ifndef SYS_fsgetpath
#define SYS_fsgetpath 557
#endif

static const double kHDReplyTimeout = 8.0;
static NSString *const kHDMachService = @"com.apple.siri.VoiceShortcuts.xpc";
static NSString *const kHDProtocolName = @"VCVoiceShortcutManagerXPCInterface";
static NSString *const kHDPhotosProvider = @"com.apple.mobileslideshow.PhotosFileProvider";
static NSString *const kHDLocalStorageProvider = @"com.apple.FileProvider.LocalStorage";
static NSString *const kHDContainersRoot = @"/private/var/mobile/Containers";
static NSString *const kHDMediaRoot = @"/private/var/mobile/Media";
static NSString *const kHDCarrierKey = @"/private/var/mobile/Library/Mobile Documents/com~apple~CloudDocs";
static NSString *const kHDCarrierParent = @"/private/var/mobile/Library/Mobile Documents";

// Bookmark record keys and types, as in the PoC.
static const uint32_t kHDBookmarkFPIdentifier = 0x2070;
static const uint32_t kHDBookmarkTypeString = 0x0101;
static const uint32_t kHDBookmarkTypeArray = 0x0601;

/// The daemon's own protocol is prefered; this is the declaration used when the
/// private framework did not load. Only the two methods the engine calls.
// -resume / -invalidate exist on both NSXPCConnection and NSXPCListener with
// different attributes; a local protocol keeps the receiver unambiguous on the
// host SDK the regression tests build with.
@protocol HDResumable <NSObject>
- (void)resume;
- (void)invalidate;
@end

@protocol HDVoiceShortcuts
- (void)resolveBookmarkData:(NSData *)data
                 completion:(void (^)(id wrapper, NSData *bookmark, NSError *error))completion;
- (void)getVoiceShortcutsWithCompletion:(void (^)(NSArray *shortcuts, NSError *error))completion;
@end

@implementation HDGrant
@end

#pragma mark - logging

static void (^gLogBlock)(NSString *line);

void HDEngineSetLog(void (^logger)(NSString *line))
{
    gLogBlock = [logger copy];
}

static void E(NSString *format, ...)
{
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    if (gLogBlock) gLogBlock(line);
    else NSLog(@"[hdengine] %@", line);
}

#pragma mark - state

static id gConn;
static id gProxy;
static NSRecursiveLock *gEngineLock;
static int64_t (*gConsume)(const char *);
static int (*gRelease)(int64_t);

// Carrier state lives here so HDEngineReset can drop it; the carrier section
// below owns the logic.
static NSData *gCarrierBookmark;
static NSString *gCarrierBlob;
static NSString *gCarrierDomain;
static NSString *gCarrierFailure;
static CFAbsoluteTime gCarrierRetryAt;
static NSString *gCarrierLastLog;

static NSRecursiveLock *EngineLock(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gEngineLock = [NSRecursiveLock new]; });
    return gEngineLock;
}

static NSString *HDCanonicalPath(NSString *path)
{
    NSString *p = path.stringByStandardizingPath;
    if ([p hasPrefix:@"/var/"]) p = [@"/private" stringByAppendingString:p];
    return p;
}

/// The path an extension token was issued for: the field after the last ';'.
static NSString *HDTokenCoveredPath(NSData *token)
{
    NSString *text = [[NSString alloc] initWithData:token encoding:NSASCIIStringEncoding];
    if (!text) text = [[NSString alloc] initWithData:token encoding:NSISOLatin1StringEncoding];
    if (!text.length) return nil;
    NSRange cut = [text rangeOfString:@";" options:NSBackwardsSearch];
    if (cut.location == NSNotFound || NSMaxRange(cut) >= text.length) return nil;
    NSString *path = [text substringFromIndex:NSMaxRange(cut)];
    while ([path hasSuffix:@"\n"] || [path hasSuffix:@"\r"]) path = [path substringToIndex:path.length - 1];
    return path.length ? path : nil;
}

static NSString *HDTokenClass(NSData *token)
{
    NSString *text = [[NSString alloc] initWithData:token encoding:NSASCIIStringEncoding];
    if (!text) {
        NSMutableString *m = [NSMutableString string];
        const unsigned char *b = token.bytes;
        for (NSUInteger i = 0; i < token.length; i++)
            [m appendFormat:@"%c", (b[i] >= 0x20 && b[i] < 0x7f) ? b[i] : '.'];
        text = m;
    }
    if ([text containsString:@"com.apple.app-sandbox.read-write"]) return @"read-write";
    if ([text containsString:@"com.apple.app-sandbox.read"]) return @"read";
    if ([text containsString:@"com.apple.security.exception"]) return @"exception";
    return @"unknown";
}

static void HDLoadSandbox(void)
{
    if (!gConsume) gConsume = (int64_t (*)(const char *))dlsym(RTLD_DEFAULT, "sandbox_extension_consume");
    if (!gRelease) gRelease = (int (*)(int64_t))dlsym(RTLD_DEFAULT, "sandbox_extension_release");
}

static void HDLoadFrameworks(void)
{
    static const char *paths[] = {
        "/System/Library/PrivateFrameworks/VoiceShortcuts.framework/VoiceShortcuts",
        "/System/Library/PrivateFrameworks/LinkServices.framework/LinkServices",
        "/System/Library/PrivateFrameworks/LinkMetadata.framework/LinkMetadata",
        "/System/Library/PrivateFrameworks/WorkflowKit.framework/WorkflowKit",
        "/System/Library/Frameworks/FileProvider.framework/FileProvider",
    };
    for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); i++) {
        void *handle = dlopen(paths[i], RTLD_NOW);
        E(@"engine: dlopen %s -> %@", strrchr(paths[i], '/') + 1, handle ? @"ok" : @(dlerror() ?: "failed"));
    }
}

#pragma mark - connection

BOOL HDEngineConnect(NSError **error)
{
    NSRecursiveLock *lock = EngineLock();
    [lock lock];
    if (gProxy && gConn) { [lock unlock]; return YES; }
    HDLoadFrameworks();
    HDLoadSandbox();

    NSError *failure = nil;
    Class connectionClass = NSClassFromString(@"NSXPCConnection");
    if (!connectionClass) {
        failure = [NSError errorWithDomain:@"HDEngine" code:1 userInfo:@{NSLocalizedDescriptionKey: @"NSXPCConnection is unavailable"}];
    } else {
        // The public SDK marks this initializer unavailable on iOS; the
        // selector is the supported way in for a private mach service.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        id connection = [(id)[connectionClass alloc] performSelector:NSSelectorFromString(@"initWithMachServiceName:options:")
                                                          withObject:kHDMachService
                                                          withObject:nil];
#pragma clang diagnostic pop
        if (!connection) {
            failure = [NSError errorWithDomain:@"HDEngine" code:2 userInfo:@{NSLocalizedDescriptionKey: @"could not create the XPC connection"}];
        } else {
            Protocol *real = NSProtocolFromString(kHDProtocolName);
            NSXPCInterface *interface = real
                ? [NSXPCInterface interfaceWithProtocol:real]
                : [NSXPCInterface interfaceWithProtocol:@protocol(HDVoiceShortcuts)];
            E(@"engine: interface from %@", real ? @"the daemon's real protocol" : @"the local declaration");
            [connection setRemoteObjectInterface:interface];
            [connection setInterruptionHandler:^{ E(@"engine: connection interrupted"); }];
            [connection setInvalidationHandler:^{ E(@"engine: connection invalidated"); }];
            [(id<HDResumable>)connection resume];
            gConn = (id)connection;
            gProxy = [connection remoteObjectProxyWithErrorHandler:^(NSError *remoteError) {
                E(@"engine: proxy error %@ %ld %@", remoteError.domain, (long)remoteError.code,
                  remoteError.localizedDescription ?: @"");
            }];

            // Control call first: if this does not answer, nothing below it
            // means anything.
            dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
            __block NSNumber *count = nil;
            __block NSString *controlError = nil;
            [(id<HDVoiceShortcuts>)gProxy getVoiceShortcutsWithCompletion:^(NSArray *shortcuts, NSError *err) {
                if (shortcuts) count = @(shortcuts.count);
                if (err) controlError = [NSString stringWithFormat:@"%@ %ld", err.domain, (long)err.code];
                dispatch_semaphore_signal(semaphore);
            }];
            if (dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kHDReplyTimeout * NSEC_PER_SEC))) != 0) {
                failure = [NSError errorWithDomain:@"HDEngine" code:3
                                         userInfo:@{NSLocalizedDescriptionKey: @"siriactionsd did not answer within 8 s"}];
            } else {
                E(@"engine: control getVoiceShortcuts -> %@", count ? [NSString stringWithFormat:@"%@ shortcuts", count]
                                                                     : (controlError ?: @"replied"));
            }
            if (failure) {
                [(id<HDResumable>)gConn invalidate];
                gConn = nil;
                gProxy = nil;
            }
        }
    }
    [lock unlock];
    if (failure) {
        E(@"engine: connect failed: %@", failure.localizedDescription);
        if (error) *error = failure;
        return NO;
    }
    return YES;
}

BOOL HDEngineIsConnected(void)
{
    NSRecursiveLock *lock = EngineLock();
    [lock lock];
    BOOL connected = gProxy != nil;
    [lock unlock];
    return connected;
}

void HDEngineReset(void)
{
    NSRecursiveLock *lock = EngineLock();
    [lock lock];
    if (gConn) [(id<HDResumable>)gConn invalidate];
    gConn = nil;
    gProxy = nil;
    gCarrierBookmark = nil;
    gCarrierBlob = nil;
    gCarrierDomain = nil;
    gCarrierFailure = nil;
    gCarrierRetryAt = 0;
    gCarrierLastLog = nil;
    [lock unlock];
    E(@"engine: connection dropped, carrier forgotten");
}

#pragma mark - bookmark surgery

static uint32_t HDRead32(NSData *data, NSUInteger offset, BOOL *ok)
{
    if (offset + 4 > data.length) { *ok = NO; return 0; }
    uint32_t value = 0;
    [data getBytes:&value range:NSMakeRange(offset, 4)];
    return OSSwapLittleToHostInt32(value);
}

/// Record offset for a TOC key, or UINT32_MAX. Walks the TOC chain.
static uint32_t HDKeyOffset(NSData *bookmark, NSUInteger header, uint32_t key)
{
    BOOL ok = YES;
    uint32_t tocOffset = HDRead32(bookmark, header, &ok);
    int guard = 0;
    while (tocOffset && ok && guard++ < 8) {
        NSUInteger toc = header + tocOffset;
        uint32_t next = HDRead32(bookmark, toc + 12, &ok);
        uint32_t count = HDRead32(bookmark, toc + 16, &ok);
        if (!ok || count > 256) break;
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger entry = toc + 20 + i * 12;
            uint32_t entryKey = HDRead32(bookmark, entry, &ok);
            uint32_t entryOffset = HDRead32(bookmark, entry + 4, &ok);
            if (!ok) break;
            if (entryKey == key) return entryOffset;
        }
        tocOffset = next;
    }
    return UINT32_MAX;
}

static uint32_t HDAppendRecord(NSMutableData *body, uint32_t type, const void *data, uint32_t length)
{
    while (body.length % 4) { uint8_t zero = 0; [body appendBytes:&zero length:1]; }
    uint32_t offset = (uint32_t)body.length;
    uint32_t storedLength = OSSwapHostToLittleInt32(length);
    uint32_t storedType = OSSwapHostToLittleInt32(type);
    [body appendBytes:&storedLength length:4];
    [body appendBytes:&storedType length:4];
    if (length) [body appendBytes:data length:length];
    while (body.length % 4) { uint8_t zero = 0; [body appendBytes:&zero length:1]; }
    return offset;
}

/// Re-serializes one record and its children (array records hold offsets, so
/// children are emitted first and the offsets rewritten).
static uint32_t HDEmit(NSData *source, NSUInteger header, uint32_t oldOffset,
                       NSMutableData *body, NSMutableDictionary *memo,
                       uint32_t leafOffset, NSData *leafReplacement,
                       uint32_t leafType, BOOL *bad)
{
    if (*bad) return 0;
    if (oldOffset == leafOffset && leafReplacement)
        return HDAppendRecord(body, leafType, leafReplacement.bytes, (uint32_t)leafReplacement.length);
    NSNumber *seen = memo[@(oldOffset)];
    if (seen) return seen.unsignedIntValue;

    BOOL ok = YES;
    NSUInteger base = header + oldOffset;
    uint32_t length = HDRead32(source, base, &ok);
    uint32_t type = HDRead32(source, base + 4, &ok);
    if (!ok || base + 8 + length > source.length) { *bad = YES; return 0; }

    uint32_t newOffset;
    if (type == kHDBookmarkTypeArray) {
        NSMutableArray<NSNumber *> *children = [NSMutableArray array];
        for (uint32_t i = 0; i + 4 <= length; i += 4) {
            uint32_t child = HDRead32(source, base + 8 + i, &ok);
            if (!ok) { *bad = YES; return 0; }
            [children addObject:@(HDEmit(source, header, child, body, memo,
                                         leafOffset, leafReplacement, leafType, bad))];
            if (*bad) return 0;
        }
        NSMutableData *offsets = [NSMutableData data];
        for (NSNumber *child in children) {
            uint32_t value = OSSwapHostToLittleInt32(child.unsignedIntValue);
            [offsets appendBytes:&value length:4];
        }
        newOffset = HDAppendRecord(body, kHDBookmarkTypeArray, offsets.bytes, (uint32_t)offsets.length);
    } else {
        newOffset = HDAppendRecord(body, type, (const uint8_t *)source.bytes + base + 8, length);
    }
    memo[@(oldOffset)] = @(newOffset);
    return newOffset;
}

/// Raw bytes of the record a TOC key points at. Nil when the key is absent.
static NSData *HDRecordFor(NSData *bookmark, uint32_t key, uint32_t *outType)
{
    BOOL ok = YES;
    uint32_t header = HDRead32(bookmark, 12, &ok);
    if (!ok) return nil;
    uint32_t offset = HDKeyOffset(bookmark, header, key);
    if (offset == UINT32_MAX) return nil;
    NSUInteger base = header + offset;
    uint32_t length = HDRead32(bookmark, base, &ok);
    uint32_t type = HDRead32(bookmark, base + 4, &ok);
    if (!ok || base + 8 + length > bookmark.length) return nil;
    if (outType) *outType = type;
    return [bookmark subdataWithRange:NSMakeRange(base + 8, length)];
}

/// Full rebuild replacing one TOC key's record wholesale.
static NSData *HDRebuildWithKey(NSData *source, uint32_t key, NSData *replacement,
                                uint32_t replacementType, NSString **outError)
{
    BOOL ok = YES;
    uint32_t header = HDRead32(source, 12, &ok);
    if (!ok || header < 16 || header > source.length) {
        if (outError) *outError = @"bad bookmark header";
        return nil;
    }
    uint32_t targetOffset = HDKeyOffset(source, header, key);

    NSMutableArray *tocIDs = [NSMutableArray array];
    NSMutableArray<NSMutableArray *> *tocEntries = [NSMutableArray array];
    uint32_t tocOffset = HDRead32(source, header, &ok);
    int guard = 0;
    while (tocOffset && ok && guard++ < 8) {
        NSUInteger toc = header + tocOffset;
        uint32_t tocID = HDRead32(source, toc + 8, &ok);
        uint32_t next = HDRead32(source, toc + 12, &ok);
        uint32_t count = HDRead32(source, toc + 16, &ok);
        if (!ok || count > 256) {
            if (outError) *outError = @"bad bookmark TOC";
            return nil;
        }
        NSMutableArray *entries = [NSMutableArray array];
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger entry = toc + 20 + i * 12;
            uint32_t entryKey = HDRead32(source, entry, &ok);
            uint32_t entryOffset = HDRead32(source, entry + 4, &ok);
            if (!ok) {
                if (outError) *outError = @"bad bookmark TOC entry";
                return nil;
            }
            [entries addObject:@[ @(entryKey), @(entryOffset) ]];
        }
        [tocIDs addObject:@(tocID)];
        [tocEntries addObject:entries];
        tocOffset = next;
    }
    if (!tocIDs.count) {
        if (outError) *outError = @"bookmark has no TOC";
        return nil;
    }
    if (targetOffset == UINT32_MAX && replacement) {
        NSMutableArray *primary = tocEntries.firstObject;
        if (primary.count >= 256) {
            if (outError) *outError = @"primary TOC full";
            return nil;
        }
        [primary addObject:@[ @(key), @(UINT32_MAX) ]];
    }

    NSMutableData *body = [NSMutableData data];
    uint32_t zero = 0;
    [body appendBytes:&zero length:4];
    NSMutableDictionary *memo = [NSMutableDictionary dictionary];
    BOOL bad = NO;
    NSMutableArray<NSMutableArray *> *newEntries = [NSMutableArray array];
    for (NSArray *entries in tocEntries) {
        NSMutableArray *mapped = [NSMutableArray array];
        for (NSArray *pair in entries) {
            uint32_t entryKey = [pair[0] unsignedIntValue];
            uint32_t entryOffset = [pair[1] unsignedIntValue];
            uint32_t newOffset = HDEmit(source, header, entryOffset, body, memo,
                                        replacement ? targetOffset : UINT32_MAX,
                                        replacement, replacementType, &bad);
            if (bad) {
                if (outError) *outError = @"bookmark record walk failed";
                return nil;
            }
            [mapped addObject:@[ @(entryKey), @(newOffset) ]];
        }
        [newEntries addObject:mapped];
    }

    NSMutableArray<NSNumber *> *tocOffsets = [NSMutableArray array];
    for (NSUInteger i = 0; i < newEntries.count; i++) {
        while (body.length % 4) { uint8_t pad = 0; [body appendBytes:&pad length:1]; }
        [tocOffsets addObject:@(body.length)];
        NSArray *entries = newEntries[i];
        uint32_t count = (uint32_t)entries.count;
        uint32_t size = 20 + count * 12 - 8;
        uint32_t magic = 0xfffffffe;
        uint32_t tocID = [tocIDs[i] unsignedIntValue];
        uint32_t next = 0;
        uint32_t value;
        value = OSSwapHostToLittleInt32(size);  [body appendBytes:&value length:4];
        value = OSSwapHostToLittleInt32(magic); [body appendBytes:&value length:4];
        value = OSSwapHostToLittleInt32(tocID); [body appendBytes:&value length:4];
        value = OSSwapHostToLittleInt32(next);  [body appendBytes:&value length:4];
        value = OSSwapHostToLittleInt32(count); [body appendBytes:&value length:4];
        for (NSArray *pair in entries) {
            value = OSSwapHostToLittleInt32([pair[0] unsignedIntValue]); [body appendBytes:&value length:4];
            value = OSSwapHostToLittleInt32([pair[1] unsignedIntValue]); [body appendBytes:&value length:4];
            value = 0; [body appendBytes:&value length:4];
        }
    }
    for (NSUInteger i = 0; i + 1 < tocOffsets.count; i++) {
        uint32_t nextOffset = OSSwapHostToLittleInt32(tocOffsets[i + 1].unsignedIntValue);
        [body replaceBytesInRange:NSMakeRange(tocOffsets[i].unsignedIntValue + 12, 4) withBytes:&nextOffset length:4];
    }
    uint32_t firstTOC = OSSwapHostToLittleInt32(tocOffsets.firstObject.unsignedIntValue);
    [body replaceBytesInRange:NSMakeRange(0, 4) withBytes:&firstTOC length:4];

    NSMutableData *result = [NSMutableData dataWithBytes:source.bytes length:header];
    [result appendData:body];
    uint32_t total = OSSwapHostToLittleInt32((uint32_t)result.length);
    [result replaceBytesInRange:NSMakeRange(4, 4) withBytes:&total length:4];
    return result;
}

static NSData *HDBookmarkForPath(NSString *path, NSString **outError)
{
    NSError *bookmarkError = nil;
    NSData *bookmark = [[NSURL fileURLWithPath:path] bookmarkDataWithOptions:0
                                       includingResourceValuesForKeys:nil
                                                        relativeToURL:nil
                                                              error:&bookmarkError];
    if (!bookmark.length && outError)
        *outError = [NSString stringWithFormat:@"%@ %ld", bookmarkError.domain, (long)bookmarkError.code];
    return bookmark;
}

static BOOL HDResolve(NSData *bookmark, NSString **outPath, NSData **outScope, NSError **error);
static int64_t HDConsume(NSData *scope);

#pragma mark - carrier

static NSData *gCarrierBookmark;
static NSString *gCarrierBlob;
static NSString *gCarrierDomain;

/// Every path worth asking for a bookmark: the two iCloud Drive spellings and
/// every child of Mobile Documents (a provider directory per app that keeps
/// one). Without iCloud Drive the first two are absent on many devices, which
/// is the state the 0.1.0 log showed.
static NSArray<NSString *> *HDCarrierCandidates(void)
{
    NSMutableArray<NSString *> *candidates = [NSMutableArray arrayWithObjects:kHDCarrierKey, kHDCarrierParent, nil];
    NSError *listError = nil;
    NSArray<NSString *> *children = [NSFileManager.defaultManager contentsOfDirectoryAtPath:kHDCarrierParent
                                                                                     error:&listError];
    for (NSString *child in children) {
        if ([child hasPrefix:@"."]) continue;
        NSString *path = [kHDCarrierParent stringByAppendingPathComponent:child];
        if (![candidates containsObject:path]) [candidates addObject:path];
    }
    return candidates;
}

/// A file in our own container can carry a FileProvider identifier on some
/// releases: the Files app presents it through LocalStorage, so a bookmark of
/// it is worth one look before giving up on a device without iCloud Drive.
static NSArray<NSString *> *HDCarrierProbeFiles(void)
{
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    for (NSString *dir in @[documents ?: @"", NSTemporaryDirectory() ?: @""]) {
        if (!dir.length) continue;
        NSString *probe = [dir stringByAppendingPathComponent:@".hd-carrier-probe"];
        if (![NSFileManager.defaultManager fileExistsAtPath:probe])
            [NSFileManager.defaultManager createFileAtPath:probe contents:[NSData data] attributes:nil];
        if ([NSFileManager.defaultManager fileExistsAtPath:probe]) [paths addObject:probe];
    }
    return paths;
}

static void HDLogCarrierState(NSString *line)
{
    if ([line isEqualToString:gCarrierLastLog ?: @""]) return;
    gCarrierLastLog = line;
    E(@"engine: carrier: %@", line);
}

static BOOL HDEnsureCarrier(NSError **error)
{
    NSRecursiveLock *lock = EngineLock();
    [lock lock];
    if (gCarrierBookmark) { [lock unlock]; return YES; }
    if (gCarrierFailure && CFAbsoluteTimeGetCurrent() < gCarrierRetryAt) {
        NSString *reason = gCarrierFailure;
        [lock unlock];
        if (error)
            *error = [NSError errorWithDomain:@"HDEngine" code:10 userInfo:@{NSLocalizedDescriptionKey: reason}];
        return NO;
    }

    // blobswap's bootstrap (rooootdev/blobswap): the *parent* directory is
    // bookmarkable even when the child is not, and consuming the parent's
    // scope is what lets the child be bookmarked at all. That is exactly the
    // NSCocoaError 260 the 0.1.0 log showed.
    int64_t bootstrapHandle = -1;
    {
        NSString *bootstrapError = nil;
        NSData *parentBookmark = HDBookmarkForPath(kHDCarrierParent, &bootstrapError);
        if (parentBookmark.length) {
            NSString *resolved = nil;
            NSData *parentScope = nil;
            NSError *resolveError = nil;
            if (HDResolve(parentBookmark, &resolved, &parentScope, &resolveError)) {
                bootstrapHandle = HDConsume(parentScope);
                E(@"engine: carrier bootstrap via %@ -> handle %lld", kHDCarrierParent, (long long)bootstrapHandle);
            } else {
                E(@"engine: carrier bootstrap resolve failed: %@", resolveError.localizedDescription ?: @"?");
            }
        } else {
            E(@"engine: carrier bootstrap %@ -> no bookmark (%@)", kHDCarrierParent, bootstrapError ?: @"?");
        }
    }

    NSMutableArray<NSString *> *notes = [NSMutableArray array];
    NSMutableArray<NSString *> *candidates = [HDCarrierCandidates() mutableCopy];
    [candidates addObjectsFromArray:HDCarrierProbeFiles()];
    for (NSString *candidate in candidates) {
        NSString *bookmarkError = nil;
        NSData *bookmark = HDBookmarkForPath(candidate, &bookmarkError);
        if (!bookmark) {
            [notes addObject:[NSString stringWithFormat:@"%@: %@", candidate, bookmarkError ?: @"no bookmark"]];
            continue;
        }
        NSData *record = HDRecordFor(bookmark, kHDBookmarkFPIdentifier, NULL);
        NSString *identifier = record ? [[NSString alloc] initWithData:record encoding:NSUTF8StringEncoding] : nil;
        NSArray<NSString *> *parts = [identifier componentsSeparatedByString:@"/"];
        if (parts.count < 4 || !parts[1].length) {
            [notes addObject:[NSString stringWithFormat:@"%@: bookmark has no FileProvider identifier", candidate]];
            continue;
        }
        if (bootstrapHandle >= 0) HDEngineRelease(bootstrapHandle);
        gCarrierBookmark = bookmark;
        gCarrierBlob = parts[1];
        gCarrierDomain = parts[3];
        gCarrierFailure = nil;
            HDLogCarrierState([NSString stringWithFormat:@"using %@ (domain %@)", candidate, gCarrierDomain]);
        [lock unlock];
        return YES;
    }

    // Nothing on this device carries an fp: identifier. A bookmark with the
    // identifier rebuilt by hand would still fail to resolve (the daemon parses
    // a real bookmark into a URL first), so this is a hard stop with the reason.
    if (bootstrapHandle >= 0) HDEngineRelease(bootstrapHandle);
    NSString *reason = [NSString stringWithFormat:
        @"no FileProvider bookmark on this device: %@", [notes componentsJoinedByString:@"; "]];
    gCarrierFailure = reason;
    gCarrierRetryAt = CFAbsoluteTimeGetCurrent() + 30;   // retry after the user turns iCloud Drive on
    HDLogCarrierState(reason);
    [lock unlock];
    if (error)
        *error = [NSError errorWithDomain:@"HDEngine" code:10 userInfo:@{NSLocalizedDescriptionKey: reason}];
    return NO;
}

BOOL HDEngineCarrierReady(void)
{
    NSError *ignored = nil;
    return HDEnsureCarrier(&ignored);
}

NSString *HDEngineCarrierDescription(void)
{
    NSRecursiveLock *lock = EngineLock();
    [lock lock];
    NSString *text = nil;
    if (gCarrierBlob) text = [NSString stringWithFormat:@"bookmark blob starting %@", [gCarrierBlob substringToIndex:MIN((NSUInteger)8, gCarrierBlob.length)]];
    else if (gCarrierFailure) text = gCarrierFailure;
    [lock unlock];
    return text ?: @"not asked yet";
}

#pragma mark - forging and resolving

/// `domain` nil reuses the carrier's domain; @"" is a real empty domain and
/// serializes as "provider//item".
static NSData *HDForge(NSString *provider, NSString *domain, NSString *item, NSError **error)
{
    NSString *carrierError = nil;
    if (!HDEnsureCarrier(error)) return nil;
    NSString *effectiveDomain = domain ?: gCarrierDomain;
    NSString *identifier = [NSString stringWithFormat:@"fp:/%@/%@/%@/%@",
                            gCarrierBlob, provider, effectiveDomain, item];
    NSString *rebuildError = nil;
    NSData *forged = HDRebuildWithKey(gCarrierBookmark, kHDBookmarkFPIdentifier,
                                      [identifier dataUsingEncoding:NSUTF8StringEncoding],
                                      kHDBookmarkTypeString, &rebuildError);
    if (!forged && error) {
        *error = [NSError errorWithDomain:@"HDEngine" code:11
                                 userInfo:@{NSLocalizedDescriptionKey: rebuildError ?: carrierError ?: @"could not forge the bookmark"}];
    }
    return forged;
}

/// One synchronous resolveBookmarkData round trip. On YES, *outScope holds the
/// FPSandboxingURLWrapper's `scope` (the minted token) and *outPath what iOS
/// resolved.
static BOOL HDResolve(NSData *bookmark, NSString **outPath, NSData **outScope, NSError **error)
{
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    __block NSData *scope = nil;
    __block NSString *resolved = nil;
    __block NSString *failure = nil;
    [(id<HDVoiceShortcuts>)gProxy resolveBookmarkData:bookmark
                                           completion:^(id wrapper, NSData *__unused returnedBookmark, NSError *daemonError) {
        if (wrapper) {
            @try {
                scope = [wrapper valueForKey:@"scope"];
                resolved = [[wrapper valueForKey:@"url"] path];
            } @catch (NSException *exception) {
                failure = exception.reason;
            }
        }
        if (daemonError)
            failure = [NSString stringWithFormat:@"%@ %ld %@", daemonError.domain, (long)daemonError.code,
                       daemonError.localizedDescription ?: @""];
        dispatch_semaphore_signal(semaphore);
    }];
    if (dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(kHDReplyTimeout * NSEC_PER_SEC))) != 0)
        failure = @"no reply within 8 s";
    if (outPath) *outPath = resolved;
    if (outScope) *outScope = scope;
    if (!scope.length) {
        if (error)
            *error = [NSError errorWithDomain:@"HDEngine" code:12
                                     userInfo:@{NSLocalizedDescriptionKey: failure ?: @"the daemon returned no sandbox token"}];
        return NO;
    }
    return YES;
}

static int64_t HDConsume(NSData *scope)
{
    if (!scope.length) return -1;
    HDLoadSandbox();
    if (!gConsume) return -1;
    NSMutableData *terminated = [scope mutableCopy];
    char nul = 0;
    [terminated appendBytes:&nul length:1];
    return gConsume((const char *)terminated.bytes);
}

#pragma mark - path to item

static NSString *HDDots(NSUInteger count)
{
    NSMutableString *dots = [NSMutableString string];
    for (NSUInteger i = 0; i < count; i++) [dots appendString:@"../"];
    return dots;
}

/// Every item worth trying for a path, most specific first.
///
/// The item is relative to the directory the carrier bookmark resolves to —
/// on the 0.2.x device that is
/// `/private/var/mobile/Containers/Shared/AppGroup/<uuid>/File Provider Storage`,
/// five levels under `/private/var/mobile`. The proven routes freeze that
/// depth (four for Containers, five for Media); the generic candidates then
/// climb to `/private/var/mobile` (or `/private/var`) and walk down, so any
/// mobile-owned path is reachable, not only those two trees.
NSArray<NSString *> *HDEnginePhotosItemsForPath(NSString *canonicalPath)
{
    NSString *path = HDCanonicalPath(canonicalPath);
    if (![path hasPrefix:@"/private/var/mobile"]) return @[];
    NSString *relative = [path substringFromIndex:@"/private/var/mobile".length];
    if ([relative hasPrefix:@"/"]) relative = [relative substringFromIndex:1];
    NSMutableArray<NSString *> *items = [NSMutableArray array];

    BOOL (^under)(NSString *, NSString *) = ^BOOL(NSString *candidate, NSString *root) {
        return [candidate isEqualToString:root] || [candidate hasPrefix:[root stringByAppendingString:@"/"]];
    };
    if (under(path, kHDContainersRoot)) {
        NSString *rest = [path substringFromIndex:kHDContainersRoot.length];
        if ([rest hasPrefix:@"/"]) rest = [rest substringFromIndex:1];
        NSString *item = [@"../../../../" stringByAppendingString:rest];
        while ([item hasSuffix:@"/"] && item.length > 1) item = [item substringToIndex:item.length - 1];
        [items addObject:item];
    }
    if (under(path, kHDMediaRoot)) {
        NSString *rest = [path substringFromIndex:kHDMediaRoot.length];
        if ([rest hasPrefix:@"/"]) rest = [rest substringFromIndex:1];
        NSString *item = [@"../../../../../Media" stringByAppendingString:rest.length ? [@"/" stringByAppendingString:rest] : @""];
        [items addObject:item];
    }
    // Generic: climb to /private/var/mobile (depth 5 on the current carrier),
    // with the neighbouring depths as fallbacks so another carrier layout
    // still works.
    for (NSNumber *depth in @[@5, @4, @6, @3, @7]) {
        NSString *item = [HDDots(depth.unsignedIntegerValue) stringByAppendingString:relative];
        while ([item hasSuffix:@"/"] && item.length > 1) item = [item substringToIndex:item.length - 1];
        if (![items containsObject:item]) [items addObject:item];
    }
    return items;
}

NSString *HDEnginePhotosItemForPath(NSString *canonicalPath)
{
    return HDEnginePhotosItemsForPath(canonicalPath).firstObject;
}

NSArray<NSString *> *HDEngineItemsForPath(NSString *canonicalPath)
{
    return HDEnginePhotosItemsForPath(canonicalPath) ?: @[];
}

BOOL HDEngineProbeItem(NSString *item, NSString **resolved, NSString **covered,
                       int64_t *handle, NSError **error)
{
    if (resolved) *resolved = nil;
    if (covered) *covered = nil;
    if (handle) *handle = -1;
    if (!HDEngineConnect(error)) return NO;
    if (!HDEnsureCarrier(error)) return NO;
    NSError *forgeError = nil;
    NSData *forged = HDForge(kHDPhotosProvider, @"", item, &forgeError);
    if (!forged) { if (error) *error = forgeError; return NO; }
    NSString *returned = nil;
    NSData *scope = nil;
    NSError *resolveError = nil;
    if (!HDResolve(forged, &returned, &scope, &resolveError)) {
        if (error) *error = resolveError;
        return NO;
    }
    if (resolved) *resolved = returned;
    if (covered) *covered = HDTokenCoveredPath(scope);
    int64_t consumed = HDConsume(scope);
    if (handle) *handle = consumed;
    if (consumed < 0) {
        if (error) *error = [NSError errorWithDomain:@"HDEngine" code:15
                                            userInfo:@{NSLocalizedDescriptionKey: @"sandbox_extension_consume refused"}];
        return NO;
    }
    return YES;
}

#pragma mark - fsgetpath

// libsystem's own entry point: the same call the PoC makes through syscall(2),
// without the deprecated trampoline.
extern long fsgetpath(char *buffer, size_t length, fsid_t *fsid, uint64_t objid);

long HDEngineFsGetPath(char *buffer, size_t length, fsid_t fsid, uint64_t objid)
{
    return fsgetpath(buffer, length, &fsid, objid);
}

static fsid_t HDDataVolumeID(void)
{
    struct statfs stats;
    if (statfs("/private/var", &stats) == 0) return stats.f_fsid;
    return (fsid_t){0};
}

static NSMutableDictionary<NSNumber *, NSString *> *gInodeMap;
static NSMutableDictionary<NSString *, NSNumber *> *gPathMap;

static void HDRememberPath(NSString *path, unsigned long long inode)
{
    if (!path.length || !inode) return;
    if (!gInodeMap) { gInodeMap = [NSMutableDictionary new]; gPathMap = [NSMutableDictionary new]; }
    gInodeMap[@(inode)] = path;
    gPathMap[path] = @(inode);
}

NSArray<NSDictionary<NSString *, id> *> *HDEngineSweep(NSString *prefix, uint64_t maxInode, double seconds)
{
    NSString *canonical = HDCanonicalPath(prefix);
    fsid_t fsid = HDDataVolumeID();
    NSMutableArray<NSDictionary<NSString *, id> *> *paths = [NSMutableArray array];
    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    char buffer[PATH_MAX];
    for (uint64_t inode = 1; inode <= maxInode; inode++) {
        if ((inode & 0x3fff) == 0 && CFAbsoluteTimeGetCurrent() - started > seconds) {
            E(@"engine: sweep stopped after %.1f s at id %llu (%lu paths)", CFAbsoluteTimeGetCurrent() - started,
              inode, (unsigned long)paths.count);
            break;
        }
        if (HDEngineFsGetPath(buffer, sizeof(buffer), fsid, inode) <= 0) continue;
        NSString *path = @(buffer);
        if (!path.length) continue;
        if (![path isEqualToString:canonical] && ![path hasPrefix:[canonical stringByAppendingString:@"/"]])
            continue;
        [paths addObject:@{ @"path": path, @"ino": @(inode) }];
        HDRememberPath(path, inode);
    }
    return paths;
}

// A targeted pass: fsgetpath every id and compare the returned path, keeping
// nothing but a hit. The full sweep below materialises every path under a root
// and is the wrong shape for one lookup under /var/mobile (a million entries).
static unsigned long long HDScanForInode(NSString *path, uint64_t maxInode, double seconds)
{
    if (gPathMap[path]) return gPathMap[path].unsignedLongLongValue;
    fsid_t fsid = HDDataVolumeID();
    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    char buffer[PATH_MAX];
    for (uint64_t inode = 1; inode <= maxInode; inode++) {
        if ((inode & 0x3fff) == 0 && CFAbsoluteTimeGetCurrent() - started > seconds) {
            E(@"engine: inode lookup for %@ stopped after %.1f s at id %llu", path,
              CFAbsoluteTimeGetCurrent() - started, inode);
            break;
        }
        if (HDEngineFsGetPath(buffer, sizeof(buffer), fsid, inode) <= 0) continue;
        if (strcmp(buffer, path.fileSystemRepresentation) != 0) continue;
        HDRememberPath(path, inode);
        return inode;
    }
    return 0;
}

static unsigned long long HDLookupInode(NSString *path)
{
    if (gPathMap[path]) return gPathMap[path].unsignedLongLongValue;
    return HDScanForInode(path, 4000000, 20);
}

/// readdir carries the inode, and the parent can be opened once its token is
/// held. This is what names a child the sandbox refuses to lstat, such as
/// /private/var/mobile/Library/SMS.
static unsigned long long HDInodeFromParentListing(NSString *path)
{
    unsigned long long found = 0;
    NSString *parent = path.stringByDeletingLastPathComponent;
    NSString *name = path.lastPathComponent;
    if (!parent.length || !name.length) return 0;
    DIR *dir = opendir(parent.fileSystemRepresentation);
    if (!dir) return 0;
    struct dirent *entry;
    while ((entry = readdir(dir))) {
        if (strcmp(entry->d_name, name.fileSystemRepresentation) != 0) continue;
        found = (unsigned long long)entry->d_ino;
        break;
    }
    closedir(dir);
    return found;
}

unsigned long long HDEngineInodeForPath(NSString *path)
{
    struct stat stats;
    if (lstat(path.fileSystemRepresentation, &stats) == 0) {
        HDRememberPath(path, (unsigned long long)stats.st_ino);
        return (unsigned long long)stats.st_ino;
    }
    NSString *canonical = HDCanonicalPath(path);
    unsigned long long listed = HDInodeFromParentListing(canonical);
    if (listed) {
        HDRememberPath(canonical, listed);
        return listed;
    }
    return HDLookupInode(canonical);
}

#pragma mark - grants

BOOL HDEngineProbe(NSString *path, int *statErrno, int *openErrno)
{
    // `open` decides. `stat` is metadata and is allowed on paths whose
    // contents stay refused — /private/var/mobile/Downloads answers stat,
    // fails open with EPERM, and a stat-based probe granted it by mistake.
    struct stat st;
    int statError = 0;
    if (stat(path.fileSystemRepresentation, &st) != 0) statError = errno;
    if (statErrno) *statErrno = statError;
    int openError = 0;
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd >= 0) close(fd);
    else openError = errno;
    if (openErrno) *openErrno = openError;
    if (openError == EPERM) return NO;
    if (fd >= 0) return YES;
    return statError != EPERM;
}

BOOL HDEngineOpens(NSString *path)
{
    return HDEngineProbe(path, NULL, NULL);
}

void HDEngineRelease(int64_t handle)
{
    HDLoadSandbox();
    if (gRelease && handle >= 0) gRelease(handle);
}

HDGrant *HDEngineGrantInode(unsigned long long inode, NSError **error)
{
    if (!HDEngineConnect(error)) return nil;
    if (!HDEnsureCarrier(error)) return nil;
    NSString *item = [NSString stringWithFormat:@"fid=%llu", inode];
    NSError *forgeError = nil;
    NSData *forged = HDForge(kHDLocalStorageProvider, @"", item, &forgeError);
    if (!forged) { if (error) *error = forgeError; return nil; }
    NSString *resolved = nil;
    NSData *scope = nil;
    NSError *resolveError = nil;
    if (!HDResolve(forged, &resolved, &scope, &resolveError)) {
        if (error) *error = resolveError;
        return nil;
    }
    int64_t handle = HDConsume(scope);
    if (handle < 0) {
        if (error) *error = [NSError errorWithDomain:@"HDEngine" code:15
                                            userInfo:@{NSLocalizedDescriptionKey: @"sandbox_extension_consume refused"}];
        return nil;
    }
    HDGrant *grant = [HDGrant new];
    grant.handle = handle;
    grant.route = HDGrantRouteInode;
    grant.resolvedPath = resolved ?: @"";
    grant.tokenClass = HDTokenClass(scope);
    grant.tokenBytes = scope.length;
    grant.coveredPath = HDTokenCoveredPath(scope);
    return grant;
}

HDGrant *HDEngineGrant(NSString *path, NSError **error)
{
    if (!path.length) {
        if (error)
            *error = [NSError errorWithDomain:@"HDEngine" code:20
                                     userInfo:@{NSLocalizedDescriptionKey: @"empty path"}];
        return nil;
    }
    if (!HDEngineConnect(error)) return nil;
    // The forge needs a blob; without one every route below is dead, and the
    // inode route costs a 20 s sweep per path.
    if (!HDEnsureCarrier(error)) return nil;

    NSString *canonical = HDCanonicalPath(path);
    // The token is issued for mobile-owned paths. /var/containers (root-owned)
    // is outside that tree, and every attempt on it used to cost a 20 s inode
    // sweep before LocalStorage answered "file does not exist". Nothing there
    // will ever open, so say so before spending anything.
    // The traversal route only reaches /private/var/mobile; the inode route
    // (LocalStorage fid=) also answers for the rest of /private/var, which is
    // where symlinks such as tmp and Downloads point. Anything above that is
    // never granted.
    if (![canonical hasPrefix:@"/private/var/"]) {
        if (error)
            *error = [NSError errorWithDomain:@"HDEngine" code:22
                                     userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:
                                         @"%@ is outside /private/var", canonical]}];
        return nil;
    }
    NSArray<NSString *> *traversalItems = HDEnginePhotosItemsForPath(canonical);
    NSMutableArray<NSArray *> *attempts = [NSMutableArray array];
    // The mobile root and its direct children are the paths where the
    // traversal always answers 4101 (the provider will not leave
    // Containers/Media); the inode route is the one that can succeed, so ask it
    // first instead of spending five XPC round trips on 4101 each time.
    BOOL topLevelChild = NO;
    NSString *prefix = @"/private/var/mobile/";
    if ([canonical hasPrefix:prefix]) {
        NSString *rest = [canonical substringFromIndex:prefix.length];
        topLevelChild = rest.length && ![rest containsString:@"/"];
    }
    if ([canonical isEqualToString:@"/private/var/mobile"] || topLevelChild) {
        unsigned long long rootInode = HDEngineInodeForPath(canonical);
        if (rootInode) [attempts addObject:@[ @(HDGrantRouteInode), [NSString stringWithFormat:@"fid=%llu", rootInode] ]];
    }
    for (NSString *item in traversalItems) [attempts addObject:@[ @(HDGrantRouteTraversal), item ]];
    unsigned long long inode = HDEngineInodeForPath(canonical);
    if (inode) [attempts addObject:@[ @(HDGrantRouteInode), [NSString stringWithFormat:@"fid=%llu", inode] ]];
    if (!attempts.count) {
        if (error)
            *error = [NSError errorWithDomain:@"HDEngine" code:21
                                     userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:
                                         @"%@ is outside the engine's reach (Containers, Media and mobile-owned Library)", canonical]}];
        return nil;
    }

    NSError *lastError = nil;
    for (NSArray *attempt in attempts) {
        HDGrantRoute route = [attempt[0] integerValue];
        NSString *item = attempt[1];
        NSString *provider = route == HDGrantRouteTraversal ? kHDPhotosProvider : kHDLocalStorageProvider;
        NSError *forgeError = nil;
        NSData *forged = HDForge(provider, @"", item, &forgeError);
        if (!forged) { lastError = forgeError; continue; }

        NSString *resolved = nil;
        NSData *scope = nil;
        NSError *resolveError = nil;
        if (!HDResolve(forged, &resolved, &scope, &resolveError)) {
            E(@"engine: %@ -> %@ (%@)", item, resolveError.localizedDescription ?: @"refused",
              HDTokenClass(scope) ?: @"no token");
            lastError = resolveError;
            continue;
        }
        int64_t handle = HDConsume(scope);
        E(@"engine: item=%@ stage=consume handle=%lld class=%@ bytes=%lu resolved=%@ covered=%@",
          item, (long long)handle, HDTokenClass(scope), (unsigned long)scope.length,
          resolved ?: @"?", HDTokenCoveredPath(scope) ?: @"?");
        if (handle < 0) {
            lastError = [NSError errorWithDomain:@"HDEngine" code:13
                                        userInfo:@{NSLocalizedDescriptionKey: @"sandbox_extension_consume refused"}];
            continue;
        }
        int statErrno = 0, openErrno = 0;
        if (!HDEngineProbe(canonical, &statErrno, &openErrno)) {
            E(@"engine: item=%@ stage=verify statErrno=%d openErrno=%d resolved=%@ covered=%@; released",
              item, statErrno, openErrno, resolved ?: @"?", HDTokenCoveredPath(scope) ?: @"?");
            HDEngineRelease(handle);
            lastError = [NSError errorWithDomain:@"HDEngine" code:14
                                        userInfo:@{NSLocalizedDescriptionKey: @"token consumed but the path stays closed"}];
            continue;
        }
        HDGrant *grant = [HDGrant new];
        grant.handle = handle;
        grant.route = route;
        grant.resolvedPath = resolved ?: canonical;
        grant.tokenClass = HDTokenClass(scope);
        grant.tokenBytes = scope.length;
        grant.coveredPath = HDTokenCoveredPath(scope);
        return grant;
    }
    if (error) *error = lastError;
    return nil;
}
