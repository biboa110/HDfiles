//
//  HDEngine.h
//  HD Files
//
//  The sandbox engine: hotd0g by lostfnm, https://github.com/lostfnm/hotd0g,
//  GPL-3.0-or-later. This port is GPL-3.0-or-later as well.
//
//  What it does: siriactionsd vends com.apple.siri.VoiceShortcuts.xpc and
//  resolves caller-supplied bookmarks through -[VCVoiceShortcutManager
//  AccessWrapper resolveBookmarkData:completion:] without consulting the
//  VCAccessSpecifier that gates every other bookmark method. The FileProvider
//  identifier inside a bookmark is not integrity-checked on that path either,
//  so a real identifier is swapped for a forged one:
//
//    fp:/<real blob>/com.apple.mobileslideshow.PhotosFileProvider//<item>
//    fp:/<real blob>/com.apple.FileProvider.LocalStorage//fid=<inode>
//
//  PhotosFileProvider walks out of its own tree on "..", which reaches
//  /private/var/mobile/Containers and /private/var/mobile/Media; LocalStorage
//  resolves an inode directly, which reaches /private/var/mobile/Library.
//  The daemon hands back an FPSandboxingURLWrapper whose `scope` is a minted
//  sandbox extension token; consuming it opens the path for this process.
//
//  No App Group, no containermanagerd query, no Library/Caches swap, no
//  symlink. Grants are per path and revocable one by one.
//

#import <Foundation/Foundation.h>
#import <sys/mount.h>
#import <sys/stat.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, HDGrantRoute) {
    HDGrantRouteNone = 0,
    HDGrantRouteTraversal,   // PhotosFileProvider item, reached by ".."
    HDGrantRouteInode,       // LocalStorage item, "fid=<inode>"
};

// One successful grant. `handle` is the consumed sandbox extension and must be
// released with HDEngineRelease when the path is no longer needed.
@interface HDGrant : NSObject
@property (nonatomic) int64_t handle;
@property (nonatomic) HDGrantRoute route;
@property (nonatomic, copy) NSString *resolvedPath;   // what the daemon returned
@property (nonatomic, copy) NSString *coveredPath;    // the path inside the token
@property (nonatomic, copy) NSString *tokenClass;
@property (nonatomic) NSUInteger tokenBytes;
@end

// Engine log lines. Set once from the access layer's log.
void HDEngineSetLog(void (^_Nullable logger)(NSString *line));

// Connects to the daemon and proves it answers. Idempotent; an existing live
// connection is reused. NO with *error when the daemon does not reply.
BOOL HDEngineConnect(NSError *_Nullable *_Nullable error);
BOOL HDEngineIsConnected(void);

// Drops the connection (and forgets the carrier bookmark). Handles already
// consumed stay valid until released; paths already granted stay open.
void HDEngineReset(void);

// Asks for access to `path` and consumes the token. Returns nil with *error on
// refusal. The caller owns the handle.
HDGrant *_Nullable HDEngineGrant(NSString *path, NSError *_Nullable *_Nullable error);

void HDEngineRelease(int64_t handle);

// A raw LocalStorage `fid=<inode>` grant, without any path policy: it is the
// only way to ask what the daemon thinks an inode is. Used by the diagnostics
// screen; the normal file layer never calls it.
HDGrant *_Nullable HDEngineGrantInode(unsigned long long inode, NSError *_Nullable *_Nullable error);

// Whether the path is openable right now (a sandbox denial is EPERM).
BOOL HDEngineOpens(NSString *path);

// Same probe, with the errno of each step for the Log: statErrno / openErrno
// are set even on success (to 0).
BOOL HDEngineProbe(NSString *path, int *_Nullable statErrno, int *_Nullable openErrno);

// The blob every forge is built on. Ready = a real FileProvider bookmark was
// found (iCloud Drive, a third-party provider, or the app's own probe file).
// The description names the source or the reason none was found.
BOOL HDEngineCarrierReady(void);
NSString *HDEngineCarrierDescription(void);

// The inode for a path: lstat, then a remembered sweep, then a bounded sweep
// of the data volume. 0 when it cannot be named.
unsigned long long HDEngineInodeForPath(NSString *path);

// fsgetpath: path for <fsid, objid>. Negative on failure, like the syscall.
long HDEngineFsGetPath(char *buffer, size_t length, fsid_t fsid, uint64_t objid);

// Every path under `prefix` that fsgetpath resolves within `maxInode`, as
// @{ @"path": NSString, @"ino": NSNumber }. Bounded by `seconds`.
NSArray<NSDictionary<NSString *, id> *> *_Nullable HDEngineSweep(NSString *prefix,
                                                                uint64_t maxInode,
                                                                double seconds);

// The items a path maps to, for tests and for the Log. Nil when the path is
// outside the two trees PhotosFileProvider can walk into.
NSString *_Nullable HDEnginePhotosItemForPath(NSString *canonicalPath);

// Every candidate item for a path (the specific routes first, then the generic
// climbs), and a raw attempt of one item: token issued, what it covers, and
// what the daemon returned. Diagnostics only; no policy, no caching.
NSArray<NSString *> *HDEngineItemsForPath(NSString *canonicalPath);
BOOL HDEngineProbeItem(NSString *item, NSString *_Nullable *_Nullable resolved,
                       NSString *_Nullable *_Nullable covered,
                       int64_t *_Nullable handle, NSError *_Nullable *_Nullable error);

NS_ASSUME_NONNULL_END
