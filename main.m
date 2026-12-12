//
//  main.m
//  HD Files
//
//  File browser for iOS 15 to 27 that reaches other apps' containers through
//  the hotd0g sandbox escape by lostfnm, https://github.com/lostfnm/hotd0g,
//  GPL-3.0-or-later. This app is GPL-3.0-or-later as well (see LICENSE).
//
//  hotd0g: siriactionsd resolves caller-supplied bookmarks without the
//  VCAccessSpecifier check, and the FileProvider identifier inside a bookmark
//  is not integrity-checked on that path. A forged identifier reaches the
//  container tree through PhotosFileProvider's ".." walk, and any mobile-owned
//  inode through LocalStorage's "fid=" namespace.
//

#import <ImageIO/ImageIO.h>
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <sys/sysctl.h>
#include <dlfcn.h>
#import <sys/utsname.h>
#import "HDTextSupport.h"
#import "HDAccess.h"
#import "HDShortcuts.h"
#import "HDLaunchServices.h"
#import "HDUI.h"
#import "HDScanJournal.h"
#import "HDSharing.h"
#import "HDDir.h"
#import "HDApps.h"
#import "HDCache.h"
#import "HDCacheSafety.h"
#import "HDCore.h"
#import "HDAccessSafety.h"
#import <CommonCrypto/CommonDigest.h>
#import "HDPlistEditor.h"
#import "HDPlistEditorSupport.h"
#import "HDHexViewer.h"
#import "HDSQLiteViewer.h"
#import "HDHealth.h"
#import "HDSQLiteSave.h"
#import "HDTrash.h"
#import "HDArchive.h"
#import "HDWebServer.h"
#import "HDTheme.h"
#import "HDSyntax.h"
#import "HDMediaStream.h"
#import "HDInspector.h"
#import "HDCrash.h"
#import <AVKit/AVKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <sys/mount.h>

static BOOL hd_looks_like_uuid(NSString *name)
{
    return name.length == 36 && [[NSUUID alloc] initWithUUIDString:name] != nil;
}

static BOOL hd_regular_file_for_ui(NSString *path)
{
    struct stat st;
    if (!hd_stat(path, &st)) return NO;
    // Symbolic links are deliberately not followed: the file APIs use
    // O_NOFOLLOW and the UI must offer the same contract.
    return S_ISREG(st.st_mode);
}

#pragma mark - Item

@interface HDItem : NSObject
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *label;
@property (nonatomic, copy) NSString *bundleID;  // for the app icon
@property (nonatomic) BOOL isDir;
@property (nonatomic) BOOL isLink;
@property (nonatomic) BOOL isRegular;
@property (nonatomic) unsigned long long size;
@property (nonatomic) mode_t mode;
@property (nonatomic) uid_t uid;
// Owner and mode keep this app out (issue #57): the row is dimmed and a tap
// explains why instead of opening it.
@property (nonatomic) BOOL unreadable;
@property (nonatomic, strong) NSDate *modified;
@property (nonatomic, strong) NSDate *created;
@property (nonatomic) NSInteger childCount;   // folders, with Show Item Counts on; -1 unknown
// Folders, with Show Folder Sizes on: bytes below it, -1 until measured;
// limited when some of it couldn't be read (shown as "at least").
@property (nonatomic) long long folderSize;
@property (nonatomic) BOOL folderSizeLimited;
// Device, inode and type when listed: delete/rename/move act only on this object.
@property (nonatomic, copy, nullable) NSDictionary<NSString *, NSNumber *> *identity;
@end

@implementation HDItem
- (instancetype)init
{
    if ((self = [super init])) { _childCount = -1; _folderSize = -1; }
    return self;
}
@end

// Settings → Show Item Counts (off by default): lists every subfolder, which
// is slow in other apps' containers.
static NSString *const kHDShowItemCountsPref = @"HDShowItemCounts";
// Reopen Last Folder (issue #41) and Check for Updates: both on by default.
static NSString *const kHDReopenOffPref = @"HDReopenLastFolderOff";
static NSString *const kHDLastFolderPref = @"HDLastFolder";
static NSString *const kHDUpdateCheckOffPref = @"HDUpdateCheckOff";
static NSString *const kHDUpdateCheckedPref = @"HDUpdateCheckedAt";
static BOOL hd_show_item_counts(void)
{
    return [NSUserDefaults.standardUserDefaults boolForKey:kHDShowItemCountsPref];
}

// Settings → Show Folder Sizes (off by default): measures every folder in a
// list in the background, rows on screen first. Sizes are kept for ten
// minutes, so going back and forth doesn't measure again.
static NSString *const kHDShowFolderSizesPref = @"HDShowFolderSizes";
static const NSTimeInterval kHDFolderSizeMaxAge = 600;
static NSString *const kHDFolderSizesFooter = @"Show Folder Sizes: shows how much space each folder takes, measured in the background with the folders on screen first. Every file below each folder is read for this, so large folders and App Data take a while. Sizes are kept for ten minutes; pull down to measure again.";
static NSString *const kHDShortcutsFooter = @"Allow Shortcuts to Read Files and to Change Files: HD Files adds actions to the Shortcuts app. They run without opening HD Files and without asking. Read Files lets shortcuts and automations list folders and backups and get files from any app's data. Change Files lets them copy, move, rename, save and delete files, clean an app's caches, and back up and restore apps; deleting and cleaning also need Allow Deleting. Turn them on only if you run shortcuts you trust: a shortcut that can read files can also send them anywhere.";

// The two switch rows (reading, changing), the same in both Settings designs.
static void hd_configure_shortcuts_row(UITableViewCell *cell, UIListContentConfiguration *c, BOOL reading)
{
    c.text = HDLocalized(reading ? @"Allow Shortcuts to Read Files" : @"Allow Shortcuts to Change Files");
    c.image = [UIImage systemImageNamed:reading ? @"square.stack.3d.up" : @"square.2.layers.3d"];
    UISwitch *toggle = [UISwitch new];
    toggle.on = reading ? hd_shortcuts_may_read() : hd_shortcuts_may_change();
    [toggle addAction:[UIAction actionWithHandler:^(UIAction *action) {
        BOOL on = ((UISwitch *)action.sender).isOn;
        if (reading) hd_set_shortcuts_may_read(on);
        else hd_set_shortcuts_may_change(on);
    }] forControlEvents:UIControlEventValueChanged];
    cell.contentConfiguration = c;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.accessoryView = toggle;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
}

static NSString *const kHDStoreIconsFooter = @"App Store Icons: other apps' icons can't be read through the engine. When on, HD Files asks Apple's App Store for them, which sends the ids of your apps to Apple, along with your region and preferred languages. For a sideloaded app, touch and hold it and use Choose Icon.";
static BOOL hd_show_folder_sizes(void)
{
    return [NSUserDefaults.standardUserDefaults boolForKey:kHDShowFolderSizesPref];
}
static NSMutableDictionary<NSString *, NSArray *> *hd_folder_size_cache(void)
{
    static NSMutableDictionary *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary new]; });
    return cache;
}
static BOOL hd_folder_size_cached(NSString *path, unsigned long long *bytes, BOOL *limited)
{
    NSMutableDictionary *cache = hd_folder_size_cache();
    @synchronized (cache) {
        NSArray *entry = cache[path];
        if (!entry || NSDate.date.timeIntervalSinceReferenceDate - [entry[2] doubleValue] > kHDFolderSizeMaxAge) return NO;
        *bytes = [entry[0] unsignedLongLongValue];
        *limited = [entry[1] boolValue];
        return YES;
    }
}
static void hd_folder_size_store(NSString *path, unsigned long long bytes, BOOL limited,
                                 HDScanCancellation *cancellation)
{
    NSMutableDictionary *cache = hd_folder_size_cache();
    @synchronized (cache) {
        if (cancellation.isCancelled) return;
        if (cache.count > 5000) [cache removeAllObjects];
        cache[path] = @[@(bytes), @(limited), @(NSDate.date.timeIntervalSinceReferenceDate)];
    }
}
// A folder's contents changed here (delete, move, save): its size and its
// parents' sizes are measured again next time.
static void hd_folder_size_forget(NSString *path)
{
    NSMutableDictionary *cache = hd_folder_size_cache();
    @synchronized (cache) {
        for (NSString *key in cache.allKeys)
            if ([path isEqualToString:key] || [path hasPrefix:[key stringByAppendingString:@"/"]] ||
                [key hasPrefix:[path stringByAppendingString:@"/"]]) [cache removeObjectForKey:key];
    }
}

// Rows on screen, read by the size measuring queue to measure those first.
@interface HDVisibleFolders : NSObject
@property (atomic, copy) NSSet<NSString *> *paths;
@end
@implementation HDVisibleFolders
@end

#pragma mark - File viewer

typedef NS_ENUM(NSInteger, HDOpenMode) { HDOpenAuto, HDOpenPlist, HDOpenText, HDOpenHex, HDOpenSQLite, HDOpenMedia };
// Opens a file in the fitting viewer (Auto: chosen from its first bytes).
static void hd_open_file(UINavigationController *nav, NSString *path, BOOL readOnly, HDOpenMode mode);
static void hd_add_recent(NSString *rawPath, NSString *title, BOOL directory, BOOL readOnly);

typedef NS_ENUM(NSInteger, HDViewKind) { HDViewText, HDViewPlist, HDViewImage, HDViewHex };

static const NSUInteger kViewLimit = 4 * 1024 * 1024;
static const NSUInteger kHexLimit = 64 * 1024;

// Parsing and image creation happen on the I/O queue; the main thread only
// installs the prepared display.
@interface HDFileDisplay : NSObject
@property (nonatomic) BOOL truncated;
@property (nonatomic, strong) NSString *plistText;
@property (nonatomic) NSPropertyListFormat plistFormat;
@property (nonatomic, strong) UIImage *image;
@property (nonatomic, strong) NSString *text;
@property (nonatomic, strong) NSString *hexText;
@end
@implementation HDFileDisplay
@end

static NSString *hd_file_hex_dump(NSData *data, BOOL truncated)
{
    NSUInteger len = MIN(data.length, kHexLimit);
    const uint8_t *b = data.bytes;
    NSMutableString *out = [NSMutableString stringWithCapacity:len * 4];
    for (NSUInteger off = 0; off < len; off += 16) {
        [out appendFormat:@"%08lx  ", (unsigned long)off];
        NSMutableString *ascii = [NSMutableString new];
        for (NSUInteger i = 0; i < 16; i++) {
            if (off + i < len) {
                uint8_t c = b[off + i];
                [out appendFormat:@"%02x ", c];
                [ascii appendFormat:@"%c", (c >= 0x20 && c < 0x7f) ? c : '.'];
            } else {
                [out appendString:@"   "];
            }
        }
        [out appendFormat:@" %@\n", ascii];
    }
    if (data.length > len || truncated) [out appendString:@"\n… (only the beginning is shown)\n"];
    return out;
}

@interface HDFileViewController : UIViewController <UITextViewDelegate, HDUnsavedEditing>
@property (nonatomic) BOOL readOnly;
- (instancetype)initWithPath:(NSString *)path;
@end

@implementation HDFileViewController {
    NSString *_path;
    UITextView *_textView;
    UIImageView *_imageView;
    UIBarButtonItem *_editButton;
    HDViewKind _kind;
    NSPropertyListFormat _plistFormat;
    BOOL _truncated;
    HDEditState *_editState;
    NSDictionary<NSString *, NSNumber *> *_version;
    NSString *_syntaxLanguage;
    NSUInteger _syntaxGeneration;
}

static UIColor *hd_syntax_color(HDSyntaxKind kind)
{
    switch (kind) {
        case HDSyntaxComment: return UIColor.systemGrayColor;
        case HDSyntaxString: return UIColor.systemRedColor;
        case HDSyntaxKey: return UIColor.systemTealColor;
        case HDSyntaxKeyword: return UIColor.systemPinkColor;
        case HDSyntaxNumber: return UIColor.systemPurpleColor;
        case HDSyntaxTag: return UIColor.systemBlueColor;
        case HDSyntaxAttribute: return UIColor.systemOrangeColor;
        case HDSyntaxPreprocessor: return UIColor.systemBrownColor;
    }
    return UIColor.labelColor;
}

// Colors the text in the background; edits recolor after a short pause.
- (void)highlightAfter:(NSTimeInterval)delay
{
    NSString *language = _syntaxLanguage;
    if (!language) return;
    NSUInteger generation = ++_syntaxGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        HDFileViewController *strongSelf = weakSelf;
        if (!strongSelf || generation != strongSelf->_syntaxGeneration) return;
        NSString *text = [strongSelf->_textView.text copy];
        if (text.length > kHDSyntaxMaxLength) return;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSData *tokens = hd_syntax_tokens(text, language, ^BOOL {
                HDFileViewController *s = weakSelf;
                return !s || generation != s->_syntaxGeneration;
            });
            if (!tokens) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                HDFileViewController *s = weakSelf;
                if (!s || generation != s->_syntaxGeneration) return;
                UITextView *view = s->_textView;
                // Not while the keyboard is composing (marked text), or if the text moved on.
                if (view.markedTextRange) { [s highlightAfter:0.5]; return; }
                if (![view.text isEqualToString:text]) return;
                NSTextStorage *storage = view.textStorage;
                NSRange all = NSMakeRange(0, storage.length);
                [storage beginEditing];
                [storage addAttribute:NSForegroundColorAttributeName value:UIColor.labelColor range:all];
                const HDSyntaxToken *t = tokens.bytes;
                for (NSUInteger i = 0; i < tokens.length / sizeof(HDSyntaxToken); i++)
                    if (NSMaxRange(t[i].range) <= storage.length)
                        [storage addAttribute:NSForegroundColorAttributeName value:hd_syntax_color(t[i].kind) range:t[i].range];
                [storage endEditing];
                NSMutableDictionary *typing = [view.typingAttributes mutableCopy];
                typing[NSForegroundColorAttributeName] = UIColor.labelColor;
                view.typingAttributes = typing;
            });
        });
    });
}


- (instancetype)initWithPath:(NSString *)path
{
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _path = [path copy];
        _editState = [HDEditState new];
        self.title = path.lastPathComponent;
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    _textView = [UITextView new];
    _textView.translatesAutoresizingMaskIntoConstraints = NO;
    _textView.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    // File contents stay left-to-right in right-to-left languages, like code editors.
    _textView.semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;
    _textView.textAlignment = NSTextAlignmentLeft;
    _textView.editable = NO;
    _textView.autocorrectionType = UITextAutocorrectionTypeNo;
    _textView.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _textView.smartQuotesType = UITextSmartQuotesTypeNo;
    _textView.smartDashesType = UITextSmartDashesTypeNo;
    _textView.alwaysBounceVertical = YES;
    _textView.delegate = self;
    [self.view addSubview:_textView];
    __weak typeof(self) weakSelf = self;
    self.navigationItem.backAction = [UIAction actionWithHandler:^(UIAction *__unused a) { [weakSelf leave]; }];
    _imageView = [UIImageView new];
    _imageView.translatesAutoresizingMaskIntoConstraints = NO;
    _imageView.contentMode = UIViewContentModeScaleAspectFit;
    _imageView.hidden = YES;
    [self.view addSubview:_imageView];
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    for (UIView *v in @[_textView, _imageView]) {
        [NSLayoutConstraint activateConstraints:@[
            [v.topAnchor constraintEqualToAnchor:g.topAnchor],
            [v.bottomAnchor constraintEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor],
            [v.leadingAnchor constraintEqualToAnchor:g.leadingAnchor],
            [v.trailingAnchor constraintEqualToAnchor:g.trailingAnchor],
        ]];
    }
    UIBarButtonItem *share = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAction
                                                                           target:self action:@selector(share:)];
    UIMenu *openAs = [UIMenu menuWithTitle:HDLocalizedNullable(@"Open As") children:@[
        [UIAction actionWithTitle:HDLocalizedNullable(@"Plist Editor") image:[UIImage systemImageNamed:@"list.bullet.indent"] identifier:nil
                          handler:^(UIAction *__unused a) { [weakSelf reopenAs:HDOpenPlist]; }],
        [UIAction actionWithTitle:HDLocalizedNullable(@"Hex Viewer") image:[UIImage systemImageNamed:@"number"] identifier:nil
                          handler:^(UIAction *__unused a) { [weakSelf reopenAs:HDOpenHex]; }],
        [UIAction actionWithTitle:HDLocalizedNullable(@"SQLite Viewer") image:[UIImage systemImageNamed:@"tablecells"] identifier:nil
                          handler:^(UIAction *__unused a) { [weakSelf reopenAs:HDOpenSQLite]; }],
        [UIAction actionWithTitle:HDLocalizedNullable(@"Media Player") image:[UIImage systemImageNamed:@"play.rectangle"] identifier:nil
                          handler:^(UIAction *__unused a) { [weakSelf reopenAs:HDOpenMedia]; }],
    ]];
    UIBarButtonItem *more = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"] menu:openAs];
    self.navigationItem.rightBarButtonItems = @[share, more];
    _textView.text = HDLocalizedNullable(@"Loading…");
    [self load];
}

static const off_t kImageReadLimit = 192 * 1024 * 1024;

// nil unless `head` starts a picture format ImageIO knows and the whole file,
// still at `version`, decodes. At most 4096 pixels on the long side.
static UIImage *hd_downsampled_image(NSString *path, NSData *head, NSDictionary *version)
{
    CGImageSourceRef probe = CGImageSourceCreateWithData((__bridge CFDataRef)head, NULL);
    BOOL picture = probe && CGImageSourceGetType(probe) != NULL;
    if (probe) CFRelease(probe);
    if (!picture) return nil;
    NSData *all = hd_read(path, (NSUInteger)kImageReadLimit + 1, NULL);
    NSDictionary *after = hd_file_version(path);
    if (!all || all.length > (NSUInteger)kImageReadLimit || !after || ![after isEqualToDictionary:version]) return nil;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)all, NULL);
    if (!source) return nil;
    NSDictionary *options = @{ (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                               (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                               (id)kCGImageSourceThumbnailMaxPixelSize: @4096 };
    CGImageRef scaled = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    CFRelease(source);
    if (!scaled) return nil;
    UIImage *image = [UIImage imageWithCGImage:scaled];
    CGImageRelease(scaled);
    return image;
}

- (void)load
{
    NSString *path = _path;
    dispatch_async(hd_io(), ^{
        NSString *error = nil;
        struct stat st;
        BOOL exists = hd_stat(path, &st);
        NSDictionary *__unused before = hd_file_version(path);
        NSData *data = hd_read(path, kViewLimit + 1, &error);
        NSDictionary *version = hd_file_version(path);
        if (data && (!before || !version || ![before isEqualToDictionary:version])) {
            data = nil;
            error = version ? @"The file changed while it was being read. Open it again."
                            : @"Could not establish a stable file version. Open it again.";
        }
        HDFileDisplay *display = nil;
        if (data) {
            display = [HDFileDisplay new];
            display.truncated = data.length > kViewLimit;
            NSData *view = display.truncated ? [data subdataWithRange:NSMakeRange(0, kViewLimit)] : data;
            // The cut can land inside a UTF-8 character: text keeps only whole ones.
            NSData *textView = display.truncated ? HDUTF8Prefix(data, kViewLimit) : data;
            if (!display.truncated) {
                NSPropertyListFormat format = 0;
                id plist = [NSPropertyListSerialization propertyListWithData:view options:0 format:&format error:nil];
                if (plist) {
                    NSData *xml = [NSPropertyListSerialization dataWithPropertyList:plist
                                                                            format:NSPropertyListXMLFormat_v1_0
                                                                           options:0 error:nil];
                    NSString *text = xml ? [[NSString alloc] initWithData:xml encoding:NSUTF8StringEncoding] : nil;
                    if (text) {
                        display.plistFormat = format;
                        display.plistText = text;
                    }
                }
            }
            // A picture larger than the view limit: the first 4 MB alone decode
            // to a cut-off picture (or to nothing). Read all of it and scale
            // it down while decoding.
            if (display.truncated && exists && st.st_size <= kImageReadLimit) {
                UIImage *whole = hd_downsampled_image(path, view, version);
                if (whole) {
                    display.image = whole;
                    display.truncated = NO;
                }
            }
            if (!display.plistText && !display.image) {
                display.image = [UIImage imageWithData:view];
                if (!display.image) {
                    NSString *text = [[NSString alloc] initWithData:textView encoding:NSUTF8StringEncoding];
                    if (text && ![text containsString:@"\0"]) display.text = text;
                    else display.hexText = hd_file_hex_dump(view, display.truncated);
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_version = version;
            if (!display) {
                NSString *hint = hd_permission_hint(path, NO);
                self->_textView.text = HDLocalizedFormat(@"Cannot read this file.\n\n%@", hint ?: error);
                return;
            }
            NSString *info = exists
                ? [NSString stringWithFormat:@"%@ · mode %o · uid %u", hd_size_text((unsigned long long)st.st_size),
                   st.st_mode & 07777, st.st_uid]
                : @"";
            self.navigationItem.prompt = info.length ? info : nil;
            if (hd_permission_hint(path, YES)) self->_readOnly = YES;   // only the owner may write it
            [self showDisplay:display];
        });
    });
}

- (void)showDisplay:(HDFileDisplay *)display
{
    _truncated = display.truncated;
    if (display.plistText) {
        _kind = HDViewPlist;
        _plistFormat = display.plistFormat;
        _textView.text = display.plistText;
        _syntaxLanguage = @"xml";
        [self highlightAfter:0];
        if (!HDPlistFormatIsWritable(display.plistFormat)) {
            _readOnly = YES;
            NSString *prompt = self.navigationItem.prompt;
            NSString *reason = HDLocalizedFormat(@"%@ · read only", HDLocalized(HDPlistFormatName(display.plistFormat)));
            self.navigationItem.prompt = prompt.length ? [prompt stringByAppendingFormat:@" · %@", reason] : reason;
        }
        if (!_readOnly) [self enableEditing];
        return;
    }
    if (display.image) {
        _kind = HDViewImage;
        _imageView.image = display.image;
        _imageView.hidden = NO;
        _textView.hidden = YES;
        return;
    }
    if (display.text) {
        _kind = HDViewText;
        _textView.text = display.text;
        _syntaxLanguage = _truncated ? nil : hd_syntax_language(_path.lastPathComponent, display.text);
        [self highlightAfter:0];
        if (!_truncated && !_readOnly) [self enableEditing];
        return;
    }
    _kind = HDViewHex;
    _textView.text = display.hexText ?: @"";
}

- (void)updateEditButton
{
    _editButton.title = _textView.editable ? HDLocalized(@"Save") : HDLocalized(@"Edit");
    _editButton.style = _textView.editable ? hd_primary_button_style() : UIBarButtonItemStylePlain;
    _editButton.enabled = !_editState.saving;
}

- (void)enableEditing
{
    if (_editButton) return;
    _editButton = [[UIBarButtonItem alloc] initWithTitle:HDLocalizedNullable(@"Edit") style:UIBarButtonItemStylePlain
                                                  target:self action:@selector(toggleEdit:)];
    NSArray *items = self.navigationItem.rightBarButtonItems;
    self.navigationItem.rightBarButtonItems = [items arrayByAddingObject:_editButton];
}

- (void)textViewDidChange:(UITextView *)textView
{
    if (_editState.saving) return;
    [_editState noteChange];
    [self highlightAfter:0.4];
}

- (BOOL)blockWhileSaving
{
    if (!_editState.saving) return NO;
    hd_alert(self, @"Save in progress", @"Wait for the current save to finish before leaving or making more changes.");
    return YES;
}

- (BOOL)hd_needsLeaveConfirmation
{
    return _editState.dirty || _editState.saving;
}

- (void)confirmLeaveThen:(void (^)(void))proceed
{
    if ([self blockWhileSaving]) return;
    if (!_editState.dirty) { proceed(); return; }
    UIAlertController *alert = hd_alert_controller(@"Discard changes?", @"Your text changes have not been saved.", UIAlertControllerStyleAlert);
    [alert addAction:hd_alert_action(@"Keep Editing", UIAlertActionStyleCancel, nil)];
    [alert addAction:hd_alert_action(@"Discard", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
        [self->_editState discard];
        self->_textView.editable = NO;
        [self->_textView resignFirstResponder];
        [self updateEditButton];
        proceed();
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)leave
{
    [self confirmLeaveThen:^{ [self.navigationController popViewControllerAnimated:YES]; }];
}

- (void)toggleEdit:(UIBarButtonItem *)sender
{
    if ([self blockWhileSaving]) return;
    if (!_textView.editable) {
        _textView.editable = YES;
        [self updateEditButton];
        [_textView becomeFirstResponder];
        return;
    }
    if (!_editState.dirty) {
        _textView.editable = NO;
        [_textView resignFirstResponder];
        [self updateEditButton];
        return;
    }
    if (!_version) {
        hd_alert(self, @"Cannot save", @"The file has no verified version snapshot. Reopen it before saving.");
        return;
    }
    NSData *newData = nil;
    if (_kind == HDViewPlist) {
        NSData *xml = [_textView.text dataUsingEncoding:NSUTF8StringEncoding];
        NSError *error = nil;
        id plist = xml ? [NSPropertyListSerialization propertyListWithData:xml options:0 format:NULL error:&error] : nil;
        if (!plist) {
            hd_alert(self, @"Not a valid property list", error.localizedDescription ?: @"Check the XML.");
            return;
        }
        newData = [NSPropertyListSerialization dataWithPropertyList:plist format:_plistFormat options:0 error:&error];
        if (!newData) {
            hd_alert(self, @"Cannot encode", error.localizedDescription ?: @"");
            return;
        }
    } else {
        newData = [_textView.text dataUsingEncoding:NSUTF8StringEncoding];
    }
    if (!newData) {
        hd_alert(self, @"Cannot encode", @"The text could not be encoded as UTF-8.");
        return;
    }
    NSString *message = HDLocalizedFormat(@"%@ will be overwritten in place. The current version is backed up to Backups first.", _path);
    UIAlertController *confirm = hd_alert_controller(@"Save changes?", message, UIAlertControllerStyleAlert);
    [confirm addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [confirm addAction:hd_alert_action(@"Save", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
        NSUInteger savedRevision = [self->_editState beginSave];
        self->_textView.editable = NO;
        [self->_textView resignFirstResponder];
        [self updateEditButton];
        NSString *path = self->_path;
        NSDictionary *expectedVersion = [self->_version copy];
        dispatch_async(hd_io(), ^{
            NSString *error = nil;
            NSDictionary *newVersion = nil;
            BOOL ok = hd_write_if_unchanged_get_version(path, newData, expectedVersion, &newVersion, &error);
            dispatch_async(dispatch_get_main_queue(), ^{
                [self->_editState finishSave:ok revision:savedRevision];
                if (ok) self->_version = newVersion;
                self->_textView.editable = self->_editState.dirty;
                [self updateEditButton];
                if (!ok) hd_alert(self, @"Save failed", error ?: hd_permission_hint(path, YES) ?: @"Unknown error");
            });
        });
    })];
    [self presentViewController:confirm animated:YES completion:nil];
}

- (void)share:(UIBarButtonItem *)sender
{
    hd_share(self, _path, nil);
}

- (void)reopenAs:(HDOpenMode)mode
{
    [self confirmLeaveThen:^{
        UINavigationController *nav = self.navigationController;
        NSString *path = self->_path;
        BOOL readOnly = self->_readOnly;
        [nav popViewControllerAnimated:NO];
        hd_open_file(nav, path, readOnly, mode);
    }];
}

@end

#pragma mark - Choosing a viewer

static HDOpenMode hd_sniff(NSData *head)
{
    const uint8_t *b = head.bytes;
    NSUInteger n = head.length;
    if (n >= 7 && memcmp(b, "bplist0", 7) == 0) return HDOpenPlist;
    if (hd_is_sqlite_header(head)) return HDOpenSQLite;
    if ((n >= 8 && memcmp(b, "\x89PNG", 4) == 0) || (n >= 3 && b[0] == 0xff && b[1] == 0xd8 && b[2] == 0xff) ||
        (n >= 4 && memcmp(b, "GIF8", 4) == 0) || (n >= 12 && memcmp(b + 4, "ftyp", 4) == 0))
        return HDOpenText;   // images: the file viewer renders them
    if (n == 0) return HDOpenText;
    if (memchr(b, 0, n)) return HDOpenHex;
    NSString *text = nil;
    for (NSUInteger cut = 0; cut < 4 && !text && cut < n; cut++)   // the sample may end mid-character
        text = [[NSString alloc] initWithBytes:b length:n - cut encoding:NSUTF8StringEncoding];
    if (!text) return HDOpenHex;
    if ([text containsString:@"<plist"] || [text containsString:@"<!DOCTYPE plist"]) return HDOpenPlist;
    return HDOpenText;
}

static NSUInteger hd_open_generation;

// Audio and video by extension; local HLS playlists open as text (see
// HDMediaStream).
static BOOL hd_is_media_name(NSString *name)
{
    return [HDMediaStream opensAsMediaByDefault:name];
}

// Fallback copies live in their own folder, tmp/wq-media/<UUID>/, owned by
// one object. The player that plays the copy keeps the owner; when the player
// goes away (or a late copy finds no player), the owner deletes exactly that
// folder, so one player's copy never removes another's.
@interface HDMediaCopyDir : NSObject
@property (nonatomic, readonly, copy) NSString *path;
@end

@implementation HDMediaCopyDir

+ (NSString *)root
{
    return [NSTemporaryDirectory() stringByAppendingPathComponent:@"wq-media"];
}

- (instancetype)init
{
    if ((self = [super init])) _path = [HDMediaCopyDir.root stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    return self;
}

- (void)dealloc
{
    NSString *path = _path;
    dispatch_async(hd_io(), ^{ [NSFileManager.defaultManager removeItemAtPath:path error:nil]; });
}

@end

static char kHDMediaCopyDirsKey;

static void hd_media_keep_copy_dir(UIViewController *owner, HDMediaCopyDir *dir)
{
    NSMutableArray *dirs = objc_getAssociatedObject(owner, &kHDMediaCopyDirsKey);
    if (!dirs) {
        dirs = [NSMutableArray new];
        objc_setAssociatedObject(owner, &kHDMediaCopyDirsKey, dirs, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [dirs addObject:dir];
}

// At launch: every copy left in tmp/wq-media belongs to an earlier run. Runs
// on the serial I/O queue ahead of any new copy.
static void hd_media_sweep_stale(void)
{
    dispatch_async(hd_io(), ^{
        NSString *root = HDMediaCopyDir.root;
        if ([NSFileManager.defaultManager removeItemAtPath:root error:nil]) hd_log(@"media: removed stale copies");
    });
}

// Copies the file into a new folder of its own and calls back on the main
// queue with the local URL (and the folder's owner) or an error.
static void hd_media_copy(NSString *path, void (^done)(NSURL *_Nullable local, HDMediaCopyDir *_Nullable dir, NSString *_Nullable error))
{
    dispatch_async(hd_io(), ^{
        HDMediaCopyDir *dir = [HDMediaCopyDir new];
        NSString *error = nil;
        NSString *local = [dir.path stringByAppendingPathComponent:path.lastPathComponent];
        BOOL ok = [NSFileManager.defaultManager createDirectoryAtPath:dir.path withIntermediateDirectories:YES
                                                           attributes:@{NSFilePosixPermissions: @0700} error:nil];
        if (ok) ok = hd_copy_to_local(path, local, &error);
        else error = HDLocalized(@"The file could not be read.");
        hd_log(@"media: copy %@ -> %@", path.lastPathComponent, ok ? @"OK" : error);
        dispatch_async(dispatch_get_main_queue(), ^{
            done(ok ? [NSURL fileURLWithPath:local] : nil, dir, ok ? nil : (error ?: HDLocalized(@"The file could not be read.")));
        });
    });
}

// Plays audio and video. It streams the file through HD Files (the media
// process can't read other apps' folders itself), so playback starts at once
// and seeking reads only what's needed. Every range comes from one descriptor
// opened here; if the file changes underneath, the stream fails and the file
// is copied once instead. Types that can't stream that way, and files whose
// stream fails, are copied to a temporary folder of their own and played from
// there.
static void hd_open_media(UINavigationController *nav, NSString *path, BOOL (^stillWanted)(void))
{
    UIViewController *host = nav.topViewController;
    dispatch_async(hd_io(), ^{
        HDMediaFileReader *reader = [[HDMediaFileReader alloc] initWithDescriptor:hd_open_for_reading(path)];
        BOOL regular = reader != nil;
        unsigned long long size = reader.size;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!stillWanted()) return;
            [AVAudioSession.sharedInstance setCategory:AVAudioSessionCategoryPlayback error:nil];
            AVPlayerViewController *player = [AVPlayerViewController new];
            player.title = path.lastPathComponent;
            __weak AVPlayerViewController *weakPlayer = player;
            // Fallback: copy, then swap the copy into the same player. The
            // player owns the copy's folder from then on.
            void (^playCopy)(NSString *) = ^(NSString *why) {
                hd_log(@"media: %@: %@; copying it first", path.lastPathComponent, why);
                AVPlayerViewController *p = weakPlayer;
                if (p && !p.player) p.player = [AVPlayer new];
                UIAlertController *hud = hd_alert_controller(@"Preparing…", path.lastPathComponent, UIAlertControllerStyleAlert);
                UIViewController *presenter = p.viewIfLoaded.window ? p : host;
                [presenter presentViewController:hud animated:YES completion:nil];
                hd_media_copy(path, ^(NSURL *local, HDMediaCopyDir *dir, NSString *error) {
                    void (^finish)(void) = ^{
                        AVPlayerViewController *q = weakPlayer;
                        if (!local) {
                            hd_alert(q.viewIfLoaded.window ? q : host, @"Cannot play", error);
                            return;
                        }
                        // No player any more: dir is released with this
                        // block and removes the copy.
                        if (!q) return;
                        hd_media_keep_copy_dir(q, dir);
                        [q.player replaceCurrentItemWithPlayerItem:[AVPlayerItem playerItemWithURL:local]];
                        [q.player play];
                    };
                    if (presenter.presentedViewController == hud) [presenter dismissViewControllerAnimated:YES completion:finish];
                    else finish();
                });
            };
            AVPlayerItem *item = nil;
            if (regular) {
                item = [HDMediaStream playerItemForName:path.lastPathComponent size:size
                    read:^NSData *(unsigned long long offset, NSUInteger length, NSString **error) {
                        return [reader readOffset:offset length:length error:error];
                    } onFailure:^(NSString *reason) {
                        if (weakPlayer) playCopy([@"streaming failed: " stringByAppendingString:reason]);
                    }];
            }
            [nav pushViewController:player animated:YES];
            if (item) {
                hd_log(@"media: streaming %@ (%@, %@)", path.lastPathComponent,
                       [HDMediaStream contentTypeForFileName:path.lastPathComponent], hd_size_text(size));
                player.player = [AVPlayer playerWithPlayerItem:item];
                [player.player play];
            } else {
                playCopy(regular ? @"type can't be streamed" : @"not a regular file or not readable");
            }
        });
    });
}

static void hd_open_file(UINavigationController *nav, NSString *path, BOOL readOnly, HDOpenMode mode)
{
    if (!nav || !path.length) return;
    hd_add_recent(path, path.lastPathComponent, NO, readOnly);
    // All calls originate on the main thread. A newer explicit or automatic
    // open invalidates older sniff requests, and leaving the originating screen
    // also prevents a late push.
    NSUInteger request = ++hd_open_generation;
    UIViewController *origin = nav.topViewController;
    void (^push)(HDOpenMode) = ^(HDOpenMode m) {
        if (request != hd_open_generation || nav.topViewController != origin) return;
        if (m == HDOpenMedia) {
            hd_open_media(nav, path, ^BOOL { return request == hd_open_generation && nav.topViewController == origin; });
            return;
        }
        UIViewController *vc;
        if (m == HDOpenPlist) {
            HDPlistEditorViewController *editor = [[HDPlistEditorViewController alloc] initWithPath:path readOnly:readOnly];
            __weak UINavigationController *weakNav = nav;
            editor.openAsText = ^{ hd_open_file(weakNav, path, readOnly, HDOpenText); };
            editor.openAsHex = ^{ hd_open_file(weakNav, path, readOnly, HDOpenHex); };
            vc = editor;
        } else if (m == HDOpenHex) {
            vc = [[HDHexViewController alloc] initWithPath:path readOnly:readOnly];
        } else if (m == HDOpenSQLite) {
            vc = [[HDSQLiteViewController alloc] initWithPath:path readOnly:readOnly];
        } else {
            HDFileViewController *file = [[HDFileViewController alloc] initWithPath:path];
            file.readOnly = readOnly;
            vc = file;
        }
        [nav pushViewController:vc animated:YES];
    };
    if (mode == HDOpenAuto && hd_is_media_name(path)) mode = HDOpenMedia;
    // Checking the file can wait for access to its folder: never on the
    // main thread, so a slow grant doesn't freeze the screen.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (!hd_regular_file_for_ui(path)) {
            struct stat st;
            BOOL link = hd_stat(path, &st) && S_ISLNK(st.st_mode);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!origin || request != hd_open_generation || nav.topViewController != origin) return;
                hd_alert(origin, link ? @"Symbolic link" : @"Cannot open this item",
                         link ? @"HD Files does not follow symbolic links for viewing, sharing or editing."
                              : @"Only regular files can be viewed.");
            });
            return;
        }
        HDOpenMode m = mode;
        if (m == HDOpenAuto) {
            NSData *head = hd_permission_hint(path, NO) ? nil : hd_read_range(path, 0, 4096, NULL);
            m = head ? hd_sniff(head) : HDOpenText;   // unreadable: the file viewer shows why
        }
        dispatch_async(dispatch_get_main_queue(), ^{ push(m); });
    });
}

#pragma mark - Folder

static NSString *hd_folder_date_text(NSDate *date)
{
    static NSDateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSDateFormatter new];
        formatter.dateStyle = NSDateFormatterShortStyle;
        formatter.timeStyle = NSDateFormatterShortStyle;
        formatter.locale = NSLocale.autoupdatingCurrentLocale;
    });
    return date ? [formatter stringFromDate:date] : @"";
}

#pragma mark - Folder sorting

// One sort order for all folders, remembered. Each key starts in its natural
// direction (A–Z, newest first, largest first); picking it again reverses it.
typedef NS_ENUM(NSInteger, HDSortKey) { HDSortName, HDSortModified, HDSortCreated, HDSortSize };
// Container lists (App Data, App Groups…): 0 all, 1 Apple, 2 other, 3 backed up.
static NSString *const kHDContainerFilterPref = @"HDContainerFilter";

static BOOL hd_id_is_apple(NSString *identifier)
{
    for (NSString *prefix in @[@"com.apple.", @"group.com.apple.", @"systemgroup.com.apple."])
        if ([identifier hasPrefix:prefix]) return YES;
    return NO;
}

static NSString *const kHDSortKeyPref = @"HDFolderSortKey";
static NSString *const kHDSortAscendingPref = @"HDFolderSortAscending";
static NSString *const kHDFoldersFirstPref = @"HDFolderSortFoldersFirst";

static HDSortKey hd_sort_key(void)
{
    NSInteger key = [NSUserDefaults.standardUserDefaults integerForKey:kHDSortKeyPref];
    return key >= HDSortName && key <= HDSortSize ? (HDSortKey)key : HDSortName;
}

static BOOL hd_sort_ascending(void)
{
    id value = [NSUserDefaults.standardUserDefaults objectForKey:kHDSortAscendingPref];
    return value ? [value boolValue] : YES;
}

static BOOL hd_folders_first(void)
{
    id value = [NSUserDefaults.standardUserDefaults objectForKey:kHDFoldersFirstPref];
    return value ? [value boolValue] : YES;
}

static void hd_choose_sort(HDSortKey key)
{
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    BOOL ascending = key == hd_sort_key() ? !hd_sort_ascending() : key == HDSortName;
    [d setInteger:key forKey:kHDSortKeyPref];
    [d setBool:ascending forKey:kHDSortAscendingPref];
}

static NSString *hd_sort_direction_text(HDSortKey key, BOOL ascending)
{
    switch (key) {
        case HDSortName: return ascending ? HDLocalized(@"A–Z") : HDLocalized(@"Z–A");
        case HDSortSize: return ascending ? HDLocalized(@"Smallest first") : HDLocalized(@"Largest first");
        default: return ascending ? HDLocalized(@"Oldest first") : HDLocalized(@"Newest first");
    }
}

// An app's backup folder (Documents/AppBackups/<bundle id>): its backups are
// named by date, and listed newest first like the restore picker.
static BOOL hd_is_app_backup_folder(NSString *path)
{
    NSString *root = HDCanonicalVarPath(hd_app_backup_root().stringByStandardizingPath);
    return root.length && [HDCanonicalVarPath(path.stringByStandardizingPath.stringByDeletingLastPathComponent) isEqualToString:root];
}

static NSArray<HDItem *> *hd_sorted_items(NSArray<HDItem *> *items, BOOL newestFirst)
{
    HDSortKey key = hd_sort_key();
    BOOL ascending = hd_sort_ascending(), foldersFirst = hd_folders_first();
    // By name, date-named backups go newest first (the restore picker's
    // order); the other sort keys stay as chosen.
    if (newestFirst && key == HDSortName) ascending = NO;
    return [items sortedArrayUsingComparator:^NSComparisonResult(HDItem *a, HDItem *b) {
        if (foldersFirst && a.isDir != b.isDir) return a.isDir ? NSOrderedAscending : NSOrderedDescending;
        NSComparisonResult r = NSOrderedSame;
        switch (key) {
            case HDSortName: break;
            case HDSortModified: r = [(a.modified ?: NSDate.distantPast) compare:(b.modified ?: NSDate.distantPast)]; break;
            case HDSortCreated: r = [(a.created ?: NSDate.distantPast) compare:(b.created ?: NSDate.distantPast)]; break;
            case HDSortSize: {
                // Folders by their measured size (Show Folder Sizes), else 0.
                unsigned long long sa = a.isDir ? (unsigned long long)MAX(0LL, a.folderSize) : a.size;
                unsigned long long sb = b.isDir ? (unsigned long long)MAX(0LL, b.folderSize) : b.size;
                r = sa < sb ? NSOrderedAscending : sa > sb ? NSOrderedDescending : NSOrderedSame;
                break;
            }
        }
        NSComparisonResult byName = [(a.label ?: a.name ?: @"") localizedStandardCompare:(b.label ?: b.name ?: @"")];
        if (key == HDSortName) r = byName;
        if (r == NSOrderedSame) return byName;
        return ascending ? r : (NSComparisonResult)-r;
    }];
}

// Sidebar letter for an entry: its first letter without accents, "#" for the rest.
static NSString *hd_index_letter(NSString *name)
{
    if (!name.length) return @"#";
    NSString *first = [[name substringWithRange:[name rangeOfComposedCharacterSequenceAtIndex:0]]
                       stringByFoldingWithOptions:NSDiacriticInsensitiveSearch | NSCaseInsensitiveSearch locale:nil].uppercaseString;
    unichar c = first.length ? [first characterAtIndex:0] : 0;
    return (c >= 'A' && c <= 'Z') ? [NSString stringWithCharacters:&c length:1] : @"#";
}

static NSString *const kHDFavorites = @"HDFavorites";

static NSArray<NSDictionary *> *hd_favorites(void)
{
    return [NSUserDefaults.standardUserDefaults arrayForKey:kHDFavorites] ?: @[];
}

static NSUInteger hd_favorite_index(NSArray<NSDictionary *> *favorites, NSString *path)
{
    return [favorites indexOfObjectPassingTest:^BOOL(NSDictionary *entry, NSUInteger __unused index, BOOL *__unused stop) {
        return [entry[@"path"] isEqualToString:path];
    }];
}

static void hd_set_favorite(NSString *path, NSString *title, BOOL readOnly, BOOL add)
{
    NSMutableArray *favorites = [hd_favorites() mutableCopy];
    NSUInteger index = hd_favorite_index(favorites, path);
    if (add && index == NSNotFound)
        [favorites addObject:@{@"path": path, @"title": title ?: path, @"readOnly": @(readOnly)}];
    else if (!add && index != NSNotFound)
        [favorites removeObjectAtIndex:index];
    [NSUserDefaults.standardUserDefaults setObject:favorites forKey:kHDFavorites];
}

// Recent folders and files (home screen "Recent", classic Tools → Recent).
// Newest first, at most kHDRecentsMax. Entry points that are always on the
// home screen (container roots, backups) aren't recorded. Drilling down
// replaces the folders passed through on the way (within two minutes), so
// App Data → WhatsApp → Documents leaves Documents, not all three.
static NSString *const kHDRecents = @"HDRecents";
static NSString *const kHDRecentsChanged = @"HDRecentsChanged";
static const NSUInteger kHDRecentsMax = 10;

static NSArray<NSDictionary *> *hd_recents(void)
{
    NSMutableArray *valid = [NSMutableArray new];
    for (id entry in [NSUserDefaults.standardUserDefaults arrayForKey:kHDRecents] ?: @[])
        if ([entry isKindOfClass:NSDictionary.class] && [entry[@"path"] isKindOfClass:NSString.class]) [valid addObject:entry];
    return valid;
}

static void hd_save_recents(NSArray<NSDictionary *> *list)
{
    [NSUserDefaults.standardUserDefaults setObject:list forKey:kHDRecents];
    [NSNotificationCenter.defaultCenter postNotificationName:kHDRecentsChanged object:nil];
}

// The container a path lies in (".../Data/Application/<UUID>"), or nil.
static NSString *hd_recent_container(NSString *path)
{
    for (NSString *root in @[@"/private/var/mobile/Containers/Data/Application", @"/private/var/mobile/Containers/Data/PluginKitPlugin",
                             @"/private/var/mobile/Containers/Shared/AppGroup", @"/private/var/mobile/Containers/Data/InternalDaemon",
                             @"/private/var/containers/Data/System", @"/private/var/containers/Shared/SystemGroup"]) {
        NSString *prefix = [root stringByAppendingString:@"/"];
        if (![path hasPrefix:prefix]) continue;
        NSString *uuid = [path substringFromIndex:prefix.length].pathComponents.firstObject;
        return uuid.length == 36 ? [prefix stringByAppendingString:uuid] : nil;
    }
    return nil;
}

static BOOL hd_recent_skipped(NSString *path)
{
    NSMutableSet *roots = [NSMutableSet setWithArray:@[@"/", @"/private/var", @"/private/var/mobile",
        @"/private/var/mobile/Containers/Data/Application", @"/private/var/mobile/Containers/Data/PluginKitPlugin",
        @"/private/var/mobile/Containers/Shared/AppGroup", @"/private/var/mobile/Containers/Data/InternalDaemon",
        @"/private/var/containers/Data/System", @"/private/var/containers/Shared/SystemGroup",
        @"/private/var/containers/Bundle/Application"]];
    if (hd_backup_root().length) [roots addObject:HDCanonicalVarPath(hd_backup_root())];
    if (hd_app_backup_root().length) [roots addObject:HDCanonicalVarPath(hd_app_backup_root())];
    return [roots containsObject:path];
}

static void hd_add_recent(NSString *rawPath, NSString *title, BOOL directory, BOOL readOnly)
{
    if (!rawPath.length) return;
    NSString *path = HDCanonicalVarPath(rawPath);
    if (hd_recent_skipped(path)) return;
    NSMutableArray<NSDictionary *> *list = [NSMutableArray new];
    for (NSDictionary *entry in hd_recents()) {
        NSString *other = entry[@"path"];
        if ([other isEqualToString:path]) continue;
        NSDate *when = [entry[@"date"] isKindOfClass:NSDate.class] ? entry[@"date"] : nil;
        if (directory && [entry[@"dir"] boolValue] && [path hasPrefix:[other stringByAppendingString:@"/"]] &&
            when && -when.timeIntervalSinceNow < 120) continue;   // passed through on the way here
        [list addObject:entry];
    }
    NSMutableDictionary *entry = [@{@"path": path, @"title": title.length ? title : path.lastPathComponent,
                                    @"dir": @(directory), @"readOnly": @(readOnly), @"date": NSDate.date} mutableCopy];
    [list insertObject:entry atIndex:0];
    while (list.count > kHDRecentsMax) [list removeLastObject];
    hd_save_recents(list);
    // Which app it belongs to, for the subtitle: needs the container's label,
    // which can mean file access, so never on the main thread.
    NSString *container = hd_recent_container(path);
    if (!container) return;
    dispatch_async(hd_io(), ^{
        NSString *bid = hd_container_label(container);
        NSString *app = bid ? (hd_display_name(bid) ?: bid) : nil;
        if (!app.length) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSMutableArray<NSDictionary *> *current = [hd_recents() mutableCopy];
            for (NSUInteger i = 0; i < current.count; i++) {
                if (![current[i][@"path"] isEqualToString:path]) continue;
                NSMutableDictionary *updated = [current[i] mutableCopy];
                updated[@"app"] = app;
                current[i] = updated;
                hd_save_recents(current);
                break;
            }
        });
    });
}

static void hd_remove_recent(NSString *path)
{
    NSMutableArray<NSDictionary *> *list = [hd_recents() mutableCopy];
    [list filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *entry, NSDictionary *__unused bindings) {
        return ![entry[@"path"] isEqualToString:path];
    }]];
    hd_save_recents(list);
}

// "WhatsApp · Documents/Chats" for a path inside a container, else the path.
static NSString *hd_recent_subtitle(NSDictionary *entry)
{
    NSString *path = entry[@"path"], *app = [entry[@"app"] isKindOfClass:NSString.class] ? entry[@"app"] : nil;
    NSString *container = hd_recent_container(path);
    if (!app.length || !container) return path;
    NSString *inside = path.length > container.length ? [path substringFromIndex:container.length + 1] : @"";
    return inside.length ? [NSString stringWithFormat:@"%@ · %@", app, inside] : app;
}

// Items picked with Move, waiting for "Move Here" in another folder, with the
// identity (device, inode, type) each had when picked, or NSNull if unknown.
static NSArray<NSString *> *gHDMovePaths;
static NSArray *gHDMoveIdentities;
static BOOL gHDCopyPending;
static NSString *const kHDMoveChanged = @"HDMoveChanged";

static void hd_set_move_paths(NSArray<NSString *> *paths, NSArray *identities, BOOL copying)
{
    gHDCopyPending = paths.count > 0 && copying;
    gHDMovePaths = paths.count ? [paths copy] : nil;
    gHDMoveIdentities = paths.count && identities.count == paths.count ? [identities copy] : nil;
    [NSNotificationCenter.defaultCenter postNotificationName:kHDMoveChanged object:nil];
}

static NSDictionary<NSString *, NSNumber *> *hd_identity_at(NSArray *identities, NSUInteger index)
{
    id identity = index < identities.count ? identities[index] : nil;
    return [identity isKindOfClass:NSDictionary.class] ? identity : nil;
}

// ZIP reading and writing through HDAccess, so other apps' files work too.
// Go to Path: a path on the clipboard, else the last one opened here, else
// empty with an example (/private/var itself can't be opened, so it was a
// useless default).
static NSString *const kHDLastGoToPathPref = @"HDLastGoToPath";

static void hd_go_to_path_prefill(UITextField *field)
{
    NSString *clip = UIPasteboard.generalPasteboard.hasStrings ? UIPasteboard.generalPasteboard.string : nil;
    clip = [clip stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *last = [NSUserDefaults.standardUserDefaults stringForKey:kHDLastGoToPathPref];
    if ([clip hasPrefix:@"/"] && ![clip containsString:@"\n"]) field.text = clip;
    else if ([last hasPrefix:@"/"]) field.text = last;
    field.placeholder = @"/private/var/mobile/Containers/Data/Application/…";
}

static HDArchiveIO *hd_app_archive_io(void)
{
    HDArchiveIO *io = [HDArchiveIO new];
    io.stat = ^BOOL(NSString *path, struct stat *st) { return hd_stat(path, st); };
    io.list = ^NSArray<NSString *> *(NSString *dir) { return hd_list(dir, NULL); };
    io.openRead = ^int(NSString *path) { return hd_open_for_reading(path); };
    return io;
}

static NSString *hd_temp_work_dir(NSString *prefix)
{
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:
                     [NSString stringWithFormat:@"%@-%@", prefix, NSUUID.UUID.UUIDString]];
    return [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil] ? dir : nil;
}

// Changes the rwx bits of one file or folder (Get Info > Permissions).
@interface HDPermissionsViewController : UITableViewController
- (instancetype)initWithPath:(NSString *)path mode:(mode_t)mode folder:(BOOL)folder
                    identity:(nullable NSDictionary<NSString *, NSNumber *> *)identity
                     changed:(void (^)(mode_t mode))changed;
@end

// Get Info: what HD Files knows about one item. Sizes of folders, item
// counts and a file's SHA-256 are worked out in the background; leaving the
// screen stops that work.
@interface HDInfoViewController : UITableViewController
// `editable`: the Permissions row opens an editor for the item `identity` names.
- (instancetype)initWithPath:(NSString *)path editable:(BOOL)editable
                    identity:(nullable NSDictionary<NSString *, NSNumber *> *)identity;
@end

@implementation HDInfoViewController {
    NSString *_path;
    NSMutableArray<NSArray<NSString *> *> *_rows;   // @[title, value]
    HDScanCancellation *_cancellation;
    BOOL _editable, _modeKnown, _folder;
    mode_t _mode;
    NSDictionary<NSString *, NSNumber *> *_identity;
}

- (instancetype)initWithPath:(NSString *)path editable:(BOOL)editable identity:(NSDictionary<NSString *, NSNumber *> *)identity
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _path = [path copy];
        _editable = editable;
        _identity = [identity copy];
        _rows = [NSMutableArray new];
        self.title = HDVerbatim(path.lastPathComponent);
    }
    return self;
}

static NSString *hd_info_mode_text(mode_t mode)
{
    char text[11] = "----------";
    text[0] = S_ISDIR(mode) ? 'd' : S_ISLNK(mode) ? 'l' : S_ISREG(mode) ? '-' : '?';
    const char *bits = "rwxrwxrwx";
    for (int i = 0; i < 9; i++) if (mode & (1 << (8 - i))) text[i + 1] = bits[i];
    return [NSString stringWithFormat:@"%s (%03o)", text, mode & 0777];
}

static NSString *hd_info_date(struct timespec ts)
{
    NSDate *date = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)ts.tv_sec + ts.tv_nsec / 1e9];
    return [NSDateFormatter localizedStringFromDate:date dateStyle:NSDateFormatterMediumStyle timeStyle:NSDateFormatterMediumStyle];
}

- (void)setValue:(NSString *)value forRow:(NSString *)title
{
    for (NSUInteger i = 0; i < _rows.count; i++)
        if ([_rows[i][0] isEqualToString:title]) { _rows[i] = @[title, value]; [self.tableView reloadData]; return; }
    [_rows addObject:@[title, value]];
    [self.tableView reloadData];
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    NSString *path = _path;
    HDScanCancellation *cancellation = [HDScanCancellation new];
    _cancellation = cancellation;
    __weak typeof(self) weakSelf = self;
    [self setValue:HDVerbatim(path) forRow:HDLocalized(@"Path")];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        struct stat st;
        BOOL found = hd_stat(path, &st);
        void (^show)(NSString *, NSString *) = ^(NSString *title, NSString *value) {
            dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf setValue:value forRow:title]; });
        };
        if (!found) { show(HDLocalized(@"Kind"), HDLocalized(@"Not found")); return; }
        NSString *kind = S_ISDIR(st.st_mode) ? HDLocalized(@"Folder") : S_ISREG(st.st_mode) ? HDLocalized(@"File")
                       : S_ISLNK(st.st_mode) ? HDLocalized(@"Symbolic link") : HDLocalized(@"Special file");
        show(HDLocalized(@"Kind"), kind);
        if (S_ISREG(st.st_mode)) show(HDLocalized(@"Size"), HDVerbatim([NSString stringWithFormat:@"%@ (%lld bytes)",
                                                                         hd_size_text((unsigned long long)st.st_size), (long long)st.st_size]));
        if (S_ISDIR(st.st_mode)) show(HDLocalized(@"Size"), HDLocalized(@"Calculating…"));
        show(HDLocalized(@"Created"), HDVerbatim(hd_info_date(st.st_birthtimespec)));
        show(HDLocalized(@"Modified"), HDVerbatim(hd_info_date(st.st_mtimespec)));
        show(HDLocalized(@"Owner"), HDVerbatim([NSString stringWithFormat:@"uid %u, gid %u", st.st_uid, st.st_gid]));
        show(HDLocalized(@"Permissions"), HDVerbatim(hd_info_mode_text(st.st_mode)));
        mode_t mode = st.st_mode;
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf->_mode = mode;
            strongSelf->_folder = S_ISDIR(mode);
            strongSelf->_modeKnown = S_ISDIR(mode) || S_ISREG(mode);
            [strongSelf.tableView reloadData];
        });
        show(HDLocalized(@"Inode"), HDVerbatim([NSString stringWithFormat:@"%llu (device %d)", (unsigned long long)st.st_ino, st.st_dev]));
        if (S_ISLNK(st.st_mode)) {
            char target[PATH_MAX];
            ssize_t n = readlink(path.fileSystemRepresentation, target, sizeof(target) - 1);
            if (n >= 0) { target[n] = 0; show(HDLocalized(@"Points to"), HDVerbatim(@(target) ?: @"?")); }
        }
        if (S_ISDIR(st.st_mode)) {
            HDTreeCount count = hd_tree_count(path, 1000000);
            if (cancellation.isCancelled) return;
            unsigned long long bytes = 0;
            HDMeasureResult measured = hd_measure_tree(path, cancellation, &bytes);
            if (measured == HDMeasureResultCancelled) return;
            NSString *size = hd_size_text(bytes);
            if (measured != HDMeasureResultKnown || count.state != HDTreeCountExact)
                size = HDLocalizedFormat(@"at least %@ (some items couldn't be read)", size);
            show(HDLocalized(@"Size"), HDVerbatim(size));
            show(HDLocalized(@"Files"), HDVerbatim([NSString stringWithFormat:@"%lu%@", (unsigned long)(count.regular + count.other),
                                                   count.state == HDTreeCountLimited ? @"+" : @""]));
        }
        if (S_ISREG(st.st_mode)) {
            show(@"SHA-256", HDLocalized(@"Calculating…"));
            int fd = hd_open_for_reading(path);
            if (fd < 0) { show(@"SHA-256", HDLocalized(@"The file could not be read.")); return; }
            CC_SHA256_CTX ctx;
            CC_SHA256_Init(&ctx);
            uint8_t buffer[256 * 1024];
            BOOL ok = YES;
            for (;;) {
                if (cancellation.isCancelled) { ok = NO; break; }
                ssize_t n = read(fd, buffer, sizeof(buffer));
                if (n < 0 && errno == EINTR) continue;
                if (n < 0) { ok = NO; break; }
                if (n == 0) break;
                CC_SHA256_Update(&ctx, buffer, (CC_LONG)n);
            }
            close(fd);
            if (cancellation.isCancelled) return;
            unsigned char digest[CC_SHA256_DIGEST_LENGTH];
            CC_SHA256_Final(digest, &ctx);
            NSMutableString *hex = [NSMutableString new];
            for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
            show(@"SHA-256", ok ? HDVerbatim(hex) : HDLocalized(@"The file could not be read."));
        }
    });
}

- (void)viewDidDisappear:(BOOL)animated
{
    [super viewDidDisappear:animated];
    if (self.isMovingFromParentViewController || !self.navigationController) [_cancellation cancel];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return (NSInteger)_rows.count; }

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    return HDLocalized(@"Tap a row to copy its value.");
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"info"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"info"];
    UIListContentConfiguration *c = [UIListContentConfiguration valueCellConfiguration];
    c.prefersSideBySideTextAndSecondaryText = NO;
    c.text = _rows[(NSUInteger)indexPath.row][0];
    c.secondaryText = _rows[(NSUInteger)indexPath.row][1];
    c.secondaryTextProperties.numberOfLines = 0;
    c.secondaryTextProperties.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular];
    c.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    cell.contentConfiguration = c;
    cell.accessoryType = [self canEditRow:indexPath.row] ? UITableViewCellAccessoryDisclosureIndicator : UITableViewCellAccessoryNone;
    return cell;
}

- (BOOL)canEditRow:(NSInteger)row
{
    return _editable && _modeKnown && [_rows[(NSUInteger)row][0] isEqualToString:HDLocalized(@"Permissions")];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if ([self canEditRow:indexPath.row]) {
        __weak typeof(self) weakSelf = self;
        HDPermissionsViewController *editor = [[HDPermissionsViewController alloc]
            initWithPath:_path mode:_mode folder:_folder identity:_identity changed:^(mode_t mode) {
                typeof(self) strongSelf = weakSelf;
                if (!strongSelf) return;
                strongSelf->_mode = (strongSelf->_mode & ~(mode_t)0777) | mode;
                [strongSelf setValue:HDVerbatim(hd_info_mode_text(strongSelf->_mode)) forRow:HDLocalized(@"Permissions")];
            }];
        [self.navigationController pushViewController:editor animated:YES];
        return;
    }
    UIPasteboard.generalPasteboard.string = _rows[(NSUInteger)indexPath.row][1];
}

@end

@implementation HDPermissionsViewController {
    NSString *_path;
    NSDictionary<NSString *, NSNumber *> *_identity;
    mode_t _original, _mode;
    BOOL _folder;
    void (^_changed)(mode_t);
}

- (instancetype)initWithPath:(NSString *)path mode:(mode_t)mode folder:(BOOL)folder
                    identity:(NSDictionary<NSString *, NSNumber *> *)identity changed:(void (^)(mode_t))changed
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _path = [path copy];
        _identity = [identity copy];
        _original = _mode = mode & 0777;
        _folder = folder;
        _changed = [changed copy];
        self.title = HDLocalized(@"Permissions");
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:HDLocalized(@"Save") style:hd_primary_button_style()
                                                                             target:self action:@selector(save)];
    [self refresh];
}

- (void)refresh
{
    self.navigationItem.rightBarButtonItem.enabled = _mode != _original;
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 4; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return section == 0 ? 1 : 3; }

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    switch (section) {
        case 1: return HDLocalized(@"Owner");
        case 2: return HDLocalized(@"Group");
        case 3: return HDLocalized(@"Everyone");
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    return section == 3 ? HDLocalized(@"Execute lets a folder be opened. Only an item's owner can change its permissions.") : nil;
}

// The bit for row (read, write, execute) of section (owner, group, everyone).
static mode_t hd_permission_bit(NSInteger section, NSInteger row)
{
    return (mode_t)(1u << (3 * (3 - section) + (2 - row)));
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *c = [UIListContentConfiguration valueCellConfiguration];
    if (indexPath.section == 0) {
        c.text = HDVerbatim(hd_info_mode_text((_folder ? S_IFDIR : S_IFREG) | _mode));
        c.textProperties.font = [UIFont monospacedSystemFontOfSize:17 weight:UIFontWeightRegular];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else {
        NSArray<NSString *> *names = @[HDLocalized(@"Read"), HDLocalized(@"Write"), HDLocalized(@"Execute")];
        c.text = names[(NSUInteger)indexPath.row];
        mode_t bit = hd_permission_bit(indexPath.section, indexPath.row);
        UISwitch *toggle = [UISwitch new];
        toggle.on = (_mode & bit) != 0;
        __weak typeof(self) weakSelf = self;
        [toggle addAction:[UIAction actionWithHandler:^(UIAction *action) {
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            if (((UISwitch *)action.sender).isOn) strongSelf->_mode |= bit;
            else strongSelf->_mode &= (mode_t)~bit;
            [strongSelf refresh];
        }] forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    cell.contentConfiguration = c;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != 0) return;
    UIAlertController *alert = hd_alert_controller(HDLocalized(@"Permissions"),
        HDLocalized(@"Enter three octal digits, like 644 or 755."), UIAlertControllerStyleAlert);
    NSString *current = [NSString stringWithFormat:@"%03o", (unsigned)_mode];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = current;
        field.keyboardType = UIKeyboardTypeNumberPad;
    }];
    [alert addAction:hd_alert_action(HDLocalized(@"Cancel"), UIAlertActionStyleCancel, nil)];
    __weak typeof(self) weakSelf = self;
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:hd_alert_action(HDLocalized(@"OK"), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        typeof(self) strongSelf = weakSelf;
        NSString *text = [weakAlert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (!strongSelf) return;
        NSCharacterSet *octal = [[NSCharacterSet characterSetWithCharactersInString:@"01234567"] invertedSet];
        if (text.length != 3 || [text rangeOfCharacterFromSet:octal].location != NSNotFound) {
            hd_alert(strongSelf, HDLocalized(@"Not changed"), HDLocalized(@"Enter three octal digits, like 644 or 755."));
            return;
        }
        strongSelf->_mode = (mode_t)strtoul(text.UTF8String, NULL, 8) & 0777;
        [strongSelf refresh];
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)save
{
    // The owner keeps what it needs to use the item: read and write, and for a
    // folder execute (to open it). Taking one away is confirmed first.
    mode_t needed = S_IRUSR | S_IWUSR | (_folder ? S_IXUSR : 0);
    if ((_original & needed & ~_mode) != 0) {
        UIAlertController *alert = hd_alert_controller(HDLocalized(@"Permissions"),
            HDLocalized(@"Without read and write for the owner (and execute, for a folder), the app this belongs to and HD Files may no longer be able to use it. Change anyway?"),
            UIAlertControllerStyleAlert);
        [alert addAction:hd_alert_action(HDLocalized(@"Cancel"), UIAlertActionStyleCancel, nil)];
        __weak typeof(self) weakSelf = self;
        [alert addAction:hd_alert_action(HDLocalized(@"Change Anyway"), UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
            [weakSelf apply];
        })];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    [self apply];
}

- (void)apply
{
    NSString *path = _path;
    NSDictionary *identity = _identity;
    mode_t mode = _mode;
    self.navigationItem.rightBarButtonItem.enabled = NO;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *error = nil;
        BOOL ok = hd_chmod_expecting(path, mode, identity, &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            if (!ok) {
                [strongSelf refresh];
                hd_alert(strongSelf, HDLocalized(@"Not changed"), error);
                return;
            }
            strongSelf->_original = mode;
            if (strongSelf->_changed) strongSelf->_changed(mode);
            [strongSelf.navigationController popViewControllerAnimated:YES];
        });
    });
}

@end

@interface HDFolderSearchViewController : UITableViewController
// `query` nil: the largest files under `path` instead of matching names.
- (instancetype)initWithPath:(NSString *)path query:(nullable NSString *)query readOnly:(BOOL)readOnly;
@end

@implementation HDFolderSearchViewController {
    NSString *_root, *_query, *_status;
    BOOL _readOnly;
    NSArray<HDItem *> *_matches;
    HDScanCancellation *_cancellation;
}

- (instancetype)initWithPath:(NSString *)path query:(NSString *)query readOnly:(BOOL)readOnly
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _root = [path copy];
        _query = [query copy];
        _readOnly = readOnly;
        self.title = query ?: HDLocalized(@"Largest Files");
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    _status = HDLocalized(@"Searching…");
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:HDLocalized(@"Stop")
        style:UIBarButtonItemStylePlain target:self action:@selector(stopSearch)];
    HDScanCancellation *cancellation = [HDScanCancellation new];
    _cancellation = cancellation;
    NSString *root = _root, *query = _query;
    __weak typeof(self) weakSelf = self;
    // Its own queue: a long walk must not hold up file loads and saves on hd_io.
    static dispatch_queue_t searchQueue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ searchQueue = dispatch_queue_create("wqfiles.folder-search", DISPATCH_QUEUE_SERIAL); });
    dispatch_async(searchQueue, ^{
        CFAbsoluteTime lastProgress = 0;
        NSMutableArray<NSString *> *pending = [NSMutableArray arrayWithObject:root];
        NSMutableArray<HDItem *> *matches = [NSMutableArray new];
        NSUInteger visited = 0;
        BOOL unreadable = NO, limited = NO;
        // Largest files: every regular file is a candidate; the top 100 are kept.
        BOOL largest = query == nil;
        const NSUInteger entryLimit = largest ? 300000 : 100000, matchLimit = largest ? NSUIntegerMax : 1000, largestShown = 100;
        while (pending.count && !cancellation.isCancelled && !limited) {
            @autoreleasepool {
                NSString *folder = pending.lastObject;
                [pending removeLastObject];
                struct stat parent;
                if (!hd_stat(folder, &parent) || !S_ISDIR(parent.st_mode)) {
                    unreadable = YES;
                    continue;
                }
                NSArray<NSString *> *names = hd_list(folder, NULL);
                if (!names) unreadable = YES;
                for (NSString *name in names) {
                    if (cancellation.isCancelled) break;
                    if (visited++ >= entryLimit || matches.count >= matchLimit) { limited = YES; break; }
                    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                    if (now - lastProgress > 0.3) {
                        lastProgress = now;
                        NSString *text = largest
                            ? HDLocalizedFormat(@"Measuring… %lu items checked", (unsigned long)visited)
                            : HDLocalizedFormat(@"Searching… %lu items checked, %lu found",
                                                (unsigned long)visited, (unsigned long)matches.count);
                        dispatch_async(dispatch_get_main_queue(), ^{
                            HDFolderSearchViewController *screen = weakSelf;
                            if (!screen || !screen->_cancellation) return;
                            screen->_status = text;
                            [screen.tableView reloadData];
                        });
                    }
                    @autoreleasepool {
                        NSString *path = [folder stringByAppendingPathComponent:name];
                        struct stat st;
                        if (!hd_stat(path, &st)) { unreadable = YES; continue; }
                        if (S_ISDIR(st.st_mode)) [pending addObject:path];
                        if (largest ? !S_ISREG(st.st_mode)
                                    : (!(S_ISDIR(st.st_mode) || S_ISREG(st.st_mode)) || ![name localizedStandardContainsString:query])) continue;
                        HDItem *item = [HDItem new];
                        item.path = path;
                        item.name = name;
                        item.isDir = S_ISDIR(st.st_mode);
                        item.isRegular = S_ISREG(st.st_mode);
                        item.size = (unsigned long long)st.st_size;
                        item.identity = hd_identity_for_stat(&st);
                        [matches addObject:item];
                        // Keep memory bounded: trim to the largest few now and then.
                        if (largest && matches.count >= largestShown * 20) {
                            [matches sortUsingComparator:^NSComparisonResult(HDItem *a, HDItem *b) {
                                return a.size == b.size ? NSOrderedSame : (a.size > b.size ? NSOrderedAscending : NSOrderedDescending);
                            }];
                            [matches removeObjectsInRange:NSMakeRange(largestShown, matches.count - largestShown)];
                        }
                    }
                }
            }
        }
        [matches sortUsingComparator:^NSComparisonResult(HDItem *a, HDItem *b) {
            if (largest && a.size != b.size) return a.size > b.size ? NSOrderedAscending : NSOrderedDescending;
            NSComparisonResult order = [a.name localizedStandardCompare:b.name];
            return order == NSOrderedSame ? [a.path localizedStandardCompare:b.path] : order;
        }];
        if (largest && matches.count > largestShown) [matches removeObjectsInRange:NSMakeRange(largestShown, matches.count - largestShown)];
        dispatch_async(dispatch_get_main_queue(), ^{
            HDFolderSearchViewController *screen = weakSelf;
            if (!screen) return;
            screen->_cancellation = nil;
            screen->_matches = matches;
            screen.navigationItem.rightBarButtonItem = nil;
            if (cancellation.isCancelled) screen->_status = HDLocalized(@"Search stopped. Results may be incomplete.");
            else if (limited) screen->_status = largest ? HDLocalized(@"Item limit reached: only part of the folder was measured. Try a smaller folder.")
                                                        : HDLocalized(@"Search limit reached. Try a smaller folder or a more specific name.");
            else if (unreadable) screen->_status = HDLocalized(@"Some items could not be searched.");
            else if (largest) screen->_status = matches.count ? HDLocalizedFormat(@"The %lu largest of %lu items checked.", (unsigned long)matches.count, (unsigned long)visited)
                                                              : HDLocalized(@"No files.");
            else screen->_status = matches.count ? nil : HDLocalized(@"No matching names.");
            [screen.tableView reloadData];
        });
    });
}

- (void)stopSearch
{
    [_cancellation cancel];
    self.navigationItem.rightBarButtonItem.enabled = NO;
}

- (void)viewDidDisappear:(BOOL)animated
{
    [super viewDidDisappear:animated];
    if (self.isMovingFromParentViewController || !self.navigationController)
        [_cancellation cancel];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return (NSInteger)_matches.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    return _status;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    HDItem *item = _matches[(NSUInteger)indexPath.row];
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"match"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"match"];
    UIListContentConfiguration *content = [UIListContentConfiguration subtitleCellConfiguration];
    content.text = item.name;
    NSUInteger prefix = [_root hasSuffix:@"/"] ? _root.length : _root.length + 1;
    NSString *relative = item.path.length > prefix ? [item.path substringFromIndex:prefix] : item.path;
    content.secondaryText = _query ? relative
        : [NSString stringWithFormat:@"%@ · %@", hd_size_text(item.size), relative.stringByDeletingLastPathComponent.length ? relative.stringByDeletingLastPathComponent : @"."];
    content.secondaryTextProperties.numberOfLines = 2;
    content.image = [UIImage systemImageNamed:item.isDir ? @"folder" : @"doc"];
    cell.contentConfiguration = content;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    HDItem *item = _matches[(NSUInteger)indexPath.row];
    dispatch_async(hd_io(), ^{
        BOOL current = [item.identity isEqualToDictionary:hd_item_identity(item.path)];
        dispatch_async(dispatch_get_main_queue(), ^{
            UINavigationController *nav = self.navigationController;
            if (nav.topViewController != self) return;
            if (!current) { hd_alert(self, @"Not found", HDVerbatim(item.path)); return; }
            if (item.isDir) {
                HDDirViewController *folder = [[HDDirViewController alloc] initWithPath:item.path title:item.name];
                folder.readOnly = self->_readOnly;
                [nav pushViewController:folder animated:YES];
            } else {
                hd_open_file(nav, item.path, self->_readOnly, HDOpenAuto);
            }
        });
    });
}

@end

#pragma mark - Custom inspectors (#45)

// Shows what a user-installed inspector script returns for one file: its
// sections as a table, console.log lines at the end. Tap a row to copy its
// value; Share sends everything as text.
@interface HDInspectorViewController : UITableViewController
- (instancetype)initWithPath:(NSString *)path inspector:(HDInspector *)inspector;
@end

@implementation HDInspectorViewController {
    NSString *_path;
    HDInspector *_inspector;
    HDInspectorResult *_result;
    NSArray<NSString *> *_log;
    NSString *_status;       // running / error text
    BOOL _failed;
}

- (instancetype)initWithPath:(NSString *)path inspector:(HDInspector *)inspector
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _path = [path copy];
        _inspector = inspector;
        self.title = HDVerbatim(inspector.name);
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAction
                                                                                           target:self action:@selector(share:)];
    self.navigationItem.rightBarButtonItem.enabled = NO;
    [self run];
}

- (void)run
{
    _status = HDLocalized(@"Running the inspector…");
    _failed = NO;
    [self.tableView reloadData];
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("wq.inspector", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0)); });
    NSString *path = _path;
    HDInspector *inspector = _inspector;
    __weak typeof(self) weakSelf = self;
    dispatch_async(queue, ^{
        if (!weakSelf) return;   // left before it started
        NSString *error = nil;
        struct stat st = {0};
        BOOL found = hd_stat(path, &st);
        NSData *bytes = found ? hd_read(path, HDInspectorMaxInputBytes + 1, &error) : nil;
        BOOL truncated = bytes.length > HDInspectorMaxInputBytes;
        if (truncated) bytes = [bytes subdataWithRange:NSMakeRange(0, HDInspectorMaxInputBytes)];
        NSArray *log = nil;
        HDInspectorResult *result = bytes
            ? hd_inspector_run(inspector, bytes, truncated, path.lastPathComponent, (unsigned long long)st.st_size, 2.0, &log, &error) : nil;
        if (!bytes && !error) error = HDLocalized(@"The file can't be read.");
        hd_log(@"inspector %@ on %@: %@", inspector.name, path.lastPathComponent, result ? @"OK" : error);
        dispatch_async(dispatch_get_main_queue(), ^{
            HDInspectorViewController *strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf->_result = result;
            strongSelf->_log = log;
            strongSelf->_failed = result == nil;
            strongSelf->_status = result ? (result.capped ? HDLocalized(@"The result was shortened to the inspector limits.") : nil) : error;
            if (result.title.length) strongSelf.title = HDVerbatim(result.title);
            strongSelf.navigationItem.rightBarButtonItem.enabled = result != nil;
            [strongSelf.tableView reloadData];
        });
    });
}

// Sections: [status] + result sections + [log].
- (BOOL)hasStatus { return _status.length > 0; }
- (NSInteger)resultOffset { return self.hasStatus ? 1 : 0; }

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
    return self.resultOffset + (NSInteger)_result.sections.count + (_log.count ? 1 : 0);
}

- (HDInspectorSection *)sectionAt:(NSInteger)section
{
    NSInteger i = section - self.resultOffset;
    return i >= 0 && i < (NSInteger)_result.sections.count ? _result.sections[(NSUInteger)i] : nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    if (self.hasStatus && section == 0) return 1;
    HDInspectorSection *s = [self sectionAt:section];
    if (!s) return (NSInteger)_log.count;
    return (NSInteger)s.rows.count + (s.text.length ? 1 : 0);
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    if (self.hasStatus && section == 0) return nil;
    HDInspectorSection *s = [self sectionAt:section];
    return s ? s.title : HDLocalizedNullable(@"Log");
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    if (section != [self numberOfSectionsInTableView:tableView] - 1 || _failed) return nil;
    return HDLocalizedFormat(@"From the inspector in %@. Tap a value to copy it.", _inspector.folder.lastPathComponent);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"i"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"i"];
    UIListContentConfiguration *c = UIListContentConfiguration.subtitleCellConfiguration;
    c.textProperties.numberOfLines = 0;
    c.secondaryTextProperties.numberOfLines = 0;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    if (self.hasStatus && indexPath.section == 0) {
        c.text = _status;
        c.textProperties.color = _failed ? UIColor.systemRedColor : UIColor.secondaryLabelColor;
        c.secondaryText = _failed ? HDLocalized(@"Fix the inspector's script, then tap to run it again.") : nil;
        cell.contentConfiguration = c;
        cell.selectionStyle = _failed ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
        return cell;
    }
    HDInspectorSection *s = [self sectionAt:indexPath.section];
    UIFont *mono = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular];
    if (!s) {
        c.text = HDVerbatim(_log[(NSUInteger)indexPath.row]);
        c.textProperties.font = mono;
    } else if ((NSUInteger)indexPath.row < s.rows.count) {
        HDInspectorRow *row = s.rows[(NSUInteger)indexPath.row];
        // Short pairs side by side; otherwise the label above the value.
        UIListContentConfiguration *v = UIListContentConfiguration.valueCellConfiguration;
        if (row.value.length <= 40 && row.label.length <= 30) {
            v.text = row.label.length ? HDVerbatim(row.label) : @" ";
            v.secondaryText = HDVerbatim(row.value);
            v.secondaryTextProperties.numberOfLines = 0;
            cell.contentConfiguration = v;
            return cell;
        }
        c.text = row.label.length ? HDVerbatim(row.label) : nil;
        c.textProperties.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        c.textProperties.color = UIColor.secondaryLabelColor;
        c.secondaryText = HDVerbatim(row.value);
        c.secondaryTextProperties.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
        c.secondaryTextProperties.color = UIColor.labelColor;
    } else {
        c.text = HDVerbatim(s.text);
        c.textProperties.font = mono;
    }
    cell.contentConfiguration = c;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.hasStatus && indexPath.section == 0) { if (_failed) [self run]; return; }
    HDInspectorSection *s = [self sectionAt:indexPath.section];
    NSString *copy = !s ? _log[(NSUInteger)indexPath.row]
        : (NSUInteger)indexPath.row < s.rows.count ? s.rows[(NSUInteger)indexPath.row].value : s.text;
    UIPasteboard.generalPasteboard.string = copy;
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [haptic impactOccurred];
}

- (void)share:(UIBarButtonItem *)sender
{
    if (!_result) return;
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[_result.plainText] applicationActivities:nil];
    share.popoverPresentationController.barButtonItem = sender;
    [self presentViewController:share animated:YES completion:nil];
}

@end

// Touch and hold → Add to / Remove from Cache Cleaner.
static void hd_toggle_cache_cleaner_target(UIViewController *host, NSString *path, BOOL isDir)
{
    NSString *container = nil;
    NSString *relative = HDCacheCustomRelativeForPath(path, &container);
    if (!relative) return;
    NSDictionary *existing = hd_cache_custom_target_for_path(path);
    if (existing) {
        hd_cache_custom_target_remove(existing[@"bundle"], relative);
        hd_alert(host, @"Removed from Cache Cleaner", HDLocalizedFormat(@"%@ is no longer offered in the Cache Cleaner. Nothing was deleted.", HDVerbatim(path.lastPathComponent)));
        return;
    }
    __weak UIViewController *weakHost = host;
    dispatch_async(hd_io(), ^{
        NSString *bundle = hd_container_label(container);
        NSString *app = bundle ? (hd_display_name(bundle) ?: bundle) : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController *h = weakHost;
            if (!h) return;
            if (!bundle.length) {
                hd_alert(h, @"Not Added", HDLocalized(@"The app this folder belongs to can't be identified, so it can't be added."));
                return;
            }
            NSString *what = isDir
                ? HDLocalizedFormat(@"The Cache Cleaner will offer to empty “%@” of %@ (the folder itself stays).", HDVerbatim(path.lastPathComponent), HDVerbatim(app))
                : HDLocalizedFormat(@"The Cache Cleaner will offer to delete “%@” of %@.", HDVerbatim(path.lastPathComponent), HDVerbatim(app));
            UIAlertController *alert = hd_alert_controller(@"Add to Cache Cleaner?",
                HDVerbatim([what stringByAppendingFormat:@"\n\n%@", HDLocalized(@"Always Select: it's selected after every scan and by Select All, like caches. Select by Hand: you pick it each time. You can change this later by touching and holding it in the Cache Cleaner.\n\nOnly add what the app can do without: anything it keeps there (drafts, downloads, logins) is gone once cleaned.")]),
                UIAlertControllerStyleAlert);
            [alert addAction:hd_alert_action(@"Always Select", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
                hd_cache_custom_target_add(bundle, app, container, relative, !isDir, YES);
            })];
            [alert addAction:hd_alert_action(@"Select by Hand", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
                hd_cache_custom_target_add(bundle, app, container, relative, !isDir, NO);
            })];
            [alert addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
            [h presentViewController:alert animated:YES completion:nil];
        });
    });
}

// Settings → Inspectors: the folder they're installed in.
static void hd_open_inspectors_folder(UINavigationController *nav)
{
    [nav pushViewController:[[HDDirViewController alloc] initWithPath:hd_inspectors_folder() title:HDLocalized(@"Inspectors")] animated:YES];
}

static NSString *hd_inspectors_summary(void)
{
    NSUInteger n = hd_inspectors_in(hd_inspectors_folder(), NULL).count;
    return n ? [NSNumberFormatter localizedStringFromNumber:@(n) numberStyle:NSNumberFormatterDecimalStyle] : HDLocalized(@"None");
}

// A .zip opened with HD Files (share sheet, Files app): installed as an
// inspector when it holds one, otherwise explained.
static void hd_install_inspector_url(UIViewController *host, NSURL *url)
{
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *temp = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingString:@".zip"]];
        BOOL scoped = [url startAccessingSecurityScopedResource];
        NSError *copyError = nil;
        BOOL copied = [NSFileManager.defaultManager copyItemAtURL:url toURL:[NSURL fileURLWithPath:temp] error:&copyError];
        if (scoped) [url stopAccessingSecurityScopedResource];
        NSString *error = copied ? nil : copyError.localizedDescription;
        BOOL replaced = NO;
        HDInspector *inspector = copied ? hd_inspector_install_zip(temp, hd_inspectors_folder(), &replaced, &error) : nil;
        [NSFileManager.defaultManager removeItemAtPath:temp error:nil];
        hd_log(@"inspectors: install %@: %@", url.lastPathComponent, inspector ? inspector.folder.lastPathComponent : error);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!host) return;
            if (inspector)
                hd_alert(host, replaced ? @"Inspector Updated" : @"Inspector Installed",
                         HDVerbatim(HDLocalizedFormat(@"“%@” is ready. Long-press a file and choose Open As → Custom Inspector… to use it.", inspector.name)));
            else
                hd_alert(host, @"Not an Inspector", HDVerbatim(error ?: @"?"));
        });
    });
}

// Open As → Custom Inspector…: the installed inspectors for this file; one
// match opens directly, several (or none matching) ask which to use.
static void hd_open_custom_inspector(UIViewController *host, NSString *path, UIView *source)
{
    NSString *folder = hd_inspectors_folder();
    NSArray<NSString *> *problems = nil;
    NSArray<HDInspector *> *all = hd_inspectors_in(folder, &problems);
    for (NSString *p in problems) hd_log(@"inspectors: skipped %@", p);
    UINavigationController *nav = host.navigationController;
    void (^open)(HDInspector *) = ^(HDInspector *inspector) {
        [nav pushViewController:[[HDInspectorViewController alloc] initWithPath:path inspector:inspector] animated:YES];
    };
    if (!all.count) {
        NSString *message = HDLocalized(@"Custom inspectors are small JavaScript programs that show a file's contents your way. Put one folder per inspector (manifest.json and inspect.js) into HD Files' Inspectors folder, also reachable in the Files app. The README on GitHub describes the format.");
        if (problems.count) message = [message stringByAppendingFormat:@"\n\n%@", [problems componentsJoinedByString:@"\n"]];
        UIAlertController *alert = hd_alert_controller(@"No Custom Inspectors", message, UIAlertControllerStyleAlert);
        [alert addAction:hd_alert_action(@"Open Inspectors Folder", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
            [nav pushViewController:[[HDDirViewController alloc] initWithPath:folder title:HDLocalized(@"Inspectors")] animated:YES];
        })];
        [alert addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
        [host presentViewController:alert animated:YES completion:nil];
        return;
    }
    NSArray<HDInspector *> *matching = [all filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(HDInspector *i, NSDictionary *__unused b) {
        return [i matchesFileName:path.lastPathComponent];
    }]];
    if (matching.count == 1) { open(matching.firstObject); return; }
    NSArray<HDInspector *> *offer = matching.count ? matching : all;
    NSString *message = matching.count ? nil
        : HDLocalizedFormat(@"No inspector is set up for .%@ files. Use one anyway?", path.pathExtension.length ? path.pathExtension : @"?");
    UIAlertController *sheet = hd_alert_controller(@"Custom Inspector", message, UIAlertControllerStyleActionSheet);
    for (HDInspector *inspector in offer)
        [sheet addAction:hd_alert_action(HDVerbatim(inspector.name), UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) { open(inspector); })];
    [sheet addAction:hd_alert_action(@"Open Inspectors Folder", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        [nav pushViewController:[[HDDirViewController alloc] initWithPath:folder title:HDLocalized(@"Inspectors")] animated:YES];
    })];
    [sheet addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    sheet.popoverPresentationController.sourceView = source ?: host.view;
    sheet.popoverPresentationController.sourceRect = (source ?: host.view).bounds;
    [host presentViewController:sheet animated:YES completion:nil];
}

@interface HDDirViewController ()
- (BOOL)hd_wantsToolbar;
@end

@implementation HDDirViewController {
    NSString *_path;
    NSArray<HDItem *> *_all;     // everything in the folder
    // Per listing, not per tap, cell or keystroke: both read the disk.
    NSArray<NSString *> *_backupUnitPaths;   // deletable backup units among _items
    NSArray<HDItem *> *_backupUnitsFor;      // the _items they were computed for
    NSSet<NSString *> *_backedUpIDs;         // apps with a backup (Backed Up filter); nil = not read yet
    BOOL _allEnumerated;         // _all came from container enumeration (the folder itself can't be listed)
    BOOL _recordedRecent;        // added to Recent when it first appeared
    NSArray<HDItem *> *_items;   // what the search lets through (shown)
    NSString *_query;
    UILabel *_pathLabel;
    UIView *_headerBox;
    NSString *_scanStatus;
    float _scanFraction;          // progress bar under _scanStatus; negative hides it
    UIProgressView *_scanBar;
    CGFloat _headerWidth;
    NSString *_error;
    BOOL _labels;
    BOOL _backupManager;
    BOOL _backupStorage;
    BOOL _selectingBackups;
    NSMutableSet<NSString *> *_selectedBackups;
    UIBarButtonItem *_selectItem;
    UIBarButtonItem *_menuItem;
    UIBarButtonItem *_doneItem;
    UIBarButtonItem *_deleteItem;
    UIBarButtonItem *_allItem;
    NSString *_baseTitle;
    HDScanCancellation *_scanCancellation;
    NSUInteger _scanGeneration;
    BOOL _scanInFlight;
    BOOL _scanNeedsRefresh;
    NSTimeInterval _lastReloadFinished;
    NSArray<NSString *> *_indexTitles;          // sidebar letters, when sorted by name
    NSDictionary<NSString *, NSNumber *> *_indexRows;   // letter -> first row
    BOOL _selectingFiles;
    BOOL _importingFolder;
    NSMutableOrderedSet<NSString *> *_selectedFiles;
    UIBarButtonItem *_fileSelectItem;
    UIBarButtonItem *_fileDoneItem;
    UIBarButtonItem *_fileAllItem;
    HDScanCancellation *_sizeCancellation;   // Show Folder Sizes
    HDVisibleFolders *_visibleFolders;
    BOOL _reloadKeepsSizes;                  // opening or returning: cached sizes stay
}

- (instancetype)initWithPath:(NSString *)path title:(NSString *)title
{
    if ((self = [super initWithStyle:UITableViewStylePlain])) {
        _path = [path copy];
        self.title = title ?: (path.lastPathComponent.length ? path.lastPathComponent : @"/");
        _baseTitle = self.title;
        _selectedBackups = [NSMutableSet new];
        _selectedFiles = [NSMutableOrderedSet new];
        // The tab bar stays hidden while browsing (the selection toolbar needs the room).
        // Not on iPad: its tab bar sits at the top, and hiding it there leaves the
        // navigation bar on the previous screen (no back button, wrong title).
        self.hidesBottomBarWhenPushed = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone;
        // Container parents: show bundle/group identifiers instead of UUIDs.
        NSString *parent = path.lastPathComponent;
        _labels = [@[@"Application", @"AppGroup", @"PluginKitPlugin", @"InternalDaemon", @"System"] containsObject:parent];
        NSString *appBackups = hd_app_backup_root();
        NSString *fileBackups = hd_backup_root();
        _backupManager = appBackups.length &&
            ([_path isEqualToString:appBackups] || [_path hasPrefix:[appBackups stringByAppendingString:@"/"]]);
        _backupStorage = _backupManager ||
            (fileBackups.length && ([_path isEqualToString:fileBackups] || [_path hasPrefix:[fileBackups stringByAppendingString:@"/"]]));
    }
    return self;
}

- (void)storeIconsChanged:(NSNotification *)note { (void)note; hd_reload_visible_rows(self.tableView); }

- (void)viewDidLoad
{
    [super viewDidLoad];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(storeIconsChanged:) name:HDStoreIconsChangedNotification object:nil];
    if (hd_prism_enabled()) {
        hd_prism_install_background(self);
        self.tableView.backgroundColor = [UIColor clearColor];
    }
    self.refreshControl = [UIRefreshControl new];
    [self.refreshControl addTarget:self action:@selector(userRefresh) forControlEvents:UIControlEventValueChanged];
    __weak typeof(self) weakSelf = self;
    NSString *path = _path;
    NSMutableArray<UIMenuElement *> *menuItems = [NSMutableArray new];
    if (!self.readOnly && !_backupStorage) {
        [menuItems addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"New Folder") image:[UIImage systemImageNamed:@"folder.badge.plus"] identifier:nil
                          handler:^(UIAction *__unused a) { [weakSelf promptNewFolder]; }]];
        [menuItems addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Import Files") image:[UIImage systemImageNamed:@"square.and.arrow.down"] identifier:nil
                          handler:^(UIAction *__unused a) { [weakSelf importFile]; }]];
        [menuItems addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Import Folder") image:[UIImage systemImageNamed:@"folder.badge.plus"] identifier:nil
                          handler:^(UIAction *__unused a) { [weakSelf importFolder]; }]];
    }
    [menuItems addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Copy Path") image:[UIImage systemImageNamed:@"doc.on.doc"] identifier:nil
                          handler:^(UIAction *__unused a) { UIPasteboard.generalPasteboard.string = path; }]];
    [menuItems addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Share on Wi-Fi…") image:[UIImage systemImageNamed:@"wifi"] identifier:nil
                          handler:^(UIAction *__unused a) { [weakSelf shareOnWiFi]; }]];
    [menuItems addObject:[UIDeferredMenuElement elementWithUncachedProvider:^(void (^completion)(NSArray<UIMenuElement *> *)) {
        HDDirViewController *folder = weakSelf;
        if (!folder) { completion(@[]); return; }
        NSString *favoritePath = HDCanonicalVarPath(path);
        BOOL saved = hd_favorite_index(hd_favorites(), favoritePath) != NSNotFound;
        UIAction *favorite = [UIAction actionWithTitle:HDLocalized(saved ? @"Remove from Favorites" : @"Add to Favorites")
                                                image:[UIImage systemImageNamed:saved ? @"star.slash" : @"star"] identifier:nil
                                              handler:^(UIAction *__unused action) {
            HDDirViewController *current = weakSelf;
            if (current) hd_set_favorite(favoritePath, current->_baseTitle, current.readOnly, !saved);
        }];
        completion(@[favorite]);
    }]];
    if (!_labels) {
        [menuItems addObject:[UIAction actionWithTitle:HDLocalized(@"Search Inside Folders…") image:[UIImage systemImageNamed:@"magnifyingglass"]
                                          identifier:nil handler:^(UIAction *__unused action) { [weakSelf promptFolderSearch]; }]];
        [menuItems addObject:[UIAction actionWithTitle:HDLocalized(@"Largest Files") image:[UIImage systemImageNamed:@"chart.bar.doc.horizontal"]
                                          identifier:nil handler:^(UIAction *__unused action) {
            HDDirViewController *folder = weakSelf;
            if (!folder) return;
            HDFolderSearchViewController *largest = [[HDFolderSearchViewController alloc] initWithPath:folder->_path query:nil
                readOnly:folder.readOnly || folder->_backupStorage];
            [folder.navigationController pushViewController:largest animated:YES];
        }]];
    }
    // Built when the menu opens, so the checkmarks show the current order.
    [menuItems addObject:[UIDeferredMenuElement elementWithUncachedProvider:^(void (^completion)(NSArray<UIMenuElement *> *)) {
        HDSortKey current = hd_sort_key();
        BOOL ascending = hd_sort_ascending();
        NSMutableArray *sortActions = [NSMutableArray new];
        NSArray *titles = @[@"Name", @"Date Modified", @"Date Created", @"Size"];
        for (NSInteger key = HDSortName; key <= HDSortSize; key++) {
            UIAction *action = [UIAction actionWithTitle:HDLocalizedNullable(titles[(NSUInteger)key]) image:nil identifier:nil handler:^(UIAction *__unused a) {
                hd_choose_sort((HDSortKey)key);
                [weakSelf resortAfterChange];
            }];
            if (key == current) {
                action.state = UIMenuElementStateOn;
                action.subtitle = hd_sort_direction_text((HDSortKey)key, ascending);
            }
            [sortActions addObject:action];
        }
        UIAction *folders = [UIAction actionWithTitle:HDLocalizedNullable(@"Folders on Top") image:nil identifier:nil handler:^(UIAction *__unused a) {
            [NSUserDefaults.standardUserDefaults setBool:!hd_folders_first() forKey:kHDFoldersFirstPref];
            [weakSelf resortAfterChange];
        }];
        folders.state = hd_folders_first() ? UIMenuElementStateOn : UIMenuElementStateOff;
        UIMenu *order = [UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[folders]];
        UIMenu *sort = [UIMenu menuWithTitle:HDLocalizedNullable(@"Sort By") image:[UIImage systemImageNamed:@"arrow.up.arrow.down"] identifier:nil options:0
                                    children:[sortActions arrayByAddingObject:order]];
        sort.subtitle = HDLocalizedFormat(@"%@, %@", HDLocalizedNullable(titles[(NSUInteger)current]), hd_sort_direction_text(current, ascending));
        HDDirViewController *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf->_labels) { completion(@[sort]); return; }
        // Container lists filter like Apps (issue #44).
        NSInteger shown = strongSelf.containerFilter;
        NSArray *filterTitles = @[@"All", @"Apple", @"Other", @"Backed Up"];
        NSMutableArray *filters = [NSMutableArray new];
        for (NSInteger i = 0; i < (NSInteger)filterTitles.count; i++) {
            if (i == 3 && !strongSelf.offersBackedUpFilter) continue;
            UIAction *f = [UIAction actionWithTitle:HDLocalizedNullable(filterTitles[(NSUInteger)i]) image:nil identifier:nil handler:^(UIAction *__unused a) {
                [NSUserDefaults.standardUserDefaults setInteger:i forKey:kHDContainerFilterPref];
                [weakSelf resortAfterChange];
            }];
            f.state = i == shown ? UIMenuElementStateOn : UIMenuElementStateOff;
            [filters addObject:f];
        }
        UIMenu *show = [UIMenu menuWithTitle:HDLocalizedNullable(@"Show") image:[UIImage systemImageNamed:@"line.3.horizontal.decrease.circle"]
                                  identifier:nil options:0 children:filters];
        show.subtitle = HDLocalizedNullable(filterTitles[(NSUInteger)shown]);
        completion(@[sort, show]);
    }]];
    _menuItem = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"]
                                                 menu:[UIMenu menuWithChildren:menuItems]];
    if (_backupStorage) {
        _selectItem = [[UIBarButtonItem alloc] initWithTitle:HDLocalizedNullable(@"Select") style:UIBarButtonItemStylePlain
                                                       target:self action:@selector(enterBackupSelection)];
        _selectItem.enabled = NO;
    } else if ([self canEditHere]) {
        _fileSelectItem = [[UIBarButtonItem alloc] initWithTitle:HDLocalizedNullable(@"Select") style:UIBarButtonItemStylePlain
                                                           target:self action:@selector(enterFileSelection)];
    }
    [self restoreRightItems];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(updateToolbar)
                                               name:kHDMoveChanged object:nil];
    [self updateToolbar];
    [self updateHeader];
    UISearchController *search = [[UISearchController alloc] initWithSearchResultsController:nil];
    search.searchResultsUpdater = self;
    search.obscuresBackgroundDuringPresentation = NO;
    search.searchBar.placeholder = _labels ? HDLocalized(@"Search names and bundle IDs") : HDLocalized(@"Search this folder");
    search.searchBar.autocapitalizationType = UITextAutocapitalizationTypeNone;
    search.searchBar.autocorrectionType = UITextAutocorrectionTypeNo;
    self.navigationItem.searchController = search;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;
    _reloadKeepsSizes = YES;
    [self reload];
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    // Folder sizes stopped while another screen was in front: carry on
    // (sizes already measured come from the cache).
    if (!_scanInFlight && _all && (!_sizeCancellation || _sizeCancellation.isCancelled))
        [self measureFolderSizesOf:_all generation:_scanGeneration];
    // Recent: once per screen, so going back up doesn't reorder the list.
    if (!_recordedRecent) {
        _recordedRecent = YES;
        hd_add_recent(_path, _baseTitle, YES, self.readOnly);
    }
    // The folder in front is the one to reopen at the next launch.
    if (![NSUserDefaults.standardUserDefaults boolForKey:kHDReopenOffPref])
        [NSUserDefaults.standardUserDefaults setObject:@{ @"path": _path, @"title": _baseTitle ?: _path.lastPathComponent,
                                                           @"readOnly": @(self.readOnly) } forKey:kHDLastFolderPref];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self updateToolbar];
    if (_scanInFlight) return;
    NSTimeInterval age = NSDate.date.timeIntervalSinceReferenceDate - _lastReloadFinished;
    if (_scanNeedsRefresh || _lastReloadFinished <= 0 || age > 2.0) {
        _reloadKeepsSizes = YES;
        [self reload];
    }
}

- (void)viewWillDisappear:(BOOL)animated
{
    [super viewWillDisappear:animated];
    if (_selectingBackups) [self exitBackupSelection];
    if (_selectingFiles) [self exitFileSelection];
    // Keep the scan, its progress and refresh state until it finishes. Leaving
    // this view is not a request to cancel; reload supersedes an older scan.
}

// With the search field active, this view presents the search controller
// (definesPresentationContext), and iOS refuses anything else presented from
// here: Rename, Delete, New Folder… and their messages did nothing during a
// search. Present them over the search instead.
- (void)presentViewController:(UIViewController *)controller animated:(BOOL)animated completion:(void (^)(void))completion
{
    UIViewController *presenter = hd_presentation_host(self);
    if (presenter != self && controller != presenter) {
        [presenter presentViewController:controller animated:animated completion:completion];
        return;
    }
    [super presentViewController:controller animated:animated completion:completion];
}

// Closes a progress window this view put up, and only that: dismissing from
// self would also close an active search it sits on.
static void hd_dismiss_hud(UIAlertController *hud, void (^finish)(void))
{
    UIViewController *presenter = hud.presentingViewController;
    if (presenter && presenter.presentedViewController == hud) [presenter dismissViewControllerAnimated:YES completion:finish];
    else finish();
}

- (void)viewDidDisappear:(BOOL)animated
{
    [super viewDidDisappear:animated];
    if (!self.presentedViewController && self.navigationController.topViewController != self) {
        hd_share_cancel(self);
    }
    // Folder sizes share one queue: the folder in front measures, not this
    // one. Measured sizes are kept; the rest resume when it's back.
    [_sizeCancellation cancel];
}

// Wi-Fi sharing of this folder. Container roots (App Data and so on) can't be
// listed directly; the server gets the containers this screen found instead.
- (void)shareOnWiFi
{
    // Never list here: on a container root that goes through the sandbox
    // access path and can take long enough to freeze the screen.
    NSArray<HDWebEntry *> *entries = nil;
    if (_allEnumerated) {
        NSMutableArray<HDWebEntry *> *list = [NSMutableArray new];
        for (HDItem *item in _all) {
            HDWebEntry *entry = [HDWebEntry new];
            entry.path = item.path;
            entry.label = item.label;
            [list addObject:entry];
        }
        entries = list;
    }
    hd_present_wifi_sharing(self, _path, _baseTitle ?: _path.lastPathComponent, entries, !self.readOnly && !_backupStorage);
}

// Device strip, then the full path in normal-size text that wraps at the
// slashes (the navigation bar's prompt shrank it until unreadable). Tap to copy.
- (void)updateHeader
{
    CGFloat width = self.tableView.bounds.size.width ?: self.view.bounds.size.width;
    if (!_pathLabel) {
        _pathLabel = [UILabel new];
        _pathLabel.numberOfLines = 2;
        _pathLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        _pathLabel.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
        _pathLabel.semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;
        _pathLabel.textAlignment = NSTextAlignmentLeft;   // paths read left to right in every language
        _pathLabel.textColor = UIColor.secondaryLabelColor;
        _pathLabel.userInteractionEnabled = YES;
        [_pathLabel addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(copyPath)]];
    }
    if (!_headerBox) {
        _headerBox = hd_device_header(width);
        [_headerBox addSubview:_pathLabel];
        self.tableView.tableHeaderView = _headerBox;
    }
    // Zero-width spaces after each slash let lines break between components.
    NSString *breakable = [_path stringByReplacingOccurrencesOfString:@"/" withString:@"/\u200B"];
    _pathLabel.text = _scanStatus ? [NSString stringWithFormat:@"%@\n%@", breakable, _scanStatus] : breakable;
    CGFloat side = 16, top = kHDDeviceStripHeight + 8;
    CGSize fit = [_pathLabel sizeThatFits:CGSizeMake(width - 2 * side, CGFLOAT_MAX)];
    CGFloat height = top + ceil(fit.height) + 10;
    // Loading progress, easier to follow than the small counter text.
    BOOL showBar = _scanStatus && _scanFraction >= 0;
    if (showBar && !_scanBar) {
        _scanBar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        [_headerBox addSubview:_scanBar];
    }
    _scanBar.hidden = !showBar;
    if (showBar) {
        [_scanBar setProgress:MIN(1.0f, _scanFraction) animated:NO];
        _scanBar.frame = CGRectMake(side, height - 2, width - 2 * side, 4);
        height += 12;
    }
    CGFloat oldHeight = _headerBox.frame.size.height;
    _headerBox.frame = CGRectMake(0, 0, width, height);
    _pathLabel.frame = CGRectMake(side, top, width - 2 * side, ceil(fit.height));
    _headerWidth = width;
    if (fabs(height - oldHeight) > 0.5) self.tableView.tableHeaderView = _headerBox;
}

- (void)viewDidLayoutSubviews
{
    [super viewDidLayoutSubviews];
    if (fabs(self.tableView.bounds.size.width - _headerWidth) > 0.5) [self updateHeader];
}

- (void)promptFolderSearch
{
    UIAlertController *alert = hd_alert_controller(@"Search Inside Folders…", nil, UIAlertControllerStyleAlert);
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = HDLocalized(@"Name");
        field.text = self.navigationItem.searchController.searchBar.text;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.returnKeyType = UIReturnKeySearch;
    }];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [alert addAction:hd_alert_action(@"Search", UIAlertActionStyleDefault, ^(UIAlertAction *__unused action) {
        NSString *query = [weakAlert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!query.length) return;
        HDFolderSearchViewController *results = [[HDFolderSearchViewController alloc] initWithPath:self->_path
            query:query readOnly:self.readOnly || self->_backupStorage];
        [self.navigationController pushViewController:results animated:YES];
    })];
    alert.preferredAction = alert.actions.lastObject;
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)copyPath
{
    UIPasteboard.generalPasteboard.string = _path;
    _scanStatus = HDLocalized(@"Path copied");
    _scanFraction = -1;
    [self updateHeader];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if ([self->_scanStatus isEqualToString:HDLocalized(@"Path copied")]) { self->_scanStatus = nil; [self updateHeader]; }
    });
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController
{
    NSString *q = [searchController.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    _query = q.length ? q : nil;
    [self applyFilter];
    [self.tableView reloadData];
}

// App name, bundle or group ID, or file name; case and accents ignored.
- (BOOL)offersBackedUpFilter { return [_path.lastPathComponent isEqualToString:@"Application"]; }

- (NSInteger)containerFilter
{
    if (!_labels) return 0;
    NSInteger filter = [NSUserDefaults.standardUserDefaults integerForKey:kHDContainerFilterPref];
    if (filter < 0 || filter > 3 || (filter == 3 && !self.offersBackedUpFilter)) return 0;
    return filter;
}

- (void)applyFilter
{
    NSArray<HDItem *> *shown = _all ?: @[];
    NSInteger filter = self.containerFilter;
    if (filter) {
        NSSet *backedUp = _backedUpIDs;
        if (filter == 3 && !backedUp) {
            NSMutableSet *ids = [NSMutableSet new];
            NSString *root = hd_app_backup_root();
            for (NSString *bid in [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:nil]) {
                if ([bid hasPrefix:@"."]) continue;
                NSArray *units = [NSFileManager.defaultManager contentsOfDirectoryAtPath:[root stringByAppendingPathComponent:bid] error:nil];
                for (NSString *u in units) if (![u hasPrefix:@"."]) { [ids addObject:bid]; break; }
            }
            backedUp = _backedUpIDs = ids;
        }
        shown = [shown filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(HDItem *item, NSDictionary *__unused b) {
            NSString *identifier = item.bundleID ?: item.label ?: @"";
            if (filter == 1) return hd_id_is_apple(identifier);
            if (filter == 2) return !hd_id_is_apple(identifier);
            return [backedUp containsObject:identifier];
        }]];
    }
    if (_query) {
        NSStringCompareOptions opts = NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch;
        NSString *q = _query;
        shown = [shown filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(HDItem *item, NSDictionary *__unused b) {
            for (NSString *field in @[item.label ?: @"", item.name ?: @"", item.bundleID ?: @""])
                if ([field rangeOfString:q options:opts].location != NSNotFound) return YES;
            return NO;
        }]];
    }
    _items = hd_sorted_items(shown, hd_is_app_backup_folder(_path));
    // Alphabet sidebar: only for longer lists sorted by name.
    NSMutableArray *titles = [NSMutableArray new];
    NSMutableDictionary *rows = [NSMutableDictionary new];
    if (hd_sort_key() == HDSortName && _items.count >= 25) {
        // Folders on Top makes two alphabetical runs. One index over both
        // would list the letters out of order, so it covers the longer run.
        NSUInteger folders = 0;
        for (HDItem *item in _items) if (item.isDir) folders++;
        BOOL mixed = hd_folders_first() && folders && folders < _items.count;
        BOOL indexFolders = folders * 2 >= _items.count;
        [_items enumerateObjectsUsingBlock:^(HDItem *item, NSUInteger row, BOOL *__unused stop) {
            if (mixed && item.isDir != indexFolders) return;
            NSString *letter = hd_index_letter(item.label ?: item.name);
            if (!rows[letter]) { rows[letter] = @(row); [titles addObject:letter]; }
        }];
    }
    _indexTitles = titles.count > 1 ? titles : nil;
    _indexRows = rows;
    // A filled menu button shows that a Show filter hides some containers.
    _menuItem.image = [UIImage systemImageNamed:filter ? @"ellipsis.circle.fill" : @"ellipsis.circle"];
    [self updateEmptyState];
}

// An empty list says so instead of showing a blank screen: an empty folder,
// or a search or Show filter that matches nothing.
- (void)updateEmptyState
{
    UIContentUnavailableConfiguration *config = nil;
    if (_all && !_error && !_items.count) {
        if (_all.count) {
            config = [UIContentUnavailableConfiguration searchConfiguration];
            if (!_query.length) {
                config.text = HDLocalized(@"No Matches");
                config.secondaryText = HDLocalized(@"The Show filter hides everything in this list.");
            }
        } else if (!_scanInFlight) {
            config = [UIContentUnavailableConfiguration emptyConfiguration];
            config.image = [UIImage systemImageNamed:@"folder"];
            config.text = HDLocalized(@"Empty Folder");
            config.secondaryText = HDLocalized(@"There are no files or folders in here.");
        }
    }
    self.contentUnavailableConfiguration = config;
}

- (NSArray<NSString *> *)sectionIndexTitlesForTableView:(UITableView *)tableView
{
    return _selectingBackups || _selectingFiles || _error ? nil : _indexTitles;
}

- (NSInteger)tableView:(UITableView *)tableView sectionForSectionIndexTitle:(NSString *)title atIndex:(NSInteger)index
{
    NSNumber *row = _indexRows[title];
    if (row && row.unsignedIntegerValue < _items.count)
        [tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:row.integerValue inSection:0]
                         atScrollPosition:UITableViewScrollPositionTop animated:NO];
    return -1;   // already scrolled to the row; the list has one section
}

- (void)resortAfterChange
{
    [self applyFilter];
    [self.tableView reloadData];
    [self.tableView reloadSectionIndexTitles];
}

#pragma mark Backup multi-selection

- (NSArray<NSString *> *)backupUnitPathsInItems
{
    if (_backupUnitPaths && _backupUnitsFor == _items) return _backupUnitPaths;
    NSMutableArray<NSString *> *paths = [NSMutableArray new];
    for (HDItem *item in _items)
        if (hd_backup_unit_deletable(item.path)) [paths addObject:item.path];
    _backupUnitPaths = paths;
    _backupUnitsFor = _items;
    return paths;
}

- (void)updateBackupSelectionAvailability
{
    if (!_selectItem) return;   // not a backup folder: no Select button, nothing to check
    _selectItem.enabled = !_selectingBackups && [self backupUnitPathsInItems].count > 0;
}

- (void)updateBackupSelectionBar
{
    _deleteItem.enabled = _selectedBackups.count > 0;
    _allItem.enabled = _selectedBackups.count < [self backupUnitPathsInItems].count;
}

- (void)enterBackupSelection
{
    if ([self backupUnitPathsInItems].count == 0) {
        hd_alert(self, @"Nothing to select", @"Only complete backup folders can be selected here.");
        return;
    }
    _selectingBackups = YES;
    [_selectedBackups removeAllObjects];
    if (!_doneItem) {
        _doneItem = [[UIBarButtonItem alloc] initWithTitle:HDLocalizedNullable(@"Done") style:hd_primary_button_style()
                                                       target:self action:@selector(exitBackupSelection)];
        _deleteItem = [[UIBarButtonItem alloc] initWithTitle:HDLocalizedNullable(@"Delete") style:UIBarButtonItemStylePlain
                                                       target:self action:@selector(deleteSelectedBackups)];
        _deleteItem.tintColor = UIColor.systemRedColor;
        _allItem = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"checkmark.circle"]
                                                     style:UIBarButtonItemStylePlain
                                                    target:self action:@selector(selectAllBackups)];
        _allItem.accessibilityLabel = HDLocalizedNullable(@"Select All");
    }
    self.refreshControl.enabled = NO;
    self.tableView.allowsMultipleSelection = YES;
    self.title = HDLocalizedNullable(@"Select Backups");
    self.navigationItem.rightBarButtonItems = @[_allItem, _deleteItem, _doneItem];
    [self updateBackupSelectionBar];
    [self.tableView reloadData];
}

- (void)exitBackupSelection
{
    if (!_selectingBackups) return;
    _selectingBackups = NO;
    [_selectedBackups removeAllObjects];
    self.tableView.allowsMultipleSelection = NO;
    self.refreshControl.enabled = YES;
    self.title = _baseTitle;
    [self restoreRightItems];
    [self.tableView reloadData];
    [self updateBackupSelectionAvailability];
}

- (void)selectAllBackups
{
    NSArray<NSString *> *paths = [self backupUnitPathsInItems];
    [_selectedBackups addObjectsFromArray:paths];
    [self updateBackupSelectionBar];
    [self.tableView reloadData];
}

- (void)deleteSelectedBackups
{
    if (hd_refuse_if_deleting_off(self)) return;
    NSArray<NSString *> *paths = [_selectedBackups.allObjects sortedArrayUsingSelector:@selector(compare:)];
    if (paths.count == 0) return;
    NSString *message = HDLocalizedFormat(@"Selected: %lu. This permanently removes the selection and all its contents. It cannot be undone.",
                                          (unsigned long)paths.count);
    UIAlertController *alert = hd_alert_controller(@"Delete backups?", message, UIAlertControllerStyleAlert);
    [alert addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [alert addAction:hd_alert_action(@"Delete", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
        [self exitBackupSelection];
        [self runIO:^BOOL(NSString **error) {
            NSString *first = nil;
            for (NSString *path in paths) {
                NSString *failure = nil;
                if (!hd_delete_backup(path, &failure) && first == nil)
                    first = failure ?: @"Could not remove a backup.";
            }
            if (first) {
                if (error) *error = [NSString stringWithFormat:@"%@ Some selected backups may still exist.", first];
                return NO;
            }
            return YES;
        } failure:HDLocalizedNullable(@"Cannot delete backups")];
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark File selection, Move, Compress, Extract

// Ordinary folders where files may be created, moved and deleted: not
// read-only areas, not backup storage, not the container lists themselves.
- (BOOL)canEditHere
{
    return !self.readOnly && !_backupStorage && !_labels;
}

- (void)restoreRightItems
{
    if (_backupStorage && _selectItem) self.navigationItem.rightBarButtonItems = @[_selectItem, _menuItem];
    else if (_fileSelectItem) self.navigationItem.rightBarButtonItems = @[_fileSelectItem, _menuItem];
    else self.navigationItem.rightBarButtonItems = @[_menuItem];
}

- (BOOL)hd_wantsToolbar
{
    return _selectingFiles || gHDMovePaths.count > 0;
}

- (BOOL)canMoveHere
{
    if (![self canEditHere] || _error || !gHDMovePaths.count) return NO;
    NSString *destination = HDCanonicalVarPath(_path);
    for (NSString *path in gHDMovePaths) {
        NSString *source = HDCanonicalVarPath(path);
        if ([source.stringByDeletingLastPathComponent isEqualToString:destination]) return NO;
        if ([destination isEqualToString:source] || [destination hasPrefix:[source stringByAppendingString:@"/"]]) return NO;
    }
    return YES;
}

- (void)updateToolbar
{
    _fileSelectItem.enabled = !_error && _all.count > 0;
    UIBarButtonItem *flex = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    if (_selectingFiles) {
        BOOL any = _selectedFiles.count > 0;
        UIBarButtonItem *move = [[UIBarButtonItem alloc] initWithTitle:HDLocalizedNullable(@"Move") style:UIBarButtonItemStylePlain
                                                                target:self action:@selector(moveSelectedFiles)];
        UIBarButtonItem *zip = [[UIBarButtonItem alloc] initWithTitle:HDLocalizedNullable(@"Compress") style:UIBarButtonItemStylePlain
                                                               target:self action:@selector(compressSelectedFiles)];
        UIBarButtonItem *del = [[UIBarButtonItem alloc] initWithTitle:HDLocalizedNullable(@"Delete") style:UIBarButtonItemStylePlain
                                                               target:self action:@selector(deleteSelectedFiles)];
        del.tintColor = UIColor.systemRedColor;
        UIBarButtonItem *rename = [[UIBarButtonItem alloc] initWithTitle:HDLocalizedNullable(@"Rename") style:UIBarButtonItemStylePlain
                                                                  target:self action:@selector(renameSelectedFile)];
        move.enabled = zip.enabled = del.enabled = any;
        rename.enabled = _selectedFiles.count == 1;   // issue #41
        self.toolbarItems = hd_deleting_allowed() ? @[move, flex, rename, flex, zip, flex, del] : @[move, flex, rename, flex, zip];
    } else if (gHDMovePaths.count) {
        UIBarButtonItem *cancel = [[UIBarButtonItem alloc] initWithTitle:HDLocalizedNullable(@"Cancel") style:UIBarButtonItemStylePlain
                                                                  target:self action:@selector(cancelMove)];
        UILabel *label = [UILabel new];
        label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        label.textColor = UIColor.secondaryLabelColor;
        label.text = gHDCopyPending ? HDLocalized(@"Copy to Folder…") : gHDMovePaths.count == 1
            ? HDLocalizedFormat(@"Moving “%@”", gHDMovePaths.firstObject.lastPathComponent)
            : HDLocalizedFormat(@"Moving %lu items", (unsigned long)gHDMovePaths.count);
        label.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [label sizeToFit];
        CGRect frame = label.frame;
        frame.size.width = MIN(frame.size.width, 180);
        label.frame = frame;
        UIBarButtonItem *info = [[UIBarButtonItem alloc] initWithCustomView:label];
        UIBarButtonItem *here = [[UIBarButtonItem alloc] initWithTitle:HDLocalizedNullable(gHDCopyPending ? @"Copy Here" : @"Move Here") style:hd_primary_button_style()
                                                                target:self action:gHDCopyPending ? @selector(copyHere) : @selector(moveHere)];
        here.enabled = [self canMoveHere];
        self.toolbarItems = @[cancel, flex, info, flex, here];
    } else {
        self.toolbarItems = nil;
    }
    if (self.navigationController.topViewController == self)
        [self.navigationController setToolbarHidden:![self hd_wantsToolbar] animated:YES];
}

- (void)updateFileSelectionTitle
{
    self.title = _selectedFiles.count
        ? HDLocalizedFormat(@"%lu Selected", (unsigned long)_selectedFiles.count) : HDLocalized(@"Select Items");
    _fileAllItem.enabled = _selectedFiles.count < _items.count;
    [self updateToolbar];
}

- (void)enterFileSelection
{
    if (_error || _items.count == 0) return;
    _selectingFiles = YES;
    [_selectedFiles removeAllObjects];
    if (!_fileDoneItem) {
        _fileDoneItem = [[UIBarButtonItem alloc] initWithTitle:HDLocalizedNullable(@"Done") style:hd_primary_button_style()
                                                        target:self action:@selector(exitFileSelection)];
        _fileAllItem = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"checkmark.circle"]
                                                         style:UIBarButtonItemStylePlain
                                                        target:self action:@selector(selectAllFiles)];
        _fileAllItem.accessibilityLabel = HDLocalizedNullable(@"Select All");
    }
    self.refreshControl.enabled = NO;
    self.navigationItem.rightBarButtonItems = @[_fileDoneItem, _fileAllItem];
    [self updateFileSelectionTitle];
    [self.tableView reloadData];
    [self.tableView reloadSectionIndexTitles];
}

- (void)exitFileSelection
{
    if (!_selectingFiles) return;
    _selectingFiles = NO;
    [_selectedFiles removeAllObjects];
    self.refreshControl.enabled = YES;
    self.title = _baseTitle;
    [self restoreRightItems];
    [self updateToolbar];
    [self.tableView reloadData];
    [self.tableView reloadSectionIndexTitles];
}

- (void)selectAllFiles
{
    for (HDItem *item in _items) [_selectedFiles addObject:item.path];
    [self updateFileSelectionTitle];
    [self.tableView reloadData];
}

- (NSArray<NSString *> *)selectedFilePaths
{
    return _selectedFiles.array.copy;
}

// The identity each path had when it was listed (NSNull when unknown), so a
// later delete or move acts only on the selected objects.
- (NSArray *)identitiesForPaths:(NSArray<NSString *> *)paths
{
    NSMutableDictionary<NSString *, NSDictionary *> *listed = [NSMutableDictionary new];
    for (HDItem *item in _all) if (item.identity) listed[item.path] = item.identity;
    NSMutableArray *identities = [NSMutableArray new];
    for (NSString *path in paths) [identities addObject:listed[path] ?: hd_item_identity(path) ?: (id)NSNull.null];
    return identities;
}

- (void)moveSelectedFiles
{
    NSArray<NSString *> *paths = [self selectedFilePaths];
    if (!paths.count) return;
    NSArray *identities = [self identitiesForPaths:paths];
    [self exitFileSelection];
    [self startMove:paths identities:identities];
}

- (void)startMove:(NSArray<NSString *> *)paths identities:(NSArray *)identities
{
    hd_set_move_paths(paths, identities, NO);
    hd_alert(self, paths.count == 1 ? HDLocalized(@"Move") : HDLocalizedFormat(@"Move %lu items", (unsigned long)paths.count),
             @"Open the folder you want to move to, then tap Move Here at the bottom. Any app's folder works.");
}

- (void)startCopy:(HDItem *)item
{
    if (!item.identity || item.isLink || !(item.isRegular || item.isDir)) return;
    hd_set_move_paths(@[item.path], @[item.identity], YES);
    hd_alert(self, @"Copy to Folder…", @"Open the destination folder, then tap Copy Here.");
}

- (void)copyHere
{
    if (!gHDCopyPending || ![self canMoveHere]) return;
    NSString *source = gHDMovePaths.firstObject;
    NSDictionary *identity = hd_identity_at(gHDMoveIdentities, 0);
    NSString *folder = _path;
    hd_set_move_paths(nil, nil, NO);
    [self runBusy:HDLocalized(@"Copy") failure:HDLocalized(@"Copying failed.")
             work:^BOOL(NSString **error, NSString **__unused note) {
        struct stat st;
        if (!identity || !hd_stat(source, &st) || ![identity isEqualToDictionary:hd_identity_for_stat(&st)]) {
            *error = HDLocalized(@"The item was moved, replaced or changed after it was selected. It was left as it is.");
            return NO;
        }
        // A same-named item there is kept; the copy gets "Name 2".
        NSString *name = hd_free_name_in(folder, source.lastPathComponent, [NSMutableSet new]);
        if (!name) { *error = HDLocalized(@"No free name in this folder"); return NO; }
        NSString *destination = [folder stringByAppendingPathComponent:name];
        return S_ISDIR(st.st_mode) ? hd_copy_tree_new(source, destination, nil, error)
                                  : hd_create_file_from(destination, source, error);
    }];
}

- (void)cancelMove
{
    hd_set_move_paths(nil, nil, NO);
}

// Whether the main file and every -wal/-journal of path's SQLite set are in
// `selected`.
static BOOL hd_sqlite_set_selected(NSString *path, NSSet<NSString *> *selected)
{
    NSString *dir = path.stringByDeletingLastPathComponent;
    NSString *base = [dir stringByAppendingPathComponent:hd_sqlite_family_base(path.lastPathComponent)];
    if (![selected containsObject:base]) return NO;
    for (NSString *suffix in @[@"-wal", @"-journal"]) {
        NSString *companion = [base stringByAppendingString:suffix];
        struct stat st;
        if (lstat(companion.fileSystemRepresentation, &st) == 0 && ![selected containsObject:companion]) return NO;
    }
    return YES;
}

- (void)moveHere
{
    NSArray<NSString *> *paths = gHDMovePaths;
    NSArray *identities = gHDMoveIdentities;
    if (![self canMoveHere]) return;
    NSString *dest = _path;
    hd_set_move_paths(nil, nil, NO);
    [self runIO:^BOOL(NSString **error) {
        NSUInteger failed = 0;
        NSString *first = nil;
        NSSet<NSString *> *selected = [NSSet setWithArray:paths];
        for (NSNumber *index in hd_sqlite_family_order(paths)) {
            NSUInteger i = index.unsignedIntegerValue;
            NSString *path = paths[i];
            NSString *e = nil;
            // A SQLite file whose main file and -wal/-journal are all selected
            // moves even with rows still in the -wal: the set moves together
            // (main file first).
            BOOL wholeSet = hd_sqlite_set_selected(path, selected);
            if (!(wholeSet ? hd_move_set_member_expecting(path, dest, hd_identity_at(identities, i), &e)
                           : hd_move_expecting(path, dest, hd_identity_at(identities, i), &e))) {
                failed++;
                if (!first) first = [NSString stringWithFormat:@"%@: %@", path.lastPathComponent, e ?: @"failed"];
            }
        }
        if (failed && error) {
            *error = paths.count == 1 ? first
                : HDLocalizedFormat(@"Items not moved: %lu of %lu.\n\n%@", (unsigned long)failed, (unsigned long)paths.count, first);
        }
        return failed == 0;
    } failure:HDLocalizedNullable(@"Cannot move")];
}

// Which SQLite set a selected file belongs to: its folder and base name.
static NSString *hd_sqlite_set_key(NSString *path)
{
    return [path.stringByDeletingLastPathComponent stringByAppendingPathComponent:
            hd_sqlite_family_base(path.lastPathComponent)].lowercaseString;
}

- (void)deleteSelectedFiles
{
    if (hd_refuse_if_deleting_off(self)) return;
    NSArray<NSString *> *paths = [self selectedFilePaths];
    if (!paths.count) return;
    NSArray *identities = [self identitiesForPaths:paths];
    BOOL folders = NO, special = NO;
    for (NSString *path in paths) {
        struct stat st;
        BOOL known = lstat(path.fileSystemRepresentation, &st) == 0 || hd_stat(path, &st);
        if (known && S_ISDIR(st.st_mode)) folders = YES;
        else if (known && !S_ISREG(st.st_mode)) special = YES;
    }
    if (folders) { [self exitFileSelection]; [self confirmDeleteFolders:paths identities:identities]; return; }
    NSString *title = paths.count == 1 ? HDLocalizedFormat(@"Delete “%@”?", paths.firstObject.lastPathComponent)
                                       : HDLocalizedFormat(@"Delete %lu items?", (unsigned long)paths.count);
    // Links and special files have no backup; say so instead of promising one.
    UIAlertController *alert = hd_alert_controller(title, special
        ? @"Files are copied to Backups first. Links and special files (pipes, sockets) are removed without a backup and can't be restored."
        : @"Files are copied to Backups first.", UIAlertControllerStyleAlert);
    [alert addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [alert addAction:hd_alert_action(@"Delete", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
        [self exitFileSelection];
        [self runIO:^BOOL(NSString **error) {
            NSUInteger failed = 0;
            NSString *first = nil;
            // Each SQLite database before its -wal/-shm, which are skipped
            // when the database itself was not deleted: the set stays whole.
            NSMutableDictionary<NSString *, NSString *> *failedSets = [NSMutableDictionary new];
            for (NSNumber *index in hd_sqlite_family_order(paths)) {
                NSUInteger i = index.unsignedIntegerValue;
                NSString *path = paths[i];
                NSString *set = hd_sqlite_set_key(path);
                NSString *e = failedSets[set] ? hd_sqlite_family_skipped_text(failedSets[set]) : nil;
                if (e || !hd_delete_expecting(path, hd_identity_at(identities, i), &e)) {
                    failed++;
                    if (!failedSets[set]) failedSets[set] = path.lastPathComponent;
                    if (!first) first = [NSString stringWithFormat:@"%@: %@", path.lastPathComponent, e ?: @"failed"];
                }
            }
            if (failed && error) {
                *error = paths.count == 1 ? first
                    : HDLocalizedFormat(@"Items not deleted: %lu of %lu.\n\n%@", (unsigned long)failed, (unsigned long)paths.count, first);
            }
            return failed == 0;
        } failure:HDLocalizedNullable(@"Cannot delete")];
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

// "Name.zip", or "Name 2.zip" when that is taken in this folder.
- (NSString *)unusedName:(NSString *)base extension:(NSString *)extension
{
    NSMutableSet<NSString *> *taken = [NSMutableSet new];
    for (HDItem *item in _all) [taken addObject:item.name.lowercaseString];
    for (NSUInteger n = 1; n < 10000; n++) {
        NSString *stem = n == 1 ? base : [NSString stringWithFormat:@"%@ %lu", base, (unsigned long)n];
        NSString *name = extension.length ? [stem stringByAppendingPathExtension:extension] : stem;
        if (![taken containsObject:name.lowercaseString]) return name;
    }
    return [NSString stringWithFormat:@"%@ %@", base, NSUUID.UUID.UUIDString];
}

// Runs a long ZIP job with a progress alert that can cancel it. The job calls
// `finishing` before its final step (publishing the result); a cancel that
// arrives too late to stop it is reported as such, not as nothing done.
- (void)runArchiveJob:(NSString *)title failure:(NSString *)failureTitle
                 work:(BOOL (^)(HDArchiveCancelled cancelled, HDArchiveProgress progress, void (^finishing)(void),
                                NSString **error, NSString **note))work
{
    [self runArchiveJob:title failure:failureTitle work:work done:nil];
}

// `done` runs on success (not after a cancel) instead of showing the note;
// it gets the note to show where it fits.
- (void)runArchiveJob:(NSString *)title failure:(NSString *)failureTitle
                 work:(BOOL (^)(HDArchiveCancelled cancelled, HDArchiveProgress progress, void (^finishing)(void),
                                NSString **error, NSString **note))work
                 done:(void (^)(NSString *note))done
{
    HDScanCancellation *cancellation = [HDScanCancellation new];
    UIAlertController *hud = hd_alert_controller(title, @"Starting…", UIAlertControllerStyleAlert);
    [hud addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, ^(UIAlertAction *__unused a) { [cancellation cancel]; })];
    [self presentViewController:hud animated:YES completion:nil];
    __block CFAbsoluteTime lastUpdate = 0;
    __block BOOL finishingShown = NO;   // main queue only
    HDArchiveProgress progress = ^(unsigned long long bytes) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - lastUpdate < 0.25) return;
        lastUpdate = now;
        NSString *text = hd_size_text(bytes);
        dispatch_async(dispatch_get_main_queue(), ^{ if (!finishingShown) hud.message = text; });
    };
    void (^finishing)(void) = ^{
        dispatch_async(dispatch_get_main_queue(), ^{ finishingShown = YES; hud.message = HDLocalized(@"Finishing…"); });
    };
    HDArchiveCancelled cancelled = ^BOOL { return cancellation.isCancelled; };
    dispatch_async(hd_io(), ^{
        NSString *error = nil, *note = nil;
        BOOL ok = work(cancelled, progress, finishing, &error, &note);
        BOOL wasCancelled = cancellation.isCancelled;
        // A clean cancel leaves nothing behind and needs no message; any other
        // failure (including a cancel that couldn't clean up) is reported.
        BOOL quietCancel = !ok && wasCancelled && (!error || [error isEqualToString:@"Cancelled"]);
        dispatch_async(dispatch_get_main_queue(), ^{
            void (^finish)(void) = ^{
                if (!ok && !quietCancel) hd_alert(self, failureTitle, error ?: @"Unknown error");
                else if (ok && wasCancelled)
                    hd_alert(self, title, note ? [NSString stringWithFormat:@"%@\n\n%@", HDLocalized(@"It had already finished when you cancelled, so the result was kept."), note]
                                               : HDLocalized(@"It had already finished when you cancelled, so the result was kept."));
                else if (ok && done) { [self reload]; done(note); return; }
                else if (ok && note) hd_alert(self, title, note);
                [self reload];
            };
            hd_dismiss_hud(hud, finish);
        });
    });
}

- (void)compressSelectedFiles
{
    NSArray<NSString *> *paths = [self selectedFilePaths];
    if (!paths.count) return;
    [self exitFileSelection];
    [self compressPaths:paths];
}

- (void)compressPaths:(NSArray<NSString *> *)paths
{
    NSString *base = paths.count == 1 ? paths.firstObject.lastPathComponent : @"Archive";
    NSString *zipName = [self unusedName:base extension:@"zip"];
    NSString *dest = [_path stringByAppendingPathComponent:zipName];
    [self runArchiveJob:HDLocalized(@"Compressing") failure:HDLocalizedNullable(@"Cannot compress")
                   work:^BOOL(HDArchiveCancelled cancelled, HDArchiveProgress progress, void (^finishing)(void),
                              NSString **error, NSString **note) {
        NSString *work = hd_temp_work_dir(@"wq-zip");
        if (!work) { *error = @"Can't create a temporary folder"; return NO; }
        NSString *local = [work stringByAppendingPathComponent:zipName];
        NSUInteger skipped = 0;
        BOOL ok = hd_zip_write(paths, local, hd_app_archive_io(), cancelled, progress, &skipped, error);
        if (ok && cancelled()) ok = NO;
        // Writing the finished ZIP into place can't be interrupted halfway.
        if (ok) { finishing(); ok = hd_create_file_from(dest, local, error); }
        [NSFileManager.defaultManager removeItemAtPath:work error:nil];
        hd_log(@"compress: %lu item(s) -> %@: %@", (unsigned long)paths.count, dest, ok ? @"OK" : *error);
        if (ok && skipped)
            *note = skipped == 1
                ? HDLocalizedFormat(@"Created %@. %lu symbolic link or special file was left out.",
                                    zipName, (unsigned long)skipped)
                : HDLocalizedFormat(@"Created %@. %lu symbolic links or special files were left out.",
                                    zipName, (unsigned long)skipped);
        return ok;
    }];
}

- (void)extractZip:(NSString *)zipPath
{
    [self extractZip:zipPath open:NO];
}

// Tapping a ZIP (issue #41): extract it next to itself and open the folder,
// or open the file itself as before.
- (void)offerZipOpen:(HDItem *)item
{
    UIAlertController *sheet = hd_alert_controller(HDVerbatim(item.name), nil, UIAlertControllerStyleActionSheet);
    [sheet addAction:hd_alert_action(@"Extract and Open", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        [self extractZip:item.path open:YES];
    })];
    [sheet addAction:hd_alert_action(@"Open as File", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        self->_scanNeedsRefresh = YES;
        hd_open_file(self.navigationController, item.path, self.readOnly, HDOpenAuto);
    })];
    [sheet addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    NSUInteger row = [_items indexOfObject:item];
    UITableViewCell *cell = row == NSNotFound ? nil : [self.tableView cellForRowAtIndexPath:[NSIndexPath indexPathForRow:(NSInteger)row inSection:0]];
    sheet.popoverPresentationController.sourceView = cell ?: self.view;
    sheet.popoverPresentationController.sourceRect = (cell ?: self.view).bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)extractZip:(NSString *)zipPath open:(BOOL)openAfter
{
    NSString *base = zipPath.lastPathComponent.stringByDeletingPathExtension;
    NSString *folder = [self unusedName:base.length ? base : @"Archive" extension:nil];
    NSString *dest = [_path stringByAppendingPathComponent:folder];
    [self runArchiveJob:HDLocalized(@"Extracting") failure:HDLocalizedNullable(@"Cannot extract")
                   work:^BOOL(HDArchiveCancelled cancelled, HDArchiveProgress progress, void (^finishing)(void),
                              NSString **error, NSString **note) {
        NSString *work = hd_temp_work_dir(@"wq-unzip");
        if (!work) { *error = @"Can't create a temporary folder"; return NO; }
        NSString *local = [work stringByAppendingPathComponent:folder];
        [NSFileManager.defaultManager createDirectoryAtPath:local withIntermediateDirectories:NO attributes:nil error:nil];
        // The files exist twice for a moment (temporary copy, then in place).
        struct statfs fs;
        unsigned long long available = statfs(work.fileSystemRepresentation, &fs) == 0
            ? (unsigned long long)fs.f_bavail * fs.f_bsize : 0;
        unsigned long long reserve = 256ull * 1024 * 1024;
        unsigned long long limit = available > reserve ? (available - reserve) / 2 : 0;
        NSUInteger files = 0, skipped = 0;
        BOOL ok = hd_zip_extract(zipPath, local, hd_app_archive_io(), limit, cancelled, progress, &files, &skipped, error);
        if (ok && cancelled()) ok = NO;
        // All or nothing: copied next to the destination, then published by
        // one rename that never replaces an item that appeared meanwhile.
        // Cancelling still works until that rename.
        if (ok) { finishing(); ok = hd_copy_tree_new(local, dest, cancelled, error); }
        [NSFileManager.defaultManager removeItemAtPath:work error:nil];
        hd_log(@"extract: %@ -> %@: %@ (%lu files, %lu skipped)", zipPath, dest, ok ? @"OK" : *error,
               (unsigned long)files, (unsigned long)skipped);
        if (ok && skipped) {
            NSString *key;
            if (files == 1 && skipped == 1)
                key = @"Extracted %lu file into %@. %lu symbolic link in the ZIP was left out.";
            else if (files == 1)
                key = @"Extracted %lu file into %@. %lu symbolic links in the ZIP were left out.";
            else if (skipped == 1)
                key = @"Extracted %lu files into %@. %lu symbolic link in the ZIP was left out.";
            else
                key = @"Extracted %lu files into %@. %lu symbolic links in the ZIP were left out.";
            *note = HDLocalizedFormat(key, (unsigned long)files, folder, (unsigned long)skipped);
        }
        return ok;
    } done:openAfter ? ^(NSString *note) {
        HDDirViewController *dir = [[HDDirViewController alloc] initWithPath:dest title:folder];
        dir.readOnly = self.readOnly;
        [self.navigationController pushViewController:dir animated:YES];
        if (note) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            hd_alert(dir, HDLocalized(@"Extracting"), note);
        });
    } : nil];
}

// Pull to refresh: container lists are scanned again instead of reused.
- (void)userRefresh
{
    hd_enumerate_invalidate();
    hd_display_names_reset_miss();
    [self reload];
}

- (void)reload
{
    // Any other reload follows a change here (delete, move, save, extract) or
    // pull to refresh: sizes below this folder are measured again.
    [_sizeCancellation cancel];
    if (!_reloadKeepsSizes) hd_folder_size_forget(_path);
    _reloadKeepsSizes = NO;
    [_scanCancellation cancel];
    HDScanCancellation *cancellation = [HDScanCancellation new];
    _scanCancellation = cancellation;
    NSUInteger generation = ++_scanGeneration;
    _scanInFlight = YES;
    _scanNeedsRefresh = NO;
    _scanStatus = nil;
    [self.refreshControl endRefreshing];
    [self updateHeader];
    NSString *path = _path;
    BOOL labels = _labels;
    BOOL enumerable = [@[@"/private/var/mobile/Containers/Data/Application",
                         @"/var/mobile/Containers/Data/Application",
                         @"/private/var/mobile/Containers/Data/PluginKitPlugin",
                         @"/var/mobile/Containers/Data/PluginKitPlugin",
                         @"/private/var/mobile/Containers/Data/InternalDaemon",
                         @"/var/mobile/Containers/Data/InternalDaemon",
                         // Listable on iOS 27; on iOS 26 only by scanning.
                         @"/private/var/mobile/Containers/Shared/AppGroup",
                         @"/var/mobile/Containers/Shared/AppGroup"] containsObject:path];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *error = nil;
        // Warm the token first: the first listing of a folder whose token was
        // evicted (a 475-container scan cycles the 192-handle cache) otherwise
        // can come back empty until the next refresh.
        (void)hd_grant(path);
        NSArray *names = hd_list(path, &error);
        if (!names) {
            usleep(250 * 1000);
            names = hd_list(path, &error);
        }
        NSArray *childPaths = nil;
        // App bundles: the app database knows every installed app's bundle
        // container, so no scan is needed when the folder can't be listed.
        BOOL bundleRoot = [path isEqualToString:@"/private/var/containers/Bundle/Application"] ||
                          [path isEqualToString:@"/var/containers/Bundle/Application"];
        if (!names && bundleRoot && !cancellation.isCancelled) {
            NSArray *bundles = hd_ls_bundle_containers();
            if (bundles.count) childPaths = bundles;
            else hd_log(@"app bundles: can't list %@ (%@) and the app database lists no bundles", path, error ?: @"no reason");
        }
        // Parent gives no token on 27.x: discover children with fsgetpath.
        if (!names && !childPaths && enumerable && !cancellation.isCancelled) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (generation != self->_scanGeneration || cancellation.isCancelled) return;
                self->_scanStatus = HDLocalized(@"Scanning inodes…");
                self->_scanFraction = 0;
                [self updateHeader];
            });
            CFAbsoluteTime scanStarted = CFAbsoluteTimeGetCurrent();
            childPaths = hd_enumerate(path, 0, cancellation, ^(int64_t done, int64_t total, NSUInteger __unused f) {
                // Time left, once the rate is known: an iOS 26 id scan can take most of an hour.
                double elapsed = CFAbsoluteTimeGetCurrent() - scanStarted;
                NSString *left = @"";
                if (elapsed > 5 && done > 0 && done < total) {
                    double remaining = elapsed * (double)(total - done) / (double)done;
                    left = remaining >= 90 ? HDLocalizedFormat(@" · about %.0f min left", ceil(remaining / 60))
                                           : HDLocalized(@" · less than 2 min left");
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (generation != self->_scanGeneration || cancellation.isCancelled) return;
                    self->_scanStatus = HDLocalizedFormat(@"Scanning inodes… %lld%% · %lu found%@", total ? (long long)(done * 100 / total) : 0, (unsigned long)f, left);
                    self->_scanFraction = total ? (float)((double)done / (double)total) : 0;
                    [self updateHeader];
                });
            });
            dispatch_async(dispatch_get_main_queue(), ^{
                if (generation != self->_scanGeneration || cancellation.isCancelled) return;
                self->_scanStatus = nil;
                [self updateHeader];
            });
        }
        if (cancellation.isCancelled) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (generation != self->_scanGeneration) return;
                self->_scanInFlight = NO;
                self->_scanNeedsRefresh = YES;
                self->_scanStatus = nil;
                [self.refreshControl endRefreshing];
                [self updateHeader];
            });
            return;
        }
        NSMutableArray<HDItem *> *items = [NSMutableArray new];
        NSUInteger labelIssues = 0;
        NSArray *entries = names ?: childPaths;
        BOOL haveFullPaths = names == nil;
        NSUInteger entryIndex = 0, entryCount = entries.count;
        for (NSString *entry in entries) {
            entryIndex++;
            // Each container needs a token and its identifier: hundreds take a
            // few seconds, so show where it is.
            if (haveFullPaths && (entryIndex == 1 || entryIndex % 10 == 0)) {
                NSUInteger shown = entryIndex;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (generation != self->_scanGeneration || cancellation.isCancelled) return;
                    self->_scanStatus = HDLocalizedFormat(@"Reading containers… %lu of %lu", (unsigned long)shown, (unsigned long)entryCount);
                    self->_scanFraction = entryCount ? (float)((double)shown / (double)entryCount) : 0;
                    [self updateHeader];
                });
            }
            if (cancellation.isCancelled) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (generation != self->_scanGeneration) return;
                    self->_scanInFlight = NO;
                    self->_scanNeedsRefresh = YES;
                    self->_scanStatus = nil;
                    [self.refreshControl endRefreshing];
                    [self updateHeader];
                });
                return;
            }
            HDItem *item = [HDItem new];
            item.name = haveFullPaths ? entry.lastPathComponent : entry;
            item.path = haveFullPaths ? entry : [path stringByAppendingPathComponent:entry];
            NSString *name = item.name;
            // Enumerated containers need a token before they can be stat'd.
            if (haveFullPaths) {
                item.isDir = YES;
                BOOL token = hd_grant(item.path);
                NSString *bid = token ? hd_container_label(item.path) : nil;
                if (!bid && bundleRoot) bid = hd_bundle_id_for_container(item.path);
                item.bundleID = bid;
                if (bid) (void)hd_app_icon(bid);   // warm the icon off the main thread
                item.label = token || bid ? (hd_display_name(bid) ?: bid ?: HDLocalized(@"(no label)")) : HDLocalized(@"NO TOKEN");
                if (!token && labelIssues < 3) {
                    hd_log(@"label: no token for %@", item.path);
                    labelIssues++;
                } else if (token && !bid.length && labelIssues < 3) {
                    // Once per container per launch; refreshes would repeat it.
                    static NSMutableSet<NSString *> *reported;
                    @synchronized ([HDItem class]) {
                        if (!reported) reported = [NSMutableSet new];
                        if (![reported containsObject:item.path]) {
                            [reported addObject:item.path];
                            hd_log(@"label: no container identifier for %@", item.path);
                        }
                    }
                    labelIssues++;
                }
            }
            struct stat st;
            if (lstat(item.path.fileSystemRepresentation, &st) == 0) {
                item.isLink = S_ISLNK(st.st_mode);
                item.isDir = S_ISDIR(st.st_mode);
                item.isRegular = S_ISREG(st.st_mode);
                item.identity = hd_identity_for_stat(&st);
                item.size = (unsigned long long)st.st_size;
                item.mode = st.st_mode;
                item.uid = st.st_uid;
                item.unreadable = !item.isLink && (item.isDir || item.isRegular) && !hd_stat_readable(&st);
                item.modified = [NSDate dateWithTimeIntervalSince1970:st.st_mtimespec.tv_sec];
                item.created = [NSDate dateWithTimeIntervalSince1970:st.st_birthtimespec.tv_sec];
            } else {
                // Folders the sandbox refuses to stat: the directory entry
                // already says whether it is a folder, so the row gets the
                // right icon instead of "0 KB" as a file.
                char kind = hd_entry_type(item.path);
                if (kind == 'd') item.isDir = YES;
                else if (kind == 'f') item.isRegular = YES;
                else if (kind == 'l') item.isLink = YES;
            }
            if (!haveFullPaths && labels && item.isDir && hd_looks_like_uuid(name)) {
                NSString *bid = hd_container_label(item.path);
                item.bundleID = bid;
                if (bid) (void)hd_app_icon(bid);   // warm the icon off the main thread
                item.label = hd_display_name(bid) ?: bid;
            }
            if (!haveFullPaths && item.isDir && !item.bundleID) {
                // App backups: AppBackups/<bundle id>/...
                if ([path.lastPathComponent isEqualToString:@"AppBackups"]) {
                    item.bundleID = name;
                    item.label = hd_display_name(name) ?: name;
                }
                // File backups mirror the original path; label container UUIDs
                // from the live container they came from.
                NSString *live = hd_backup_original_path(item.path);
                if (live && hd_looks_like_uuid(name)) {
                    NSString *bid = hd_container_label(live);
                    if (bid) { item.bundleID = bid; item.label = hd_display_name(bid) ?: bid; (void)hd_app_icon(bid); }
                }
                if ([path isEqualToString:hd_backup_root().stringByDeletingLastPathComponent]) {
                    if ([name isEqualToString:@"Backups"]) item.label = HDLocalized(@"File Backups");
                    if ([name isEqualToString:@"AppBackups"]) item.label = HDLocalized(@"App Backups");
                }
            }
            [items addObject:item];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self->_scanGeneration) return;
            self->_scanInFlight = NO;
            if (cancellation.isCancelled) {
                self->_scanNeedsRefresh = YES;
                self->_scanStatus = nil;
                [self.refreshControl endRefreshing];
                [self updateHeader];
                return;
            }
            self->_all = items;
            self->_backedUpIDs = nil;   // read again with the new listing
            self->_allEnumerated = haveFullPaths;
            [self applyFilter];
            [self countChildrenOf:items generation:generation cancellation:cancellation];
            self->_error = (names || childPaths != nil) ? nil
                : (error.length ? error
                   : !hd_engine_available() ? HDLocalized(@"The bookmark service didn't answer, so HD Files can't open other apps' folders. See Log for the reason and tap Try Again.")
                   : hd_full_scan_was_declined() ? HDLocalized(@"Not listed yet: this needs a scan of all files. Pull down to start it.")
                   : HDLocalized(@"Cannot list this folder. Container enumeration failed; see Log."));
            self->_scanStatus = nil;
            self->_lastReloadFinished = NSDate.date.timeIntervalSinceReferenceDate;
            [self.refreshControl endRefreshing];
            [self updateHeader];
            [self updateEmptyState];
            [self.tableView reloadData];
            // After _error is current and the rows are on screen: an error
            // just cleared no longer stops it, and visible rows go first.
            [self measureFolderSizesOf:items generation:generation];
            [self updateBackupSelectionAvailability];
            if (self->_selectingBackups) [self updateBackupSelectionBar];
            if (self->_selectingFiles) {
                NSMutableSet<NSString *> *present = [NSMutableSet new];
                for (HDItem *item in items) [present addObject:item.path];
                for (NSString *path in self->_selectedFiles.array.copy)
                    if (![present containsObject:path]) [self->_selectedFiles removeObject:path];
                [self updateFileSelectionTitle];
            }
            [self updateToolbar];
        });
    });
}

// Show Item Counts: list each subfolder in the background after the folder
// appears; visible rows update as counts arrive. Container lists are left out
// (hundreds of other apps' folders).
- (void)countChildrenOf:(NSArray<HDItem *> *)items generation:(NSUInteger)generation
           cancellation:(HDScanCancellation *)cancellation
{
    if (!hd_show_item_counts() || _labels) return;
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("wq.item-counts", DISPATCH_QUEUE_SERIAL); });
    __weak typeof(self) weakSelf = self;
    void (^refresh)(void) = ^{
        HDDirViewController *strongSelf = weakSelf;
        if (!strongSelf || generation != strongSelf->_scanGeneration || strongSelf->_error) return;
        NSArray *visible = strongSelf.tableView.indexPathsForVisibleRows;
        if (visible.count) [strongSelf.tableView reconfigureRowsAtIndexPaths:visible];
    };
    dispatch_async(queue, ^{
        CFAbsoluteTime lastRefresh = CFAbsoluteTimeGetCurrent();
        for (HDItem *item in items) {
            if (cancellation.isCancelled || !weakSelf) return;
            if (!item.isDir || item.isLink) continue;
            NSArray *names = hd_list(item.path, NULL);
            NSInteger count = names ? (NSInteger)names.count : -1;
            dispatch_async(dispatch_get_main_queue(), ^{ item.childCount = count; });
            if (CFAbsoluteTimeGetCurrent() - lastRefresh > 0.3) {
                lastRefresh = CFAbsoluteTimeGetCurrent();
                dispatch_async(dispatch_get_main_queue(), refresh);
            }
        }
        dispatch_async(dispatch_get_main_queue(), refresh);
    });
}

// Show Folder Sizes: measure each subfolder in the background, rows on
// screen first; visible rows update as sizes arrive. Container lists (App
// Data and the like) too: that's where sizes help most. Sorting by size
// re-sorts once, when every folder is measured.
- (void)measureFolderSizesOf:(NSArray<HDItem *> *)items generation:(NSUInteger)generation
{
    [_sizeCancellation cancel];
    _sizeCancellation = nil;
    if (!hd_show_folder_sizes() || _error) return;
    NSMutableArray<HDItem *> *todo = [NSMutableArray new];
    BOOL anyCached = NO;
    for (HDItem *item in items) {
        if (!item.isDir || item.isLink || item.unreadable) continue;
        unsigned long long bytes = 0;
        BOOL limited = NO;
        // A cached 0 is measured again: that also lists it, to say "Empty".
        if (hd_folder_size_cached(item.path, &bytes, &limited) && (bytes || limited)) {
            item.folderSize = (long long)bytes;
            item.folderSizeLimited = limited;
            anyCached = YES;
        } else [todo addObject:item];
    }
    // The order changed with the sizes: the rows have to follow the items.
    if (anyCached && hd_sort_key() == HDSortSize) [self resortAfterChange];
    if (!todo.count) return;
    HDScanCancellation *cancellation = [HDScanCancellation new];
    _sizeCancellation = cancellation;
    if (!_visibleFolders) _visibleFolders = [HDVisibleFolders new];
    HDVisibleFolders *visible = _visibleFolders;
    [self noteVisibleFolders];
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // User-initiated: a utility queue throttles disk reads (see 0.9.13).
        queue = dispatch_queue_create("wq.folder-sizes", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    });
    __weak typeof(self) weakSelf = self;
    void (^refresh)(BOOL) = ^(BOOL last) {
        HDDirViewController *strongSelf = weakSelf;
        if (cancellation.isCancelled || !strongSelf || generation != strongSelf->_scanGeneration || strongSelf->_error) return;
        if (last && hd_sort_key() == HDSortSize) { [strongSelf resortAfterChange]; return; }
        NSArray *rows = strongSelf.tableView.indexPathsForVisibleRows;
        if (rows.count) [strongSelf.tableView reconfigureRowsAtIndexPaths:rows];
    };
    dispatch_async(queue, ^{
        NSMutableDictionary<NSString *, NSNumber *> *positions =
            [NSMutableDictionary dictionaryWithCapacity:todo.count];
        [todo enumerateObjectsUsingBlock:^(HDItem *item, NSUInteger index, BOOL *__unused stop) {
            positions[item.path] = @(index);
        }];
        NSMutableIndexSet *measured = [NSMutableIndexSet indexSet];
        NSUInteger next = 0;
        CFAbsoluteTime lastRefresh = CFAbsoluteTimeGetCurrent();
        while (measured.count < todo.count) {
            // Paused in the background like the other scans.
            if (!hd_scan_wait(cancellation)) return;
            NSUInteger pick = NSNotFound;
            for (NSString *path in visible.paths) {
                NSNumber *position = positions[path];
                if (position) pick = MIN(pick, position.unsignedIntegerValue);
            }
            if (pick == NSNotFound) {
                while ([measured containsIndex:next]) next++;
                pick = next;
            }
            HDItem *item = todo[pick];
            [positions removeObjectForKey:item.path];
            [measured addIndex:pick];
            unsigned long long bytes = 0;
            HDMeasureResult result = hd_measure_tree(item.path, cancellation, &bytes);
            if (result == HDMeasureResultCancelled || cancellation.isCancelled) return;
            if (result == HDMeasureResultMissing) continue;
            BOOL limited = result != HDMeasureResultKnown;
            hd_folder_size_store(item.path, bytes, limited, cancellation);
            // 0 bytes: empty, or only empty files and folders. A listing tells
            // which, so an empty folder says "Empty" rather than "Zero KB".
            NSInteger children = -1;
            if (!bytes && !limited) {
                NSArray *names = hd_list(item.path, NULL);
                if (names) children = (NSInteger)names.count;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (cancellation.isCancelled) return;
                item.folderSize = (long long)bytes;
                item.folderSizeLimited = limited;
                if (children >= 0) item.childCount = children;
            });
            if (CFAbsoluteTimeGetCurrent() - lastRefresh > 0.3) {
                lastRefresh = CFAbsoluteTimeGetCurrent();
                dispatch_async(dispatch_get_main_queue(), ^{ refresh(NO); });
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{ refresh(YES); });
    });
}

- (void)noteVisibleFolders
{
    if (!_visibleFolders) return;
    NSMutableSet *paths = [NSMutableSet new];
    for (NSIndexPath *indexPath in self.tableView.indexPathsForVisibleRows)
        if ((NSUInteger)indexPath.row < _items.count) [paths addObject:_items[(NSUInteger)indexPath.row].path];
    _visibleFolders.paths = paths;
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *__unused)scrollView { [self noteVisibleFolders]; }
- (void)scrollViewDidEndDragging:(UIScrollView *__unused)scrollView willDecelerate:(BOOL)decelerate
{
    if (!decelerate) [self noteVisibleFolders];
}
- (void)scrollViewDidScrollToTop:(UIScrollView *__unused)scrollView { [self noteVisibleFolders]; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return _error ? 1 : (NSInteger)_items.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"item"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"item"];
    cell.backgroundColor = hd_prism_enabled() ? [UIColor clearColor] : nil;
    UIListContentConfiguration *c = cell.defaultContentConfiguration;
    if (_error) {
        c.text = HDLocalizedNullable(@"Cannot open this folder");
        BOOL container = [_path containsString:@"/Containers/"] || [_path containsString:@"/SystemGroup/"];
        c.secondaryText = container ? _error
            : HDLocalizedFormat(@"%@\n\nThis method only opens containers. Use App Data, App Groups, Extension Data, Internal Daemons or System Groups for the folders inside /private/var.", _error);
        c.secondaryTextProperties.numberOfLines = 0;
        c.image = [UIImage systemImageNamed:@"exclamationmark.triangle"];
        cell.contentConfiguration = c;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }
    HDItem *item = _items[(NSUInteger)indexPath.row];
    c.text = item.label ?: item.name;
    BOOL byCreated = hd_sort_key() == HDSortCreated;
    NSString *date = hd_folder_date_text(byCreated ? item.created : item.modified);
    NSString *detail = item.isDir ? date : HDLocalizedFormat(@"%@ · %@", hd_size_text(item.size), date);
    // Empty folders say so (item count or size), rather than "0 items".
    BOOL emptyFolder = item.isDir && item.childCount == 0;
    if (emptyFolder) {
        detail = HDLocalizedFormat(@"%@ · %@", HDLocalized(@"Empty"), date);
    } else if (item.isDir && item.childCount >= 0) {
        NSString *items = item.childCount == 1
            ? HDLocalizedFormat(@"%ld item", (long)item.childCount)
            : HDLocalizedFormat(@"%ld items", (long)item.childCount);
        detail = HDLocalizedFormat(@"%@ · %@", date, items);
    }
    // Show Folder Sizes: in front, like a file's size; "≥" when part of the
    // folder couldn't be read.
    if (item.isDir && item.folderSize >= 0 && hd_show_folder_sizes() && !emptyFolder) {
        NSString *size = hd_size_text((unsigned long long)item.folderSize);
        if (item.folderSizeLimited) size = [@"≥ " stringByAppendingString:size];
        detail = HDLocalizedFormat(@"%@ · %@", size, detail);
    }
    // Container lists: the bundle id (issue #27); the folder's UUID is in its path.
    if (item.label) detail = HDLocalizedFormat(@"%@\n%@", item.bundleID.length ? item.bundleID : item.name, detail);
    if (item.isLink) detail = [HDLocalized(@"symlink · ") stringByAppendingString:detail];
    if (item.unreadable) detail = HDLocalizedFormat(@"%@ · %@", HDLocalized(@"No access"), detail);
    c.secondaryText = detail;
    c.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    UIImage *appIcon = item.bundleID ? hd_app_icon(item.bundleID) : nil;
    c.image = appIcon ?: [UIImage systemImageNamed:item.unreadable ? (item.isDir ? @"lock.fill" : @"lock.doc")
                                                 : item.isDir ? @"folder.fill" : (item.isLink ? @"link" : @"doc")];
    if (appIcon) c.imageProperties.maximumSize = CGSizeMake(36, 36);
    if (item.unreadable) {
        c.textProperties.color = UIColor.tertiaryLabelColor;
        c.secondaryTextProperties.color = UIColor.tertiaryLabelColor;
        c.imageProperties.tintColor = UIColor.tertiaryLabelColor;
    }
    cell.contentConfiguration = c;
    if (_selectingFiles) {
        cell.accessoryType = [_selectedFiles containsObject:item.path]
            ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else if (_selectingBackups) {
        BOOL selectable = hd_backup_unit_deletable(item.path);
        cell.accessoryType = selectable && [_selectedBackups containsObject:item.path]
            ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        cell.selectionStyle = selectable ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
    } else {
        cell.accessoryType = item.isDir ? UITableViewCellAccessoryDisclosureIndicator : UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }
    return cell;
}

- (NSIndexPath *)tableView:(UITableView *)tableView willSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    if (_error || indexPath.section != 0 || (NSUInteger)indexPath.row >= _items.count) return nil;
    if (!_selectingBackups) return indexPath;
    HDItem *item = _items[(NSUInteger)indexPath.row];
    return hd_backup_unit_deletable(item.path) ? indexPath : nil;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    if (_selectingFiles) {
        [tableView deselectRowAtIndexPath:indexPath animated:NO];
        if (indexPath.section != 0 || (NSUInteger)indexPath.row >= _items.count) return;
        NSString *path = _items[(NSUInteger)indexPath.row].path;
        if ([_selectedFiles containsObject:path]) [_selectedFiles removeObject:path];
        else [_selectedFiles addObject:path];
        [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
        [self updateFileSelectionTitle];
        return;
    }
    if (_selectingBackups) {
        if (indexPath.section != 0 || (NSUInteger)indexPath.row >= _items.count) return;
        HDItem *selected = _items[(NSUInteger)indexPath.row];
        if (!hd_backup_unit_deletable(selected.path)) return;
        // Toggled here, as for files: reloading rows (and Select All) drops
        // the table's own selection, so a second tap never arrived as a
        // deselect and a checked backup could not be unchecked.
        [tableView deselectRowAtIndexPath:indexPath animated:NO];
        if ([_selectedBackups containsObject:selected.path]) [_selectedBackups removeObject:selected.path];
        else [_selectedBackups addObject:selected.path];
        [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
        [self updateBackupSelectionBar];
        return;
    }
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (_error) return;
    if (indexPath.section != 0 || (NSUInteger)indexPath.row >= _items.count) return;
    HDItem *item = _items[(NSUInteger)indexPath.row];
    UIViewController *next;
    if (item.unreadable) {
        NSString *owner = item.uid == 0 ? @"root" : [NSString stringWithFormat:@"uid %u", item.uid];
        hd_alert(self, HDLocalized(@"No access"),
                 HDLocalizedFormat(@"This item belongs to %@ (mode %o). HD Files runs as mobile (uid %d) and can't open it; no app without root can.",
                                   owner, item.mode & 07777, (int)getuid()));
        return;
    }
    if (item.isLink) {
        hd_alert(self, @"Symbolic link",
                 @"HD Files does not follow symbolic links for viewing, sharing or editing. Use Copy Path to open the target explicitly.");
        return;
    }
    if (item.isDir) {
        HDDirViewController *dir = [[HDDirViewController alloc] initWithPath:item.path title:item.label ?: item.name];
        dir.readOnly = self.readOnly;
        next = dir;
    } else {
        if (!item.isRegular) {
            hd_alert(self, @"Cannot open this item", item.isLink
                     ? @"Symbolic links are not followed for viewing, sharing or editing."
                     : @"Only regular files can be viewed.");
            return;
        }
        if ([self canEditHere] && [item.name.pathExtension caseInsensitiveCompare:@"zip"] == NSOrderedSame) {
            [self offerZipOpen:item];
            return;
        }
        _scanNeedsRefresh = YES;
        hd_open_file(self.navigationController, item.path, self.readOnly, HDOpenAuto);
        return;
    }
    [self.navigationController pushViewController:next animated:YES];
}

- (void)tableView:(UITableView *)tableView didDeselectRowAtIndexPath:(NSIndexPath *)indexPath
{
    if (!_selectingBackups) return;
    if (indexPath.section != 0 || (NSUInteger)indexPath.row >= _items.count) return;
    HDItem *item = _items[(NSUInteger)indexPath.row];
    [_selectedBackups removeObject:item.path];
    [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
    [self updateBackupSelectionBar];
}

// Swipe left to delete, with the same rules and confirmation as the
// long-press menu (files are backed up first; backups only as whole units).
- (UISwipeActionsConfiguration *)deleteSwipeForRowAtIndexPath:(NSIndexPath *)indexPath
{
    if (_selectingBackups || _selectingFiles || _error || !hd_deleting_allowed()) return nil;
    if (indexPath.section != 0 || (NSUInteger)indexPath.row >= _items.count) return nil;
    HDItem *item = _items[(NSUInteger)indexPath.row];
    BOOL backupUnit = item.isDir && hd_backup_unit_deletable(item.path);
    BOOL regular = !self.readOnly && !_backupStorage;
    if (!backupUnit && !regular) return nil;
    NSString *itemPath = [item.path copy];
    __weak typeof(self) weakSelf = self;
    UIContextualAction *action = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
        title:HDLocalizedNullable(@"Delete") handler:^(UIContextualAction *__unused a, UIView *__unused view, void (^done)(BOOL)) {
        HDDirViewController *strongSelf = weakSelf;
        HDItem *current = nil;
        if (strongSelf && (NSUInteger)indexPath.row < strongSelf->_items.count &&
            [strongSelf->_items[(NSUInteger)indexPath.row].path isEqualToString:itemPath])
            current = strongSelf->_items[(NSUInteger)indexPath.row];
        // The row stays until the confirmed delete reloads the folder.
        done(NO);
        if (!current) return;
        if (backupUnit) [strongSelf confirmDeleteBackup:current];
        else [strongSelf confirmDelete:current];
    }];
    action.image = [UIImage systemImageNamed:@"trash"];
    UISwipeActionsConfiguration *config = [UISwipeActionsConfiguration configurationWithActions:@[action]];
    config.performsFirstActionWithFullSwipe = YES;
    return config;
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
{
    return [self deleteSwipeForRowAtIndexPath:indexPath];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    leadingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
{
    // Delete is on the left swipe only (issue #36).
    return [UISwipeActionsConfiguration configurationWithActions:@[]];
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath point:(CGPoint)point
{
    if (_selectingBackups || _selectingFiles || _error) return nil;
    if (indexPath.section != 0 || (NSUInteger)indexPath.row >= _items.count) return nil;
    HDItem *item = _items[(NSUInteger)indexPath.row];
    NSString *itemPath = [item.path copy];
    __weak typeof(self) weakSelf = self;
    HDItem *(^currentItem)(void) = ^HDItem *{
        HDDirViewController *strongSelf = weakSelf;
        if (!strongSelf || indexPath.section != 0 || (NSUInteger)indexPath.row >= strongSelf->_items.count) return nil;
        HDItem *current = strongSelf->_items[(NSUInteger)indexPath.row];
        return [current.path isEqualToString:itemPath] ? current : nil;
    };
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil
        actionProvider:^UIMenu *(NSArray<UIMenuElement *> *__unused suggested) {
        HDItem *current = currentItem();
        HDDirViewController *strongSelf = weakSelf;
        if (!current || !strongSelf) return nil;
        NSMutableArray *actions = [NSMutableArray new];
        if (current.isDir) {
            [actions addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Share as ZIP (AirDrop…)") image:[UIImage systemImageNamed:@"square.and.arrow.up"]
                                              identifier:nil handler:^(UIAction *__unused a) {
                HDItem *latest = currentItem();
                UITableViewCell *cell = [weakSelf.tableView cellForRowAtIndexPath:indexPath];
                if (latest && weakSelf) hd_share_folder(weakSelf, latest.path, nil, cell);
            }]];
        }
        if (!current.isDir && current.isRegular) {
            [actions addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Share") image:[UIImage systemImageNamed:@"square.and.arrow.up"]
                                              identifier:nil handler:^(UIAction *__unused a) {
                HDItem *latest = currentItem();
                UITableViewCell *cell = [weakSelf.tableView cellForRowAtIndexPath:indexPath];
                if (latest && weakSelf) hd_share(weakSelf, latest.path, cell);
            }]];
            NSString *original = hd_backup_original_path(current.path);
            if (original) {
                [actions addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Restore to Original Location")
                                                       image:[UIImage systemImageNamed:@"arrow.uturn.backward"]
                                                  identifier:nil handler:^(UIAction *__unused a) {
                    HDItem *latest = currentItem();
                    if (latest && weakSelf) [weakSelf restoreBackup:latest.path to:original];
                }]];
            }
        }
        if (!current.isDir && current.isRegular) {
            BOOL ro = weakSelf.readOnly;
            [actions addObject:[UIMenu menuWithTitle:HDLocalizedNullable(@"Open As") image:[UIImage systemImageNamed:@"arrow.up.forward.app"] identifier:nil
                                             options:0 children:@[
                [UIAction actionWithTitle:HDLocalizedNullable(@"Plist Editor") image:[UIImage systemImageNamed:@"list.bullet.indent"] identifier:nil
                                  handler:^(UIAction *__unused a) { HDDirViewController *strongSelf = weakSelf; HDItem *latest = currentItem(); if (strongSelf && latest) hd_open_file(strongSelf.navigationController, latest.path, ro, HDOpenPlist); }],
                [UIAction actionWithTitle:HDLocalizedNullable(@"Text / Image") image:[UIImage systemImageNamed:@"doc.plaintext"] identifier:nil
                                  handler:^(UIAction *__unused a) { HDDirViewController *strongSelf = weakSelf; HDItem *latest = currentItem(); if (strongSelf && latest) hd_open_file(strongSelf.navigationController, latest.path, ro, HDOpenText); }],
                [UIAction actionWithTitle:HDLocalizedNullable(@"Hex Viewer") image:[UIImage systemImageNamed:@"number"] identifier:nil
                                  handler:^(UIAction *__unused a) { HDDirViewController *strongSelf = weakSelf; HDItem *latest = currentItem(); if (strongSelf && latest) hd_open_file(strongSelf.navigationController, latest.path, ro, HDOpenHex); }],
                [UIAction actionWithTitle:HDLocalizedNullable(@"SQLite Viewer") image:[UIImage systemImageNamed:@"tablecells"] identifier:nil
                                  handler:^(UIAction *__unused a) { HDDirViewController *strongSelf = weakSelf; HDItem *latest = currentItem(); if (strongSelf && latest) hd_open_file(strongSelf.navigationController, latest.path, ro, HDOpenSQLite); }],
                [UIAction actionWithTitle:HDLocalizedNullable(@"Media Player") image:[UIImage systemImageNamed:@"play.rectangle"] identifier:nil
                                  handler:^(UIAction *__unused a) { HDDirViewController *strongSelf = weakSelf; HDItem *latest = currentItem(); if (strongSelf && latest) hd_open_file(strongSelf.navigationController, latest.path, ro, HDOpenMedia); }],
                [UIAction actionWithTitle:HDLocalizedNullable(@"Custom Inspector…") image:[UIImage systemImageNamed:@"curlybraces"] identifier:nil
                                  handler:^(UIAction *__unused a) {
                    HDDirViewController *strongSelf = weakSelf; HDItem *latest = currentItem();
                    if (strongSelf && latest) hd_open_custom_inspector(strongSelf, latest.path, [strongSelf.tableView cellForRowAtIndexPath:indexPath]);
                }],
            ]]];
        }
        [actions addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Copy Path") image:[UIImage systemImageNamed:@"doc.on.doc"]
                                          identifier:nil handler:^(UIAction *__unused a) {
            HDItem *latest = currentItem();
            if (latest) UIPasteboard.generalPasteboard.string = latest.path;
        }]];
        // Inside an app's data container: let the Cache Cleaner empty this
        // folder or delete this file on request.
        if (!current.isLink && (current.isDir || current.isRegular) && HDCacheCustomRelativeForPath(current.path, NULL)) {
            NSDictionary *existing = hd_cache_custom_target_for_path(current.path);
            UIAction *cleaner = [UIAction actionWithTitle:HDLocalizedNullable(existing ? @"Remove from Cache Cleaner" : @"Add to Cache Cleaner")
                                                    image:[UIImage systemImageNamed:existing ? @"minus.circle" : @"sparkles"] identifier:nil
                                                  handler:^(UIAction *__unused a) {
                HDItem *latest = currentItem();
                if (latest && weakSelf) hd_toggle_cache_cleaner_target(weakSelf, latest.path, latest.isDir);
            }];
            [actions addObject:cleaner];
        }
        if (current.label) {
            [actions addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Copy Identifier") image:[UIImage systemImageNamed:@"tag"]
                                              identifier:nil handler:^(UIAction *__unused a) {
                HDItem *latest = currentItem();
                if (latest) UIPasteboard.generalPasteboard.string = latest.bundleID ?: latest.label;
            }]];
        }
        // App backups (AppBackups/<bundle id>[/<backup>]): restore through Apps,
        // which knows the installed app's container.
        NSString *backupParent = current.path.stringByDeletingLastPathComponent;
        NSString *restoreID = [backupParent isEqualToString:hd_app_backup_root()] ? current.name
            : [backupParent.stringByDeletingLastPathComponent isEqualToString:hd_app_backup_root()] ? backupParent.lastPathComponent : nil;
        if (current.isDir && restoreID.length) {
            [actions addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Restore Backup…") image:[UIImage systemImageNamed:@"clock.arrow.circlepath"]
                                              identifier:nil handler:^(UIAction *__unused a) {
                [weakSelf.navigationController pushViewController:[[HDAppsViewController alloc] initRestoringBundleID:restoreID]
                                                         animated:YES];
            }]];
        }
        if (current.isDir && hd_backup_unit_deletable(current.path) && hd_deleting_allowed()) {
            UIAction *remove = [UIAction actionWithTitle:HDLocalizedNullable(@"Delete Backup…") image:[UIImage systemImageNamed:@"trash"]
                                              identifier:nil handler:^(UIAction *__unused a) {
                HDItem *latest = currentItem();
                if (latest) [weakSelf confirmDeleteBackup:latest];
            }];
            remove.attributes = UIMenuElementAttributesDestructive;
            [actions addObject:remove];
        }
        [actions addObject:[UIAction actionWithTitle:HDLocalized(@"Get Info") image:[UIImage systemImageNamed:@"info.circle"]
                                          identifier:nil handler:^(UIAction *__unused a) {
            HDItem *latest = currentItem();
            if (!latest) return;
            BOOL editable = [weakSelf canEditHere] && !latest.isLink && latest.identity;
            [weakSelf.navigationController pushViewController:[[HDInfoViewController alloc] initWithPath:latest.path editable:editable
                                                                                                identity:latest.identity]
                                                     animated:YES];
        }]];
        if (!current.isLink && (current.isRegular || current.isDir) && current.identity) {
            [actions addObject:[UIAction actionWithTitle:HDLocalized(@"Copy to Folder…") image:[UIImage systemImageNamed:@"doc.on.doc"]
                                              identifier:nil handler:^(UIAction *__unused a) {
                HDItem *latest = currentItem();
                if (latest) [weakSelf startCopy:latest];
            }]];
        }
        if ([strongSelf canEditHere]) {
            if (!current.isLink && (current.isDir || current.isRegular)) {
                [actions addObject:[UIAction actionWithTitle:HDLocalized(@"Duplicate") image:[UIImage systemImageNamed:@"plus.square.on.square"]
                                                  identifier:nil handler:^(UIAction *__unused a) {
                    HDItem *latest = currentItem();
                    if (latest) [weakSelf duplicateItem:latest];
                }]];
            }
            if (!current.isDir && current.isRegular &&
                [current.name.pathExtension caseInsensitiveCompare:@"zip"] == NSOrderedSame) {
                [actions addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Extract") image:[UIImage systemImageNamed:@"archivebox"]
                                                  identifier:nil handler:^(UIAction *__unused a) {
                    HDItem *latest = currentItem();
                    if (latest) [weakSelf extractZip:latest.path];
                }]];
            }
            [actions addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Compress") image:[UIImage systemImageNamed:@"doc.zipper"]
                                              identifier:nil handler:^(UIAction *__unused a) {
                HDItem *latest = currentItem();
                if (latest) [weakSelf compressPaths:@[latest.path]];
            }]];
            [actions addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Move…") image:[UIImage systemImageNamed:@"folder"]
                                              identifier:nil handler:^(UIAction *__unused a) {
                HDItem *latest = currentItem();
                if (latest) [weakSelf startMove:@[latest.path] identities:@[latest.identity ?: hd_item_identity(latest.path) ?: (id)NSNull.null]];
            }]];
        }
        if (!strongSelf.readOnly && !strongSelf->_backupStorage) {
            [actions addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Rename") image:[UIImage systemImageNamed:@"pencil"]
                                              identifier:nil handler:^(UIAction *__unused a) { HDItem *latest = currentItem(); if (latest) [weakSelf promptRename:latest]; }]];
            UIAction *del = [UIAction actionWithTitle:HDLocalizedNullable(@"Delete") image:[UIImage systemImageNamed:@"trash"]
                                           identifier:nil handler:^(UIAction *__unused a) { HDItem *latest = currentItem(); if (latest) [weakSelf confirmDelete:latest]; }];
            del.attributes = UIMenuElementAttributesDestructive;
            if (hd_deleting_allowed()) [actions addObject:del];
        }
        return [UIMenu menuWithChildren:actions];
    }];
}

#pragma mark Actions

- (void)runIO:(BOOL (^)(NSString **error))work failure:(NSString *)failureTitle
{
    dispatch_async(hd_io(), ^{
        NSString *error = nil;
        BOOL ok = work(&error);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!ok) hd_alert(self, failureTitle, error ?: @"Unknown error");
            [self reload];
        });
    });
}

- (void)promptNewFolder
{
    UIAlertController *alert = hd_alert_controller(@"New Folder", _path, UIAlertControllerStyleAlert);
    [alert addTextFieldWithConfigurationHandler:^(UITextField *f) { f.placeholder = HDLocalizedNullable(@"Name"); }];
    [alert addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    __weak UIAlertController *weakAlert = alert;   // the action belongs to the alert
    [alert addAction:hd_alert_action(@"Create", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        NSString *name = weakAlert.textFields.firstObject.text;
        if (name.length == 0 || [name containsString:@"/"]) return;
        NSString *path = [self->_path stringByAppendingPathComponent:name];
        [self runIO:^BOOL(NSString **error) { return hd_create_dir(path, error); } failure:HDLocalizedNullable(@"Cannot create folder")];
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)renameSelectedFile
{
    NSString *path = [self selectedFilePaths].firstObject;
    if ([self selectedFilePaths].count != 1) return;
    HDItem *item = nil;
    for (HDItem *candidate in _all) if ([candidate.path isEqualToString:path]) { item = candidate; break; }
    if (!item) return;
    [self exitFileSelection];
    [self promptRename:item];
}

- (void)promptRename:(HDItem *)item
{
    UIAlertController *alert = hd_alert_controller(@"Rename", item.path, UIAlertControllerStyleAlert);
    [alert addTextFieldWithConfigurationHandler:^(UITextField *f) { f.text = item.name; }];
    [alert addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    __weak UIAlertController *weakAlert = alert;   // the action belongs to the alert
    [alert addAction:hd_alert_action(@"Rename", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        NSString *name = weakAlert.textFields.firstObject.text;
        [self runIO:^BOOL(NSString **error) { return hd_rename_expecting(item.path, name, item.identity, error); } failure:HDLocalizedNullable(@"Cannot rename")];
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmDeleteBackup:(HDItem *)item
{
    if (hd_refuse_if_deleting_off(self)) return;
    BOOL bundle = [item.path.stringByDeletingLastPathComponent isEqualToString:hd_app_backup_root()];
    NSString *message = bundle
        ? HDLocalizedFormat(@"%@\n\nThis removes every backup for this app. It cannot be undone.", item.path)
        : HDLocalizedFormat(@"%@\n\nThis removes the selected backup. It cannot be undone.", item.path);
    UIAlertController *alert = hd_alert_controller(@"Delete backup?", message, UIAlertControllerStyleAlert);
    [alert addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [alert addAction:hd_alert_action(@"Delete", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
        [self runIO:^BOOL(NSString **error) { return hd_delete_backup(item.path, error); } failure:HDLocalizedNullable(@"Cannot delete backup")];
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

// Folders and everything in them (and any files among `paths`): counted
// first, so the alert says how much goes, which of it is backed up (regular
// files) and which is not (links, pipes, sockets), and whether the count is
// complete. `identities` are the selected objects (NSNull when unknown).
- (void)confirmDeleteFolders:(NSArray<NSString *> *)paths identities:(NSArray *)identities
{
    if (hd_refuse_if_deleting_off(self)) return;
    for (NSString *path in paths) {
        if (hd_is_protected_folder(path)) {
            hd_alert(self, @"Cannot delete", HDLocalizedFormat(@"%@\n\nThis folder holds an app's or the system's data and can't be deleted here.", path));
            return;
        }
    }
    dispatch_async(hd_io(), ^{
        static const NSUInteger kLimit = 1000000;
        HDTreeCount total = { 0, 0, 0, HDTreeCountExact };
        for (NSString *path in paths) {
            if (total.regular + total.other >= kLimit) { total.state = MAX(total.state, HDTreeCountLimited); break; }
            HDTreeCount count = hd_tree_count(path, kLimit - total.regular - total.other);
            total.regular += count.regular; total.other += count.other; total.bytes += count.bytes;
            total.state = MAX(total.state, count.state);   // Unreadable outranks Limited
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            NSString *title = paths.count == 1 ? HDLocalizedFormat(@"Delete “%@”?", paths.firstObject.lastPathComponent)
                                               : HDLocalizedFormat(@"Delete %lu items?", (unsigned long)paths.count);
            NSMutableString *message = [HDLocalizedFormat(@"%lu files (%@) in total, including everything in the folders. Each file is copied to Backups first and can be restored from Recently Deleted.",
                                                          (unsigned long)total.regular, hd_size_text(total.bytes)) mutableCopy];
            if (total.other)
                [message appendFormat:@"\n\n%@", HDLocalizedFormat(@"%lu links or special files (pipes, sockets) are removed without a backup and can't be restored.",
                                                                    (unsigned long)total.other)];
            if (total.state == HDTreeCountLimited)
                [message appendFormat:@"\n\n%@", HDLocalizedFormat(@"Counting stopped at %lu items, so there may be more.", (unsigned long)kLimit)];
            else if (total.state == HDTreeCountUnreadable)
                [message appendFormat:@"\n\n%@", HDLocalized(@"Some folders or items could not be read, so these totals may be incomplete. Anything in them that is not a regular file is removed without a backup.")];
            UIAlertController *alert = hd_alert_controller(title, nil, UIAlertControllerStyleAlert);
            alert.message = message;
            [alert addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
            [alert addAction:hd_alert_action(@"Delete", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
                [self deleteTrees:paths identities:identities total:total.regular + total.other];
            })];
            [self presentViewController:alert animated:YES completion:nil];
        });
    });
}

- (void)deleteTrees:(NSArray<NSString *> *)paths identities:(NSArray *)identities total:(NSUInteger)total
{
    HDScanCancellation *cancellation = [HDScanCancellation new];
    UIAlertController *hud = hd_alert_controller(@"Deleting…", @"Starting…", UIAlertControllerStyleAlert);
    [hud addAction:hd_alert_action(@"Stop", UIAlertActionStyleCancel, ^(UIAlertAction *__unused a) { [cancellation cancel]; })];
    [self presentViewController:hud animated:YES completion:nil];
    dispatch_async(hd_io(), ^{
        __block CFAbsoluteTime lastUpdate = 0;
        __block NSUInteger done = 0;
        NSString *error = nil;
        BOOL ok = YES;
        for (NSUInteger i = 0; i < paths.count; i++) {
            NSString *path = paths[i];
            NSUInteger before = done, deleted = 0;
            NSString *e = nil;
            ok = hd_delete_tree_expecting(path, hd_identity_at(identities, i), ^BOOL { return cancellation.isCancelled; }, ^(NSUInteger n) {
                NSUInteger now = before + n;
                CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
                if (t - lastUpdate < 0.2) return;
                lastUpdate = t;
                NSString *text = HDLocalizedFormat(@"%lu of %lu files", (unsigned long)now, (unsigned long)total);
                dispatch_async(dispatch_get_main_queue(), ^{ hud.message = text; });
            }, &deleted, NULL, &e);
            done += deleted;
            if (!ok) { error = e; break; }
        }
        BOOL stopped = cancellation.isCancelled;
        dispatch_async(dispatch_get_main_queue(), ^{
            void (^finish)(void) = ^{
                if (!ok && !stopped)
                    hd_alert(self, @"Not everything was deleted",
                             HDLocalizedFormat(@"%lu files were deleted (copies are in Backups), then:\n%@", (unsigned long)done, error ?: @"unknown error"));
                // Stopped part-way: say what is already gone (review DR-55).
                else if (stopped && done)
                    hd_alert(self, @"Stopped",
                             HDLocalizedFormat(@"Stopped after %lu files were deleted. Copies of deleted files are in Backups; the rest is still there.", (unsigned long)done));
                [self reload];
            };
            hd_dismiss_hud(hud, finish);
        });
    });
}

- (void)confirmDelete:(HDItem *)item
{
    if (hd_refuse_if_deleting_off(self)) return;
    NSString *message;
    if (item.isLink) {
        message = HDLocalizedFormat(@"%@\n\nRemoves the symbolic link only; its target is not changed.", item.path);
    } else if (item.isDir) {
        if (hd_is_protected_folder(item.path)) {
            message = HDLocalizedFormat(@"%@\n\nOnly empty folders can be deleted.", item.path);
        } else {
            [self confirmDeleteFolders:@[item.path] identities:@[item.identity ?: hd_item_identity(item.path) ?: (id)NSNull.null]];
            return;
        }
    } else if (item.isRegular) {
        message = HDLocalizedFormat(@"%@\n\nA copy is kept in Backups.", item.path);
    } else {
        message = HDLocalizedFormat(@"%@\n\nThis special file is removed; no backup is kept.", item.path);
    }
    UIAlertController *alert = hd_alert_controller(HDLocalizedFormat(@"Delete \"%@\"?", item.name), message, UIAlertControllerStyleAlert);
    [alert addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [alert addAction:hd_alert_action(@"Delete", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
        [self runIO:^BOOL(NSString **error) { return hd_delete_expecting(item.path, item.identity, error); } failure:HDLocalizedNullable(@"Cannot delete")];
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)restoreBackup:(NSString *)backup to:(NSString *)original
{
    NSString *message = hd_keep_before_restore()
        ? HDLocalizedFormat(@"Write this backup back to\n%@?\n\nIf a file is there now, it is backed up first.", original)
        : HDLocalizedFormat(@"Write this backup back to\n%@?\n\nIf a file is there now, it is backed up first and that backup is deleted after a successful restore (Keep Data Before Restore is off).", original);
    UIAlertController *alert = hd_alert_controller(@"Restore", message, UIAlertControllerStyleAlert);
    [alert addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [alert addAction:hd_alert_action(@"Restore", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
        [self runIO:^BOOL(NSString **error) {
            struct stat st;
            NSMutableArray<NSString *> *units = [NSMutableArray new];
            if (!hd_stat(original, &st)) {
                if (!hd_create_file_from(original, backup, error)) return NO;
            } else {
                NSString *unit = nil;
                if (!hd_write_from_file_with_backup(original, backup, &unit, error)) return NO;
                if (unit) [units addObject:unit];
            }
            // An SQLite database: its live -wal/-shm would reopen the newer data.
            if (!hd_sqlite_restore_sidecars(original, backup, units, error)) return NO;
            // Keep Data Before Restore off: drop the copies of what was replaced.
            if (!hd_keep_before_restore()) {
                for (NSString *unit in units) {
                    NSString *discardError = nil;
                    if (hd_delete_backup(unit, &discardError))
                        hd_log(@"restore %@: removed the before-restore backup %@ (Keep Data Before Restore is off)",
                               original.lastPathComponent, unit.lastPathComponent);
                    else
                        hd_log(@"restore %@: couldn't remove the before-restore backup %@ (%@)",
                               original.lastPathComponent, unit.lastPathComponent, discardError);
                }
            }
            return YES;
        } failure:HDLocalizedNullable(@"Restore failed")];
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)importFile
{
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypeItem] asCopy:YES];
    picker.allowsMultipleSelection = YES;
    picker.delegate = self;
    _importingFolder = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)importFolder
{
    // Folders can't be handed over as a copy; the picker grants temporary
    // access to the folder itself, which is copied with everything inside.
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypeFolder] asCopy:NO];
    picker.allowsMultipleSelection = YES;
    picker.delegate = self;
    _importingFolder = YES;
    [self presentViewController:picker animated:YES completion:nil];
}

// A name in dir that nothing uses yet: "Name", "Name 2", … (keeps the extension).
static NSString *hd_free_name_in(NSString *dir, NSString *name, NSMutableSet<NSString *> *claimed)
{
    NSString *ext = name.pathExtension, *stem = name.stringByDeletingPathExtension;
    if (!stem.length) { stem = name; ext = @""; }
    for (NSUInteger n = 1; n < 10000; n++) {
        NSString *candidate = n == 1 ? name : [NSString stringWithFormat:@"%@ %lu", stem, (unsigned long)n];
        if (n > 1 && ext.length) candidate = [candidate stringByAppendingPathExtension:ext];
        struct stat st;
        if ([claimed containsObject:candidate.lowercaseString] ||
            hd_stat([dir stringByAppendingPathComponent:candidate], &st)) continue;
        [claimed addObject:candidate.lowercaseString];
        return candidate;
    }
    return nil;
}

// Shows a progress alert while work runs on the IO queue, then reports.
- (void)runBusy:(NSString *)title failure:(NSString *)failureTitle
           work:(BOOL (^)(NSString **error, NSString **note))work
{
    UIAlertController *hud = hd_alert_controller(title, @"Please wait…", UIAlertControllerStyleAlert);
    [self presentViewController:hud animated:YES completion:nil];
    dispatch_async(hd_io(), ^{
        NSString *error = nil, *note = nil;
        BOOL ok = work(&error, &note);
        dispatch_async(dispatch_get_main_queue(), ^{
            void (^finish)(void) = ^{
                if (!ok) hd_alert(self, failureTitle, error ?: @"Unknown error");
                else if (note) hd_alert(self, title, note);
                [self reload];
            };
            hd_dismiss_hud(hud, finish);
        });
    });
}

- (void)duplicateItem:(HDItem *)item
{
    if (![self canEditHere] || item.isLink || !(item.isRegular || item.isDir)) return;
    NSString *source = item.path;
    NSString *directory = source.stringByDeletingLastPathComponent;
    NSDictionary *identity = item.identity;
    BOOL isDirectory = item.isDir;
    [self runBusy:HDLocalized(@"Duplicating…") failure:HDLocalized(@"Copying failed.")
             work:^BOOL(NSString **error, NSString **__unused note) {
        if (!identity || ![identity isEqualToDictionary:hd_item_identity(source)]) {
            *error = HDLocalized(@"The item was moved, replaced or changed after it was selected. It was left as it is.");
            return NO;
        }
        // Reserve the original name even if it disappears after the identity check.
        NSMutableSet *claimed = [NSMutableSet setWithObject:source.lastPathComponent.lowercaseString];
        NSString *name = hd_free_name_in(directory, source.lastPathComponent, claimed);
        if (!name) { *error = HDLocalized(@"No free name in this folder"); return NO; }
        NSString *destination = [directory stringByAppendingPathComponent:name];
        return isDirectory ? hd_copy_tree_new(source, destination, nil, error)
                           : hd_create_file_from(destination, source, error);
    }];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls
{
    if (!urls.count) return;
    if (_importingFolder) { [self importFolders:urls]; return; }
    // One file: the existing flow, which offers to replace a file of the same name.
    if (urls.count == 1) { [self importSingleFile:urls.firstObject.path]; return; }
    // Several files: when some names are taken, one question for all of them
    // (issue #49): Replace All (each replaced file is backed up first, as for
    // a single file) or Keep Both ("Name 2.ext").
    NSString *dir = _path;
    NSArray<NSString *> *sources = [urls valueForKey:@"path"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableDictionary<NSString *, NSDictionary *> *conflicts = [NSMutableDictionary new];
        for (NSString *source in sources) {
            NSString *destination = [dir stringByAppendingPathComponent:source.lastPathComponent];
            conflicts[source] = hd_file_version(destination);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!conflicts.count) { [self importFiles:sources into:dir replacing:nil]; return; }
            UIAlertController *ask = hd_alert_controller(@"Replace existing files?",
                HDLocalizedFormat(@"%lu of the %lu files already exist here. Replace them (each is backed up first) or keep both?",
                                  (unsigned long)conflicts.count, (unsigned long)sources.count), UIAlertControllerStyleAlert);
            [ask addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, ^(UIAlertAction *__unused a) {
                for (NSString *source in sources) [NSFileManager.defaultManager removeItemAtPath:source error:nil];
            })];
            [ask addAction:hd_alert_action(@"Keep Both", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
                [self importFiles:sources into:dir replacing:nil];
            })];
            [ask addAction:hd_alert_action(@"Replace All", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
                [self importFiles:sources into:dir replacing:conflicts];
            })];
            [self presentViewController:ask animated:YES completion:nil];
        });
    });
}

// Replace only the versions shown in the confirmation. Other files get a
// free name, including destinations that appeared after the preflight.
- (void)importFiles:(NSArray<NSString *> *)sources into:(NSString *)dir replacing:(NSDictionary<NSString *, NSDictionary *> *)versions
{
    [self runBusy:HDLocalized(@"Importing") failure:HDLocalizedNullable(@"Import failed") work:^BOOL(NSString **error, NSString **note) {
        NSMutableSet<NSString *> *claimed = [NSMutableSet new];
        NSUInteger done = 0, renamed = 0, replaced = 0;
        NSString *first = nil;
        // An imported SQLite database goes in before its -wal/-shm, which are
        // skipped when it fails: a -wal on top of another database corrupts it.
        NSMutableDictionary<NSString *, NSString *> *failedSets = [NSMutableDictionary new];
        // A database that got another name ("db 2.sqlite") takes its -wal/-shm
        // along: under their own names they would sit beside the database
        // that was already here, which then replays a foreign -wal.
        NSMutableDictionary<NSString *, NSString *> *movedSets = [NSMutableDictionary new];
        for (NSNumber *index in hd_sqlite_family_order(sources)) {
            NSString *source = sources[index.unsignedIntegerValue];
            NSString *e = nil;
            NSString *existing = [dir stringByAppendingPathComponent:source.lastPathComponent];
            NSDictionary *expected = versions[source];
            BOOL ok;
            NSString *name = source.lastPathComponent;
            NSString *set = hd_sqlite_family_base(name).lowercaseString;
            if (failedSets[set]) {
                e = hd_sqlite_family_skipped_text(failedSets[set]);
                ok = NO;
            } else if (HDSQLiteCompanionNameForMoved(name, set, movedSets[set])) {
                name = HDSQLiteCompanionNameForMoved(name, set, movedSets[set]);
                struct stat taken;
                if ([claimed containsObject:name.lowercaseString] || hd_stat([dir stringByAppendingPathComponent:name], &taken)) {
                    e = hd_sqlite_family_skipped_text(movedSets[set]);
                    ok = NO;
                } else {
                    [claimed addObject:name.lowercaseString];
                    ok = hd_create_file_from([dir stringByAppendingPathComponent:name], source, &e);
                    if (ok) renamed++;
                }
            } else if (expected && ![claimed containsObject:name.lowercaseString]) {
                ok = hd_write_from_file_if_unchanged(existing, source, expected, &e);
                [claimed addObject:name.lowercaseString];
                if (ok) replaced++;
            } else {
                name = hd_free_name_in(dir, source.lastPathComponent, claimed);
                ok = name && hd_create_file_from([dir stringByAppendingPathComponent:name], source, &e);
                if (ok && ![name isEqualToString:source.lastPathComponent]) {
                    renamed++;
                    if ([source.lastPathComponent.lowercaseString isEqualToString:set]) movedSets[set] = name;
                }
            }
            [NSFileManager.defaultManager removeItemAtPath:source error:nil];
            if (ok) done++;
            else {
                if (!failedSets[set]) failedSets[set] = name;
                if (!first) first = [NSString stringWithFormat:@"%@: %@", source.lastPathComponent, e ?: @"no free name"];
            }
        }
        hd_log(@"import: %lu of %lu files into %@ (%lu replaced, %lu renamed)", (unsigned long)done, (unsigned long)sources.count,
               dir, (unsigned long)replaced, (unsigned long)renamed);
        if (done < sources.count) {
            *error = HDLocalizedFormat(@"%lu of %lu files were imported.\n\n%@",
                      (unsigned long)done, (unsigned long)sources.count, first);
            return NO;
        }
        if (renamed) *note = HDLocalizedFormat(@"Imported %lu files. %lu had a name that was already taken and got a number added.",
                              (unsigned long)done, (unsigned long)renamed);
        return YES;
    }];
}

- (void)importFolders:(NSArray<NSURL *> *)urls
{
    NSString *dir = _path;
    [self runBusy:HDLocalized(@"Importing") failure:HDLocalizedNullable(@"Import failed") work:^BOOL(NSString **error, NSString **note) {
        NSMutableSet<NSString *> *claimed = [NSMutableSet new];
        NSMutableArray<NSString *> *renamed = [NSMutableArray new];
        for (NSURL *url in urls) {
            BOOL scoped = [url startAccessingSecurityScopedResource];
            NSString *name = hd_free_name_in(dir, url.lastPathComponent, claimed);
            __block BOOL ok = NO;
            __block NSString *e = nil;
            if (name) {
                NSString *dest = [dir stringByAppendingPathComponent:name];
                // A coordinated read makes cloud folders download first.
                NSError *coordError = nil;
                [[NSFileCoordinator new] coordinateReadingItemAtURL:url options:0 error:&coordError byAccessor:^(NSURL *readable) {
                    NSString *copyError = nil;
                    // All or nothing, never replacing an item that appeared meanwhile.
                    ok = hd_copy_tree_new(readable.path, dest, nil, &copyError);
                    e = copyError;
                }];
                if (coordError) e = e ?: coordError.localizedDescription;
            } else {
                e = HDLocalized(@"No free name in this folder");
            }
            if (scoped) [url stopAccessingSecurityScopedResource];
            hd_log(@"import folder: %@ -> %@/%@: %@", url.path, dir, name, ok ? @"OK" : e);
            if (!ok) { *error = [NSString stringWithFormat:@"%@: %@", url.lastPathComponent, e ?: @"failed"]; return NO; }
            if (![name isEqualToString:url.lastPathComponent]) [renamed addObject:name];
        }
        if (renamed.count)
            *note = HDLocalizedFormat(@"A folder with the same name already existed, so the import is named %@.",
                     [renamed componentsJoinedByString:@", "]);
        return YES;
    }];
}

- (void)importSingleFile:(NSString *)source
{
    // The picker hands over a local copy (asCopy). It is streamed into place,
    // never read into memory, and the existence check runs off the main thread.
    NSString *dest = [_path stringByAppendingPathComponent:source.lastPathComponent];
    void (^cleanup)(void) = ^{ [NSFileManager.defaultManager removeItemAtPath:source error:nil]; };
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        struct stat st;
        BOOL exists = hd_stat(dest, &st);
        // The version the user is asked about: a file that changes after the
        // question is refused rather than overwritten (as for several files).
        NSDictionary *confirmed = exists ? hd_file_version(dest) : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!exists) {
                [self runIO:^BOOL(NSString **error) {
                    BOOL ok = hd_create_file_from(dest, source, error);
                    cleanup();
                    return ok;
                } failure:HDLocalizedNullable(@"Import failed")];
                return;
            }
            UIAlertController *alert = hd_alert_controller(@"Replace existing file?", HDLocalizedFormat(@"%@ already exists. It is backed up before being replaced.", dest), UIAlertControllerStyleAlert);
            [alert addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, ^(UIAlertAction *__unused a) { cleanup(); })];
            [alert addAction:hd_alert_action(@"Replace", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
                [self runIO:^BOOL(NSString **error) {
                    BOOL ok = confirmed ? hd_write_from_file_if_unchanged(dest, source, confirmed, error)
                                        : hd_write_from_file(dest, source, error);
                    cleanup();
                    return ok;
                } failure:HDLocalizedNullable(@"Import failed")];
            })];
            [self presentViewController:alert animated:YES completion:nil];
        });
    });
}

@end

#pragma mark - System groups

// The SystemGroup parent gets no token on 27.0.1, so it cannot be listed.
// Known container names are checked one by one (lstat works without access).
@interface HDSystemGroupsViewController : UITableViewController
@end

@implementation HDSystemGroupsViewController {
    NSArray<NSString *> *_names;
    BOOL _listed;
}

static NSString *const kSystemGroupRoot = @"/private/var/containers/Shared/SystemGroup";

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = HDLocalizedNullable(@"System Groups");
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                                                           target:self action:@selector(tryName)];
    dispatch_async(hd_io(), ^{
        NSArray *listed = hd_list(kSystemGroupRoot, NULL);
        NSArray *names = listed;
        if (!names) {
            NSArray *known = @[
                @"systemgroup.com.apple.configurationprofiles", @"systemgroup.com.apple.mobilegestaltcache",
                @"systemgroup.com.apple.osanalytics", @"systemgroup.com.apple.lsd.iconscache",
                @"systemgroup.com.apple.lsd.identifiers", @"systemgroup.com.apple.ManagedSettings",
                @"systemgroup.com.apple.sharedpclogging", @"systemgroup.com.apple.media.shared.books",
                @"systemgroup.com.apple.nsurlstoragedresources", @"systemgroup.com.apple.pisco.suinfo",
                @"systemgroup.com.apple.icloud.findmydevice.managed", @"systemgroup.com.apple.mobilestoragemounter",
                @"systemgroup.com.apple.mobileactivationd", @"systemgroup.com.apple.sensorkit",
                @"systemgroup.com.apple.powerlog", @"systemgroup.com.apple.diagnosticextensionsd",
                @"systemgroup.com.apple.mediaanalysisd", @"systemgroup.com.apple.translationd",
                @"systemgroup.com.apple.chronod", @"systemgroup.com.apple.coreaudio",
                @"systemgroup.com.apple.ManagedConfiguration.ExternalTrust", @"systemgroup.com.apple.cfprefsd",
            ];
            NSMutableArray *found = [NSMutableArray new];
            for (NSString *name in known) {
                struct stat st;
                NSString *p = [kSystemGroupRoot stringByAppendingPathComponent:name];
                if (lstat(p.fileSystemRepresentation, &st) == 0) [found addObject:name];
            }
            names = found;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_listed = listed != nil;
            self->_names = [names sortedArrayUsingSelector:@selector(compare:)];
            [self.tableView reloadData];
        });
    });
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    if (!_names) return HDLocalized(@"Loading…");
    return _listed ? nil : HDLocalized(@"This folder cannot be listed on this iOS version. Known names that exist are shown; tap + to try another name.");
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return (NSInteger)_names.count; }

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"g"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"g"];
    UIListContentConfiguration *c = cell.defaultContentConfiguration;
    c.text = [_names[(NSUInteger)indexPath.row] stringByReplacingOccurrencesOfString:@"systemgroup." withString:@""];
    c.image = [UIImage systemImageNamed:@"folder.fill"];
    cell.contentConfiguration = c;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSString *name = _names[(NSUInteger)indexPath.row];
    [self.navigationController pushViewController:[[HDDirViewController alloc]
        initWithPath:[kSystemGroupRoot stringByAppendingPathComponent:name] title:nil] animated:YES];
}

- (void)tryName
{
    UIAlertController *alert = hd_alert_controller(@"Open System Group", nil, UIAlertControllerStyleAlert);
    [alert addTextFieldWithConfigurationHandler:^(UITextField *f) {
        f.text = @"systemgroup.com.apple.";
        f.autocapitalizationType = UITextAutocapitalizationTypeNone;
        f.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [alert addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [alert addAction:hd_alert_action(@"Open", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        NSString *name = alert.textFields.firstObject.text;
        if (name.length == 0 || [name containsString:@"/"]) return;
        NSString *path = [kSystemGroupRoot stringByAppendingPathComponent:name];
        struct stat st;
        if (lstat(path.fileSystemRepresentation, &st) != 0) {
            hd_alert(self, @"Not found", path);
            return;
        }
        [self.navigationController pushViewController:[[HDDirViewController alloc] initWithPath:path title:nil] animated:YES];
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

#pragma mark - Log

@interface HDLogViewController : UIViewController
@end

@implementation HDLogViewController {
    UITextView *_textView;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = HDLocalizedNullable(@"Log");
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    _textView = [[UITextView alloc] initWithFrame:self.view.bounds];
    _textView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _textView.editable = NO;
    _textView.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    _textView.semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;
    _textView.textAlignment = NSTextAlignmentLeft;   // log lines stay left to right
    [self.view addSubview:_textView];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAction
                                                                                           target:self action:@selector(share:)];
}

// App version, device and iOS first, so a Log someone sends in says where it
// came from.
- (NSString *)fullLog
{
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    return HDLocalizedFormat(@"HD Files %@ (%@)\n%@\n\n%@",
            info[@"CFBundleShortVersionString"] ?: @"?", info[@"CFBundleVersion"] ?: @"?", hd_device_line(), hd_log_text());
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    _textView.text = [self fullLog];
}

- (void)share:(UIBarButtonItem *)sender
{
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[[self fullLog]]
                                                                        applicationActivities:nil];
    share.popoverPresentationController.barButtonItem = sender;
    [self presentViewController:share animated:YES completion:nil];
}

@end

#pragma mark - Touch trace (debug builds, #70)

// Built with HD_EXTRA_CFLAGS=-DHD_TOUCH_TRACE=1 only: every touch, the view it
// landed on and the screen around it go to the Log, to find what swallows
// taps on a reporter's device. Off (compiled out) in normal releases.
#ifndef HD_TOUCH_TRACE
#define HD_TOUCH_TRACE 0
#endif

#if HD_TOUCH_TRACE
static void hd_trace(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void hd_trace(NSString *format, ...)
{
    static NSUInteger lines;
    if (++lines > 1500) return;
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    hd_log(@"trace: %@", line);
}

static NSString *hd_trace_rect(CGRect r)
{
    return [NSString stringWithFormat:@"(%.0f,%.0f %.0fx%.0f)", r.origin.x, r.origin.y, r.size.width, r.size.height];
}

// A view as "Class(frame in window) < Parent < … @ ViewController".
static NSString *hd_trace_view(UIView *view)
{
    if (!view) return @"nil";
    NSMutableArray *chain = [NSMutableArray new];
    UIView *v = view;
    for (int i = 0; v && i < 6; i++, v = v.superview) [chain addObject:NSStringFromClass(v.class)];
    NSString *frame = view.window ? hd_trace_rect([view convertRect:view.bounds toView:nil]) : @"(no window)";
    UIResponder *r = view;
    while (r && ![r isKindOfClass:UIViewController.class]) r = r.nextResponder;
    return [NSString stringWithFormat:@"%@%@ @ %@", [chain componentsJoinedByString:@" < "], frame,
            r ? NSStringFromClass(r.class) : @"?"];
}

@interface HDTraceWindow : UIWindow
@end

@implementation HDTraceWindow
- (void)sendEvent:(UIEvent *)event
{
    if (event.type == UIEventTypeTouches) {
        for (UITouch *t in event.allTouches) {
            if (t.phase != UITouchPhaseBegan && t.phase != UITouchPhaseEnded && t.phase != UITouchPhaseCancelled) continue;
            CGPoint p = [t locationInView:self];
            NSString *phase = t.phase == UITouchPhaseBegan ? @"down" : t.phase == UITouchPhaseEnded ? @"up" : @"cancelled";
            NSString *type = t.type == UITouchTypeDirect ? @"finger" : t.type == UITouchTypeIndirectPointer ? @"pointer" : @"other";
            hd_trace(@"touch %@ (%@) at (%.0f,%.0f) on %@", phase, type, p.x, p.y, hd_trace_view(t.view));
        }
    }
    [super sendEvent:event];
}
@end

// The navigation bar and anything of it reaching below its bottom edge.
static void hd_trace_navigation_bar(UINavigationController *nav, NSString *when)
{
    UINavigationBar *bar = nav.navigationBar;
    CGRect barFrame = [bar convertRect:bar.bounds toView:nil];
    hd_trace(@"%@: nav bar %@ top %@ depth %lu", when, hd_trace_rect(barFrame),
             NSStringFromClass(nav.topViewController.class), (unsigned long)nav.viewControllers.count);
    NSMutableArray *queue = [NSMutableArray arrayWithObject:bar];
    NSUInteger seen = 0;
    while (queue.count && seen < 400) {
        UIView *v = queue.firstObject; [queue removeObjectAtIndex:0]; seen++;
        for (UIView *sub in v.subviews) [queue addObject:sub];
        if (v == bar || v.hidden || v.alpha < 0.01 || !v.userInteractionEnabled) continue;
        CGRect f = [v convertRect:v.bounds toView:nil];
        if (CGRectGetMaxY(f) > CGRectGetMaxY(barFrame) + 1 && f.size.height > 1)
            hd_trace(@"%@: below the bar: %@", when, hd_trace_view(v));
    }
}
#endif

#pragma mark - Navigation

// Adds a Home button next to Back on screens two or more levels deep. Editors
// guard Back, Home and the interactive edge swipe through HDUnsavedEditing.
@interface HDNavigationController : UINavigationController <UINavigationControllerDelegate, UIGestureRecognizerDelegate>
- (void)goHome;
- (BOOL)hd_confirmLeavingEditorForHome;
@end

@implementation HDNavigationController

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.delegate = self;
    self.interactivePopGestureRecognizer.delegate = self;
    if (!hd_prism_enabled()) return;
    self.navigationBar.prefersLargeTitles = YES;
    UINavigationBarAppearance *appearance = [UINavigationBarAppearance new];
    [appearance configureWithDefaultBackground];
    appearance.backgroundColor = [UIColor clearColor];
    appearance.shadowColor = [UIColor clearColor];
    self.navigationBar.standardAppearance = appearance;
    self.navigationBar.scrollEdgeAppearance = appearance;
    self.navigationBar.compactAppearance = appearance;
    self.navigationBar.tintColor = hd_theme_accent();
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(themeChanged)
                                               name:HDThemeChangedNotification object:nil];
}

- (void)themeChanged
{
    self.navigationBar.tintColor = hd_theme_accent();   // a new object, so the bar redraws
}

- (void)navigationController:(UINavigationController *)nav willShowViewController:(UIViewController *)vc animated:(BOOL)animated
{
    BOOL toolbar = [vc isKindOfClass:HDDirViewController.class] && [(HDDirViewController *)vc hd_wantsToolbar];
    [nav setToolbarHidden:!toolbar animated:animated];
    NSUInteger depth = [nav.viewControllers indexOfObject:vc];
    if (depth == NSNotFound || depth < 2) {
        if (vc.navigationItem.leftBarButtonItem.tag == 0x484f4d45) vc.navigationItem.leftBarButtonItem = nil;
        return;
    }
    if (vc.navigationItem.leftBarButtonItem) return;
    UIBarButtonItem *home = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"house"]
                                                             style:UIBarButtonItemStylePlain target:self action:@selector(goHome)];
    home.tag = 0x484f4d45;   // "HOME"
    home.accessibilityLabel = HDLocalizedNullable(@"Home");
    vc.navigationItem.leftItemsSupplementBackButton = YES;
    vc.navigationItem.leftBarButtonItem = home;
}

// On iOS 27 beta 5 / public beta 3 (24A5408d), the blurred band under the
// navigation bar (a ScrollEdgeEffectView) keeps the height of the screen it
// came back from — taller with a search field — and catches taps meant for the
// rows under it (#70: after a swipe back, the Backups tab's first row stopped
// responding). Release iOS doesn't do this. The band is decoration only, so
// it never gets touches; on release iOS that changes nothing. Its too-tall
// look on that beta stays: nothing public resets it.
static void hd_pass_through_edge_effects(UIView *root)
{
    if (!root) return;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    for (NSUInteger seen = 0; queue.count && seen < 600; seen++) {
        UIView *v = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if ([NSStringFromClass(v.class) containsString:@"ScrollEdgeEffect"]) {
            v.userInteractionEnabled = NO;
            continue;
        }
        [queue addObjectsFromArray:v.subviews];
    }
}

- (void)navigationController:(UINavigationController *)nav didShowViewController:(UIViewController *)vc animated:(BOOL)animated
{
    (void)animated;
    hd_pass_through_edge_effects(vc.view);
#if HD_TOUCH_TRACE
    hd_trace_navigation_bar(nav, [NSString stringWithFormat:@"shown %@ \"%@\"", NSStringFromClass(vc.class), vc.title ?: @""]);
#else
    (void)nav;
#endif
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer
{
    if (gestureRecognizer != self.interactivePopGestureRecognizer) return YES;
    if (self.viewControllers.count <= 1) return NO;
    UIViewController<HDUnsavedEditing> *editor = (UIViewController<HDUnsavedEditing> *)self.topViewController;
    if (![editor conformsToProtocol:@protocol(HDUnsavedEditing)] || !editor.hd_needsLeaveConfirmation) return YES;
    __weak typeof(self) weakSelf = self;
    [editor confirmLeaveThen:^{ [weakSelf popViewControllerAnimated:YES]; }];
    return NO;
}

// Tapping the tab that is already selected pops to its first screen: with an
// editor holding unsaved changes on top, ask first, as Back and Home do.
- (BOOL)hd_confirmLeavingEditorForHome
{
    UIViewController<HDUnsavedEditing> *top = (UIViewController<HDUnsavedEditing> *)self.topViewController;
    if (![top conformsToProtocol:@protocol(HDUnsavedEditing)] || !top.hd_needsLeaveConfirmation) return NO;
    [self goHome];
    return YES;
}

- (void)goHome
{
    UIViewController<HDUnsavedEditing> *top = (UIViewController<HDUnsavedEditing> *)self.topViewController;
    __weak typeof(self) weakSelf = self;
    void (^home)(void) = ^{ [weakSelf popToRootViewControllerAnimated:YES]; };
    if ([top conformsToProtocol:@protocol(HDUnsavedEditing)]) [top confirmLeaveThen:home];
    else home();
}

@end

#pragma mark - Root

#pragma mark - Recently Deleted

// Backed-up files whose original is gone (HDTrash): view, restore to where
// they were, or delete them from Backups for good.
@interface HDRecentlyDeletedViewController : UITableViewController
@end

@implementation HDRecentlyDeletedViewController {
    NSArray<HDDeletedItem *> *_items;
    NSString *_problem;   // Backups could not be read (completely)
    NSDictionary<NSString *, NSString *> *_places;   // original path -> "App · folder"
    BOOL _loading;
}

- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = HDLocalizedNullable(@"Recently Deleted");
    self.refreshControl = [UIRefreshControl new];
    [self.refreshControl addTarget:self action:@selector(load) forControlEvents:UIControlEventValueChanged];
    [self load];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    if (_items) [self load];
}

// "App · Library/Preferences": the app owning the container, and the folder
// inside it.
static NSString *hd_deleted_place(NSString *original)
{
    NSArray<NSString *> *parts = original.stringByDeletingLastPathComponent.pathComponents;
    NSUInteger containersAt = [parts indexOfObject:@"Containers"];
    if (containersAt == NSNotFound) containersAt = [parts indexOfObject:@"containers"];
    if (containersAt != NSNotFound && parts.count > containersAt + 3) {
        NSString *container = [NSString pathWithComponents:[parts subarrayWithRange:NSMakeRange(0, containersAt + 4)]];
        NSString *bid = hd_container_label(container);
        NSString *app = hd_display_name(bid) ?: bid ?: container.lastPathComponent;
        NSArray *inside = [parts subarrayWithRange:NSMakeRange(containersAt + 4, parts.count - containersAt - 4)];
        return inside.count ? [NSString stringWithFormat:@"%@ · %@", app, [inside componentsJoinedByString:@"/"]] : app;
    }
    return original.stringByDeletingLastPathComponent;
}

- (void)load
{
    if (_loading) return;
    _loading = YES;
    if (!_items) [self.tableView reloadData];
    dispatch_async(hd_io(), ^{
        NSString *problem = nil;
        NSArray<HDDeletedItem *> *items = hd_recently_deleted_checked(&problem) ?: @[];
        NSMutableDictionary *places = [NSMutableDictionary new];
        for (HDDeletedItem *item in items) places[item.originalPath] = hd_deleted_place(item.originalPath);
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_loading = NO;
            self->_items = items;
            self->_problem = problem;
            self->_places = places;
            [self.refreshControl endRefreshing];
            [self.tableView reloadData];
            [self updateButtons];
        });
    });
}

- (void)updateButtons
{
    if (!_items.count || !hd_deleting_allowed()) { self.navigationItem.rightBarButtonItem = nil; return; }
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:HDLocalizedNullable(@"Delete Backups…")
        style:UIBarButtonItemStylePlain target:self action:@selector(confirmDeleteAll)];
    self.navigationItem.rightBarButtonItem.tintColor = UIColor.systemRedColor;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return _items.count ? (NSInteger)_items.count : 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    NSString *text = HDLocalized(@"Restore returns a file to its original location. Delete Backup removes the selected copy. Older copies may still be available.");
    return _problem && _items.count ? [NSString stringWithFormat:@"%@\n\n%@", _problem, text] : text;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"d"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"d"];
    UIListContentConfiguration *c = [UIListContentConfiguration subtitleCellConfiguration];
    cell.accessoryType = UITableViewCellAccessoryNone;
    if (!_items.count) {
        c.text = !_items ? HDLocalized(@"Looking through Backups…") : _problem ?: HDLocalized(@"Nothing deleted");
        c.textProperties.color = UIColor.secondaryLabelColor;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        HDDeletedItem *item = _items[(NSUInteger)indexPath.row];
        c.text = item.originalPath.lastPathComponent;
        c.image = [UIImage systemImageNamed:@"doc"];
        NSString *when = [NSDateFormatter localizedStringFromDate:item.date dateStyle:NSDateFormatterShortStyle timeStyle:NSDateFormatterShortStyle];
        c.secondaryText = [NSString stringWithFormat:@"%@\n%@ · %@", _places[item.originalPath] ?: @"", when, hd_size_text(item.size)];
        c.secondaryTextProperties.numberOfLines = 2;
        c.secondaryTextProperties.lineBreakMode = NSLineBreakByTruncatingMiddle;
        c.secondaryTextProperties.color = UIColor.secondaryLabelColor;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    cell.contentConfiguration = c;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if ((NSUInteger)indexPath.row >= _items.count) return;
    hd_open_file(self.navigationController, _items[(NSUInteger)indexPath.row].backupPath, YES, HDOpenAuto);
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
{
    if ((NSUInteger)indexPath.row >= _items.count) return nil;
    HDDeletedItem *item = _items[(NSUInteger)indexPath.row];
    NSMutableArray *actions = [NSMutableArray new];
    if (hd_deleting_allowed()) {
        UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
            title:HDLocalizedNullable(@"Delete") handler:^(UIContextualAction *__unused a, UIView *__unused v, void (^done)(BOOL)) {
            done(NO);
            [self confirmDelete:@[item]];
        }];
        [actions addObject:del];
    }
    UIContextualAction *restore = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
        title:HDLocalizedNullable(@"Restore") handler:^(UIContextualAction *__unused a, UIView *__unused v, void (^done)(BOOL)) {
        done(NO);
        [self restore:item];
    }];
    restore.backgroundColor = UIColor.systemBlueColor;
    [actions addObject:restore];
    UISwipeActionsConfiguration *config = [UISwipeActionsConfiguration configurationWithActions:actions];
    config.performsFirstActionWithFullSwipe = NO;
    return config;
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath point:(CGPoint)point
{
    if ((NSUInteger)indexPath.row >= _items.count) return nil;
    HDDeletedItem *item = _items[(NSUInteger)indexPath.row];
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil
        actionProvider:^UIMenu *(NSArray<UIMenuElement *> *__unused suggested) {
        NSMutableArray *actions = [NSMutableArray arrayWithObjects:
            [UIAction actionWithTitle:HDLocalizedNullable(@"Restore") image:[UIImage systemImageNamed:@"arrow.uturn.backward"]
                           identifier:nil handler:^(UIAction *__unused a) { [weakSelf restore:item]; }],
            [UIAction actionWithTitle:HDLocalizedNullable(@"Share") image:[UIImage systemImageNamed:@"square.and.arrow.up"]
                           identifier:nil handler:^(UIAction *__unused a) {
                UITableViewCell *cell = [weakSelf.tableView cellForRowAtIndexPath:indexPath];
                if (weakSelf) hd_share(weakSelf, item.backupPath, cell);
            }],
            [UIAction actionWithTitle:HDLocalizedNullable(@"Copy Original Path") image:[UIImage systemImageNamed:@"doc.on.doc"]
                           identifier:nil handler:^(UIAction *__unused a) { UIPasteboard.generalPasteboard.string = item.originalPath; }],
            nil];
        if (hd_deleting_allowed()) {
            UIAction *del = [UIAction actionWithTitle:HDLocalizedNullable(@"Delete Backup…") image:[UIImage systemImageNamed:@"trash"]
                                           identifier:nil handler:^(UIAction *__unused a) { [weakSelf confirmDelete:@[item]]; }];
            del.attributes = UIMenuElementAttributesDestructive;
            [actions addObject:del];
        }
        return [UIMenu menuWithChildren:actions];
    }];
}

- (void)restore:(HDDeletedItem *)item
{
    UIAlertController *alert = hd_alert_controller(@"Restore", HDLocalizedFormat(@"Put %@ back in\n%@?",
        item.originalPath.lastPathComponent, item.originalPath.stringByDeletingLastPathComponent), UIAlertControllerStyleAlert);
    [alert addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [alert addAction:hd_alert_action(@"Restore", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        dispatch_async(hd_io(), ^{
            NSString *error = nil;
            BOOL ok = hd_restore_deleted(item, &error);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!ok) hd_alert(self, @"Restore failed", error ?: @"?");
                [self load];
            });
        });
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmDeleteAll { [self confirmDelete:_items]; }

// Deletes the backup units holding these files. A deleted folder's files
// share one unit, so the message says when more goes with it.
- (void)confirmDelete:(NSArray<HDDeletedItem *> *)items
{
    if (!items.count || !hd_deleting_allowed()) return;
    NSMutableOrderedSet<NSString *> *units = [NSMutableOrderedSet new];
    NSUInteger files = 0;
    for (HDDeletedItem *item in items) if (![units containsObject:item.unitPath]) { [units addObject:item.unitPath]; files += item.unitFileCount; }
    NSString *message = items.count == 1 && files == 1
        ? HDLocalizedFormat(@"This removes the selected backup of %@. Older copies may still be available.", items.firstObject.originalPath.lastPathComponent)
        : HDLocalizedFormat(@"This removes %lu backed-up files, including other files in the selected backups. Older copies may still be available.", (unsigned long)files);
    UIAlertController *alert = hd_alert_controller(@"Delete backup?", message, UIAlertControllerStyleAlert);
    [alert addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [alert addAction:hd_alert_action(@"Delete", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
        NSArray *paths = units.array;
        dispatch_async(hd_io(), ^{
            NSMutableArray *failed = [NSMutableArray new];
            for (NSString *unit in paths) {
                NSString *error = nil;
                if (!hd_delete_backup(unit, &error)) [failed addObject:[NSString stringWithFormat:@"%@: %@", unit.lastPathComponent, error ?: @"?"]];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (failed.count) hd_alert(self, @"Not everything was deleted", [failed componentsJoinedByString:@"\n"]);
                [self load];
            });
        });
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

@interface HDHealthViewController : UITableViewController
- (instancetype)initWithChecks:(NSArray<HDHealthCheck *> *)checks;
@property (nonatomic, copy, nullable) void (^onPassed)(NSArray<HDHealthCheck *> *checks);
@end

#define kHDLanguagePref HDLanguageDefaultsKey

// The language picked in HD Files, or nil for the device's.
static NSString *hd_chosen_language(void)
{
    NSString *code = [NSUserDefaults.standardUserDefaults stringForKey:kHDLanguagePref];
    return code.length ? code : nil;
}

// Each language in its own name, so it can be found whatever is shown now.
static NSString *hd_language_name(NSString *code)
{
    if (!code.length) return HDLocalized(@"System Default");
    // A regional table (pt-BR) is named with its region: "Português (Brasil)".
    NSLocale *own = [NSLocale localeWithLocaleIdentifier:code];
    NSString *name = [code containsString:@"-"] && ![code isEqualToString:@"zh-Hans"]
        ? [own localizedStringForLocaleIdentifier:code] : [own localizedStringForLanguageCode:code];
    if ([code isEqualToString:@"zh-Hans"]) name = @"简体中文";
    return name.length ? [[name substringToIndex:1].uppercaseString stringByAppendingString:[name substringFromIndex:1]] : code;
}

// A flag for each shipped language, drawn as an image so the names line up.
// Languages are spoken in many countries; the flag is the usual pick for
// language menus (English: UK, Arabic: Saudi Arabia, Portuguese: Brazil as
// shipped). System Default gets a globe.
static UIImage *hd_language_flag(NSString *code)
{
    if (!code.length) {
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightRegular];
        return [UIImage systemImageNamed:@"globe" withConfiguration:cfg];
    }
    static NSDictionary<NSString *, NSString *> *regions;
    static NSCache *images;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        regions = @{ @"en": @"GB", @"de": @"DE", @"it": @"IT", @"es": @"ES", @"pt-BR": @"BR", @"pl": @"PL",
                     @"ru": @"RU", @"ko": @"KR", @"zh-Hans": @"CN", @"ar": @"SA", @"tr": @"TR", @"th": @"TH", @"vi": @"VN",
                     @"ja": @"JP", @"fr": @"FR", @"nl": @"NL", @"sv": @"SE", @"da": @"DK", @"nb": @"NO", @"fi": @"FI",
                     @"cs": @"CZ", @"sk": @"SK", @"hu": @"HU", @"ro": @"RO", @"el": @"GR", @"he": @"IL", @"uk": @"UA",
                     @"id": @"ID", @"ms": @"MY", @"hi": @"IN", @"bn": @"BD", @"ta": @"LK", @"ur": @"PK", @"fa": @"IR",
                     @"bg": @"BG", @"hr": @"HR", @"sr": @"RS", @"sl": @"SI", @"et": @"EE", @"lv": @"LV", @"lt": @"LT",
                     @"is": @"IS", @"ca": @"AD", @"fil": @"PH" };
        images = [NSCache new];
    });
    NSString *region = regions[code];
    if (!region) region = [[NSLocale localeWithLocaleIdentifier:code] objectForKey:NSLocaleCountryCode];
    if (region.length != 2) return nil;
    UIImage *cached = [images objectForKey:region];
    if (cached) return cached;
    // Regional indicator symbols: A = U+1F1E6.
    NSMutableString *flag = [NSMutableString new];
    for (NSUInteger i = 0; i < 2; i++) {
        UTF32Char scalar = 0x1F1E6 + ([region.uppercaseString characterAtIndex:i] - 'A');
        UTF32Char be = NSSwapHostIntToBig(scalar);
        [flag appendString:[[NSString alloc] initWithBytes:&be length:4 encoding:NSUTF32BigEndianStringEncoding]];
    }
    NSDictionary *attrs = @{ NSFontAttributeName: [UIFont systemFontOfSize:24] };
    CGSize size = [flag sizeWithAttributes:attrs];
    UIImage *image = [[[UIGraphicsImageRenderer alloc] initWithSize:size] imageWithActions:^(UIGraphicsImageRendererContext *__unused ctx) {
        [flag drawAtPoint:CGPointZero withAttributes:attrs];
    }];
    [images setObject:image forKey:region];
    return image;
}

// iOS only offers Settings → HD Files → Language when the device has more
// than one preferred language, so HD Files has its own list, built from the
// languages the app ships. The choice takes effect when HD Files restarts:
// HDLocalized reads the picked language's table itself, and the AppleLanguages
// default makes iOS use it too (system buttons, right-to-left layout). Inside
// LiveContainer iOS doesn't apply that default, so the table is what counts
// (#77); main() then sets the layout direction.
@interface HDLanguageViewController : UITableViewController
@end

@implementation HDLanguageViewController {
    NSArray<NSString *> *_codes;
}

- (instancetype)init
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        self.title = HDLocalized(@"Language");
        // localizations can name a language twice (the .lproj folder and the
        // CFBundleLocalizations entry, sometimes spelled differently): one
        // row per language.
        NSMutableArray *codes = [NSMutableArray new];
        NSMutableSet *seen = [NSMutableSet new];
        for (NSString *code in NSBundle.mainBundle.localizations) {
            NSString *canonical = [NSLocale canonicalLanguageIdentifierFromString:code];
            if ([code isEqualToString:@"Base"] || [seen containsObject:canonical]) continue;
            [seen addObject:canonical];
            [codes addObject:code];
        }
        [codes sortUsingComparator:^NSComparisonResult(NSString *x, NSString *y) {
            return [hd_language_name(x) localizedCaseInsensitiveCompare:hd_language_name(y)];
        }];
        _codes = codes;
    }
    return self;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return section == 0 ? 1 : (NSInteger)_codes.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    return section == 1 ? HDLocalized(@"The new language is used the next time HD Files starts.") : nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"l"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"l"];
    UIListContentConfiguration *c = [UIListContentConfiguration subtitleCellConfiguration];
    NSString *code = indexPath.section == 0 ? @"" : _codes[(NSUInteger)indexPath.row];
    c.text = hd_language_name(code);
    c.image = hd_language_flag(code);
    c.imageProperties.reservedLayoutSize = CGSizeMake(34, 0);
    if (!code.length) c.imageProperties.tintColor = UIColor.secondaryLabelColor;
    // Like iOS: each language in its own name, and in the one shown now.
    NSString *shownLanguage = HDLanguageInUse();
    if (code.length) {
        NSLocale *shown = [NSLocale localeWithLocaleIdentifier:shownLanguage];
        NSString *here = [code containsString:@"-"] && ![code isEqualToString:@"zh-Hans"]
            ? [shown localizedStringForLocaleIdentifier:code] : [shown localizedStringForLanguageCode:code];
        if (here.length && [here localizedCaseInsensitiveCompare:c.text] != NSOrderedSame) c.secondaryText = here;
    } else {
        NSString *device = [NSLocale preferredLanguages].firstObject;
        if (device.length) c.secondaryText = [[NSLocale localeWithLocaleIdentifier:shownLanguage] localizedStringForLanguageCode:device];
    }
    c.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    cell.contentConfiguration = c;
    cell.accessoryType = [code isEqualToString:hd_chosen_language() ?: @""] ? UITableViewCellAccessoryCheckmark
                                                                          : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSString *code = indexPath.section == 0 ? @"" : _codes[(NSUInteger)indexPath.row];
    if ([code isEqualToString:hd_chosen_language() ?: @""]) return;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (code.length) {
        [defaults setObject:code forKey:kHDLanguagePref];
        [defaults setObject:@[code] forKey:@"AppleLanguages"];
    } else {
        [defaults removeObjectForKey:kHDLanguagePref];
        [defaults removeObjectForKey:@"AppleLanguages"];
    }
    [tableView reloadData];
    UIAlertController *restart = hd_alert_controller(@"Restart HD Files",
        @"The new language is used the next time HD Files starts.", UIAlertControllerStyleAlert);
    [restart addAction:hd_alert_action(@"Later", UIAlertActionStyleCancel, nil)];
    [restart addAction:hd_alert_action(@"Quit Now", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        [NSUserDefaults.standardUserDefaults synchronize];
        exit(0);
    })];
    [self presentViewController:restart animated:YES completion:nil];
}

@end

#pragma mark - Release notes (#75)

// The notes of every version are in the app (build.sh copies
// RELEASE_NOTES_<version>.md into ReleaseNotes), so they can be read offline.
static NSString *hd_release_notes_dir(void)
{
    return [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"ReleaseNotes"];
}

// Newest first; 0.9.10 comes after 0.9.9, and 0.9 before 0.9.1.
static NSArray<NSString *> *hd_release_note_versions(void)
{
    NSMutableArray<NSString *> *versions = [NSMutableArray new];
    NSString *prefix = @"RELEASE_NOTES_";
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:hd_release_notes_dir() error:nil] ?: @[]) {
        if (![name hasPrefix:prefix] || ![name.pathExtension isEqualToString:@"md"]) continue;
        NSString *version = [name.stringByDeletingPathExtension substringFromIndex:prefix.length];
        if (version.length) [versions addObject:version];
    }
    [versions sortUsingComparator:^NSComparisonResult(NSString *x, NSString *y) {
        return [y compare:x options:NSNumericSearch];
    }];
    return versions;
}

static NSString *hd_release_notes_text(NSString *version)
{
    NSString *file = [NSString stringWithFormat:@"RELEASE_NOTES_%@.md", version];
    return [NSString stringWithContentsOfFile:[hd_release_notes_dir() stringByAppendingPathComponent:file]
                                     encoding:NSUTF8StringEncoding error:nil];
}

// The sentence under the title that says what the version is about.
static NSString *hd_release_notes_summary(NSString *markdown)
{
    BOOL afterTitle = NO;
    for (NSString *raw in [markdown componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (!afterTitle) { afterTitle = [line hasPrefix:@"# "]; continue; }
        if (!line.length) continue;
        if ([line hasPrefix:@"#"] || [line hasPrefix:@"-"] || [line hasPrefix:@">"]) return nil;
        NSAttributedString *plain = [[NSAttributedString alloc] initWithMarkdownString:line options:nil baseURL:nil error:nil];
        return plain.string.length ? plain.string : line;
    }
    return nil;
}

// One line's bold, code and links, in the given font.
static NSAttributedString *hd_release_notes_inline(NSString *text, UIFont *font, UIColor *color)
{
    NSAttributedStringMarkdownParsingOptions *options = [NSAttributedStringMarkdownParsingOptions new];
    options.interpretedSyntax = NSAttributedStringMarkdownInterpretedSyntaxInlineOnlyPreservingWhitespace;
    NSAttributedString *parsed = [[NSAttributedString alloc] initWithMarkdownString:text options:options baseURL:nil error:nil];
    NSMutableAttributedString *out = [[NSMutableAttributedString alloc] initWithString:parsed ? parsed.string : text
                                                                           attributes:@{ NSFontAttributeName: font, NSForegroundColorAttributeName: color }];
    if (!parsed) return out;
    UIFontDescriptor *boldDescriptor = [font.fontDescriptor fontDescriptorWithSymbolicTraits:font.fontDescriptor.symbolicTraits | UIFontDescriptorTraitBold];
    UIFont *bold = boldDescriptor ? [UIFont fontWithDescriptor:boldDescriptor size:0] : font;
    UIFont *code = [UIFont monospacedSystemFontOfSize:font.pointSize * 0.92 weight:UIFontWeightRegular];
    [parsed enumerateAttributesInRange:NSMakeRange(0, parsed.length) options:0
                            usingBlock:^(NSDictionary<NSAttributedStringKey, id> *attrs, NSRange range, BOOL *__unused stop) {
        NSUInteger intent = [attrs[NSInlinePresentationIntentAttributeName] unsignedIntegerValue];
        if (intent & NSInlinePresentationIntentCode) [out addAttribute:NSFontAttributeName value:code range:range];
        else if (intent & NSInlinePresentationIntentStronglyEmphasized) [out addAttribute:NSFontAttributeName value:bold range:range];
        NSURL *link = attrs[NSLinkAttributeName];
        if ([link isKindOfClass:NSURL.class] && ([link.scheme isEqualToString:@"https"] || [link.scheme isEqualToString:@"http"]))
            [out addAttribute:NSLinkAttributeName value:link range:range];
    }];
    return out;
}

// The notes are written for the GitHub release page: titles, bullets (two
// levels), the "> Requires" lines, bold, code and links. That much is shown
// as on the page; the notes are in English, so they stay left to right.
static NSAttributedString *hd_release_notes_attributed(NSString *markdown)
{
    NSMutableAttributedString *out = [NSMutableAttributedString new];
    UIFont *body = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    for (NSString *raw in [markdown componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        // The IPA can't hold its own hash; that line belongs to the release page.
        if (!line.length || [line hasPrefix:@"SHA-256 of HDFiles.ipa"]) continue;
        NSUInteger indent = [raw rangeOfCharacterFromSet:NSCharacterSet.whitespaceCharacterSet.invertedSet].location;
        UIFont *font = body;
        UIColor *color = UIColor.labelColor;
        NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
        style.baseWritingDirection = NSWritingDirectionLeftToRight;
        style.alignment = NSTextAlignmentLeft;
        style.paragraphSpacing = 8;
        NSString *bullet = nil;
        if ([line hasPrefix:@"## "]) {
            line = [line substringFromIndex:3];
            font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
            style.paragraphSpacingBefore = 14;
        } else if ([line hasPrefix:@"# "]) {
            line = [line substringFromIndex:2];
            font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
            UIFontDescriptor *d = [font.fontDescriptor fontDescriptorWithSymbolicTraits:UIFontDescriptorTraitBold];
            if (d) font = [UIFont fontWithDescriptor:d size:0];
            style.paragraphSpacingBefore = 6;
        } else if ([line hasPrefix:@"> "]) {
            line = [line substringFromIndex:2];
            font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
            color = UIColor.secondaryLabelColor;
        } else if ([line hasPrefix:@"- "]) {
            line = [line substringFromIndex:2];
            BOOL nested = indent >= 2;
            bullet = nested ? @"◦" : @"•";
            CGFloat lead = nested ? 20 : 0;
            style.firstLineHeadIndent = lead;
            style.headIndent = lead + 16;
            style.tabStops = @[[[NSTextTab alloc] initWithTextAlignment:NSTextAlignmentLeft location:lead + 16 options:@{}]];
            style.paragraphSpacing = 5;
        }
        NSMutableAttributedString *paragraph = [NSMutableAttributedString new];
        if (bullet)
            [paragraph appendAttributedString:[[NSAttributedString alloc] initWithString:[bullet stringByAppendingString:@"\t"]
                attributes:@{ NSFontAttributeName: font, NSForegroundColorAttributeName: UIColor.secondaryLabelColor }]];
        [paragraph appendAttributedString:hd_release_notes_inline(line, font, color)];
        [paragraph appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n" attributes:@{ NSFontAttributeName: font }]];
        [paragraph addAttribute:NSParagraphStyleAttributeName value:style range:NSMakeRange(0, paragraph.length)];
        [out appendAttributedString:paragraph];
    }
    return out;
}

@interface HDReleaseNoteViewController : UIViewController
- (instancetype)initWithVersion:(NSString *)version;
@end

@implementation HDReleaseNoteViewController {
    NSString *_version;
}

- (instancetype)initWithVersion:(NSString *)version
{
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _version = [version copy];
        self.title = version;
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    UITextView *text = [[UITextView alloc] initWithFrame:self.view.bounds];
    text.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    text.editable = NO;
    text.backgroundColor = UIColor.clearColor;
    text.textContainerInset = UIEdgeInsetsMake(16, 14, 24, 14);
    text.semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;
    text.attributedText = hd_release_notes_attributed(hd_release_notes_text(_version) ?: @"");
    [self.view addSubview:text];
}

@end

@interface HDReleaseNotesViewController : UITableViewController
@end

@implementation HDReleaseNotesViewController {
    NSArray<NSString *> *_versions;
    NSMutableDictionary<NSString *, NSString *> *_summaries;
}

- (instancetype)init
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        self.title = HDLocalized(@"Release Notes");
        _versions = hd_release_note_versions();
        _summaries = [NSMutableDictionary new];
    }
    return self;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return (NSInteger)_versions.count; }

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"n"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"n"];
    NSString *version = _versions[(NSUInteger)indexPath.row];
    NSString *summary = _summaries[version];
    if (!summary) {
        summary = hd_release_notes_summary(hd_release_notes_text(version) ?: @"") ?: @"";
        _summaries[version] = summary;
    }
    UIListContentConfiguration *c = [UIListContentConfiguration subtitleCellConfiguration];
    BOOL installed = [version isEqualToString:NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"]];
    c.text = installed ? [NSString stringWithFormat:@"%@ (%@)", version, HDLocalized(@"Installed")] : version;
    c.secondaryText = summary.length ? summary : nil;
    c.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    c.secondaryTextProperties.numberOfLines = 3;
    cell.contentConfiguration = c;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    [self.navigationController pushViewController:[[HDReleaseNoteViewController alloc] initWithVersion:_versions[(NSUInteger)indexPath.row]]
                                         animated:YES];
}

@end

// A build without the notes (built by hand from a partial checkout) shows the
// release page instead of an empty list.
static void hd_open_release_notes(UINavigationController *nav)
{
    if (hd_release_note_versions().count) {
        [nav pushViewController:[HDReleaseNotesViewController new] animated:YES];
        return;
    }
    [UIApplication.sharedApplication openURL:[NSURL URLWithString:@"https://github.com/kolbicz/HDFiles/releases"] options:@{} completionHandler:nil];
}

#pragma mark - Recent

// Opens a Recent entry: a folder in the browser, a file in its viewer. A
// missing item is taken off the list.
static void hd_open_recent(UIViewController *host, NSDictionary *entry)
{
    NSString *path = entry[@"path"], *title = entry[@"title"];
    BOOL readOnly = [entry[@"readOnly"] boolValue];
    __weak UIViewController *weakHost = host;
    dispatch_async(hd_io(), ^{
        struct stat st;
        BOOL exists = hd_stat(path, &st);
        BOOL directory = exists && S_ISDIR(st.st_mode);
        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController *current = weakHost;
            if (!current) return;
            if (!exists) {
                hd_remove_recent(path);
                hd_alert(current, @"Not found", HDVerbatim(path));
                return;
            }
            if (directory) {
                HDDirViewController *folder = [[HDDirViewController alloc] initWithPath:path title:title];
                folder.readOnly = readOnly;
                [current.navigationController pushViewController:folder animated:YES];
            } else {
                hd_open_file(current.navigationController, path, readOnly, HDOpenAuto);
            }
        });
    });
}

static UIMenu *hd_recent_menu(NSDictionary *entry)
{
    NSString *path = entry[@"path"];
    NSMutableArray<UIMenuElement *> *items = [NSMutableArray new];
    if ([entry[@"dir"] boolValue] && hd_favorite_index(hd_favorites(), path) == NSNotFound) {
        [items addObject:[UIAction actionWithTitle:HDLocalized(@"Add to Favorites") image:[UIImage systemImageNamed:@"star"] identifier:nil
                                           handler:^(UIAction *__unused a) {
            hd_set_favorite(path, entry[@"title"], [entry[@"readOnly"] boolValue], YES);
            [NSNotificationCenter.defaultCenter postNotificationName:kHDRecentsChanged object:nil];
        }]];
    }
    [items addObject:[UIAction actionWithTitle:HDLocalized(@"Copy Path") image:[UIImage systemImageNamed:@"doc.on.doc"] identifier:nil
                                       handler:^(UIAction *__unused a) { UIPasteboard.generalPasteboard.string = path; }]];
    [items addObject:[UIAction actionWithTitle:HDLocalized(@"Remove from Recent") image:[UIImage systemImageNamed:@"minus.circle"] identifier:nil
                                       handler:^(UIAction *__unused a) { hd_remove_recent(path); }]];
    UIAction *clear = [UIAction actionWithTitle:HDLocalized(@"Clear Recent") image:[UIImage systemImageNamed:@"clock.badge.xmark"] identifier:nil
                                        handler:^(UIAction *__unused a) { hd_save_recents(@[]); }];
    clear.attributes = UIMenuElementAttributesDestructive;
    [items addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[clear]]];
    return [UIMenu menuWithTitle:HDVerbatim(hd_recent_subtitle(entry)) children:items];
}

@interface HDRecentsViewController : UITableViewController
@end

@implementation HDRecentsViewController {
    NSArray<NSDictionary *> *_recents;
}

- (instancetype)init
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) self.title = HDLocalized(@"Recent");
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    if (hd_prism_enabled()) {
        hd_prism_install_background(self);
        self.tableView.backgroundColor = UIColor.clearColor;
    }
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:HDLocalized(@"Clear")
        style:UIBarButtonItemStylePlain target:self action:@selector(clear)];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(reload) name:kHDRecentsChanged object:nil];
    [self reload];
}

- (void)dealloc
{
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)reload
{
    _recents = hd_recents();
    self.navigationItem.rightBarButtonItem.enabled = _recents.count > 0;
    [self.tableView reloadData];
}

- (void)clear
{
    hd_save_recents(@[]);
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return (NSInteger)_recents.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    return _recents.count ? nil : HDLocalized(@"Folders and files you open show up here.");
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    NSDictionary *entry = _recents[(NSUInteger)indexPath.row];
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"recent"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"recent"];
    UIListContentConfiguration *content = [UIListContentConfiguration subtitleCellConfiguration];
    content.text = HDVerbatim(entry[@"title"]);
    content.secondaryText = HDVerbatim(hd_recent_subtitle(entry));
    content.secondaryTextProperties.lineBreakMode = NSLineBreakByTruncatingMiddle;
    content.secondaryTextProperties.numberOfLines = 1;
    content.image = [UIImage systemImageNamed:[entry[@"dir"] boolValue] ? @"folder" : @"doc"];
    cell.contentConfiguration = content;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    hd_open_recent(self, _recents[(NSUInteger)indexPath.row]);
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath point:(CGPoint)point
{
    NSDictionary *entry = _recents[(NSUInteger)indexPath.row];
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil
                                                    actionProvider:^UIMenu *(NSArray<UIMenuElement *> *__unused suggested) {
        return hd_recent_menu(entry);
    }];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
{
    NSString *path = _recents[(NSUInteger)indexPath.row][@"path"];
    UIContextualAction *remove = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
        title:HDLocalized(@"Remove from Recent") handler:^(UIContextualAction *__unused action, UIView *__unused view, void (^completion)(BOOL)) {
            hd_remove_recent(path);
            completion(YES);
        }];
    remove.backgroundColor = UIColor.systemGrayColor;
    UISwipeActionsConfiguration *config = [UISwipeActionsConfiguration configurationWithActions:@[remove]];
    config.performsFirstActionWithFullSwipe = NO;
    return config;
}

@end

// Clock button for the start screens: a dropdown with the recent folders and
// files (rebuilt each time it opens), Show All and Clear Recent. Keeps the
// start screen's height fixed however long the list gets.
static UIBarButtonItem *hd_recent_bar_button(UIViewController *host)
{
    __weak UIViewController *weakHost = host;
    UIDeferredMenuElement *items = [UIDeferredMenuElement elementWithUncachedProvider:^(void (^completion)(NSArray<UIMenuElement *> *)) {
        NSArray<NSDictionary *> *recents = hd_recents();
        if (!recents.count) {
            UIAction *none = [UIAction actionWithTitle:HDLocalized(@"Folders and files you open show up here.") image:nil identifier:nil
                                               handler:^(UIAction *__unused a) {}];
            none.attributes = UIMenuElementAttributesDisabled;
            completion(@[none]);
            return;
        }
        NSMutableArray<UIMenuElement *> *list = [NSMutableArray new];
        for (NSDictionary *entry in recents) {
            BOOL directory = [entry[@"dir"] boolValue];
            UIAction *open = [UIAction actionWithTitle:HDVerbatim(entry[@"title"]) image:[UIImage systemImageNamed:directory ? @"folder" : @"doc"]
                                            identifier:nil handler:^(UIAction *__unused a) {
                UIViewController *current = weakHost;
                if (current) hd_open_recent(current, entry);
            }];
            open.subtitle = HDVerbatim(hd_recent_subtitle(entry));
            [list addObject:open];
        }
        UIAction *all = [UIAction actionWithTitle:HDLocalized(@"Show All") image:[UIImage systemImageNamed:@"list.bullet"] identifier:nil
                                          handler:^(UIAction *__unused a) {
            [weakHost.navigationController pushViewController:[HDRecentsViewController new] animated:YES];
        }];
        UIAction *clear = [UIAction actionWithTitle:HDLocalized(@"Clear Recent") image:[UIImage systemImageNamed:@"clock.badge.xmark"] identifier:nil
                                            handler:^(UIAction *__unused a) { hd_save_recents(@[]); }];
        clear.attributes = UIMenuElementAttributesDestructive;
        [list addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[all, clear]]];
        completion(list);
    }];
    UIBarButtonItem *button = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"clock.arrow.circlepath"]
                                                                menu:[UIMenu menuWithTitle:HDLocalized(@"Recent") children:@[items]]];
    button.accessibilityLabel = HDLocalized(@"Recent");
    return button;
}

@interface HDFavoritesViewController : UITableViewController
@end

@implementation HDFavoritesViewController {
    NSArray<NSDictionary *> *_favorites;
}

- (instancetype)init
{
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    self.title = HDLocalized(@"Favorites");
    [self reloadFavorites];
}

- (void)reloadFavorites
{
    _favorites = hd_favorites();
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return (NSInteger)_favorites.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    return _favorites.count ? nil : HDLocalized(@"Add a folder from its More menu.");
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    NSDictionary *favorite = _favorites[(NSUInteger)indexPath.row];
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"favorite"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"favorite"];
    UIListContentConfiguration *content = [UIListContentConfiguration subtitleCellConfiguration];
    content.text = favorite[@"title"];
    content.secondaryText = favorite[@"path"];
    content.image = [UIImage systemImageNamed:@"star"];
    cell.contentConfiguration = content;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *favorite = _favorites[(NSUInteger)indexPath.row];
    NSString *path = favorite[@"path"];
    dispatch_async(hd_io(), ^{
        struct stat st;
        BOOL directory = hd_stat(path, &st) && S_ISDIR(st.st_mode);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.navigationController.topViewController != self) return;
            if (!directory) { hd_alert(self, @"Not found", HDVerbatim(path)); return; }
            HDDirViewController *folder = [[HDDirViewController alloc] initWithPath:path title:favorite[@"title"]];
            folder.readOnly = [favorite[@"readOnly"] boolValue];
            [self.navigationController pushViewController:folder animated:YES];
        });
    });
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
{
    NSString *path = _favorites[(NSUInteger)indexPath.row][@"path"];
    UIContextualAction *remove = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
        title:HDLocalized(@"Remove from Favorites") handler:^(UIContextualAction *__unused action, UIView *__unused view, void (^completion)(BOOL)) {
            hd_set_favorite(path, nil, NO, NO);
            completion(YES);
            [self reloadFavorites];
        }];
    remove.backgroundColor = UIColor.systemGrayColor;
    UISwipeActionsConfiguration *config = [UISwipeActionsConfiguration configurationWithActions:@[remove]];
    config.performsFirstActionWithFullSwipe = NO;
    return config;
}

@end

#pragma mark - HD Prism UI

// ---------------------------------------------------------------------------
// HD Prism: the first UIKit layer of the redesign. The data and safety logic
// stays in the existing controllers; these views only present it.
// ---------------------------------------------------------------------------

static NSArray<UIColor *> *HDPrismTone(NSString *tone)
{
    NSArray<UIColor *> *themed = hd_theme_tile_colors(tone ?: @"blue");
    if (themed.count == 2) return themed;
    if ([tone isEqualToString:@"violet"]) return @[[UIColor colorWithRed:0.71 green:0.61 blue:1.00 alpha:1], [UIColor colorWithRed:0.43 green:0.31 blue:0.91 alpha:1]];
    if ([tone isEqualToString:@"mint"])   return @[[UIColor colorWithRed:0.38 green:0.92 blue:0.80 alpha:1], [UIColor colorWithRed:0.04 green:0.67 blue:0.55 alpha:1]];
    if ([tone isEqualToString:@"amber"])  return @[[UIColor colorWithRed:1.00 green:0.84 blue:0.54 alpha:1], [UIColor colorWithRed:0.88 green:0.55 blue:0.09 alpha:1]];
    if ([tone isEqualToString:@"pink"])   return @[[UIColor colorWithRed:1.00 green:0.62 blue:0.80 alpha:1], [UIColor colorWithRed:0.87 green:0.23 blue:0.53 alpha:1]];
    if ([tone isEqualToString:@"sky"])    return @[[UIColor colorWithRed:0.54 green:0.85 blue:1.00 alpha:1], [UIColor colorWithRed:0.17 green:0.58 blue:0.91 alpha:1]];
    if ([tone isEqualToString:@"orange"]) return @[[UIColor colorWithRed:1.00 green:0.73 blue:0.49 alpha:1], [UIColor colorWithRed:0.89 green:0.42 blue:0.12 alpha:1]];
    if ([tone isEqualToString:@"indigo"]) return @[[UIColor colorWithRed:0.55 green:0.55 blue:1.00 alpha:1], [UIColor colorWithRed:0.26 green:0.25 blue:0.79 alpha:1]];
    if ([tone isEqualToString:@"gray"])   return @[[UIColor colorWithRed:0.67 green:0.71 blue:0.80 alpha:1], [UIColor colorWithRed:0.35 green:0.40 blue:0.49 alpha:1]];
    return @[[UIColor colorWithRed:0.50 green:0.65 blue:1.00 alpha:1], [UIColor colorWithRed:0.24 green:0.38 blue:0.90 alpha:1]];
}

@interface HDPrismGlassView : UIView
@property (nonatomic, readonly) UIView *contentView;
- (instancetype)initWithRadius:(CGFloat)radius;
@end

@implementation HDPrismGlassView {
    UIVisualEffectView *_effect;
}

- (void)themeChanged
{
    self.backgroundColor = hd_theme_card() ?: [UIColor colorWithWhite:0.42 alpha:0.055];
}

- (instancetype)initWithRadius:(CGFloat)radius
{
    if ((self = [super initWithFrame:CGRectZero])) {
        self.translatesAutoresizingMaskIntoConstraints = NO;
        self.layer.cornerRadius = radius;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.clipsToBounds = YES;
        self.backgroundColor = hd_theme_card() ?: [UIColor colorWithWhite:0.42 alpha:0.055];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(themeChanged)
                                                   name:HDThemeChangedNotification object:nil];

        _effect = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial]];
        _effect.translatesAutoresizingMaskIntoConstraints = NO;
        _effect.userInteractionEnabled = NO;
        [self addSubview:_effect];
        [NSLayoutConstraint activateConstraints:@[
            [_effect.topAnchor constraintEqualToAnchor:self.topAnchor],
            [_effect.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
            [_effect.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [_effect.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        ]];

        _contentView = [UIView new];
        _contentView.translatesAutoresizingMaskIntoConstraints = NO;
        _contentView.backgroundColor = [UIColor clearColor];
        [self addSubview:_contentView];
        [NSLayoutConstraint activateConstraints:@[
            [_contentView.topAnchor constraintEqualToAnchor:self.topAnchor],
            [_contentView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
            [_contentView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [_contentView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        ]];
        [self updateBorder];
        [self registerForTraitChanges:@[UITraitUserInterfaceStyle.class, UITraitDisplayScale.class]
                           withAction:@selector(updateBorder)];
    }
    return self;
}

- (void)updateBorder
{
    BOOL dark = self.traitCollection.userInterfaceStyle != UIUserInterfaceStyleLight;
    CGFloat scale = self.traitCollection.displayScale;
    if (scale <= 0) scale = 3.0;
    self.layer.borderWidth = 1.0 / scale;
    self.layer.borderColor = [UIColor colorWithWhite:(dark ? 1.0 : 0.0) alpha:(dark ? 0.14 : 0.08)].CGColor;
}

@end

@interface HDPrismIconTile : UIView
- (instancetype)initWithSymbol:(NSString *)symbol tone:(NSString *)tone size:(CGFloat)size;
@end

@implementation HDPrismIconTile {
    CAGradientLayer *_gradient;
    UIImageView *_imageView;
    NSString *_tone;
}

- (void)themeChanged
{
    NSArray<UIColor *> *colors = HDPrismTone(_tone);
    _gradient.colors = @[(id)colors[0].CGColor, (id)colors[1].CGColor];
}

- (instancetype)initWithSymbol:(NSString *)symbol tone:(NSString *)tone size:(CGFloat)size
{
    if ((self = [super initWithFrame:CGRectZero])) {
        self.translatesAutoresizingMaskIntoConstraints = NO;
        self.userInteractionEnabled = NO;
        self.layer.cornerRadius = size * 0.29;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.clipsToBounds = YES;
        _tone = [tone copy];
        _gradient = [CAGradientLayer layer];
        _gradient.startPoint = CGPointMake(0.0, 0.0);
        _gradient.endPoint = CGPointMake(1.0, 1.0);
        [self.layer addSublayer:_gradient];
        [self themeChanged];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(themeChanged)
                                                   name:HDThemeChangedNotification object:nil];

        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:size * 0.44
                                                                                         weight:UIImageSymbolWeightSemibold];
        _imageView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbol withConfiguration:cfg]];
        _imageView.translatesAutoresizingMaskIntoConstraints = NO;
        _imageView.tintColor = UIColor.whiteColor;
        _imageView.contentMode = UIViewContentModeScaleAspectFit;
        [self addSubview:_imageView];
        [NSLayoutConstraint activateConstraints:@[
            [self.widthAnchor constraintEqualToConstant:size],
            [self.heightAnchor constraintEqualToConstant:size],
            [_imageView.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [_imageView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_imageView.widthAnchor constraintEqualToConstant:size * 0.60],
            [_imageView.heightAnchor constraintEqualToConstant:size * 0.60],
        ]];
    }
    return self;
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    _gradient.frame = self.bounds;
}

@end

@interface HDPrismCardView : UIControl
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *metaLabel;
@property (nonatomic, strong) UIButton *moreButton;
- (instancetype)initWithTitle:(NSString *)title
                         meta:(NSString *)meta
                       symbol:(NSString *)symbol
                         tone:(NSString *)tone
                      compact:(BOOL)compact;
@end

@implementation HDPrismCardView {
    HDPrismGlassView *_glass;
    HDPrismIconTile *_icon;
    UIImageView *_chevron;
    CAGradientLayer *_tint;   // Colored Cards: the icon's color, fading across the card
    NSString *_tone;
}

- (void)updateTint
{
    _tint.hidden = !hd_colored_cards();
    if (_tint.hidden) return;
    UIColor *picked = hd_card_color();
    NSArray<UIColor *> *colors = picked ? @[picked, picked] : HDPrismTone(_tone);
    BOOL dark = self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
    _tint.colors = @[(id)[colors[1] colorWithAlphaComponent:dark ? 0.34 : 0.22].CGColor,
                     (id)[colors[0] colorWithAlphaComponent:dark ? 0.12 : 0.08].CGColor,
                     (id)UIColor.clearColor.CGColor];
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _tint.frame = self.bounds;
    [CATransaction commit];
}

- (instancetype)initWithTitle:(NSString *)title
                         meta:(NSString *)meta
                       symbol:(NSString *)symbol
                         tone:(NSString *)tone
                      compact:(BOOL)compact
{
    if ((self = [super initWithFrame:CGRectZero])) {
        self.translatesAutoresizingMaskIntoConstraints = NO;
        self.layer.cornerRadius = compact ? 20 : 24;
        self.layer.cornerCurve = kCACornerCurveContinuous;

        _glass = [[HDPrismGlassView alloc] initWithRadius:compact ? 20 : 24];
        _glass.userInteractionEnabled = NO;
        [self addSubview:_glass];
        [NSLayoutConstraint activateConstraints:@[
            [_glass.topAnchor constraintEqualToAnchor:self.topAnchor],
            [_glass.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
            [_glass.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [_glass.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        ]];
        _tone = [tone copy];
        _tint = [CAGradientLayer layer];
        _tint.startPoint = CGPointMake(0.0, 0.0);
        _tint.endPoint = CGPointMake(1.0, 1.0);
        _tint.locations = @[@0.0, @0.45, @1.0];
        _tint.cornerRadius = compact ? 20 : 24;
        _tint.cornerCurve = kCACornerCurveContinuous;
        [_glass.layer addSublayer:_tint];   // over the blur, under the content
        [self updateTint];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(updateTint)
                                                   name:HDThemeChangedNotification object:nil];
        [self registerForTraitChanges:@[UITraitUserInterfaceStyle.class] withAction:@selector(updateTint)];

        _icon = [[HDPrismIconTile alloc] initWithSymbol:symbol tone:tone size:compact ? 30 : 36];
        [self addSubview:_icon];

        UIFont *titleFont = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleSubheadline]
            scaledFontForFont:[UIFont systemFontOfSize:(compact ? 13.0 : 15.0) weight:UIFontWeightSemibold]];
        UIFont *metaFont = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption1]
            scaledFontForFont:[UIFont systemFontOfSize:(compact ? 9.5 : 10.5) weight:UIFontWeightRegular]];

        _titleLabel = [UILabel new];
        _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _titleLabel.font = titleFont;
        _titleLabel.adjustsFontForContentSizeCategory = YES;
        _titleLabel.textColor = UIColor.labelColor;
        _titleLabel.text = title;
        _titleLabel.numberOfLines = compact ? 2 : 1;
        _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        _titleLabel.adjustsFontSizeToFitWidth = YES;
        _titleLabel.minimumScaleFactor = 0.8;
        _titleLabel.userInteractionEnabled = NO;
        [self addSubview:_titleLabel];

        _metaLabel = [UILabel new];
        _metaLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _metaLabel.font = metaFont;
        _metaLabel.adjustsFontForContentSizeCategory = YES;
        _metaLabel.textColor = UIColor.secondaryLabelColor;
        _metaLabel.text = meta;
        _metaLabel.numberOfLines = 1;
        _metaLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        _metaLabel.userInteractionEnabled = NO;
        [self addSubview:_metaLabel];

        if (!compact) {
            _moreButton = [UIButton buttonWithType:UIButtonTypeSystem];
            _moreButton.translatesAutoresizingMaskIntoConstraints = NO;
            [_moreButton setImage:[UIImage systemImageNamed:@"ellipsis"] forState:UIControlStateNormal];
            _moreButton.tintColor = UIColor.tertiaryLabelColor;
            _moreButton.showsMenuAsPrimaryAction = YES;
            _moreButton.accessibilityLabel = HDLocalizedNullable(@"More");
            [self addSubview:_moreButton];

            _chevron = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right"]];
            _chevron.translatesAutoresizingMaskIntoConstraints = NO;
            _chevron.tintColor = UIColor.quaternaryLabelColor;
            _chevron.image = [_chevron.image imageFlippedForRightToLeftLayoutDirection];
            _chevron.userInteractionEnabled = NO;
            [self addSubview:_chevron];
        }

        CGFloat top = compact ? 10.0 : 13.0;
        CGFloat side = compact ? 11.0 : 13.0;
        [NSLayoutConstraint activateConstraints:@[
            [_icon.topAnchor constraintEqualToAnchor:self.topAnchor constant:top],
            [_icon.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:side],
            [_titleLabel.topAnchor constraintEqualToAnchor:_icon.bottomAnchor constant:(compact ? 8 : 11)],
            [_titleLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:side],
            [_titleLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-side],
            [_metaLabel.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:2],
            [_metaLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:side],
            [_metaLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-side],
            [self.heightAnchor constraintGreaterThanOrEqualToConstant:(compact ? 104 : 140)],
            [self.bottomAnchor constraintGreaterThanOrEqualToAnchor:_metaLabel.bottomAnchor constant:(compact ? 10 : 13)],
        ]];
        if (_moreButton) {
            [NSLayoutConstraint activateConstraints:@[
                [_moreButton.topAnchor constraintEqualToAnchor:self.topAnchor constant:5],
                [_moreButton.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-5],
                [_moreButton.widthAnchor constraintEqualToConstant:30],
                [_moreButton.heightAnchor constraintEqualToConstant:30],
                [_chevron.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-13],
                [_chevron.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-12],
                [_chevron.widthAnchor constraintEqualToConstant:11],
                [_chevron.heightAnchor constraintEqualToConstant:11],
            ]];
        }

        self.isAccessibilityElement = YES;
        self.accessibilityTraits = UIAccessibilityTraitButton;
        self.accessibilityLabel = meta.length ? [NSString stringWithFormat:@"%@, %@", title, meta] : title;
    }
    return self;
}

- (void)setHighlighted:(BOOL)highlighted
{
    [super setHighlighted:highlighted];
    [UIView animateWithDuration:0.16 animations:^{
        self.alpha = highlighted ? 0.82 : 1.0;
        self.transform = highlighted ? CGAffineTransformMakeScale(0.985, 0.985) : CGAffineTransformIdentity;
    }];
}

@end

static NSAttributedString *HDPrismButtonTitle(NSString *title)
{
    return [[NSAttributedString alloc] initWithString:title
        attributes:@{NSFontAttributeName: [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold]}];
}

static UIView *HDPrismSectionHeaderView(NSString *title, NSString *detail)
{
    UILabel *label = [UILabel new];
    label.text = title;
    UIFontDescriptor *heading = [[UIFontDescriptor preferredFontDescriptorWithTextStyle:UIFontTextStyleTitle3]
        fontDescriptorWithSymbolicTraits:UIFontDescriptorTraitBold];
    label.font = [UIFont fontWithDescriptor:heading size:0];
    label.adjustsFontForContentSizeCategory = YES;
    label.textColor = UIColor.labelColor;
    label.numberOfLines = 1;

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[label]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 8;
    if (detail.length) {
        UILabel *right = [UILabel new];
        right.text = detail;
        right.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightRegular];
        right.textColor = UIColor.tertiaryLabelColor;
        right.textAlignment = NSTextAlignmentNatural;
        [row addArrangedSubview:right];
    }
    return row;
}

// Set once the startup check ran (in either design), so switching designs
// doesn't run it again or reopen the last folder.
// Check for Updates, for both start screens: at most every 12 hours, one
// request for the public source.json on GitHub (no data about the device is
// sent). `show` runs on the main thread with a version newer than this one:
// at once for one found earlier, and again when the request finds one.
static void hd_check_for_update(void (^show)(NSString *version))
{
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([defaults boolForKey:kHDUpdateCheckOffPref]) return;
    NSDate *last = [defaults objectForKey:kHDUpdateCheckedPref];
    NSString *known = [defaults stringForKey:@"HDUpdateAvailable"];
    NSString *mine = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"0";
    if (HDVersionIsNewer(known, mine)) show(known);
    if ([last isKindOfClass:NSDate.class] && -last.timeIntervalSinceNow < 12 * 3600) return;
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.timeoutIntervalForRequest = 15;
    config.HTTPCookieStorage = nil;
    NSURL *url = [NSURL URLWithString:@"https://raw.githubusercontent.com/kolbicz/HDFiles/main/source.json"];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config];
    [[session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        if (error || status != 200 || data.length > 1024 * 1024) {
            hd_log(@"update check: failed (%@)", error.localizedDescription ?: [NSString stringWithFormat:@"HTTP %ld", (long)status]);
            return;
        }
        NSString *version = HDUpdateVersionInSource(data);
        if (!version) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [defaults setObject:NSDate.date forKey:kHDUpdateCheckedPref];
            [defaults setObject:version forKey:@"HDUpdateAvailable"];
            BOOL newer = HDVersionIsNewer(version, mine);
            hd_log(@"update check: latest %@, this is %@%@", version, mine, newer ? @" (update available)" : @"");
            if (newer) show(version);
        });
    }] resume];
    [session finishTasksAndInvalidate];   // or the session lives until the app quits
}

// Shared by both start screens (new design in a tab bar, classic without).

// Whether the start screen is in front with nothing over it, so an alert or
// a pushed folder lands where the user is looking.
static BOOL hd_start_screen_can_present(UIViewController *screen)
{
    if (!screen.view.window) return NO;
    if (screen.tabBarController && screen.tabBarController.selectedViewController != screen.navigationController) return NO;
    if (screen.navigationController && screen.navigationController.topViewController != screen) return NO;
    UIViewController *host = screen.tabBarController ?: screen.navigationController ?: screen;
    if (host.presentedViewController) return NO;
    return UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
}

// Each set of warnings once per build, so the same notice doesn't repeat on
// every launch. YES when the notice is shown; `then` runs after its OK.
static BOOL hd_start_screen_show_warnings(UIViewController *screen, NSArray<HDHealthCheck *> *checks, void (^then)(void))
{
    NSMutableArray<NSString *> *lines = [NSMutableArray new];
    for (HDHealthCheck *c in checks)
        if (c.state == HDHealthWarning) [lines addObject:[NSString stringWithFormat:@"%@: %@", c.title, c.detail]];
    NSString *text = [lines componentsJoinedByString:@"\n\n"];
    NSString *key = [NSString stringWithFormat:@"%@|%@", NSBundle.mainBundle.infoDictionary[@"CFBundleVersion"], text];
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([[defaults stringForKey:@"HDHealthWarned"] isEqualToString:key]) return NO;
    [defaults setObject:key forKey:@"HDHealthWarned"];
    UIAlertController *alert = hd_alert_controller(@"Not everything works here", text, UIAlertControllerStyleAlert);
    [alert addAction:hd_alert_action(@"OK", UIAlertActionStyleCancel, ^(UIAlertAction *__unused a) { if (then) then(); })];
    UIViewController *host = screen.tabBarController ?: screen.navigationController ?: screen;
    while (host.presentedViewController) host = host.presentedViewController;
    [host presentViewController:alert animated:YES completion:nil];
    return YES;
}

// Reopens the folder that was in front when HD Files was last used, but only
// while the start screen is still idle (if the user already went somewhere,
// they're not interrupted).
static void hd_start_screen_reopen(UIViewController *screen, NSDictionary *last)
{
    NSString *path = last[@"path"];
    if (![path isKindOfClass:NSString.class]) return;
    __weak UIViewController *weakScreen = screen;
    dispatch_async(hd_io(), ^{
        struct stat st;
        BOOL folder = hd_stat(path, &st) && S_ISDIR(st.st_mode);
        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController *front = weakScreen;
            if (!folder) { hd_log(@"reopen: %@ is gone", path); return; }
            if (!front || !hd_start_screen_can_present(front)) return;
            HDDirViewController *dir = [[HDDirViewController alloc] initWithPath:path
                title:[last[@"title"] isKindOfClass:NSString.class] ? last[@"title"] : path.lastPathComponent];
            dir.readOnly = [last[@"readOnly"] boolValue];
            [front.navigationController pushViewController:dir animated:YES];
        });
    });
}

static BOOL hd_startup_checked;
// The last access check failed. A start screen built later (New Design
// switched) didn't run the check itself and must not show "passed".
static BOOL gHealthFailed;
static void hd_apply_design(void);
static BOOL hd_design_switch_allowed(UIViewController *host, UISwitch *toggle);

@interface HDPrismHomeViewController : UIViewController
@end

@interface HDPrismSettingsViewController : UITableViewController
@end

@interface HDPrismVaultViewController : UITableViewController
@end

@implementation HDPrismHomeViewController {
    NSArray<NSArray<NSString *> *> *_locations;
    UIScrollView *_scroll;
    UIStackView *_contentStack;
    UIStackView *_containersStack;
    UIStackView *_favoritesStack;
    UIStackView *_systemRows;
    UIView *_systemSection;
    UIView *_heroView;
    UIView *_updateBanner;
    UIView *_statusPill;
    UILabel *_statusLabel;
    UILabel *_heroSubtitle;
    UIButton *_quickButton;
    NSString *_appGroupName;
    BOOL _checkingAccess;
    NSArray<HDHealthCheck *> *_pendingHealthFailure;
    BOOL _sawStartup;
    BOOL _healthRetryScheduled;
    NSDictionary *_reopenFolder;
    NSString *_availableVersion;
}

- (instancetype)init
{
    if ((self = [super initWithNibName:nil bundle:nil])) {
        self.title = HDLocalizedNullable(@"HD Files");
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    hd_prism_install_background(self);
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeAlways;
    self.navigationController.navigationBar.prefersLargeTitles = YES;

    UIBarButtonItem *gear = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"gearshape"]
                                                            style:UIBarButtonItemStylePlain
                                                           target:self
                                                           action:@selector(openSettings)];
    gear.accessibilityLabel = HDLocalizedNullable(@"Settings");
    self.navigationItem.rightBarButtonItems = @[gear, hd_recent_bar_button(self)];

    [self buildInterface];
    [self rebuildLocations];
    [self rebuildContainers];
    [self rebuildFavorites];
    [self rebuildSystem];
    [self updateHealthUI];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(recentsChanged)
                                               name:kHDRecentsChanged object:nil];

    __weak typeof(self) weakSelf = self;
    dispatch_async(hd_io(), ^{
        NSString *recovery = hd_recover_interrupted_restore();
        if (recovery) {
            dispatch_async(dispatch_get_main_queue(), ^{
                hd_alert(weakSelf, @"Restore recovery", recovery);
            });
        }
        BOOL engine = hd_engine_available();   // connect off the main thread
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf->_appGroupName = engine ? HDLocalized(@"bookmark service connected") : nil;
            [strongSelf updateHealthUI];
        });
    });
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self rebuildFavorites];
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    [self presentPendingHealthFailure];
    if (hd_startup_checked) {
        if (!_sawStartup) {   // built by a design switch: the banner is per screen
            _sawStartup = YES;
            [self checkForUpdate];
            [self updateHealthUI];
        }
        _reopenFolder = nil;
        [NSUserDefaults.standardUserDefaults removeObjectForKey:kHDLastFolderPref];
        return;
    }
    hd_startup_checked = YES;
    _sawStartup = YES;
    NSDictionary *last = [NSUserDefaults.standardUserDefaults dictionaryForKey:kHDLastFolderPref];
    if (![NSUserDefaults.standardUserDefaults boolForKey:kHDReopenOffPref] && [last[@"path"] isKindOfClass:NSString.class])
        _reopenFolder = last;
    [self checkForUpdate];
    [self runHealthCheck];
}

- (void)buildInterface
{
    _scroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _scroll.translatesAutoresizingMaskIntoConstraints = NO;
    _scroll.alwaysBounceVertical = YES;
    _scroll.showsVerticalScrollIndicator = NO;
    _scroll.contentInset = UIEdgeInsetsMake(0, 0, 104, 0);
    _scroll.verticalScrollIndicatorInsets = UIEdgeInsetsMake(0, 0, 104, 0);
    [self.view addSubview:_scroll];
    [self setContentScrollView:_scroll forEdge:NSDirectionalRectEdgeTop];

    _contentStack = [[UIStackView alloc] initWithFrame:CGRectZero];
    _contentStack.translatesAutoresizingMaskIntoConstraints = NO;
    _contentStack.axis = UILayoutConstraintAxisVertical;
    _contentStack.alignment = UIStackViewAlignmentFill;
    _contentStack.spacing = 14;
    [_scroll addSubview:_contentStack];

    [NSLayoutConstraint activateConstraints:@[
        [_scroll.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_contentStack.topAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.topAnchor constant:10],
        [_contentStack.bottomAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.bottomAnchor constant:-20],
        [_contentStack.leadingAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.leadingAnchor constant:16],
        [_contentStack.trailingAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.trailingAnchor constant:-16],
        [_contentStack.widthAnchor constraintEqualToAnchor:_scroll.frameLayoutGuide.widthAnchor constant:-32],
    ]];

    [self buildHero];
    [_contentStack setCustomSpacing:20 afterView:_heroView];

    UIView *containersHeader = HDPrismSectionHeaderView(HDLocalizedNullable(@"Containers"), nil);
    [_contentStack addArrangedSubview:containersHeader];
    [_contentStack setCustomSpacing:10 afterView:containersHeader];

    _containersStack = [[UIStackView alloc] initWithFrame:CGRectZero];
    _containersStack.axis = UILayoutConstraintAxisVertical;
    _containersStack.spacing = 10;
    [_contentStack addArrangedSubview:_containersStack];

    UIView *toolsHeader = HDPrismSectionHeaderView(HDLocalizedNullable(@"Tools"), nil);
    [_contentStack addArrangedSubview:toolsHeader];
    [_contentStack setCustomSpacing:16 afterView:toolsHeader];
    [_contentStack addArrangedSubview:[self buildToolsRail]];

    UIView *favoritesHeader = HDPrismSectionHeaderView(HDLocalizedNullable(@"Favorites"), nil);
    [_contentStack addArrangedSubview:favoritesHeader];
    [_contentStack setCustomSpacing:16 afterView:favoritesHeader];
    [_contentStack addArrangedSubview:[self buildFavoritesRail]];

    [self buildSystemSection];
    [_contentStack addArrangedSubview:[self buildFooter]];

    _contentStack.spacing = 12;
    [_contentStack setCustomSpacing:22 afterView:[_contentStack.arrangedSubviews lastObject]];
}

- (void)buildHero
{
    HDPrismGlassView *glass = [[HDPrismGlassView alloc] initWithRadius:26];
    _heroView = glass;

    _statusPill = [UIView new];
    _statusPill.translatesAutoresizingMaskIntoConstraints = NO;
    _statusPill.layer.cornerRadius = 9;
    _statusPill.layer.cornerCurve = kCACornerCurveContinuous;

    _statusLabel = [UILabel new];
    _statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _statusLabel.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightSemibold];
    _statusLabel.textColor = UIColor.systemGreenColor;
    _statusLabel.text = HDLocalizedNullable(@"Checking access…");
    [_statusPill addSubview:_statusLabel];
    [NSLayoutConstraint activateConstraints:@[
        [_statusLabel.topAnchor constraintEqualToAnchor:_statusPill.topAnchor constant:4],
        [_statusLabel.bottomAnchor constraintEqualToAnchor:_statusPill.bottomAnchor constant:-4],
        [_statusLabel.leadingAnchor constraintEqualToAnchor:_statusPill.leadingAnchor constant:9],
        [_statusLabel.trailingAnchor constraintEqualToAnchor:_statusPill.trailingAnchor constant:-9],
    ]];

    UILabel *title = [UILabel new];
    title.text = HDLocalizedNullable(@"All your containers, in one place.");
    title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
    title.adjustsFontForContentSizeCategory = YES;
    title.textColor = UIColor.labelColor;
    title.numberOfLines = 0;
    title.maximumContentSizeCategory = UIContentSizeCategoryAccessibilityLarge;

    _heroSubtitle = [UILabel new];
    _heroSubtitle.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    _heroSubtitle.adjustsFontForContentSizeCategory = YES;
    _heroSubtitle.textColor = UIColor.secondaryLabelColor;
    _heroSubtitle.numberOfLines = 2;
    _heroSubtitle.text = hd_device_line();

    UIButtonConfiguration *quickCfg = [UIButtonConfiguration tintedButtonConfiguration];
    quickCfg.attributedTitle = HDPrismButtonTitle(HDLocalizedNullable(@"Quick Check"));
    quickCfg.image = [UIImage systemImageNamed:@"arrow.clockwise"];
    quickCfg.imagePadding = 5;
    quickCfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    quickCfg.buttonSize = UIButtonConfigurationSizeSmall;
    __weak typeof(self) weakSelf = self;
    _quickButton = [UIButton buttonWithConfiguration:quickCfg primaryAction:[UIAction actionWithHandler:^(UIAction *__unused a) {
        [weakSelf runHealthCheck];
    }]];
    _quickButton.tintColor = hd_theme_accent();
    [NSNotificationCenter.defaultCenter addObserverForName:HDThemeChangedNotification object:nil queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *__unused n) {
        typeof(self) me = weakSelf;
        if (me) me->_quickButton.tintColor = hd_theme_accent();
    }];

    UIButtonConfiguration *logCfg = [UIButtonConfiguration plainButtonConfiguration];
    logCfg.attributedTitle = HDPrismButtonTitle(HDLocalizedNullable(@"Log"));
    logCfg.image = [UIImage systemImageNamed:@"doc.plaintext"];
    logCfg.imagePadding = 5;
    logCfg.buttonSize = UIButtonConfigurationSizeSmall;
    logCfg.baseForegroundColor = UIColor.secondaryLabelColor;
    UIButton *logButton = [UIButton buttonWithConfiguration:logCfg primaryAction:[UIAction actionWithHandler:^(UIAction *__unused a) {
        [weakSelf openLog];
    }]];

    UIStackView *buttons = [[UIStackView alloc] initWithArrangedSubviews:@[_quickButton, logButton]];
    buttons.axis = UILayoutConstraintAxisHorizontal;
    buttons.spacing = 8;
    buttons.alignment = UIStackViewAlignmentCenter;

    UIStackView *text = [[UIStackView alloc] initWithArrangedSubviews:@[_statusPill, title, _heroSubtitle, buttons]];
    text.axis = UILayoutConstraintAxisVertical;
    text.alignment = UIStackViewAlignmentLeading;
    text.spacing = 8;

    HDPrismIconTile *shield = [[HDPrismIconTile alloc] initWithSymbol:@"checkmark.shield.fill" tone:@"mint" size:58];
    [shield setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[text, shield]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 12;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [glass.contentView addSubview:row];
    [NSLayoutConstraint activateConstraints:@[
        [row.topAnchor constraintEqualToAnchor:glass.contentView.topAnchor constant:16],
        [row.bottomAnchor constraintEqualToAnchor:glass.contentView.bottomAnchor constant:-16],
        [row.leadingAnchor constraintEqualToAnchor:glass.contentView.leadingAnchor constant:16],
        [row.trailingAnchor constraintEqualToAnchor:glass.contentView.trailingAnchor constant:-16],
    ]];

    [_contentStack addArrangedSubview:glass];
    [self updateHealthUI];
}

- (UIView *)buildToolsRail
{
    UIStackView *grid = [[UIStackView alloc] initWithFrame:CGRectZero];
    grid.axis = UILayoutConstraintAxisVertical;
    grid.spacing = 10;
    UIStackView *row = nil;
    NSArray<NSArray<NSString *> *> *tools = @[
        @[@"Apps", @"square.grid.3x3.fill", @"sky", @"App Data"],
        @[@"Cache Cleaner", @"sparkles", @"mint", @"Library/Caches"],
        @[@"Go to Path…", @"arrow.right.circle.fill", @"violet", @"Path"],
        @[@"Backups", @"clock.arrow.circlepath", @"amber", @"App Backups"],
    ];
    for (NSUInteger i = 0; i < tools.count; i++) {
        NSArray *t = tools[i];
        HDPrismCardView *card = [[HDPrismCardView alloc] initWithTitle:HDLocalizedNullable(t[0])
                                                                  meta:HDLocalizedNullable(t[3])
                                                                symbol:t[1]
                                                                  tone:t[2]
                                                               compact:YES];
        card.tag = (NSInteger)i;
        [card addTarget:self action:@selector(openToolCard:) forControlEvents:UIControlEventTouchUpInside];
        if (i % 2 == 0) {
            row = [[UIStackView alloc] initWithFrame:CGRectZero];
            row.axis = UILayoutConstraintAxisHorizontal;
            row.spacing = 10;
            row.distribution = UIStackViewDistributionFillEqually;
            [grid addArrangedSubview:row];
        }
        [row addArrangedSubview:card];
    }
    return grid;
}

- (UIView *)buildFavoritesRail
{
    UIScrollView *rail = [[UIScrollView alloc] initWithFrame:CGRectZero];
    rail.translatesAutoresizingMaskIntoConstraints = NO;
    rail.showsHorizontalScrollIndicator = NO;
    _favoritesStack = [[UIStackView alloc] initWithFrame:CGRectZero];
    _favoritesStack.translatesAutoresizingMaskIntoConstraints = NO;
    _favoritesStack.axis = UILayoutConstraintAxisHorizontal;
    _favoritesStack.spacing = 7;
    [rail addSubview:_favoritesStack];
    [NSLayoutConstraint activateConstraints:@[
        [rail.heightAnchor constraintEqualToConstant:38],
        [_favoritesStack.topAnchor constraintEqualToAnchor:rail.contentLayoutGuide.topAnchor],
        [_favoritesStack.bottomAnchor constraintEqualToAnchor:rail.contentLayoutGuide.bottomAnchor],
        [_favoritesStack.leadingAnchor constraintEqualToAnchor:rail.contentLayoutGuide.leadingAnchor],
        [_favoritesStack.trailingAnchor constraintEqualToAnchor:rail.contentLayoutGuide.trailingAnchor],
        [_favoritesStack.heightAnchor constraintEqualToAnchor:rail.frameLayoutGuide.heightAnchor],
    ]];
    return rail;
}

- (void)recentsChanged
{
    [self rebuildFavorites];   // "Add to Favorites" from a Recent menu
}

- (void)buildSystemSection
{
    _systemSection = [[UIStackView alloc] initWithFrame:CGRectZero];
    UIStackView *stack = (UIStackView *)_systemSection;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 10;
    [stack addArrangedSubview:HDPrismSectionHeaderView(HDLocalizedNullable(@"System"), nil)];

    HDPrismGlassView *glass = [[HDPrismGlassView alloc] initWithRadius:22];
    UIStackView *rows = [[UIStackView alloc] initWithFrame:CGRectZero];
    rows.translatesAutoresizingMaskIntoConstraints = NO;
    rows.axis = UILayoutConstraintAxisVertical;
    rows.spacing = 0;
    [glass.contentView addSubview:rows];
    [NSLayoutConstraint activateConstraints:@[
        [rows.topAnchor constraintEqualToAnchor:glass.contentView.topAnchor constant:4],
        [rows.bottomAnchor constraintEqualToAnchor:glass.contentView.bottomAnchor constant:-4],
        [rows.leadingAnchor constraintEqualToAnchor:glass.contentView.leadingAnchor constant:10],
        [rows.trailingAnchor constraintEqualToAnchor:glass.contentView.trailingAnchor constant:-10],
    ]];
    _systemRows = rows;
    [stack addArrangedSubview:glass];
    [_contentStack addArrangedSubview:stack];
    [_contentStack setCustomSpacing:16 afterView:stack];
}

- (UIView *)buildFooter
{
    UILabel *version = [UILabel new];
    version.text = hd_app_version_line();
    version.font = [UIFont monospacedSystemFontOfSize:9 weight:UIFontWeightRegular];
    version.textColor = UIColor.tertiaryLabelColor;
    version.textAlignment = NSTextAlignmentCenter;

    UIButtonConfiguration *linkCfg = [UIButtonConfiguration plainButtonConfiguration];
    linkCfg.title = @"GitHub";
    linkCfg.image = [UIImage systemImageNamed:@"chevron.left.forwardslash.chevron.right"];
    linkCfg.imagePadding = 4;
    linkCfg.buttonSize = UIButtonConfigurationSizeSmall;
    linkCfg.baseForegroundColor = UIColor.secondaryLabelColor;
    UIButton *github = [UIButton buttonWithConfiguration:linkCfg primaryAction:[UIAction actionWithHandler:^(UIAction *__unused a) {
        [UIApplication.sharedApplication openURL:[NSURL URLWithString:@"https://github.com/kolbicz"] options:@{} completionHandler:nil];
    }]];

    UIButtonConfiguration *xcfg = [UIButtonConfiguration plainButtonConfiguration];
    xcfg.title = @"@_kolbicz";
    xcfg.image = [UIImage systemImageNamed:@"at"];
    xcfg.imagePadding = 4;
    xcfg.buttonSize = UIButtonConfigurationSizeSmall;
    xcfg.baseForegroundColor = UIColor.secondaryLabelColor;
    UIButton *x = [UIButton buttonWithConfiguration:xcfg primaryAction:[UIAction actionWithHandler:^(UIAction *__unused a) {
        [UIApplication.sharedApplication openURL:[NSURL URLWithString:@"https://x.com/_kolbicz"] options:@{} completionHandler:nil];
    }]];

    UIStackView *links = [[UIStackView alloc] initWithArrangedSubviews:@[github, x]];
    links.axis = UILayoutConstraintAxisHorizontal;
    links.spacing = 12;
    links.alignment = UIStackViewAlignmentCenter;

    UIButtonConfiguration *creditCfg = [UIButtonConfiguration plainButtonConfiguration];
    creditCfg.attributedTitle = [[NSAttributedString alloc] initWithString:HDLocalized(@"Sandbox escape: hotd0g by @lostfnm")
        attributes:@{NSFontAttributeName: [UIFont preferredFontForTextStyle:UIFontTextStyleCaption2]}];
    creditCfg.buttonSize = UIButtonConfigurationSizeSmall;
    creditCfg.baseForegroundColor = UIColor.tertiaryLabelColor;
    UIButton *credit = [UIButton buttonWithConfiguration:creditCfg primaryAction:[UIAction actionWithHandler:^(UIAction *__unused a) {
        [UIApplication.sharedApplication openURL:[NSURL URLWithString:@"https://x.com/forcequitOS"] options:@{} completionHandler:nil];
    }]];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[version, links, credit]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 7;
    return stack;
}

- (void)rebuildLocations
{
    NSMutableArray<NSArray<NSString *> *> *locations = [@[
        @[@"App Data", @"/private/var/mobile/Containers/Data/Application", @"square.grid.2x2"],
        @[@"App Groups", @"/private/var/mobile/Containers/Shared/AppGroup", @"square.stack.3d.up"],
        @[@"Extension Data", @"/private/var/mobile/Containers/Data/PluginKitPlugin", @"puzzlepiece.extension"],
        @[@"Internal Daemons", @"/private/var/mobile/Containers/Data/InternalDaemon", @"gearshape.2"],
        // What hotd0g reaches and worse_query did not: the media tree through
        // PhotosFileProvider's ".." walk, and the user library through
        // LocalStorage's fid= namespace.
        @[@"Media", @"/private/var/mobile/Media", @"photo.on.rectangle"],
        @[@"Photos", @"/private/var/mobile/Media/DCIM", @"camera.fill"],
        @[@"Library", @"/private/var/mobile/Library", @"books.vertical.fill"],
        @[@"Messages", @"/private/var/mobile/Library/SMS", @"message.fill"],
    ] mutableCopy];
    if (hd_app_bundles_reachable())
        [locations addObject:@[@"App Bundles", @"/private/var/containers/Bundle/Application", @"app.badge"]];
    if (hd_system_areas_reachable())
        [locations addObject:@[@"System Data", @"/private/var/containers/Data/System", @"cpu"]];
    _locations = locations;
}

- (NSString *)shortPath:(NSString *)path
{
    NSArray<NSString *> *parts = [path componentsSeparatedByString:@"/"];
    NSMutableArray<NSString *> *tail = [NSMutableArray new];
    for (NSString *part in [parts reverseObjectEnumerator]) {
        if (!part.length) continue;
        [tail insertObject:part atIndex:0];
        if (tail.count == 2) break;
    }
    return [tail componentsJoinedByString:@"/"];
}

- (NSString *)toneForContainer:(NSString *)title
{
    if ([title isEqualToString:@"App Data"]) return @"blue";
    if ([title isEqualToString:@"App Groups"]) return @"violet";
    if ([title isEqualToString:@"Media"]) return @"orange";
    if ([title isEqualToString:@"Photos"]) return @"pink";
    if ([title isEqualToString:@"Library"]) return @"indigo";
    if ([title isEqualToString:@"Messages"]) return @"mint";
    if ([title isEqualToString:@"Extension Data"]) return @"orange";
    if ([title isEqualToString:@"Internal Daemons"]) return @"mint";
    if ([title isEqualToString:@"App Bundles"]) return @"sky";
    if ([title isEqualToString:@"System Data"]) return @"indigo";
    return @"blue";
}

- (UIMenu *)containerMenuForIndex:(NSUInteger)index
{
    NSArray<NSString *> *location = _locations[index];
    NSString *title = HDLocalizedNullable(location[0]);
    NSString *path = location[1];
    NSString *canonical = HDCanonicalVarPath(path);
    BOOL saved = hd_favorite_index(hd_favorites(), canonical) != NSNotFound;
    __weak typeof(self) weakSelf = self;

    UIAction *open = [UIAction actionWithTitle:HDLocalizedNullable(@"Open")
                                        image:[UIImage systemImageNamed:@"folder"]
                                   identifier:nil
                                      handler:^(UIAction *__unused a) {
        [weakSelf openPath:path title:title];
    }];
    UIAction *favorite = [UIAction actionWithTitle:HDLocalizedNullable(saved ? @"Remove from Favorites" : @"Add to Favorites")
                                            image:[UIImage systemImageNamed:saved ? @"star.slash" : @"star"]
                                       identifier:nil
                                          handler:^(UIAction *__unused a) {
        hd_set_favorite(canonical, title, NO, !saved);
        [weakSelf rebuildFavorites];
    }];
    UIAction *copy = [UIAction actionWithTitle:HDLocalizedNullable(@"Copy Path")
                                        image:[UIImage systemImageNamed:@"doc.on.doc"]
                                   identifier:nil
                                      handler:^(UIAction *__unused a) {
        UIPasteboard.generalPasteboard.string = path;
    }];
    UIAction *info = [UIAction actionWithTitle:HDLocalizedNullable(@"Info")
                                        image:[UIImage systemImageNamed:@"info.circle"]
                                   identifier:nil
                                      handler:^(UIAction *__unused a) {
        hd_alert(weakSelf, title, HDVerbatim(path));
    }];
    return [UIMenu menuWithTitle:@"" children:@[open, favorite, copy, info]];
}

- (void)rebuildContainers
{
    for (UIView *view in _containersStack.arrangedSubviews) {
        [_containersStack removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    NSMutableArray<HDPrismCardView *> *cards = [NSMutableArray new];
    for (NSUInteger i = 0; i < _locations.count; i++) {
        NSArray<NSString *> *location = _locations[i];
        if ([location[0] isEqualToString:@"System Data"]) continue;
        NSString *title = HDLocalizedNullable(location[0]);
        HDPrismCardView *card = [[HDPrismCardView alloc] initWithTitle:title
                                                                  meta:[self shortPath:location[1]]
                                                                symbol:location[2]
                                                                  tone:[self toneForContainer:location[0]]
                                                               compact:NO];
        card.tag = (NSInteger)i;
        [card addTarget:self action:@selector(openContainerCard:) forControlEvents:UIControlEventTouchUpInside];
        card.moreButton.menu = [self containerMenuForIndex:i];
        card.metaLabel.semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;
        card.metaLabel.textAlignment = NSTextAlignmentLeft;
        [cards addObject:card];
    }
    for (NSUInteger i = 0; i < cards.count; i += 2) {
        HDPrismCardView *left = cards[i];
        UIView *right = (i + 1 < cards.count) ? cards[i + 1] : [UIView new];
        UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[left, right]];
        row.axis = UILayoutConstraintAxisHorizontal;
        row.spacing = 10;
        row.distribution = UIStackViewDistributionFillEqually;
        [_containersStack addArrangedSubview:row];
    }
    if (!hd_system_areas_reachable()) {
        UILabel *note = [UILabel new];
        note.text = HDLocalized(@"System Data, System Groups and app bundles stay root-owned and out of reach. Internal Daemons need a scan of every file id: the first one can take a while on a well-used device, later ones only check new files.");
        note.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
        note.adjustsFontForContentSizeCategory = YES;
        note.textColor = UIColor.secondaryLabelColor;
        note.numberOfLines = 0;
        [_containersStack addArrangedSubview:note];
    }
}

- (void)rebuildFavorites
{
    for (UIView *view in _favoritesStack.arrangedSubviews) {
        [_favoritesStack removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    NSArray<NSDictionary *> *favorites = hd_favorites();
    if (!favorites.count) {
        UILabel *empty = [UILabel new];
        empty.text = HDLocalizedNullable(@"Add a folder from its More menu.");
        empty.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
        empty.textColor = UIColor.tertiaryLabelColor;
        [_favoritesStack addArrangedSubview:empty];
        return;
    }
    __weak typeof(self) weakSelf = self;
    for (NSDictionary *entry in favorites) {
        NSString *path = entry[@"path"];
        if (![path isKindOfClass:NSString.class]) continue;
        UIButtonConfiguration *cfg = [UIButtonConfiguration tintedButtonConfiguration];
        cfg.title = entry[@"title"] ?: path.lastPathComponent;
        cfg.image = [UIImage systemImageNamed:@"star.fill"];
        cfg.imagePadding = 4;
        cfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
        cfg.buttonSize = UIButtonConfigurationSizeSmall;
        UIButton *button = [UIButton buttonWithConfiguration:cfg primaryAction:[UIAction actionWithHandler:^(UIAction *__unused a) {
            [weakSelf openPath:path title:entry[@"title"] ?: path.lastPathComponent];
        }]];
        button.tintColor = UIColor.systemOrangeColor;
        [_favoritesStack addArrangedSubview:button];
    }
}

- (void)rebuildSystem
{
    for (UIView *view in _systemRows.arrangedSubviews) {
        [_systemRows removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    BOOL hasRows = NO;
    if (hd_system_areas_reachable()) {
        hasRows = YES;
        [_systemRows addArrangedSubview:[self systemRowWithTitle:HDLocalizedNullable(@"System Data")
                                                         subtitle:@"/containers/Data/System"
                                                           symbol:@"cpu"
                                                             tone:@"indigo"
                                                         selector:@selector(openSystemData)]];
        [_systemRows addArrangedSubview:[self systemRowWithTitle:HDLocalizedNullable(@"System Groups")
                                                         subtitle:@"MobileGestalt · Supervision"
                                                           symbol:@"lock.square.stack"
                                                             tone:@"violet"
                                                         selector:@selector(openSystemGroups)]];
    }
    _systemSection.hidden = !hasRows;
}

- (UIControl *)systemRowWithTitle:(NSString *)title
                         subtitle:(NSString *)subtitle
                           symbol:(NSString *)symbol
                             tone:(NSString *)tone
                         selector:(SEL)selector
{
    UIControl *row = [UIControl new];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    HDPrismIconTile *icon = [[HDPrismIconTile alloc] initWithSymbol:symbol tone:tone size:30];
    [row addSubview:icon];

    UILabel *name = [UILabel new];
    name.translatesAutoresizingMaskIntoConstraints = NO;
    name.text = title;
    name.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    name.textColor = UIColor.labelColor;
    name.numberOfLines = 1;
    [row addSubview:name];

    UILabel *sub = [UILabel new];
    sub.translatesAutoresizingMaskIntoConstraints = NO;
    sub.text = subtitle;
    sub.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption2];
    sub.textColor = UIColor.secondaryLabelColor;
    sub.numberOfLines = 1;
    sub.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [row addSubview:sub];

    UIImageView *chevron = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right"]];
    chevron.translatesAutoresizingMaskIntoConstraints = NO;
    chevron.tintColor = UIColor.tertiaryLabelColor;
    chevron.image = [chevron.image imageFlippedForRightToLeftLayoutDirection];
    [row addSubview:chevron];

    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:54],
        [icon.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [icon.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [name.topAnchor constraintEqualToAnchor:row.topAnchor constant:7],
        [name.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:9],
        [name.trailingAnchor constraintEqualToAnchor:chevron.leadingAnchor constant:-8],
        [sub.topAnchor constraintEqualToAnchor:name.bottomAnchor constant:1],
        [sub.leadingAnchor constraintEqualToAnchor:name.leadingAnchor],
        [sub.trailingAnchor constraintEqualToAnchor:name.trailingAnchor],
        [chevron.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-6],
        [chevron.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [chevron.widthAnchor constraintEqualToConstant:11],
        [chevron.heightAnchor constraintEqualToConstant:11],
    ]];
    [row addTarget:self action:selector forControlEvents:UIControlEventTouchUpInside];
    return row;
}

- (void)openContainerCard:(HDPrismCardView *)sender
{
    if (sender.tag < 0 || (NSUInteger)sender.tag >= _locations.count) return;
    NSArray<NSString *> *location = _locations[(NSUInteger)sender.tag];
    if ([location[0] isEqualToString:@"System Data"]) {
        [self openSystemData];
        return;
    }
    [self openPath:location[1] title:HDLocalizedNullable(location[0])];
}

- (void)openToolCard:(HDPrismCardView *)sender
{
    switch (sender.tag) {
        case 0: [self openTab:1]; break;
        case 1: [self openTab:2]; break;
        case 2: [self goToPath]; break;
        case 3: [self openTab:3]; break;
        default: break;
    }
}

- (void)openTab:(NSInteger)index
{
    if (self.tabBarController) {
        self.tabBarController.selectedIndex = index;
        return;
    }
    if (index == 1) [self.navigationController pushViewController:[HDAppsViewController new] animated:YES];
    else if (index == 2) [self.navigationController pushViewController:[HDCacheCleanerViewController new] animated:YES];
    else if (index == 3) [self.navigationController pushViewController:[HDPrismVaultViewController new] animated:YES];
}

- (void)openPath:(NSString *)path title:(NSString *)title
{
    HDDirViewController *dir = [[HDDirViewController alloc] initWithPath:path title:title];
    [self.navigationController pushViewController:dir animated:YES];
}

- (void)openSystemData
{
    [self openPath:@"/private/var/containers/Data/System" title:HDLocalizedNullable(@"System Data")];
}

- (void)openSystemGroups
{
    [self.navigationController pushViewController:[HDSystemGroupsViewController new] animated:YES];
}

- (void)openLog
{
    [self.navigationController pushViewController:[HDLogViewController new] animated:YES];
}

- (void)openSettings
{
    HDPrismSettingsViewController *settings = [HDPrismSettingsViewController new];
    HDNavigationController *nav = [[HDNavigationController alloc] initWithRootViewController:settings];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    UISheetPresentationController *sheet = nav.sheetPresentationController;
    if (sheet) {
        sheet.detents = @[UISheetPresentationControllerDetent.largeDetent];
        sheet.prefersGrabberVisible = YES;
        sheet.preferredCornerRadius = 32;
    }
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)goToPath
{
    UIAlertController *alert = hd_alert_controller(@"Go to Path", @"A folder or file path", UIAlertControllerStyleAlert);
    [alert addTextFieldWithConfigurationHandler:^(UITextField *f) {
        hd_go_to_path_prefill(f);
        f.autocapitalizationType = UITextAutocapitalizationTypeNone;
        f.autocorrectionType = UITextAutocorrectionTypeNo;
        f.clearButtonMode = UITextFieldViewModeAlways;
    }];
    [alert addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    __weak typeof(self) weakSelf = self;
    [alert addAction:hd_alert_action(@"Open", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        NSString *path = alert.textFields.firstObject.text.stringByStandardizingPath;
        if (![path hasPrefix:@"/"]) return;
        [NSUserDefaults.standardUserDefaults setObject:path forKey:kHDLastGoToPathPref];
        dispatch_async(hd_io(), ^{
            struct stat st;
            BOOL exists = hd_stat(path, &st);
            BOOL isDir = exists && S_ISDIR(st.st_mode);
            if (exists && S_ISLNK(st.st_mode)) {
                struct stat target;
                isDir = stat(path.fileSystemRepresentation, &target) == 0 && S_ISDIR(target.st_mode);
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!exists) { hd_alert(weakSelf, @"Not found", path); return; }
                if (!isDir) { hd_open_file(weakSelf.navigationController, path, NO, HDOpenAuto); return; }
                [weakSelf openPath:path title:nil];
            });
        });
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

// MARK: Access check

- (void)runHealthCheck
{
    if (_checkingAccess) return;
    _checkingAccess = YES;
    [self updateHealthUI];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<HDHealthCheck *> *checks = hd_health_run(nil);
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf healthCheckFinished:checks];
        });
    });
}

- (void)healthCheckFinished:(NSArray<HDHealthCheck *> *)checks
{
    _checkingAccess = NO;
    _pendingHealthFailure = nil;
    [self rebuildLocations];
    [self rebuildContainers];
    [self rebuildSystem];
    HDHealthState worst = hd_health_worst(checks);
    if (worst >= HDHealthFailed) _pendingHealthFailure = checks;
    gHealthFailed = worst >= HDHealthFailed;
    [self updateHealthUI];
    if (worst >= HDHealthFailed) _reopenFolder = nil;
    if (worst == HDHealthWarning) {
        // Reopen Last Folder waits for the notice: pushed under an alert it
        // was dropped (and already forgotten).
        __weak typeof(self) weakReopen = self;
        if (![self showHealthWarnings:checks then:^{ [weakReopen reopenLastFolder]; }]) [self reopenLastFolder];
        return;
    }
    if (worst < HDHealthFailed) { [self reopenLastFolder]; return; }
    [self presentPendingHealthFailure];
}

- (void)updateHealthUI
{
    UIColor *tint;
    if (_checkingAccess) {
        tint = UIColor.systemOrangeColor;
        _statusLabel.text = HDLocalizedNullable(@"Checking access…");
    } else if (!hd_engine_connected()) {
        tint = UIColor.systemOrangeColor;
        _statusLabel.text = HDLocalizedNullable(@"No Engine");
    } else if (_pendingHealthFailure.count || gHealthFailed) {
        tint = UIColor.systemRedColor;
        _statusLabel.text = HDLocalizedNullable(@"Access check failed.");
    } else {
        tint = UIColor.systemGreenColor;
        _statusLabel.text = HDLocalizedNullable(@"Access check passed.");
    }
    _statusLabel.textColor = tint;
    _statusPill.backgroundColor = [tint colorWithAlphaComponent:0.13];
    _heroSubtitle.text = _appGroupName.length
        ? [NSString stringWithFormat:@"%@\n%@", hd_device_line(), _appGroupName]
        : [NSString stringWithFormat:@"%@\n%@", hd_device_line(), HDLocalizedNullable(@"No Engine")];
    _quickButton.enabled = !_checkingAccess;
    UIButtonConfiguration *cfg = _quickButton.configuration;
    cfg.attributedTitle = HDPrismButtonTitle(_checkingAccess ? HDLocalizedNullable(@"Checking access…") : HDLocalizedNullable(@"Quick Check"));
    _quickButton.configuration = cfg;
}

- (BOOL)healthFailureCanPresent
{
    return hd_start_screen_can_present(self);
}

- (void)presentPendingHealthFailure
{
    NSArray<HDHealthCheck *> *checks = _pendingHealthFailure;
    if (!checks) return;
    if (![self healthFailureCanPresent]) {
        if (_healthRetryScheduled) return;
        _healthRetryScheduled = YES;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf->_healthRetryScheduled = NO;
            [strongSelf presentPendingHealthFailure];
        });
        return;
    }
    _pendingHealthFailure = nil;
    HDHealthViewController *health = [[HDHealthViewController alloc] initWithChecks:checks];
    __weak typeof(self) weakSelf = self;
    health.onPassed = ^(NSArray<HDHealthCheck *> *passed) {
        gHealthFailed = NO;
        [weakSelf rebuildLocations];
        [weakSelf rebuildContainers];
        [weakSelf rebuildSystem];
        [weakSelf updateHealthUI];
        if (hd_health_worst(passed) == HDHealthWarning) [weakSelf showHealthWarnings:passed then:nil];
    };
    HDNavigationController *nav = [[HDNavigationController alloc] initWithRootViewController:health];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    nav.modalInPresentation = YES;
    [(self.tabBarController ?: self.navigationController ?: self) presentViewController:nav animated:YES completion:nil];
}

// Each set of warnings once per build, so the same notice doesn't repeat on
// every launch.
// YES when the notice is shown; `then` runs after its OK.
- (BOOL)showHealthWarnings:(NSArray<HDHealthCheck *> *)checks then:(void (^)(void))then
{
    return hd_start_screen_show_warnings(self, checks, then);
}

- (void)reopenLastFolder
{
    NSDictionary *last = _reopenFolder;
    _reopenFolder = nil;
    hd_start_screen_reopen(self, last);
}

// MARK: Update check

- (void)checkForUpdate
{
    __weak typeof(self) weakSelf = self;
    hd_check_for_update(^(NSString *version) { [weakSelf showUpdateBanner:version]; });
}

- (void)showUpdateBanner:(NSString *)version
{
    if ([_availableVersion isEqualToString:version] && _updateBanner) return;
    _availableVersion = version;
    if (_updateBanner) {
        [_contentStack removeArrangedSubview:_updateBanner];
        [_updateBanner removeFromSuperview];
        _updateBanner = nil;
    }
    UIButtonConfiguration *cfg = [UIButtonConfiguration tintedButtonConfiguration];
    cfg.title = HDLocalizedFormat(@"HD Files %@ is available", version);
    cfg.image = [UIImage systemImageNamed:@"arrow.down.circle"];
    cfg.imagePadding = 8;
    cfg.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    UIButton *button = [UIButton buttonWithConfiguration:cfg primaryAction:[UIAction actionWithHandler:^(UIAction *__unused a) {
        [UIApplication.sharedApplication openURL:[NSURL URLWithString:@"https://github.com/kolbicz/HDFiles/releases/latest"] options:@{} completionHandler:nil];
    }]];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button.heightAnchor constraintEqualToConstant:46].active = YES;
    _updateBanner = button;
    NSUInteger index = [_contentStack.arrangedSubviews indexOfObject:_heroView];
    if (index == NSNotFound) index = 0;
    [_contentStack insertArrangedSubview:button atIndex:index + 1];
}

@end

#pragma mark - Reconnect Engine

// Shared by Settings (both designs) and the startup check screen. `done` runs
// after a successful reset (the startup check retries; Settings tells the user).
static void hd_confirm_reset_access_cache(UIViewController *host, void (^done)(void))
{
    UIAlertController *alert = hd_alert_controller(@"Reconnect the engine?",
        @"Drops the connection to the bookmark service and connects again. Grant tokens already held stay valid; nothing on disk is touched.",
        UIAlertControllerStyleAlert);
    [alert addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    __weak UIViewController *weakHost = host;
    [alert addAction:hd_alert_action(@"Reset", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        NSString *error = nil;
        UIViewController *h = weakHost;
        if (hd_reset_access_cache(&error)) {
            if (done) done();
            else if (h) hd_alert(h, @"Engine reconnected", @"The bookmark service is connected again. If folders still stay empty, send the Log.");
            return;
        }
        if (h) hd_alert(h, @"Reset failed", error ?: @"see Log");
    })];
    [host presentViewController:alert animated:YES completion:nil];
}

static NSString *const kHDTroubleshootingFooter =
    @"Reconnect the engine: use it when folders stay empty or the startup check says sandbox access failed. It drops the connection to the bookmark service and connects again; nothing on disk is touched.";

#pragma mark - HD Prism settings

@implementation HDPrismSettingsViewController {
    // Read off the main thread when the screen appears (keychain, a scan of
    // the inspectors folder), not while a cell is configured.
    NSString *_passwordSummary, *_inspectorsSummary;
}

- (instancetype)init
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) self.title = HDLocalizedNullable(@"Settings");
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:HDLocalizedNullable(@"Done")
                                                                               style:UIBarButtonItemStylePlain
                                                                              target:self
                                                                              action:@selector(done)];
}

- (void)done
{
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self.tableView reloadData];
    [self refreshSummaries];
}

// The Sharing Password and Inspectors rows show a state that is read off the
// main thread: at every appearance, and after the password was edited.
- (void)refreshSummaries
{
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *password = HDLocalized(hd_sharing_password() ? @"Fixed" : @"Random each time");
        NSString *inspectors = hd_inspectors_summary();
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) me = weakSelf;
            if (!me) return;
            me->_passwordSummary = password;
            me->_inspectorsSummary = inspectors;
            [me.tableView reloadData];
        });
    });
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 3; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return section == 0 ? 11 : section == 1 ? 6 : 1;   // row 6: Show Folder Sizes, row 7: Theme, row 8: App Store Icons, rows 9 and 10: Shortcuts read and change; section 1 row 2: Inspectors, row 4: Release Notes
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    return section == 2 ? HDLocalized(@"Troubleshooting") : nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    if (section == 2) return HDLocalized(kHDTroubleshootingFooter);
    if (section == 1) return HDLocalized(@"Sharing Password: a fixed password for Wi-Fi Sharing instead of a new random one each time. It is kept in the keychain.");
    if (section != 0) return nil;
    return [NSString stringWithFormat:@"%@\n\n%@\n\n%@\n\n%@\n\n%@\n\n%@\n\n%@",
            HDLocalized(@"Allow Deleting: when off, nothing can be deleted: no Delete or swipe to delete in folders and backups, no Clear Data in Apps and no cleaning in the Cache Cleaner. Saving, moving and restoring still work.\n\nShow Item Counts: shows how many items each folder holds. Every subfolder has to be listed for this, which slows down folders with many subfolders, especially in other apps' data."),
            HDLocalized(@"Keep Data Before Restore: restoring an app or file backup first backs up what's there now, so a failed restore can be undone. When off, that backup is deleted once the restore succeeded."),
            HDLocalized(@"Reopen Last Folder: HD Files starts in the folder you were in. Check for Updates: twice a day HD Files reads the public release list on GitHub and shows a note when a new version is out; nothing about your device is sent."),
            HDLocalized(@"Theme: the colors of the new design: the built-in ones, a color you pick, or themes you import."),
            HDLocalized(kHDFolderSizesFooter),
            HDLocalized(kHDStoreIconsFooter),
            HDLocalized(kHDShortcutsFooter)];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"prism-settings"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"prism-settings"];
    cell.accessoryView = nil;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    UIListContentConfiguration *c = [UIListContentConfiguration subtitleCellConfiguration];
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (indexPath.section == 0 && indexPath.row == 7) {
        UIListContentConfiguration *v = [UIListContentConfiguration valueCellConfiguration];
        v.text = HDLocalizedNullable(@"Theme");
        v.image = [UIImage systemImageNamed:@"paintpalette"];
        HDTheme *theme = hd_active_theme();
        NSString *active = hd_active_theme_id();
        v.secondaryText = theme ? HDVerbatim(theme.name)
            : HDLocalized([active isEqualToString:HDThemeCustomColor] ? @"Custom Color" : @"Default");
        cell.contentConfiguration = v;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    if (indexPath.section == 0 && (indexPath.row == 9 || indexPath.row == 10)) {
        hd_configure_shortcuts_row(cell, c, indexPath.row == 9);
        return cell;
    }
    if (indexPath.section == 0 && indexPath.row == 8) {
        c.text = HDLocalizedNullable(@"App Store Icons");
        c.image = [UIImage systemImageNamed:@"app.badge"];
        UISwitch *toggle = [UISwitch new];
        toggle.on = hd_store_icons_enabled();
        [toggle addAction:[UIAction actionWithHandler:^(UIAction *action) {
            hd_set_store_icons_enabled(((UISwitch *)action.sender).isOn);
        }] forControlEvents:UIControlEventValueChanged];
        cell.contentConfiguration = c;
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    if (indexPath.section == 0) {
        NSArray<NSString *> *titles = @[@"Allow Deleting", @"Show Item Counts", @"Keep Data Before Restore", @"Reopen Last Folder", @"Check for Updates", @"New Design", @"Show Folder Sizes"];
        NSArray<NSString *> *symbols = @[@"trash.slash", @"number", @"clock.arrow.circlepath", @"arrow.uturn.forward", @"arrow.down.circle", @"paintbrush", @"externaldrive"];
        c.text = HDLocalizedNullable(titles[(NSUInteger)indexPath.row]);
        c.image = [UIImage systemImageNamed:symbols[(NSUInteger)indexPath.row]];
        UISwitch *toggle = [UISwitch new];
        toggle.on = indexPath.row == 1 ? hd_show_item_counts()
                   : indexPath.row == 2 ? hd_keep_before_restore()
                   : indexPath.row == 3 ? ![defaults boolForKey:kHDReopenOffPref]
                   : indexPath.row == 4 ? ![defaults boolForKey:kHDUpdateCheckOffPref]
                   : indexPath.row == 5 ? hd_prism_enabled()
                   : indexPath.row == 6 ? hd_show_folder_sizes()
                   : hd_deleting_allowed();
        // The switch lives in a cell this controller owns: no strong self.
        __weak typeof(self) weakSelf = self;
        [toggle addAction:[UIAction actionWithHandler:^(UIAction *action) {
            BOOL on = ((UISwitch *)action.sender).isOn;
            if (indexPath.row == 1) [defaults setBool:on forKey:kHDShowItemCountsPref];
            else if (indexPath.row == 6) [defaults setBool:on forKey:kHDShowFolderSizesPref];
            else if (indexPath.row == 2) hd_set_keep_before_restore(on);
            else if (indexPath.row == 3) {
                [defaults setBool:!on forKey:kHDReopenOffPref];
                if (!on) [defaults removeObjectForKey:kHDLastFolderPref];
            } else if (indexPath.row == 4) [defaults setBool:!on forKey:kHDUpdateCheckOffPref];
            else if (indexPath.row == 5) {
                if (!hd_design_switch_allowed(weakSelf, (UISwitch *)action.sender)) return;
                // Settings is a sheet over the tabs: close it, then swap the screens.
                hd_set_prism_enabled(on);
                [weakSelf dismissViewControllerAnimated:YES completion:^{ hd_apply_design(); }];
            }
            else hd_set_deleting_allowed(on);
        }] forControlEvents:UIControlEventValueChanged];
        cell.contentConfiguration = c;
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    if (indexPath.section == 2) {
        c.text = HDLocalizedNullable(@"Reconnect Engine");
        c.image = [UIImage systemImageNamed:@"arrow.counterclockwise.circle"];
        cell.contentConfiguration = c;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }
    NSArray<NSString *> *titles = @[@"Language", @"Sharing Password", @"Inspectors", @"Log", @"Release Notes", @"About"];
    NSArray<NSString *> *symbols = @[@"globe", @"key", @"curlybraces", @"doc.plaintext", @"list.bullet.rectangle", @"info.circle"];
    c.text = HDLocalizedNullable(titles[(NSUInteger)indexPath.row]);
    c.image = [UIImage systemImageNamed:symbols[(NSUInteger)indexPath.row]];
    if (indexPath.row == 0) c.secondaryText = hd_language_name(hd_chosen_language());
    if (indexPath.row == 1) c.secondaryText = _passwordSummary;
    if (indexPath.row == 2) c.secondaryText = _inspectorsSummary;
    if (indexPath.row == 5) c.secondaryText = hd_app_version_line();
    cell.contentConfiguration = c;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0 && indexPath.row == 7) {
        [self.navigationController pushViewController:hd_theme_settings_controller() animated:YES];
        return;
    }
    if (indexPath.section == 0) return;
    if (indexPath.section == 2) { hd_confirm_reset_access_cache(self, nil); return; }
    if (indexPath.row == 0) {
        [self.navigationController pushViewController:[HDLanguageViewController new] animated:YES];
    } else if (indexPath.row == 1) {
        __weak typeof(self) weakSelf = self;
        hd_edit_sharing_password(self, ^{ [weakSelf refreshSummaries]; });
    } else if (indexPath.row == 2) {
        hd_open_inspectors_folder(self.navigationController);
    } else if (indexPath.row == 3) {
        [self.navigationController pushViewController:[HDLogViewController new] animated:YES];
    } else if (indexPath.row == 4) {
        hd_open_release_notes(self.navigationController);
    } else {
        NSString *version = [NSString stringWithFormat:@"%@\n\n%@", hd_app_version_line(), HDLocalizedNullable(@"Sandbox escape: hotd0g by @lostfnm")];
        UIAlertController *alert = hd_alert_controller(@"HD Files", version, UIAlertControllerStyleAlert);
        [alert addAction:hd_alert_action(@"GitHub", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
            [UIApplication.sharedApplication openURL:[NSURL URLWithString:@"https://github.com/kolbicz/HDFiles"] options:@{} completionHandler:nil];
        })];
        [alert addAction:hd_alert_action(@"OK", UIAlertActionStyleCancel, nil)];
        [self presentViewController:alert animated:YES completion:nil];
    }
}

@end

#pragma mark - HD Prism vault

@implementation HDPrismVaultViewController

- (instancetype)init
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) self.title = HDLocalizedNullable(@"Backups");
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    hd_prism_install_background(self);
    self.tableView.backgroundColor = [UIColor clearColor];
    self.tableView.contentInset = UIEdgeInsetsMake(0, 0, 90, 0);
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 1; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return 3;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    return section == 0 ? HDLocalized(@"Overwritten and deleted files are copied to Backups first (also visible in the Files app). Long-press a backup to restore it.") : nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"prism-vault"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"prism-vault"];
    UIListContentConfiguration *c = [UIListContentConfiguration subtitleCellConfiguration];
    NSArray<NSString *> *titles = @[@"App Backups", @"File Backups", @"Recently Deleted"];
    NSArray<NSString *> *symbols = @[@"clock.arrow.circlepath", @"archivebox", @"trash.circle"];
    c.text = HDLocalizedNullable(titles[(NSUInteger)indexPath.row]);
    c.image = [UIImage systemImageNamed:symbols[(NSUInteger)indexPath.row]];
    cell.contentConfiguration = c;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.backgroundColor = [UIColor clearColor];
    return cell;
}

#if HD_TOUCH_TRACE
- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    // One turn later: after the navigation controller's didShow (edge effects).
    dispatch_async(dispatch_get_main_queue(), ^{ [self traceRows]; });
}

- (void)traceRows
{
    UITableView *t = self.tableView;
    for (NSInteger row = 0; row < 3; row++) {
        CGRect r = [t convertRect:[t rectForRowAtIndexPath:[NSIndexPath indexPathForRow:row inSection:0]] toView:nil];
        UIView *hit = [self.view.window hitTest:CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r)) withEvent:nil];
        hd_trace(@"backups appeared: row %ld at %@ is hit by %@", (long)row, hd_trace_rect(r), hd_trace_view(hit));
    }
    UIEdgeInsets i = t.adjustedContentInset;
    hd_trace(@"backups appeared: table %@ offset %.0f inset top %.0f", hd_trace_rect([t convertRect:t.bounds toView:nil]),
             t.contentOffset.y, i.top);
    if (self.navigationController) hd_trace_navigation_bar(self.navigationController, @"backups appeared");
}

- (void)tableView:(UITableView *)tableView didHighlightRowAtIndexPath:(NSIndexPath *)indexPath
{
    (void)tableView;
    hd_trace(@"backups: row %ld highlighted", (long)indexPath.row);
}
#endif

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
#if HD_TOUCH_TRACE
    hd_trace(@"backups: row %ld selected; pushing (nav %@, top %@, transitioning %d)", (long)indexPath.row,
             self.navigationController ? @"yes" : @"NO", NSStringFromClass(self.navigationController.topViewController.class),
             self.navigationController.transitionCoordinator != nil);
#endif
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.row == 0) {
        [NSFileManager.defaultManager createDirectoryAtPath:hd_app_backup_root() withIntermediateDirectories:YES attributes:nil error:nil];
        UIViewController *next = [[HDDirViewController alloc] initWithPath:hd_app_backup_root() title:HDLocalizedNullable(@"App Backups")];
        [self.navigationController pushViewController:next animated:YES];
    } else if (indexPath.row == 1) {
        [NSFileManager.defaultManager createDirectoryAtPath:hd_backup_root() withIntermediateDirectories:YES attributes:nil error:nil];
        UIViewController *next = [[HDDirViewController alloc] initWithPath:hd_backup_root() title:HDLocalizedNullable(@"File Backups")];
        [self.navigationController pushViewController:next animated:YES];
    } else {
        [self.navigationController pushViewController:[HDRecentlyDeletedViewController new] animated:YES];
    }
}

@end

#pragma mark - HD Prism tabs

@interface HDPrismTabController : UITabBarController <UITabBarControllerDelegate>
@end

@implementation HDPrismTabController

- (void)viewDidLoad
{
    [super viewDidLoad];
    HDPrismHomeViewController *home = [HDPrismHomeViewController new];
    HDAppsViewController *apps = [HDAppsViewController new];
    HDCacheCleanerViewController *clean = [HDCacheCleanerViewController new];
    HDPrismVaultViewController *vault = [HDPrismVaultViewController new];

    HDNavigationController *homeNav = [[HDNavigationController alloc] initWithRootViewController:home];
    HDNavigationController *appsNav = [[HDNavigationController alloc] initWithRootViewController:apps];
    HDNavigationController *cleanNav = [[HDNavigationController alloc] initWithRootViewController:clean];
    HDNavigationController *vaultNav = [[HDNavigationController alloc] initWithRootViewController:vault];

    homeNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:HDLocalizedNullable(@"Home")
        image:[UIImage systemImageNamed:@"house.fill"] tag:0];
    appsNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:HDLocalizedNullable(@"Apps")
        image:[UIImage systemImageNamed:@"square.grid.3x3.fill"] tag:1];
    cleanNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:HDLocalizedNullable(@"Clean")
        image:[UIImage systemImageNamed:@"sparkles"] tag:2];
    vaultNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:HDLocalizedNullable(@"Backups")
        image:[UIImage systemImageNamed:@"clock.arrow.circlepath"] tag:3];

    self.viewControllers = @[homeNav, appsNav, cleanNav, vaultNav];
    self.selectedIndex = 0;
    self.delegate = self;
    self.tabBar.tintColor = hd_theme_accent();
    __weak typeof(self) weakSelf = self;
    [NSNotificationCenter.defaultCenter addObserverForName:HDThemeChangedNotification object:nil queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *__unused n) { weakSelf.tabBar.tintColor = hd_theme_accent(); }];
}

- (BOOL)tabBarController:(UITabBarController *)tabBarController shouldSelectViewController:(UIViewController *)viewController
{
    if (viewController != tabBarController.selectedViewController) return YES;
    if (![viewController isKindOfClass:HDNavigationController.class]) return YES;
    // It asked: the pop waits for the answer.
    return ![(HDNavigationController *)viewController hd_confirmLeavingEditorForHome];
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    if (self.viewControllers.count > 2) {
        HDNavigationController *cleanNav = self.viewControllers[2];
        cleanNav.tabBarItem.title = HDLocalizedNullable(@"Clean");
    }
}

@end

#pragma mark - Classic start screen

// The design from before HD Prism, kept as a choice in Settings (New Design off).
@interface HDRootViewController : UITableViewController
@end

@implementation HDRootViewController {
    NSArray<NSArray<NSString *> *> *_locations;  // title, path, symbol
    // Kept between visits so Apps and the Cache Cleaner show their last list
    // right away instead of scanning every container again.
    HDAppsViewController *_apps;
    HDCacheCleanerViewController *_cacheCleaner;
    BOOL _checkingAccess;
    // A failed startup check waits here until the start screen is in front
    // with nothing presented over it.
    NSArray<HDHealthCheck *> *_pendingHealthFailure;
    BOOL _sawStartup;
    BOOL _healthRetryScheduled;
    NSDictionary *_reopenFolder;   // the last folder, opened once the startup check passed
    NSString *_availableVersion;   // a newer release on GitHub
}

- (void)didReceiveMemoryWarning
{
    [super didReceiveMemoryWarning];
    if (!_apps.parentViewController) _apps = nil;
    if (!_cacheCleaner.parentViewController) _cacheCleaner = nil;
}

- (instancetype)init
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        self.title = HDLocalizedNullable(@"HD Files");
        [self rebuildLocations];
    }
    return self;
}

- (void)rebuildLocations
{
    {
        _locations = @[
            @[@"App Data", @"/private/var/mobile/Containers/Data/Application", @"square.grid.2x2"],
            @[@"App Groups", @"/private/var/mobile/Containers/Shared/AppGroup", @"square.stack.3d.up"],
            @[@"Extension Data", @"/private/var/mobile/Containers/Data/PluginKitPlugin", @"puzzlepiece.extension"],
            @[@"Internal Daemons", @"/private/var/mobile/Containers/Data/InternalDaemon", @"gearshape.2"],
            @[@"Media", @"/private/var/mobile/Media", @"photo.on.rectangle"],
            @[@"Photos", @"/private/var/mobile/Media/DCIM", @"camera.fill"],
            @[@"Library", @"/private/var/mobile/Library", @"books.vertical.fill"],
            @[@"Messages", @"/private/var/mobile/Library/SMS", @"message.fill"],
        ];
        // Bundle containers open on some iOS versions only (found by the
        // startup check); System Data on iOS 27.
        if (hd_app_bundles_reachable())
            _locations = [_locations arrayByAddingObject:@[@"App Bundles", @"/private/var/containers/Bundle/Application", @"app.badge"]];
        if (hd_system_areas_reachable())
            _locations = [_locations arrayByAddingObject:@[@"System Data", @"/private/var/containers/Data/System", @"cpu"]];
    }
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.navigationController.navigationBar.prefersLargeTitles = YES;
    self.navigationItem.leftBarButtonItem = hd_recent_bar_button(self);
    self.tableView.tableFooterView = [self authorFooter];
    dispatch_async(hd_io(), ^{
        NSString *recovery = hd_recover_interrupted_restore();
        if (recovery) {
            dispatch_async(dispatch_get_main_queue(), ^{
                hd_alert(self, @"Restore recovery", recovery);
            });
        }
        (void)hd_engine_available();   // connects and logs off the main thread
    });
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    // The Language row shows the choice made in the language list.
    if (self.isViewLoaded && self.tableView.numberOfSections > 2)
        [self.tableView reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:3 inSection:2]] withRowAnimation:UITableViewRowAnimationNone];
}

// The startup check (HDHealth), once the start screen is on screen: it runs
// in the background so nothing waits for it, and browsing stays possible. A
// failure covers the app with HDHealthViewController once the user is back
// on the start screen with nothing open over it (never over an action, a
// confirmation or a progress sheet); warnings are shown once per build.
- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    [self presentPendingHealthFailure];
    if (hd_startup_checked) {
        if (!_sawStartup) {   // built by a design switch: the banner is per screen
            _sawStartup = YES;
            [self checkForUpdate];
        }
        // Back on the start screen: nothing to reopen next time.
        _reopenFolder = nil;
        [NSUserDefaults.standardUserDefaults removeObjectForKey:kHDLastFolderPref];
        return;
    }
    hd_startup_checked = YES;
    _sawStartup = YES;
    NSDictionary *last = [NSUserDefaults.standardUserDefaults dictionaryForKey:kHDLastFolderPref];
    if (![NSUserDefaults.standardUserDefaults boolForKey:kHDReopenOffPref] && [last[@"path"] isKindOfClass:NSString.class])
        _reopenFolder = last;
    [self checkForUpdate];
    _checkingAccess = YES;
    // A spinner in the bar while it runs: unlike a text row, it doesn't move
    // the list when it goes away.
    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithFrame:CGRectZero];
    [spinner sizeToFit];
    [spinner startAnimating];
    spinner.accessibilityLabel = HDLocalized(@"Checking access…");
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:spinner];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<HDHealthCheck *> *checks = hd_health_run(nil);
        dispatch_async(dispatch_get_main_queue(), ^{ [self healthCheckFinished:checks]; });
    });
}

- (void)healthCheckFinished:(NSArray<HDHealthCheck *> *)checks
{
    _checkingAccess = NO;
    self.navigationItem.rightBarButtonItem = nil;
    [self rebuildLocations];   // App Bundles depends on the result
    [self.tableView reloadData];
    HDHealthState worst = hd_health_worst(checks);
    gHealthFailed = worst >= HDHealthFailed;
    if (worst >= HDHealthFailed) _reopenFolder = nil;
    if (worst == HDHealthWarning) {
        // Reopen Last Folder waits for the notice: pushed under an alert it
        // was dropped (and already forgotten).
        __weak typeof(self) weakReopen = self;
        if (![self showHealthWarnings:checks then:^{ [weakReopen reopenLastFolder]; }]) [self reopenLastFolder];
        return;
    }
    if (worst < HDHealthFailed) { [self reopenLastFolder]; return; }
    _pendingHealthFailure = checks;
    [self presentPendingHealthFailure];
}

// Reopens the folder that was in front when HD Files was last used, but only
// after the startup check passed and while the start screen is still idle
// (if the user already went somewhere, they're not interrupted).
- (void)reopenLastFolder
{
    NSDictionary *last = _reopenFolder;
    _reopenFolder = nil;
    hd_start_screen_reopen(self, last);
}

// Check for Updates: at most every 12 hours, one request for the public
// source.json on GitHub (no data about the device is sent). A newer version
// shows a banner at the top of the start screen.
- (void)checkForUpdate
{
    __weak typeof(self) weakSelf = self;
    hd_check_for_update(^(NSString *version) { [weakSelf showUpdateBanner:version]; });
}

- (void)showUpdateBanner:(NSString *)version
{
    if ([_availableVersion isEqualToString:version]) return;
    _availableVersion = version;
    UIButtonConfiguration *config = [UIButtonConfiguration tintedButtonConfiguration];
    config.title = HDLocalizedFormat(@"HD Files %@ is available", version);
    config.image = [UIImage systemImageNamed:@"arrow.down.circle"];
    config.imagePadding = 8;
    config.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    UIButton *button = [UIButton buttonWithConfiguration:config primaryAction:[UIAction actionWithHandler:^(UIAction *__unused a) {
        [UIApplication.sharedApplication openURL:[NSURL URLWithString:@"https://github.com/kolbicz/HDFiles/releases/latest"]
                                         options:@{} completionHandler:nil];
    }]];
    CGFloat width = self.tableView.bounds.size.width ?: self.view.bounds.size.width;
    UIView *box = [[UIView alloc] initWithFrame:CGRectMake(0, 0, width, 60)];
    button.frame = CGRectMake(16, 8, width - 32, 44);
    button.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [box addSubview:button];
    self.tableView.tableHeaderView = box;
}

// Idle: the start screen is the visible screen, the app is active and
// nothing (alert, sheet, scan window) is presented.
- (BOOL)healthFailureCanPresent
{
    return hd_start_screen_can_present(self);
}

- (void)presentPendingHealthFailure
{
    NSArray<HDHealthCheck *> *checks = _pendingHealthFailure;
    if (!checks) return;
    if (![self healthFailureCanPresent]) {
        static BOOL logged;
        if (!logged) {
            logged = YES;
            hd_log(@"health: check failed; the result is shown when the start screen is back in front");
        }
        if (_healthRetryScheduled) return;
        _healthRetryScheduled = YES;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf->_healthRetryScheduled = NO;
            [strongSelf presentPendingHealthFailure];
        });
        return;
    }
    _pendingHealthFailure = nil;
    HDHealthViewController *health = [[HDHealthViewController alloc] initWithChecks:checks];
    __weak typeof(self) weakSelf = self;
    health.onPassed = ^(NSArray<HDHealthCheck *> *passed) {
        gHealthFailed = NO;
        [weakSelf rebuildLocations];
        [weakSelf.tableView reloadData];
        if (hd_health_worst(passed) == HDHealthWarning) [weakSelf showHealthWarnings:passed then:nil];
    };
    HDNavigationController *nav = [[HDNavigationController alloc] initWithRootViewController:health];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    nav.modalInPresentation = YES;
    [(self.navigationController ?: self) presentViewController:nav animated:YES completion:nil];
}

// Each set of warnings once per build, so the same notice doesn't repeat on
// every launch.
// YES when the notice is shown; `then` runs after its OK.
- (BOOL)showHealthWarnings:(NSArray<HDHealthCheck *> *)checks then:(void (^)(void))then
{
    return hd_start_screen_show_warnings(self, checks, then);
}

// "by kolbicz" with GitHub and X links, under the last section.
- (UIView *)authorFooter
{
    UIView *footer = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 128)];
    UILabel *by = [UILabel new];
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    by.text = HDLocalizedFormat(@"HD Files %@ (%@) by kolbicz",
               info[@"CFBundleShortVersionString"] ?: @"?", info[@"CFBundleVersion"] ?: @"?");
    by.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    by.textColor = UIColor.secondaryLabelColor;

    UIButton *(^link)(NSString *, NSString *, NSString *) = ^UIButton *(NSString *title, NSString *symbol, NSString *url) {
        UIButtonConfiguration *cfg = [UIButtonConfiguration tintedButtonConfiguration];
        cfg.title = title;
        cfg.image = [UIImage systemImageNamed:symbol];
        cfg.imagePadding = 6;
        cfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
        cfg.buttonSize = UIButtonConfigurationSizeSmall;
        return [UIButton buttonWithConfiguration:cfg primaryAction:[UIAction actionWithHandler:^(UIAction *__unused a) {
            [UIApplication.sharedApplication openURL:[NSURL URLWithString:url] options:@{} completionHandler:nil];
        }]];
    };
    UIStackView *links = [[UIStackView alloc] initWithArrangedSubviews:@[
        link(@"GitHub", @"chevron.left.forwardslash.chevron.right", @"https://github.com/kolbicz"),
        link(@"@_kolbicz", @"at", @"https://x.com/_kolbicz"),
    ]];
    links.spacing = 12;

    UIButtonConfiguration *creditCfg = [UIButtonConfiguration plainButtonConfiguration];
    creditCfg.attributedTitle = [[NSAttributedString alloc] initWithString:HDLocalized(@"Sandbox escape: hotd0g by @lostfnm")
        attributes:@{NSFontAttributeName: [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote]}];
    creditCfg.buttonSize = UIButtonConfigurationSizeSmall;
    UIButton *credit = [UIButton buttonWithConfiguration:creditCfg primaryAction:[UIAction actionWithHandler:^(UIAction *__unused a) {
        [UIApplication.sharedApplication openURL:[NSURL URLWithString:@"https://x.com/forcequitOS"] options:@{} completionHandler:nil];
    }]];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[by, links, credit]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 8;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [footer addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:footer.centerXAnchor],
        [stack.topAnchor constraintEqualToAnchor:footer.topAnchor constant:8],
    ]];
    return footer;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 4; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    // System Groups is the extra last row, on iOS 27 only.
    if (section == 3) return 1;
    if (section == 2) return 12;   // row 7: Sharing Password, row 8: Show Folder Sizes, row 9: App Store Icons, rows 10 and 11: Shortcuts read and change
    return section == 0 ? (NSInteger)_locations.count + (hd_system_areas_reachable() ? 1 : 0) : 11;   // row 10: Release Notes
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    if (section == 3) return HDLocalized(@"Troubleshooting");
    return section == 0 ? HDLocalized(@"Containers") : section == 1 ? HDLocalized(@"Tools") : HDLocalized(@"Settings");
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    if (section == 3) return HDLocalized(kHDTroubleshootingFooter);
    if (section == 0 && !hd_system_areas_reachable())
        return HDLocalized(@"System Data, System Groups and app bundles stay root-owned and out of reach. Internal Daemons need a scan of every file id: the first one can take a while on a well-used device, later ones only check new files.");
    if (section == 2)
        return [NSString stringWithFormat:@"%@\n\n%@",
                HDLocalized(@"Allow Deleting: when off, nothing can be deleted: no Delete or swipe to delete in folders and backups, no Clear Data in Apps and no cleaning in the Cache Cleaner. Saving, moving and restoring still work.\n\nShow Item Counts: shows how many items each folder holds. Every subfolder has to be listed for this, which slows down folders with many subfolders, especially in other apps' data."),
                [NSString stringWithFormat:@"%@\n\n%@", HDLocalized(@"Keep Data Before Restore: restoring an app or file backup first backs up what's there now, so a failed restore can be undone. When off, that backup is deleted once the restore succeeded."),
                 [NSString stringWithFormat:@"%@\n\n%@\n\n%@", HDLocalized(@"Reopen Last Folder: HD Files starts in the folder you were in. Check for Updates: twice a day HD Files reads the public release list on GitHub and shows a note when a new version is out; nothing about your device is sent."),
                  HDLocalized(@"Sharing Password: a fixed password for Wi-Fi Sharing instead of a new random one each time. It is kept in the keychain."),
                  [NSString stringWithFormat:@"%@\n\n%@\n\n%@", HDLocalized(kHDFolderSizesFooter), HDLocalized(kHDStoreIconsFooter), HDLocalized(kHDShortcutsFooter)]]]];
    return section == 1
        ? HDLocalized(@"Overwritten and deleted files are copied to Backups first (also visible in the Files app). Long-press a backup to restore it.")
        : nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"r"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"r"];
    UIListContentConfiguration *c = cell.defaultContentConfiguration;
    cell.accessoryView = nil;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    if (indexPath.section == 3) {
        c.text = HDLocalized(@"Reconnect Engine");
        c.image = [UIImage systemImageNamed:@"arrow.counterclockwise.circle"];
        cell.contentConfiguration = c;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }
    if (indexPath.section == 2 && indexPath.row == 7) {
        UIListContentConfiguration *v = [UIListContentConfiguration valueCellConfiguration];
        v.text = HDLocalized(@"Sharing Password");
        v.image = [UIImage systemImageNamed:@"key"];
        v.secondaryText = HDLocalized(hd_sharing_password() ? @"Fixed" : @"Random each time");
        cell.contentConfiguration = v;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    if (indexPath.section == 2 && indexPath.row == 3) {
        UIListContentConfiguration *v = [UIListContentConfiguration valueCellConfiguration];
        v.text = HDLocalized(@"Language");
        v.image = [UIImage systemImageNamed:@"globe"];
        v.secondaryText = hd_language_name(hd_chosen_language());
        cell.contentConfiguration = v;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    if (indexPath.section == 2 && (indexPath.row == 10 || indexPath.row == 11)) {
        hd_configure_shortcuts_row(cell, c, indexPath.row == 10);
        return cell;
    }
    if (indexPath.section == 2 && indexPath.row == 9) {
        c.text = HDLocalized(@"App Store Icons");
        c.image = [UIImage systemImageNamed:@"app.badge"];
        UISwitch *toggle = [UISwitch new];
        toggle.on = hd_store_icons_enabled();
        [toggle addAction:[UIAction actionWithHandler:^(UIAction *action) {
            hd_set_store_icons_enabled(((UISwitch *)action.sender).isOn);
        }] forControlEvents:UIControlEventValueChanged];
        cell.contentConfiguration = c;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    if (indexPath.section == 2) {
        cell.accessoryType = UITableViewCellAccessoryNone;
        NSInteger row = indexPath.row;
        // Rows 0-2, 4-6 and 8 are switches; row 3 is Language, row 7 Sharing Password (above).
        NSUInteger index = (NSUInteger)(row == 8 ? 6 : row > 3 ? row - 1 : row);
        c.text = HDLocalized(@[@"Allow Deleting", @"Show Item Counts", @"Keep Data Before Restore", @"Reopen Last Folder", @"Check for Updates", @"New Design", @"Show Folder Sizes"][index]);
        c.image = [UIImage systemImageNamed:@[@"trash.slash", @"number", @"clock.arrow.circlepath", @"arrow.uturn.forward", @"arrow.down.circle", @"paintbrush", @"externaldrive"][index]];
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        UISwitch *toggle = [UISwitch new];
        toggle.on = row == 1 ? hd_show_item_counts() : row == 2 ? hd_keep_before_restore()
                  : row == 4 ? ![defaults boolForKey:kHDReopenOffPref] : row == 5 ? ![defaults boolForKey:kHDUpdateCheckOffPref]
                  : row == 6 ? hd_prism_enabled()
                  : row == 8 ? hd_show_folder_sizes()
                  : hd_deleting_allowed();
        __weak typeof(self) weakSelf = self;   // the switch lives in a cell this controller owns
        [toggle addAction:[UIAction actionWithHandler:^(UIAction *action) {
            BOOL on = ((UISwitch *)action.sender).isOn;
            if (row == 1) [defaults setBool:on forKey:kHDShowItemCountsPref];
            else if (row == 8) [defaults setBool:on forKey:kHDShowFolderSizesPref];
            else if (row == 2) hd_set_keep_before_restore(on);
            else if (row == 4) { [defaults setBool:!on forKey:kHDReopenOffPref]; if (!on) [defaults removeObjectForKey:kHDLastFolderPref]; }
            else if (row == 5) [defaults setBool:!on forKey:kHDUpdateCheckOffPref];
            else if (row == 6) {
                if (!hd_design_switch_allowed(weakSelf, (UISwitch *)action.sender)) return;
                hd_set_prism_enabled(on); hd_apply_design();
            }
            else hd_set_deleting_allowed(on);
        }] forControlEvents:UIControlEventValueChanged];
        cell.contentConfiguration = c;
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    if (indexPath.section == 0) {
        if ((NSUInteger)indexPath.row < _locations.count) {
            NSArray *loc = _locations[(NSUInteger)indexPath.row];
            c.text = HDLocalizedNullable(loc[0]);
            c.image = [UIImage systemImageNamed:loc[2]];
        } else {
            c.text = HDLocalizedNullable(@"System Groups");
            c.image = [UIImage systemImageNamed:@"lock.square.stack"];
        }
    } else {
        NSArray *tools = @[@[@"Apps", @"square.grid.3x3"], @[@"Cache Cleaner", @"trash"], @[@"Go to Path…", @"arrow.right.circle"],
                           @[@"App Backups", @"clock.arrow.circlepath"], @[@"Backups", @"clock.arrow.circlepath"],
                           @[@"Recently Deleted", @"trash.circle"], @[@"Log", @"doc.plaintext"], @[@"Favorites", @"star"],
                           @[@"Recent", @"clock"], @[@"Inspectors", @"curlybraces"],
                           @[@"Release Notes", @"list.bullet.rectangle"]];
        c.text = HDLocalizedNullable(tools[(NSUInteger)indexPath.row][0]);
        c.image = [UIImage systemImageNamed:tools[(NSUInteger)indexPath.row][1]];
    }
    cell.contentConfiguration = c;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 2 && indexPath.row == 3) {
        [self.navigationController pushViewController:[HDLanguageViewController new] animated:YES];
        return;
    }
    if (indexPath.section == 2 && indexPath.row == 7) {
        __weak UITableView *table = tableView;
        hd_edit_sharing_password(self, ^{ [table reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone]; });
        return;
    }
    if (indexPath.section == 3) { hd_confirm_reset_access_cache(self, nil); return; }
    if (indexPath.section == 2) return;
    UIViewController *next = nil;
    if (indexPath.section == 0) {
        if ((NSUInteger)indexPath.row < _locations.count) {
            NSArray *loc = _locations[(NSUInteger)indexPath.row];
            next = [[HDDirViewController alloc] initWithPath:loc[1] title:HDLocalizedNullable(loc[0])];
        } else {
            next = [HDSystemGroupsViewController new];
        }
    } else if (indexPath.row == 0) {
        if (!_apps || _apps.parentViewController) _apps = [HDAppsViewController new];
        next = _apps;
    } else if (indexPath.row == 1) {
        if (!_cacheCleaner || _cacheCleaner.parentViewController) _cacheCleaner = [HDCacheCleanerViewController new];
        next = _cacheCleaner;
    } else if (indexPath.row == 2) {
        [self goToPath];
        return;
    } else if (indexPath.row == 3) {
        [NSFileManager.defaultManager createDirectoryAtPath:hd_app_backup_root() withIntermediateDirectories:YES attributes:nil error:nil];
        next = [[HDDirViewController alloc] initWithPath:hd_app_backup_root() title:HDLocalizedNullable(@"App Backups")];
    } else if (indexPath.row == 4) {
        [NSFileManager.defaultManager createDirectoryAtPath:hd_backup_root() withIntermediateDirectories:YES attributes:nil error:nil];
        next = [[HDDirViewController alloc] initWithPath:hd_backup_root() title:HDLocalizedNullable(@"Backups")];
    } else if (indexPath.row == 5) {
        next = [HDRecentlyDeletedViewController new];
    } else if (indexPath.row == 7) {
        next = [HDFavoritesViewController new];
    } else if (indexPath.row == 8) {
        next = [HDRecentsViewController new];
    } else if (indexPath.row == 9) {
        hd_open_inspectors_folder(self.navigationController);
        return;
    } else if (indexPath.row == 10) {
        hd_open_release_notes(self.navigationController);
        return;
    } else {
        next = [HDLogViewController new];
    }
    [self.navigationController pushViewController:next animated:YES];
}

- (void)goToPath
{
    UIAlertController *alert = hd_alert_controller(@"Go to Path", @"A folder or file path", UIAlertControllerStyleAlert);
    [alert addTextFieldWithConfigurationHandler:^(UITextField *f) {
        hd_go_to_path_prefill(f);
        f.autocapitalizationType = UITextAutocapitalizationTypeNone;
        f.autocorrectionType = UITextAutocorrectionTypeNo;
        f.clearButtonMode = UITextFieldViewModeAlways;
    }];
    [alert addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [alert addAction:hd_alert_action(@"Open", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        NSString *path = alert.textFields.firstObject.text.stringByStandardizingPath;
        if (![path hasPrefix:@"/"]) return;
        [NSUserDefaults.standardUserDefaults setObject:path forKey:kHDLastGoToPathPref];
        dispatch_async(hd_io(), ^{
            struct stat st;
            BOOL exists = hd_stat(path, &st);
            BOOL isDir = exists && S_ISDIR(st.st_mode);
            if (exists && S_ISLNK(st.st_mode)) {
                struct stat target;
                isDir = stat(path.fileSystemRepresentation, &target) == 0 && S_ISDIR(target.st_mode);
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!exists) {
                    hd_alert(self, @"Not found", path);
                    return;
                }
                if (!isDir) { hd_open_file(self.navigationController, path, NO, HDOpenAuto); return; }
                [self.navigationController pushViewController:[[HDDirViewController alloc] initWithPath:path title:nil]
                                                     animated:YES];
            });
        });
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

#pragma mark - Startup check

// The startup check runs in the background while the start screen is up
// (HDPrismHomeViewController). When something essential fails, this screen covers
// the app with what failed; it only goes away through Try Again (when the
// check then passes) or Continue Anyway. (Declared before the start screen.)

@implementation HDHealthViewController {
    NSArray<HDHealthCheck *> *_checks;
    NSString *_stage;
    BOOL _running;
}

- (instancetype)initWithChecks:(NSArray<HDHealthCheck *> *)checks
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) _checks = [checks copy];
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = HDLocalizedNullable(@"HD Files");
    self.navigationController.navigationBar.prefersLargeTitles = YES;
    self.tableView.tableHeaderView = hd_device_header(self.view.bounds.size.width);
}

- (void)retry
{
    if (_running) return;
    _running = YES;
    _stage = HDLocalized(@"Checking access…");
    [self.tableView reloadData];
    hd_enumerate_invalidate();
    hd_display_names_reset_miss();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray *checks = hd_health_run(^(NSString *text) {
            dispatch_async(dispatch_get_main_queue(), ^{ self->_stage = text; [self.tableView reloadData]; });
        });
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_running = NO;
            self->_checks = checks;
            if (hd_health_worst(checks) < HDHealthFailed) {
                void (^passed)(NSArray *) = self.onPassed;
                [self dismissViewControllerAnimated:YES completion:^{ if (passed) passed(checks); }];
                return;
            }
            [self.tableView reloadData];
        });
    });
}

// The buttons under the checks: 0 Try Again, 1 Log, 3 Signing Help (when
// the engine is missing), 4 Reconnect Engine (when no folder opens),
// 2 Continue Anyway.
- (NSArray<NSNumber *> *)actions
{
    BOOL noGroup = _checks.count && _checks[0].state == HDHealthFailed;
    BOOL noAccess = NO;
    for (HDHealthCheck *c in _checks)
        if ([c.key isEqualToString:@"Sandbox access"] && c.state == HDHealthFailed) noAccess = YES;
    if (noGroup) return @[@0, @1, @3, @2];
    // Reconnecting can't help where the daemon itself was fixed.
    return noAccess && !hd_technique_patched() ? @[@0, @4, @1, @2] : @[@0, @1, @2];
}

- (void)resetAccessCache
{
    __weak typeof(self) weakSelf = self;
    hd_confirm_reset_access_cache(self, ^{ [weakSelf retry]; });
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return _running ? 1 : 2; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    if (_running) return 1;
    return section == 0 ? (NSInteger)_checks.count : (NSInteger)self.actions.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    return !_running && section == 0 ? HDLocalized(@"HD Files can't work properly here") : nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    if (_running) return nil;
    if (section == 0)
        return HDLocalized(@"HD Files stopped here instead of showing empty or wrong lists. A new iOS version can block its sandbox access; please send the Log with your device and iOS version.");
    return HDLocalized(@"Continue Anyway opens HD Files as it is: lists may be empty or wrong, and nothing should be restored or deleted based on them.");
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"h"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"h"];
    UIListContentConfiguration *c = [UIListContentConfiguration subtitleCellConfiguration];
    cell.accessoryView = nil;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    if (_running) {
        c.text = _stage;
        UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithFrame:CGRectZero];
        [spinner sizeToFit];
        [spinner startAnimating];
        cell.accessoryView = spinner;
    } else if (indexPath.section == 0) {
        HDHealthCheck *check = _checks[(NSUInteger)indexPath.row];
        NSArray *symbols = @[@"checkmark.circle.fill", @"minus.circle", @"exclamationmark.triangle.fill", @"xmark.octagon.fill"];
        NSArray *colors = @[UIColor.systemGreenColor, UIColor.secondaryLabelColor, UIColor.systemOrangeColor, UIColor.systemRedColor];
        c.text = check.title;
        c.secondaryText = check.detail;
        c.secondaryTextProperties.numberOfLines = 0;
        c.secondaryTextProperties.color = UIColor.secondaryLabelColor;
        c.image = [UIImage systemImageNamed:symbols[(NSUInteger)check.state]];
        c.imageProperties.tintColor = colors[(NSUInteger)check.state];
    } else {
        NSArray *titles = @[@"Try Again", @"Log", @"Continue Anyway", @"Signing Help", @"Reconnect Engine"];
        NSUInteger action = self.actions[(NSUInteger)indexPath.row].unsignedIntegerValue;
        c = [UIListContentConfiguration cellConfiguration];
        c.text = HDLocalized(titles[action]);
        c.textProperties.color = action == 2 ? UIColor.systemRedColor : self.view.tintColor;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }
    cell.contentConfiguration = c;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (_running || indexPath.section != 1) return;
    switch (self.actions[(NSUInteger)indexPath.row].integerValue) {
        case 0:
            [self retry];
            break;
        case 1:
            [self.navigationController pushViewController:[HDLogViewController new] animated:YES];
            break;
        case 3:
            [UIApplication.sharedApplication openURL:[NSURL URLWithString:@"https://github.com/kolbicz/HDFiles#signing-the-app-group"]
                                             options:@{} completionHandler:nil];
            break;
        case 4:
            [self resetAccessCache];
            break;
        default: {
            UIAlertController *alert = hd_alert_controller(@"Continue Anyway?",
                @"Lists may be empty or wrong. Don't restore, clean or delete anything based on them.", UIAlertControllerStyleAlert);
            [alert addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
            [alert addAction:hd_alert_action(@"Continue", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused a) {
                hd_log(@"health: the user continued despite failed checks");
                [self dismissViewControllerAnimated:YES completion:nil];
            })];
            [self presentViewController:alert animated:YES completion:nil];
        }
    }
}

@end

#pragma mark - App

// iOS older than 15: the bookmark resolver hotd0g uses was introduced with
// the FileProvider item identifiers, so every folder is refused there.
// Sideloading can install the app anyway, ignoring MinimumOSVersion; this
// screen replaces the whole app and nothing is scanned or opened.
static BOOL hd_ios_supported(void)
{
    return NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 15;
}

@interface HDUnsupportedViewController : UIViewController
@end

@implementation HDUnsupportedViewController

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    NSOperatingSystemVersion os = NSProcessInfo.processInfo.operatingSystemVersion;
    NSString *version = os.patchVersion
        ? [NSString stringWithFormat:@"%ld.%ld.%ld", (long)os.majorVersion, (long)os.minorVersion, (long)os.patchVersion]
        : [NSString stringWithFormat:@"%ld.%ld", (long)os.majorVersion, (long)os.minorVersion];

    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"exclamationmark.triangle.fill"]];
    icon.tintColor = UIColor.systemOrangeColor;
    icon.preferredSymbolConfiguration = [UIImageSymbolConfiguration configurationWithPointSize:52 weight:UIImageSymbolWeightSemibold];
    icon.contentMode = UIViewContentModeScaleAspectFit;

    UILabel *title = [UILabel new];
    title.text = HDLocalizedFormat(@"iOS %@ isn't supported", version);
    title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
    title.adjustsFontForContentSizeCategory = YES;
    title.textAlignment = NSTextAlignmentCenter;
    title.numberOfLines = 0;

    UILabel *body = [UILabel new];
    body.text = HDLocalized(@"HD Files needs iOS 15 or later. The bookmark resolver hotd0g uses only exists there, so on this version every folder stays closed.");
    body.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    body.adjustsFontForContentSizeCategory = YES;
    body.textColor = UIColor.secondaryLabelColor;
    body.textAlignment = NSTextAlignmentCenter;
    body.numberOfLines = 0;

    UIButtonConfiguration *config = [UIButtonConfiguration filledButtonConfiguration];
    config.title = HDLocalized(@"Cyanide on GitHub");
    config.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    UIButton *cyanide = [UIButton buttonWithConfiguration:config primaryAction:[UIAction actionWithHandler:^(UIAction *__unused a) {
        [UIApplication.sharedApplication openURL:[NSURL URLWithString:@"https://github.com/kolbicz/Cyanide"] options:@{} completionHandler:nil];
    }]];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[icon, title, body, cyanide]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 16;
    [stack setCustomSpacing:28 afterView:body];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    UILayoutGuide *g = self.view.readableContentGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:8],
        [stack.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-8],
        [stack.centerYAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.centerYAnchor],
    ]];
    hd_log(@"iOS %@ is not supported (HD Files needs iOS 15 or later); nothing is scanned", version);
}

@end

// The SwiftUI shell installs this C entry point. The weak default keeps a
// build without the Swift module linkable (the regression suite builds the
// Objective-C side alone); the Swift definition wins when it is linked in.
// A dlsym lookup was tried first and silently failed: a main executable does
// not export its symbols unless -export_dynamic is passed.
__attribute__((weak)) UIViewController *hd_swiftui_make_root(void)
{
    return nil;
}

static UIViewController *hd_make_root_view_controller(void)
{
    if (!hd_ios_supported()) return [HDUnsupportedViewController new];
    // One shell: Aurora. The classic interface has no entry point any more;
    // its classes stay compiled because the file engine and the editors still
    // live beside them.
    UIViewController *shell = hd_swiftui_make_root();
    hd_log(@"shell: %@", shell ? @"Aurora (SwiftUI)" : @"missing (SwiftUI root absent)");
    if (shell) return shell;
    UIViewController *missing = [UIViewController new];
    missing.view.backgroundColor = UIColor.systemBackgroundColor;
    UILabel *label = [UILabel new];
    label.text = @"HD Files: the interface is missing from this build.";
    label.numberOfLines = 0;
    label.textAlignment = NSTextAlignmentCenter;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [missing.view addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [label.centerYAnchor constraintEqualToAnchor:missing.view.centerYAnchor],
        [label.leadingAnchor constraintEqualToAnchor:missing.view.leadingAnchor constant:32],
        [label.trailingAnchor constraintEqualToAnchor:missing.view.trailingAnchor constant:-32],
    ]];
    return missing;
}


static UIViewController *hd_top_view_controller(void);

@interface HDSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

static BOOL hd_crashed_last_run_take(void);

@implementation HDSceneDelegate

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options
{
#if HD_TOUCH_TRACE
    UIWindow *window = [[HDTraceWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    hd_trace(@"touch trace on; LiveContainer %@; AssistiveTouch %@", getenv("LC_HOME_PATH") ? @"yes" : @"no",
             UIAccessibilityIsAssistiveTouchRunning() ? @"on" : @"off");
#else
    UIWindow *window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
#endif
    window.rootViewController = hd_make_root_view_controller();
    [window makeKeyAndVisible];
    self.window = window;
    [self applyThemeTint];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(applyThemeTint)
                                               name:HDThemeChangedNotification object:nil];
    if (options.URLContexts.count) [self scene:scene openURLContexts:options.URLContexts];
    if (hd_crashed_last_run_take()) {
        // Once the first screen is up; a report nobody hears of helps nobody.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIViewController *top = hd_top_view_controller();
            if (top) hd_alert(top, @"HD Files Quit Unexpectedly",
                              @"The last run ended in a crash. The crash report is in the Log. Sharing it in a GitHub issue helps to get the cause fixed.");
        });
    }
}

// A theme's accent colors the whole window (the iPad's floating tab bar only
// follows the window); without one, the system default stays.
- (void)applyThemeTint
{
    HDTheme *theme = hd_active_theme();
    BOOL accent = [theme appearanceDark:YES].accent || [theme appearanceDark:NO].accent;
    self.window.tintColor = accent ? hd_theme_accent() : nil;
}

// A .wqtheme or inspector .zip opened with HD Files (share sheet, Files app).
- (void)scene:(UIScene *)scene openURLContexts:(NSSet<UIOpenURLContext *> *)contexts
{
    for (UIOpenURLContext *context in contexts) {
        NSURL *url = context.URL;
        if (!url.isFileURL) continue;
        NSString *ext = url.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"wqtheme"])
            dispatch_async(dispatch_get_main_queue(), ^{ hd_import_theme_url(hd_top_view_controller(), url); });
        else if ([ext isEqualToString:@"zip"])   // a custom inspector (#45)
            dispatch_async(dispatch_get_main_queue(), ^{ hd_install_inspector_url(hd_top_view_controller(), url); });
    }
}

@end

static BOOL hd_controller_has_unsaved(UIViewController *vc)
{
    if (!vc) return NO;
    if ([vc conformsToProtocol:@protocol(HDUnsavedEditing)] &&
        [(UIViewController<HDUnsavedEditing> *)vc hd_needsLeaveConfirmation]) return YES;
    for (UIViewController *child in vc.childViewControllers)   // every tab and every screen of a stack
        if (hd_controller_has_unsaved(child)) return YES;
    return vc.presentedViewController && vc.presentedViewController.presentingViewController == vc
        && hd_controller_has_unsaved(vc.presentedViewController);
}

// An editor in any window (any tab, under any sheet) with unsaved changes or
// a save under way: switching the design would throw it away.
static BOOL hd_any_unsaved_editor(void)
{
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene.delegate isKindOfClass:HDSceneDelegate.class]) continue;
        if (hd_controller_has_unsaved(((HDSceneDelegate *)scene.delegate).window.rootViewController)) return YES;
    }
    return NO;
}

// The New Design switch: refused (and turned back) while an editor has
// unsaved changes, so they are saved or discarded there first.
static BOOL hd_design_switch_allowed(UIViewController *host, UISwitch *toggle)
{
    if (!hd_any_unsaved_editor()) return YES;
    [toggle setOn:hd_prism_enabled() animated:YES];
    hd_alert(host, HDLocalized(@"Unsaved changes"), nil);
    return NO;
}

// New Design switched in Settings: every window gets the other start screen.
static void hd_apply_design(void)
{
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene.delegate isKindOfClass:HDSceneDelegate.class]) continue;
        UIWindow *window = ((HDSceneDelegate *)scene.delegate).window;
        if (!window) continue;
        if (window.rootViewController.presentedViewController)
            [window.rootViewController dismissViewControllerAnimated:NO completion:nil];
        [UIView transitionWithView:window duration:0.3 options:UIViewAnimationOptionTransitionCrossDissolve animations:^{
            BOOL enabled = UIView.areAnimationsEnabled;
            [UIView setAnimationsEnabled:NO];
            window.rootViewController = hd_make_root_view_controller();
            [UIView setAnimationsEnabled:enabled];
        } completion:nil];
    }
}

#pragma mark - Full scan: confirmation and progress window

static UIViewController *hd_top_view_controller(void)
{
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] || scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (!window.isKeyWindow) continue;
            UIViewController *top = window.rootViewController;
            while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) top = top.presentedViewController;
            return top;
        }
    }
    return nil;
}

static NSString *hd_duration_text(double seconds)
{
    if (seconds < 90) return HDLocalized(@"about a minute");
    if (seconds < 3600) return HDLocalizedFormat(@"about %.0f minutes", ceil(seconds / 60));
    return HDLocalizedFormat(@"about %.1f hours", seconds / 3600);
}

static NSString *hd_count_text(int64_t n)
{
    // Japanese counts in 万 (10,000); "%.0f million" would read "2 百万".
    if (n >= 1000000 && [HDLanguageInUse() hasPrefix:@"ja"])
        return [NSString stringWithFormat:@"%.0f万", n / 1e4];
    if (n >= 1000000) return HDLocalizedFormat(@"%.0f million", n / 1e6);
    return [NSNumberFormatter localizedStringFromNumber:@(n) numberStyle:NSNumberFormatterDecimalStyle];
}

@interface HDScanWindowController : UIViewController
- (void)updateDone:(int64_t)done total:(int64_t)total;
@end

@implementation HDScanWindowController {
    UIProgressView *_bar;
    UILabel *_status;
    CFAbsoluteTime _started;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    _started = CFAbsoluteTimeGetCurrent();
    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"magnifyingglass"]];
    icon.preferredSymbolConfiguration = [UIImageSymbolConfiguration configurationWithPointSize:40 weight:UIImageSymbolWeightRegular];
    icon.tintColor = UIColor.tintColor;
    UILabel *title = [UILabel new];
    title.text = HDLocalizedNullable(@"Scanning all files");
    title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
    title.adjustsFontForContentSizeCategory = YES;
    UILabel *text = [UILabel new];
    text.numberOfLines = 0;
    text.textAlignment = NSTextAlignmentCenter;
    text.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    text.textColor = UIColor.secondaryLabelColor;
    text.text = HDLocalizedNullable(@"iOS doesn't let HD Files list these folders directly, so it checks every file on this device once. This is only slow the first time: later scans only check new files.\n\nKeep HD Files open. Switching to another app or locking the screen pauses the scan.");
    _bar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    _status = [UILabel new];
    _status.font = [UIFont monospacedDigitSystemFontOfSize:[UIFont preferredFontForTextStyle:UIFontTextStyleBody].pointSize
                                                    weight:UIFontWeightRegular];
    _status.textAlignment = NSTextAlignmentCenter;
    _status.text = HDLocalizedNullable(@"Starting…");
    __weak typeof(self) weakSelf = self;   // the buttons are in this controller's view
    UIButton *hide = [UIButton buttonWithConfiguration:UIButtonConfiguration.borderedButtonConfiguration primaryAction:
        [UIAction actionWithTitle:HDLocalizedNullable(@"Hide") image:nil identifier:nil handler:^(UIAction *__unused a) {
            [weakSelf dismissViewControllerAnimated:YES completion:nil];
        }]];
    UIButtonConfiguration *stopConfig = UIButtonConfiguration.borderedButtonConfiguration;
    stopConfig.baseForegroundColor = UIColor.systemRedColor;
    UIButton *stop = [UIButton buttonWithConfiguration:stopConfig primaryAction:
        [UIAction actionWithTitle:HDLocalizedNullable(@"Stop Scan") image:nil identifier:nil handler:^(UIAction *__unused a) {
            hd_full_scan_stop();
            [weakSelf dismissViewControllerAnimated:YES completion:nil];
        }]];
    UIStackView *buttons = [[UIStackView alloc] initWithArrangedSubviews:@[hide, stop]];
    buttons.spacing = 12;
    buttons.distribution = UIStackViewDistributionFillEqually;
    UILabel *note = [UILabel new];
    note.numberOfLines = 0;
    note.textAlignment = NSTextAlignmentCenter;
    note.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    note.textColor = UIColor.tertiaryLabelColor;
    note.text = HDLocalizedNullable(@"Hide keeps the scan running; the list fills in when it's done.");
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[icon, title, text, _bar, _status, buttons, note]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 16;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerYAnchor constraintEqualToAnchor:g.centerYAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:24],
        [stack.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-24],
        [_bar.widthAnchor constraintEqualToAnchor:stack.widthAnchor],
        [buttons.widthAnchor constraintEqualToAnchor:stack.widthAnchor],
        [text.widthAnchor constraintEqualToAnchor:stack.widthAnchor],
        [note.widthAnchor constraintEqualToAnchor:stack.widthAnchor],
    ]];
}

- (void)updateDone:(int64_t)done total:(int64_t)total
{
    if (total <= 0) return;
    float fraction = (float)((double)done / (double)total);
    [_bar setProgress:fraction animated:NO];
    double elapsed = CFAbsoluteTimeGetCurrent() - _started;
    NSString *left = @"";
    if (elapsed > 5 && done > 0 && done < total) {
        double remaining = elapsed * (double)(total - done) / (double)done;
        left = HDLocalizedFormat(@" · %@ left", hd_duration_text(remaining));
    }
    _status.text = [NSString stringWithFormat:@"%.0f%%%@", fraction * 100, left];
}

@end

static HDScanWindowController *gScanWindow;
static UIBackgroundTaskIdentifier gScanBackgroundTask;   // 0 is UIBackgroundTaskInvalid

// Called on a scan thread: asks on the main thread and waits for the answer.
static BOOL hd_confirm_full_scan(NSString *what, int64_t ids, double seconds)
{
    dispatch_semaphore_t answered = dispatch_semaphore_create(0);
    __block BOOL start = NO;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *top = hd_top_view_controller();
        if (!top) { dispatch_semaphore_signal(answered); return; }   // not in front: don't scan unasked
        NSString *message = HDLocalizedFormat(@"To list %@, HD Files has to check every file on this device once: %@ files, %@.\n\nThis is only needed the first time; later scans only check new files and take seconds.\n\nKeep HD Files open while it scans.", what, hd_count_text(ids), hd_duration_text(seconds));
        UIAlertController *alert = hd_alert_controller(@"Scan all files?", message, UIAlertControllerStyleAlert);
        // The scan thread waits for exactly one answer. The alert can also go
        // away with no action (it was shown over a progress alert that got
        // dismissed, or never came up): that counts as Not Now, or the scan
        // queue would wait until HD Files is restarted.
        __block BOOL done = NO;   // main thread only
        void (^answer)(BOOL) = ^(BOOL yes) {
            if (done) return;
            done = YES;
            start = yes;
            dispatch_semaphore_signal(answered);
        };
        __block NSUInteger gone = 0;
        [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *timer) {
            if (done) { [timer invalidate]; return; }
            gone = alert.presentingViewController || alert.isBeingPresented ? 0 : gone + 1;
            // Twice in a row: an action's handler runs shortly after the alert has gone.
            if (gone >= 2) { [timer invalidate]; hd_log(@"full scan: the question went away unanswered"); answer(NO); }
        }];
        [alert addAction:hd_alert_action(@"Not Now", UIAlertActionStyleCancel, ^(UIAlertAction *__unused a) {
            answer(NO);
        })];
        [alert addAction:hd_alert_action(@"Start Scan", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
            if (done) return;
            // A little extra time when the user switches away (iOS grants about 30 s).
            if (gScanBackgroundTask == UIBackgroundTaskInvalid) {
                gScanBackgroundTask = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"HD full scan" expirationHandler:^{
                    hd_scan_pause_for_background();   // the extra time is over
                    [UIApplication.sharedApplication endBackgroundTask:gScanBackgroundTask];
                    gScanBackgroundTask = UIBackgroundTaskInvalid;
                }];
            }
            HDScanWindowController *window = [HDScanWindowController new];
            window.modalPresentationStyle = UIModalPresentationPageSheet;
            window.sheetPresentationController.detents = @[UISheetPresentationControllerDetent.mediumDetent,
                                                          UISheetPresentationControllerDetent.largeDetent];
            window.sheetPresentationController.prefersGrabberVisible = YES;
            gScanWindow = window;
            answer(YES);
            // After the alert has gone (presenting during its dismissal fails).
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                UIViewController *host = hd_top_view_controller();
                if (gScanWindow == window && host && host != window) [host presentViewController:window animated:YES completion:nil];
            });
        })];
        [top presentViewController:alert animated:YES completion:nil];
    });
    dispatch_semaphore_wait(answered, DISPATCH_TIME_FOREVER);
    return start;
}

static void hd_full_scan_progress(int64_t done, int64_t total, BOOL finished)
{
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!finished) { [gScanWindow updateDone:done total:total]; return; }
        HDScanWindowController *window = gScanWindow;
        gScanWindow = nil;
        if (window.presentingViewController && !window.isBeingDismissed) [window dismissViewControllerAnimated:YES completion:nil];
        if (gScanBackgroundTask != UIBackgroundTaskInvalid) {
            // Finished in the background: the other scans pause now.
            if (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) hd_scan_pause_for_background();
            [UIApplication.sharedApplication endBackgroundTask:gScanBackgroundTask];
            gScanBackgroundTask = UIBackgroundTaskInvalid;
        }
    });
}

static BOOL hd_full_scan_has_background_time(void)
{
    return gScanBackgroundTask != UIBackgroundTaskInvalid;
}

@interface HDAppDelegate : UIResponder <UIApplicationDelegate>
@end

@implementation HDAppDelegate

- (UISceneConfiguration *)application:(UIApplication *)application
configurationForConnectingSceneSession:(UISceneSession *)session
                              options:(UISceneConnectionOptions *)options
{
    UISceneConfiguration *config = [[UISceneConfiguration alloc] initWithName:@"Default" sessionRole:session.role];
    config.delegateClass = HDSceneDelegate.class;
    return config;
}

@end

// Set at launch when the previous run left a crash report; told once.
static BOOL gHDCrashedLastRun;
static BOOL hd_crashed_last_run_take(void)
{
    BOOL crashed = gHDCrashedLastRun;
    gHDCrashedLastRun = NO;
    return crashed;
}

int main(int argc, char *argv[])
{
    @autoreleasepool {
        // Container folders get their bundle id from the LaunchServices database
        // when the identifier attribute can't be read (iOS 27.2).
        hd_set_container_label_resolver(hd_bundle_id_for_container);
        hd_set_group_label_resolver(hd_group_id_for_container);
        hd_set_container_list_provider(hd_ls_container_paths);
        hd_set_full_scan_ui(hd_confirm_full_scan, hd_full_scan_progress);
        hd_scan_lifecycle_install(hd_full_scan_has_background_time);
        // Scan journals nobody resumed within a week.
        HDScanJournalPrune(7 * 86400);
        // Temporary media copies and share exports left by earlier runs.
        hd_media_sweep_stale();
        hd_share_sweep_stale_exports();
        // A crash of the previous run goes into the Log, and this run records
        // its own. First of all, so a crash during startup is caught too.
        NSString *crashDir = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject
                              stringByAppendingPathComponent:@"Crash"];
        if (crashDir.length) {
            NSString *crashed = hd_crash_take_report(crashDir);
            NSString *started = [NSDateFormatter localizedStringFromDate:NSDate.date dateStyle:NSDateFormatterShortStyle
                                                               timeStyle:NSDateFormatterMediumStyle];
            hd_crash_install(crashDir, [NSString stringWithFormat:@"%@\n%@\nStarted %@", hd_app_version_line(), hd_device_line(), started],
                             ^NSString *{
                // The last lines only: what led up to it.
                NSArray<NSString *> *lines = [hd_log_text() componentsSeparatedByString:@"\n"];
                NSUInteger keep = MIN(lines.count, (NSUInteger)60);
                return [[lines subarrayWithRange:NSMakeRange(lines.count - keep, keep)] componentsJoinedByString:@"\n"];
            });
            if (crashed.length) {
                gHDCrashedLastRun = YES;
                hd_log(@"HD Files crashed the last time it ran. Its crash report:\n%@\n(end of the crash report)", crashed);
            }
        }
        // The picked language when iOS launched the app in another one
        // (LiveContainer, #77): the text comes from the picked table, and the
        // layout direction has to follow it as well.
        NSString *launched = NSBundle.mainBundle.preferredLocalizations.firstObject ?: @"en";
        NSString *used = HDLanguageInUse();
        if (![used isEqualToString:launched]) {
            NSLocaleLanguageDirection want = [NSLocale characterDirectionForLanguage:used];
            if (want != [NSLocale characterDirectionForLanguage:launched])
                UIView.appearance.semanticContentAttribute = want == NSLocaleLanguageDirectionRightToLeft
                    ? UISemanticContentAttributeForceRightToLeft : UISemanticContentAttributeForceLeftToRight;
            hd_log(@"language: %@ picked in HD Files; iOS launched the app in %@", used, launched);
        }
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(HDAppDelegate.class));
    }
}
