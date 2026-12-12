// Portable implementation helpers for HDAccess; no privileged access is performed here.
#ifndef HD_ACCESS_SAFETY_H
#define HD_ACCESS_SAFETY_H
#import <Foundation/Foundation.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

static inline BOOL HDSameObject(const struct stat *a, const struct stat *b)
{
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino;
}

// Only Apple's documented /var alias is allowed. Do not standardize away '..'
// before walking: every actual ancestor must be opened without following links.
static inline NSString *HDCanonicalVarPath(NSString *path)
{
    if ([path isEqualToString:@"/var"] || [path hasPrefix:@"/var/"])
        return [@"/private" stringByAppendingString:path];
    return path;
}

static inline int HDOpenDirectoryNoLinksFlags(NSString *path, int flags)
{
    path = HDCanonicalVarPath(path);
    if (![path hasPrefix:@"/"] || [path rangeOfString:@"\0"].location != NSNotFound) { errno = EINVAL; return -1; }
    // Ancestors need traversal, not enumeration. A file/folder-specific sandbox
    // extension need not grant read-directory rights on all container parents.
    int fd = open("/", O_SEARCH | O_CLOEXEC);
    if (fd < 0) return -1;
    for (NSString *part in [path componentsSeparatedByString:@"/"]) {
        if (!part.length) continue;
        if ([part isEqualToString:@"."] || [part isEqualToString:@".."]) { close(fd); errno = EINVAL; return -1; }
        int next = openat(fd, part.fileSystemRepresentation, O_SEARCH | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
        int err = errno;
        close(fd);
        if (next < 0) { errno = err; return -1; }
        fd = next;
    }
    if (flags == O_SEARCH) return fd;
    int result = openat(fd, ".", flags | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    int err = errno;
    close(fd);
    if (result < 0) errno = err;
    return result;
}

static inline int HDOpenDirectoryNoLinks(NSString *path)
{
    return HDOpenDirectoryNoLinksFlags(path, O_RDONLY);
}

static inline BOOL HDSyncDirectory(int fd)
{
    int readable = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (readable < 0) return NO;
    BOOL ok = fsync(readable) == 0;
    int err = errno;
    if (close(readable) != 0 && ok) { ok = NO; err = errno; }
    if (!ok) errno = err;
    return ok;
}

static inline int HDOpenRegularAt(int parent, const char *name, int flags, mode_t mode)
{
    // Never allow truncation before the file type has been verified.
    if (flags & O_TRUNC) { errno = EINVAL; return -1; }
    struct stat entry;
    if (fstatat(parent, name, &entry, AT_SYMLINK_NOFOLLOW) == 0) {
        if (!S_ISREG(entry.st_mode)) { errno = EINVAL; return -1; }
    } else if (errno != ENOENT || !(flags & O_CREAT)) return -1;
    int fd = openat(parent, name, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode);
    if (fd < 0) return -1;
    struct stat st = {0};
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        int err = errno;
        if (!S_ISREG(st.st_mode)) err = EINVAL;
        close(fd); errno = err; return -1;
    }
    return fd;
}

static inline BOOL HDWriteBytes(int fd, NSData *data)
{
    const uint8_t *bytes = data.bytes;
    size_t done = 0;
    while (done < data.length) {
        ssize_t n = write(fd, bytes + done, data.length - done);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { if (n == 0) errno = EIO; return NO; }
        done += (size_t)n;
    }
    return fsync(fd) == 0;
}

// The newest version named by the AltStore source (source.json): the first
// app's newest entry, "versions"[0]."version" (the format the source is
// published in), or its own "version" where a source has that instead. A
// short string; nil for anything else.
static inline NSString *HDUpdateVersionInSource(NSData *data)
{
    if (!data.length) return nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    id apps = [json isKindOfClass:NSDictionary.class] ? json[@"apps"] : nil;
    id app = [apps isKindOfClass:NSArray.class] && [apps count] ? [apps firstObject] : nil;
    if (![app isKindOfClass:NSDictionary.class]) return nil;
    id versions = app[@"versions"];
    id newest = [versions isKindOfClass:NSArray.class] && [versions count] ? [versions firstObject] : nil;
    id version = [newest isKindOfClass:NSDictionary.class] ? newest[@"version"] : nil;
    if (![version isKindOfClass:NSString.class]) version = app[@"version"];
    if (![version isKindOfClass:NSString.class] || ![version length] || [version length] > 20) return nil;
    return version;
}

// "0.9.20" is newer than "0.9.9": the parts compare as numbers.
static inline BOOL HDVersionIsNewer(NSString *candidate, NSString *mine)
{
    return candidate.length && [candidate compare:mine options:NSNumericSearch] == NSOrderedDescending;
}

// Importing with "Keep Both": the name a -wal/-shm/-journal file must take
// when its database (same import, set `base`) was imported as `movedName`
// instead ("db.sqlite" -> "db 2.sqlite" gives "db 2.sqlite-wal"). nil when
// `name` is the database itself or the database kept its name: then `name`
// is used as it is.
static inline NSString *HDSQLiteCompanionNameForMoved(NSString *name, NSString *base, NSString *movedName)
{
    if (!movedName.length || !base.length || name.length <= base.length) return nil;
    if ([[name substringToIndex:base.length] caseInsensitiveCompare:base] != NSOrderedSame) return nil;
    return [movedName stringByAppendingString:[name substringFromIndex:base.length]];
}

// Up to `samples` indexes spread over `count` items, each once, in order
// (2 of 2 gives 0 and 1; 3 of 10 gives 0, 3 and 6).
static inline NSArray<NSNumber *> *HDSpreadSampleIndexes(NSUInteger count, NSUInteger samples)
{
    NSUInteger n = MIN(count, samples);
    NSMutableArray<NSNumber *> *indexes = [NSMutableArray arrayWithCapacity:n];
    for (NSUInteger i = 0; i < n; i++) [indexes addObject:@(i * count / n)];
    return indexes;
}

static inline BOOL HDAbsolutePathGrammar(NSString *path)
{
    if (![path hasPrefix:@"/"] || path.length < 2 || [path rangeOfString:@"\0"].location != NSNotFound) return NO;
    NSArray *parts = [path componentsSeparatedByString:@"/"];
    for (NSUInteger i = 1; i < parts.count; i++) {
        NSString *part = parts[i];
        if (!part.length || [part isEqualToString:@"."] || [part isEqualToString:@".."]) return NO;
    }
    return YES;
}

static inline int HDCreateDirectoriesNoLinksMode(NSString *path, mode_t mode)
{
    path = HDCanonicalVarPath(path);
    if (!HDAbsolutePathGrammar(path)) { errno = EINVAL; return -1; }
    int fd = open("/", O_SEARCH | O_CLOEXEC);
    if (fd < 0) return -1;
    for (NSString *part in [path componentsSeparatedByString:@"/"]) {
        if (!part.length) continue;
        int next = openat(fd, part.fileSystemRepresentation, O_SEARCH | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
        if (next < 0 && errno == ENOENT) {
            if (mkdirat(fd, part.fileSystemRepresentation, mode) != 0 && errno != EEXIST) { int err = errno; close(fd); errno = err; return -1; }
            if (!HDSyncDirectory(fd)) { int err = errno; close(fd); errno = err; return -1; }
            next = openat(fd, part.fileSystemRepresentation, O_SEARCH | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
        }
        int err = errno;
        close(fd);
        if (next < 0) { errno = err; return -1; }
        fd = next;
    }
    int result = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    int err = errno;
    close(fd);
    if (result < 0) errno = err;
    return result;
}

static inline int HDCreateDirectoriesNoLinks(NSString *path)
{
    return HDCreateDirectoriesNoLinksMode(path, 0700);
}

static inline BOOL HDBackupStampValid(NSString *stamp)
{
    if (stamp.length < 15) return NO;
    static NSCache<NSString *, NSNumber *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = 1024;
    });
    NSNumber *known = [cache objectForKey:stamp];
    if (known) return known.boolValue;

    // Recognize the historical second/millisecond stamps and the current
    // millisecond-counter format. No arbitrary directory can become a restore.
    NSString *pattern = @"^[0-9]{8}-[0-9]{6}(-[0-9]{3}(-[1-9][0-9]*)?)?$";
    NSRange match = [stamp rangeOfString:pattern options:NSRegularExpressionSearch];
    if (match.location != 0 || match.length != stamp.length) return NO;
    NSArray *parts = [stamp componentsSeparatedByString:@"-"];
    if (parts.count == 4) {
        uint64_t number = 0;
        for (NSUInteger i = 0; i < [parts[3] length]; i++) {
            unsigned digit = [parts[3] characterAtIndex:i] - '0';
            if (number > (UINT64_MAX - digit) / 10) return NO;
            number = number * 10 + digit;
        }
    }
    NSDateFormatter *fmt = [NSDateFormatter new];
    fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    fmt.calendar = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    fmt.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    fmt.lenient = NO;
    fmt.dateFormat = @"yyyyMMdd-HHmmss";
    NSString *datePart = [stamp substringToIndex:15];
    NSDate *date = [fmt dateFromString:datePart];
    BOOL valid = date && [[fmt stringFromDate:date] isEqualToString:datePart];
    [cache setObject:@(valid) forKey:stamp];
    return valid;
}

// One numeric field of a valid stamp (digits only, overflow already ruled out
// by HDBackupStampValid).
static inline uint64_t HDBackupStampField(NSString *part)
{
    uint64_t number = 0;
    for (NSUInteger i = 0; i < part.length; i++) number = number * 10 + (uint64_t)([part characterAtIndex:i] - '0');
    return number;
}

// Chronological order of backup unit names: date-time, then milliseconds,
// then the counter as a number ("-10" is newer than "-9"). A legacy stamp
// without milliseconds or counter sorts before one with them at the same
// prefix. Invalid names fall back to text order, after every valid stamp.
// The time is local wall-clock time: a later clock or time-zone rollback can
// still make a newer unit compare older (the format stores no offset).
static inline NSComparisonResult HDBackupStampCompare(NSString *a, NSString *b)
{
    BOOL validA = HDBackupStampValid(a), validB = HDBackupStampValid(b);
    if (!validA || !validB) {
        if (validA != validB) return validA ? NSOrderedAscending : NSOrderedDescending;
        return [a compare:b];
    }
    NSArray<NSString *> *pa = [a componentsSeparatedByString:@"-"], *pb = [b componentsSeparatedByString:@"-"];
    for (NSUInteger i = 0; i < MAX(pa.count, pb.count); i++) {
        if (i >= pa.count) return NSOrderedAscending;
        if (i >= pb.count) return NSOrderedDescending;
        uint64_t x = HDBackupStampField(pa[i]), y = HDBackupStampField(pb[i]);
        if (x != y) return x < y ? NSOrderedAscending : NSOrderedDescending;
    }
    return NSOrderedSame;
}
// iOS 27.2 replaced the container's identifier attribute with
// "com.apple.containermanager.identity", text lines such as
// "v: 01", "schema: 002", "uuid: …", "identifier: group.com.apple.newsd".
// Returns the identifier, or nil when the text has none or several.
static inline NSString *HDIdentityAttributeIdentifier(NSData *value)
{
    if (value.length == 0 || value.length > 4096) return nil;
    NSString *text = [[NSString alloc] initWithData:value encoding:NSUTF8StringEncoding];
    if (!text) return nil;
    NSString *found = nil;
    for (NSString *raw in [text componentsSeparatedByString:@"\n"]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (![line hasPrefix:@"identifier:"]) continue;
        NSString *ident = [[line substringFromIndex:11] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (!ident.length || [ident rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location != NSNotFound) return nil;
        if (found) return nil;
        found = ident;
    }
    return found;
}
// The App Group folder the container manager hands out tokens for. Inside
// LiveContainer, NSFileManager returns a stand-in under LiveContainer's own
// group (<real group>/LiveContainer/Data/AppGroup/<id>); the token is for the
// real group's Library/Caches, so swapping the stand-in never works (#65).
static inline NSString *HDGroupRootForPath(NSString *path)
{
    if (!path.length) return nil;
    NSRange lc = [path rangeOfString:@"/LiveContainer/Data/AppGroup/"];
    if (lc.location == NSNotFound) return path;
    NSString *real = [path substringToIndex:lc.location];
    // Only a container directly under Shared/AppGroup qualifies.
    NSString *parent = HDCanonicalVarPath(real.stringByDeletingLastPathComponent);
    if (![parent isEqualToString:@"/private/var/mobile/Containers/Shared/AppGroup"]) return path;
    return real;
}

#endif
