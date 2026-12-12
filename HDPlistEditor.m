//
//  HDPlistEditor.m
//  HD Files
//
//  GPL-3.0-or-later.
//

#import "HDPlistEditor.h"
#import "HDAccess.h"
#import "HDCore.h"
#import "HDUI.h"
#import "HDPlistEditorSupport.h"

typedef NS_ENUM(NSInteger, HDPType) {
    HDPTypeString, HDPTypeInteger, HDPTypeReal, HDPTypeBoolean, HDPTypeDate, HDPTypeData,
    HDPTypeDictionary, HDPTypeArray, HDPTypeUID, HDPTypeUnknown,
};

static HDPType wqp_type(id v)
{
    if ([v isKindOfClass:NSString.class]) return HDPTypeString;
    if ([v isKindOfClass:NSNumber.class]) {
        if (CFGetTypeID((__bridge CFTypeRef)v) == CFBooleanGetTypeID()) return HDPTypeBoolean;
        return CFNumberIsFloatType((__bridge CFNumberRef)v) ? HDPTypeReal : HDPTypeInteger;
    }
    if ([v isKindOfClass:NSDate.class]) return HDPTypeDate;
    if ([v isKindOfClass:NSData.class]) return HDPTypeData;
    if ([v isKindOfClass:NSDictionary.class]) return HDPTypeDictionary;
    if ([v isKindOfClass:NSArray.class]) return HDPTypeArray;
    if (HDPlistIsKeyedArchiveUID(v)) return HDPTypeUID;
    return HDPTypeUnknown;
}

// The English key for a type. Localize it exactly once: pass the key to a
// key-taking helper (hd_alert_action), or use wqp_type_name for embedding.
// Localizing a translated name again collapses types: in Italian, Polish and
// Portuguese "Date" translates to "Data", the key of the Data type.
static NSString *wqp_type_key(HDPType t)
{
    switch (t) {
        case HDPTypeString: return @"String";
        case HDPTypeInteger: return @"Number";
        case HDPTypeReal: return @"Real";
        case HDPTypeBoolean: return @"Boolean";
        case HDPTypeDate: return @"Date";
        case HDPTypeData: return @"Data";
        case HDPTypeDictionary: return @"Dictionary";
        case HDPTypeArray: return @"Array";
        case HDPTypeUID: return @"Reference";
        case HDPTypeUnknown: return HDVerbatim(@"?");
    }
    return HDVerbatim(@"?");
}

// Localized, final text (marked verbatim so no helper looks it up again).
static NSString *wqp_type_name(HDPType t)
{
    return HDVerbatim(HDLocalized(wqp_type_key(t)));
}

static NSString *wqp_hex(NSData *data, NSUInteger max)
{
    const uint8_t *b = data.bytes;
    NSUInteger n = MIN(data.length, max);
    NSMutableString *s = [NSMutableString stringWithCapacity:n * 3];
    for (NSUInteger i = 0; i < n; i++) [s appendFormat:i ? @" %02x" : @"%02x", b[i]];
    if (data.length > max) [s appendString:@" …"];
    return s;
}

static NSString *wqp_summary(id v)
{
    switch (wqp_type(v)) {
        case HDPTypeString: return [v length] ? HDPBoundedStringPreview(v) : HDLocalized(@"(empty)");
        case HDPTypeInteger: case HDPTypeReal: return [v stringValue];
        case HDPTypeBoolean: return [v boolValue] ? HDLocalized(@"YES") : HDLocalized(@"NO");
        case HDPTypeDate: return HDPDateText(v);
        case HDPTypeData: return HDLocalizedFormat(@"%lu bytes · %@", (unsigned long)[v length], wqp_hex(v, 24));
        case HDPTypeDictionary: return HDLocalizedFormat(@"%lu keys", (unsigned long)[v count]);
        case HDPTypeArray: return HDLocalizedFormat(@"%lu items", (unsigned long)[v count]);
        case HDPTypeUID: return HDLocalized(@"keyed-archive reference");
        case HDPTypeUnknown: return HDPBoundedStringPreview([v description]);
    }
    return @"";
}

static NSString *wqp_scalar_text(id value, HDPType t)
{
    if (t == HDPTypeData) return wqp_hex(value, HDPMaxDataBytes);
    if (t == HDPTypeDate) return HDPDateText(value);
    if ([value isKindOfClass:NSString.class]) return value;
    if ([value isKindOfClass:NSNumber.class]) return [value stringValue];
    return @"";
}

static id wqp_default(HDPType t)
{
    switch (t) {
        case HDPTypeString: return @"";
        case HDPTypeInteger: return @0;
        case HDPTypeReal: return @0.0;
        case HDPTypeBoolean: return @NO;
        // Whole seconds: an XML property list can't store a fraction.
        case HDPTypeDate: return [NSDate dateWithTimeIntervalSinceReferenceDate:floor(NSDate.date.timeIntervalSinceReferenceDate)];
        case HDPTypeData: return [NSData data];
        case HDPTypeDictionary: return [NSMutableDictionary dictionary];
        case HDPTypeArray: return [NSMutableArray array];
        case HDPTypeUID: return @"";
        case HDPTypeUnknown: return @"";
    }
    return @"";
}

static void wqp_alert(UIViewController *host, NSString *title, NSString *message)
{
    UIAlertController *a = hd_alert_controller(title, message, UIAlertControllerStyleAlert);
    [a addAction:hd_alert_action(@"OK", UIAlertActionStyleDefault, nil)];
    [host presentViewController:a animated:YES completion:nil];
}

#pragma mark - Document

@interface HDPlistDocument : NSObject
@property (nonatomic, copy) NSString *path;
@property (nonatomic, strong) id root;
@property (nonatomic) NSPropertyListFormat format;
@property (nonatomic) BOOL readOnly;
@property (nonatomic, strong) HDEditState *edit;
@property (nonatomic, strong) NSDictionary<NSString *, NSNumber *> *version;
@end

@implementation HDPlistDocument
@end

#pragma mark - Editor

@interface HDPlistEditorViewController ()
@property (nonatomic, strong) HDPlistDocument *doc;
@property (nonatomic, strong) id container;   // NSMutableDictionary or NSMutableArray
@property (nonatomic, copy) NSArray *keys;    // sorted keys (dictionary) or nil (array)
@property (nonatomic, copy) NSString *status; // loading / error text
@property (nonatomic) BOOL isRoot;
@end

@implementation HDPlistEditorViewController {
    NSArray *_sortedKeyCache;
    BOOL _keysDirty;
}

- (instancetype)initWithPath:(NSString *)path readOnly:(BOOL)readOnly
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _doc = [HDPlistDocument new];
        _doc.path = path;
        _doc.readOnly = readOnly;
        _doc.edit = [HDEditState new];
        _isRoot = YES;
        _status = HDLocalized(@"Loading…");
        self.title = path.lastPathComponent;
    }
    return self;
}

- (instancetype)initWithDocument:(HDPlistDocument *)doc container:(id)container title:(NSString *)title
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _doc = doc;
        _container = container;
        self.title = title;
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    __weak typeof(self) weakSelf = self;
    if (self.isRoot) {
        self.navigationItem.backAction = [UIAction actionWithHandler:^(UIAction *__unused a) { [weakSelf leave]; }];
        [self load];
    } else {
        self.navigationItem.backAction = [UIAction actionWithHandler:^(UIAction *__unused a) {
            if ([weakSelf blockWhileSaving]) return;
            [weakSelf.navigationController popViewControllerAnimated:YES];
        }];
    }
    [self updateBar];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self refresh];
}

- (void)load
{
    NSString *path = self.doc.path;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *error = nil;
        NSDictionary *__unused before = hd_file_version(path);
        // One byte over the limit: a larger file is refused, not read in
        // part (a valid XML prefix would parse and later overwrite it; DR-39).
        NSData *data = hd_read(path, HDPMaxSerializedBytes + 1, &error);
        if (data.length > HDPMaxSerializedBytes) {
            data = nil;
            error = HDLocalizedFormat(@"The property list is too large to edit (maximum %lu MiB).", (unsigned long)(HDPMaxSerializedBytes / (1024 * 1024)));
        }
        NSDictionary *version = hd_file_version(path);
        if (data && (!before || ![before isEqualToDictionary:version])) {
            data = nil;
            error = HDLocalized(@"The file changed while it was being read. Open it again.");
        }
        NSPropertyListFormat format = NSPropertyListBinaryFormat_v1_0;
        NSError *parseError = nil;
        id root = data ? [NSPropertyListSerialization propertyListWithData:data
                                                                  options:NSPropertyListMutableContainersAndLeaves
                                                                   format:&format error:&parseError] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            self.doc.version = version;
            if (!root) {
                self.status = data ? HDLocalizedFormat(@"Not a property list: %@", parseError.localizedDescription)
                                   : (hd_permission_hint(path, NO) ?: HDLocalizedFormat(@"Cannot read this file: %@", error));
            } else if (![root isKindOfClass:NSMutableDictionary.class] && ![root isKindOfClass:NSMutableArray.class]) {
                // A plist whose root is a single value: wrap it for display only.
                self.doc.format = format;
                self.doc.root = root;
                self.doc.readOnly = YES;
                self.container = [NSMutableArray arrayWithObject:root];
                self.status = nil;
            } else {
                if (hd_permission_hint(path, YES)) self.doc.readOnly = YES;   // readable, but only the owner may write
                if (!HDPlistFormatIsWritable(format)) self.doc.readOnly = YES; // OpenStep/unknown format
                self.doc.root = root;
                self.doc.format = format;
                self.container = root;
                self.status = nil;
            }
            [self refresh];
        });
    });
}

- (void)refresh
{
    if ([self.container isKindOfClass:NSDictionary.class]) {
        if (!_sortedKeyCache || _keysDirty) {
            _sortedKeyCache = [[self.container allKeys] sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
            _keysDirty = NO;
        }
        self.keys = _sortedKeyCache;
    } else {
        self.keys = nil;
        _sortedKeyCache = nil;
        _keysDirty = NO;
    }
    [self updateBar];
    [self.tableView reloadData];
}

- (BOOL)isArray
{
    return [self.container isKindOfClass:NSArray.class];
}

- (void)updateBar
{
    NSMutableArray *items = [NSMutableArray array];
    if (!self.doc.readOnly && self.container) {
        UIBarButtonItem *save = [[UIBarButtonItem alloc] initWithTitle:HDLocalizedNullable(@"Save") style:hd_primary_button_style()
                                                                target:self action:@selector(save)];
        save.enabled = self.doc.edit.dirty && !self.doc.edit.saving;
        [items addObject:save];
        UIBarButtonItem *add = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                                              target:self action:@selector(add)];
        add.enabled = !self.doc.edit.saving;
        [items addObject:add];
    }
    NSMutableArray *menu = [NSMutableArray array];
    __weak typeof(self) weakSelf = self;
    if (self.isArray && !self.doc.readOnly && !self.doc.edit.saving && self.container) {
        [menu addObject:[UIAction actionWithTitle:HDLocalizedNullable(self.tableView.editing ? @"Done Reordering" : @"Reorder Items")
                                            image:[UIImage systemImageNamed:@"arrow.up.arrow.down"] identifier:nil
                                          handler:^(UIAction *__unused a) {
            [weakSelf.tableView setEditing:!weakSelf.tableView.editing animated:YES];
            [weakSelf updateBar];
        }]];
    }
    if (self.openAsText) [menu addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Open as XML Text") image:[UIImage systemImageNamed:@"doc.plaintext"]
                                                         identifier:nil handler:^(UIAction *__unused a) { [weakSelf leaveThen:weakSelf.openAsText]; }]];
    if (self.openAsHex) [menu addObject:[UIAction actionWithTitle:HDLocalizedNullable(@"Open in Hex Viewer") image:[UIImage systemImageNamed:@"number"]
                                                        identifier:nil handler:^(UIAction *__unused a) { [weakSelf leaveThen:weakSelf.openAsHex]; }]];
    if (menu.count)
        [items addObject:[[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"]
                                                           menu:[UIMenu menuWithChildren:menu]]];
    self.navigationItem.rightBarButtonItems = items;
}

#pragma mark Leaving and saving

- (BOOL)hd_needsLeaveConfirmation
{
    // Ordinary dirty child navigation keeps the shared edits, but no editor
    // may leave while the shared document is being written.
    return self.doc.edit.saving || (self.isRoot && self.doc.edit.dirty);
}

- (void)leave
{
    [self leaveThen:nil];
}

- (BOOL)blockWhileSaving
{
    if (!self.doc.edit.saving) return NO;
    wqp_alert(self, @"Save in progress", @"Wait for the current save to finish before leaving or making more changes.");
    return YES;
}

// Asks before throwing away unsaved changes, then pops to the folder and runs `then`.
- (void)leaveThen:(void (^)(void))then
{
    if ([self blockWhileSaving]) return;
    UINavigationController *nav = self.navigationController;
    NSUInteger rootIndex = [nav.viewControllers indexOfObjectPassingTest:^BOOL(UIViewController *vc, NSUInteger __unused i, BOOL *__unused stop) {
        return [vc isKindOfClass:HDPlistEditorViewController.class] && ((HDPlistEditorViewController *)vc).isRoot &&
               ((HDPlistEditorViewController *)vc).doc == self.doc;
    }];
    void (^go)(void) = ^{
        if (rootIndex != NSNotFound && rootIndex > 0)
            [nav popToViewController:nav.viewControllers[rootIndex - 1] animated:then == nil];
        if (then) then();
    };
    [self discardIfConfirmedThen:go];
}

// Runs `proceed` at once without unsaved edits, else after the user agreed
// to throw them away.
- (void)discardIfConfirmedThen:(void (^)(void))proceed
{
    if (!self.doc.edit.dirty) { proceed(); return; }
    UIAlertController *a = hd_alert_controller(@"Discard changes?", @"Your edits to this property list have not been saved.", UIAlertControllerStyleAlert);
    [a addAction:hd_alert_action(@"Keep Editing", UIAlertActionStyleCancel, nil)];
    [a addAction:hd_alert_action(@"Discard", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused x) {
        [self.doc.edit discard];
        proceed();
    })];
    [self presentViewController:a animated:YES completion:nil];
}

// Home button: ask before throwing away unsaved changes.
- (void)confirmLeaveThen:(void (^)(void))proceed
{
    if ([self blockWhileSaving]) return;
    [self discardIfConfirmedThen:proceed];
}

- (void)save
{
    if ([self blockWhileSaving] || self.doc.readOnly || !self.doc.edit.dirty) return;
    HDPlistDocument *doc = self.doc;
    if (!HDPlistFormatIsWritable(doc.format)) {
        wqp_alert(self, @"Read-only format", @"This property list uses an OpenStep/unknown format that cannot be saved by the editor. Use Open as XML Text and choose a supported format explicitly.");
        return;
    }
    if (!doc.version) {
        wqp_alert(self, @"Cannot save safely", @"The current file version is unavailable. Reopen the file before saving again.");
        return;
    }
    NSString *fmt = HDLocalized(HDPlistFormatName(doc.format));
    UIAlertController *a = hd_alert_controller(@"Save changes?", HDVerbatim(HDLocalizedFormat(@"%@ is overwritten in place (%@ format). The current version is backed up first.", doc.path, fmt)), UIAlertControllerStyleAlert);
    [a addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [a addAction:hd_alert_action(@"Save", UIAlertActionStyleDestructive, ^(UIAlertAction *__unused x) {
        NSUInteger savedRevision = [doc.edit beginSave];
        NSDictionary *expectedVersion = [doc.version copy];
        NSString *path = [doc.path copy];
        NSPropertyListFormat format = doc.format;
        id root = doc.root;
        UINavigationController *navigationController = self.navigationController;
        __weak HDPlistEditorViewController *weakSelf = self;
        [self refresh];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSError *serializationError = nil;
            NSString *writeError = nil;
            BOOL ok = NO;
            NSDictionary *savedVersion = nil;
            NSString *copyError = nil;
            id snapshot = HDPlistImmutableCopy(root, &copyError);
            NSData *data = snapshot ? [NSPropertyListSerialization dataWithPropertyList:snapshot
                                                                                     format:format
                                                                                    options:0
                                                                                      error:&serializationError] : nil;
            if (!snapshot) {
                writeError = copyError ?: HDLocalized(@"The edited property list contains an unsupported value.");
            } else if (format == NSPropertyListXMLFormat_v1_0 && HDPHasFractionalDate(snapshot)) {
                writeError = HDLocalized(@"This XML property list can only store dates to the second, and a date here has a fraction of a second. Remove the fraction from the date, then save again. Nothing was saved.");
            } else if (!data) {
                writeError = serializationError.localizedDescription ?: HDLocalized(@"The edited property list is not valid.");
            } else if (!HDPSerializedDataWithinLimit(data)) {
                writeError = HDLocalizedFormat(@"The serialized property list is too large (maximum %lu MiB).", (unsigned long)(HDPMaxSerializedBytes / (1024 * 1024)));
            } else {
                NSError *validationError = nil;
                id check = [NSPropertyListSerialization propertyListWithData:data
                                                                        options:NSPropertyListImmutable
                                                                         format:NULL
                                                                          error:&validationError];
                if (!check) {
                    writeError = validationError.localizedDescription ?: HDLocalized(@"The serialized property list could not be validated.");
                } else {
                    ok = hd_write_if_unchanged_get_version(path, data, expectedVersion, &savedVersion, &writeError);
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                [doc.edit finishSave:ok revision:savedRevision];
                // Returned while the saved bytes were verified on the locked
                // descriptor; a later external change is rejected next save.
                if (ok) doc.version = savedVersion;

                HDPlistEditorViewController *origin = weakSelf;
                UINavigationController *nav = navigationController ?: origin.navigationController;
                HDPlistEditorViewController *visible = nil;
                for (UIViewController *controller in nav.viewControllers) {
                    if (![controller isKindOfClass:HDPlistEditorViewController.class]) continue;
                    HDPlistEditorViewController *editor = (HDPlistEditorViewController *)controller;
                    if (editor.doc != doc) continue;
                    [editor refresh];
                    if (controller == nav.visibleViewController) visible = editor;
                }
                if (!visible && origin.doc == doc) {
                    [origin refresh];
                    if (origin.viewIfLoaded.window) visible = origin;
                }
                if (!ok && visible.viewIfLoaded.window) {
                    NSString *hint = hd_permission_hint(path, YES);
                    NSString *reason = hint ?: writeError;
                    wqp_alert(visible, @"Save failed", reason ? HDVerbatim(reason) : @"Unknown error");
                }
            });
        });
    })];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)changed
{
    if (self.doc.readOnly || self.doc.edit.saving) return;
    // Callers have already changed the data. Record it even during a save: the
    // newer revision keeps the document dirty when that save finishes. The
    // guard above also protects stale UI callbacks from changing readonly or
    // frozen documents.
    _keysDirty = YES;
    [self.doc.edit noteChange];
    [self refresh];
}

#pragma mark Table

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return self.status ? 0 : (NSInteger)[self.container count];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    if (self.status) return self.status;
    if (!self.isRoot) return nil;
    NSString *fmt = HDLocalized(HDPlistFormatName(self.doc.format));
    if (self.doc.readOnly) {
        NSString *reason = HDPlistFormatIsWritable(self.doc.format) ? HDLocalized(@"read only") : HDLocalized(@"read only · writing is not supported");
        return HDLocalizedFormat(@"%@ property list · %@", fmt, reason);
    }
    return HDLocalizedFormat(@"%@ property list. Tap a value to edit it, swipe to delete or rename, + to add.", fmt);
}

- (id)keyAt:(NSInteger)row
{
    return self.isArray ? @(row) : self.keys[(NSUInteger)row];
}

- (id)valueAt:(NSInteger)row
{
    return self.isArray ? self.container[(NSUInteger)row] : self.container[self.keys[(NSUInteger)row]];
}

- (void)setValue:(id)value at:(NSInteger)row
{
    if (self.doc.readOnly || self.doc.edit.saving) return;
    if (self.isArray) self.container[(NSUInteger)row] = value;
    else self.container[self.keys[(NSUInteger)row]] = value;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"plist"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"plist"];
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    UIListContentConfiguration *c = [UIListContentConfiguration subtitleCellConfiguration];
    id value = [self valueAt:indexPath.row];
    HDPType t = wqp_type(value);
    c.text = self.isArray ? HDLocalizedFormat(@"Item %ld", (long)indexPath.row) : [self keyAt:indexPath.row];
    c.secondaryText = HDLocalizedFormat(@"%@ · %@", wqp_type_name(t), wqp_summary(value));
    c.secondaryTextProperties.numberOfLines = 3;
    c.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    if (t == HDPTypeDictionary || t == HDPTypeArray) {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if (t == HDPTypeBoolean) {
        UISwitch *sw = [UISwitch new];
        sw.on = [value boolValue];
        sw.enabled = !self.doc.readOnly && !self.doc.edit.saving;
        sw.tag = indexPath.row;
        [sw addTarget:self action:@selector(boolChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    cell.contentConfiguration = c;
    return cell;
}

- (void)boolChanged:(UISwitch *)sw
{
    if (self.doc.readOnly || self.doc.edit.saving) {
        sw.on = [[self valueAt:sw.tag] boolValue];
        return;
    }
    [self setValue:@(sw.on) at:sw.tag];
    [self changed];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.doc.edit.saving) return;
    id value = [self valueAt:indexPath.row];
    HDPType t = wqp_type(value);
    // A raw plist key or an already rendered "Item n": shown as is, never
    // looked up as a localization key.
    NSString *name = HDVerbatim(self.isArray ? HDLocalizedFormat(@"Item %ld", (long)indexPath.row) : [self keyAt:indexPath.row]);
    if (t == HDPTypeDictionary || t == HDPTypeArray) {
        HDPlistEditorViewController *child = [[HDPlistEditorViewController alloc] initWithDocument:self.doc container:value title:name];
        [self.navigationController pushViewController:child animated:YES];
        return;
    }
    if (t == HDPTypeUID) {
        wqp_alert(self, @"Reference value", @"Keyed-archive references are read-only in this editor. Edit the archived data through its owning key instead.");
        return;
    }
    if (t == HDPTypeBoolean || self.doc.readOnly || self.doc.edit.saving) return;
    NSInteger row = indexPath.row;
    [self editValueOfType:t current:value title:name done:^(id newValue) {
        [self setValue:newValue at:row];
        [self changed];
    }];
}

// Asks for a scalar value of type `t`; `done` gets the parsed value.
- (void)editValueOfType:(HDPType)t current:(id)current title:(NSString *)title done:(void (^)(id value))done
{
    if (self.doc.readOnly || self.doc.edit.saving) return;
    if (t == HDPTypeUID) return;
    if (t == HDPTypeData && [current length] > HDPMaxDataBytes) {
        wqp_alert(self, @"Too large to edit here", @"Data over 4 KB can't be edited in this editor.");
        return;
    }
    if (t == HDPTypeString && [current length] > HDPMaxStringInputCharacters) {
        wqp_alert(self, @"Too large to edit here", @"Strings over 64 KB can't be edited in this editor.");
        return;
    }
    NSString *hint = nil;
    switch (t) {
        case HDPTypeInteger: hint = HDLocalized(@"Whole number"); break;
        case HDPTypeReal: hint = HDLocalized(@"Number"); break;
        case HDPTypeDate: hint = HDLocalized(@"ISO 8601, e.g. 2026-11-09T15:00:00Z"); break;
        case HDPTypeData: hint = HDLocalized(@"Hex bytes, e.g. 01 ab ff"); break;
        default: break;
    }
    UIAlertController *a = hd_alert_controller(title, HDVerbatim([wqp_type_name(t) stringByAppendingString:hint ? [@" · " stringByAppendingString:hint] : @""]), UIAlertControllerStyleAlert);
    NSString *initialText = wqp_scalar_text(current, t);
    [a addTextFieldWithConfigurationHandler:^(UITextField *f) {
        f.text = initialText;
        f.autocapitalizationType = UITextAutocapitalizationTypeNone;
        f.autocorrectionType = UITextAutocorrectionTypeNo;
        f.clearButtonMode = UITextFieldViewModeAlways;
        if (t == HDPTypeInteger) f.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
        // Not the decimal pad: it has no minus and no "e".
        if (t == HDPTypeReal) f.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
    }];
    [a addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    __weak UIAlertController *weakAlert = a;   // the action belongs to the alert
    [a addAction:hd_alert_action(@"Set", UIAlertActionStyleDefault, ^(UIAlertAction *__unused x) {
        NSString *text = weakAlert.textFields.firstObject.text ?: @"";
        id value = nil;
        if (t != HDPTypeData && !HDPStringInputWithinLimit(text)) {
            wqp_alert(self, @"Value too large", @"Scalar values are limited to 64 KB in this editor.");
            return;
        }
        if (t == HDPTypeData && !HDPDataInputWithinLimit(text)) {
            wqp_alert(self, @"Value too large", @"Hex input is limited to 16 KB in this editor.");
            return;
        }
        // Unchanged text keeps the original value exactly (sub-millisecond
        // date precision, integer representation, data bytes).
        if (current && [text isEqualToString:initialText]) { done(current); return; }
        switch (t) {
            case HDPTypeString: value = text; break;
            case HDPTypeInteger: value = HDPParseInteger(text); break;   // rejects overflow, keeps unsigned 64-bit
            case HDPTypeReal: value = HDPParseReal(text); break;   // accepts "1,5"; rejects 1e999
            case HDPTypeDate: value = HDPParseDate(text); break;
            case HDPTypeData: {
                NSData *data = HDParseHex(text, YES);
                if (data.length > HDPMaxDataBytes) {
                    wqp_alert(self, @"Value too large", @"Data values are limited to 4 KB in this editor.");
                    return;
                }
                value = data;
                break;
            }
            default: break;
        }
        if (!value) { wqp_alert(self, @"Not a valid value", HDVerbatim(HDLocalizedFormat(@"Expected: %@", hint ?: wqp_type_name(t)))); return; }
        done(value);
    })];
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark Adding, deleting, renaming, moving

- (void)add
{
    if (self.doc.readOnly || self.doc.edit.saving) return;
    UIAlertController *sheet = hd_alert_controller(@"Add", @"Type of the new value", UIAlertControllerStyleActionSheet);
    for (HDPType t = HDPTypeString; t <= HDPTypeArray; t++) {
        [sheet addAction:hd_alert_action(wqp_type_key(t), UIAlertActionStyleDefault, ^(UIAlertAction *__unused x) {
            [self addValueOfType:t];
        })];
    }
    [sheet addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    sheet.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItems.count > 1
        ? self.navigationItem.rightBarButtonItems[1] : self.navigationItem.rightBarButtonItems.firstObject;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)addValueOfType:(HDPType)t
{
    if (self.doc.readOnly || self.doc.edit.saving) return;
    void (^insert)(NSString *key) = ^(NSString *key) {
        if (self.doc.readOnly || self.doc.edit.saving) return;
        id value = wqp_default(t);
        void (^put)(id) = ^(id v) {
            if (self.doc.readOnly || self.doc.edit.saving) return;
            if (self.isArray) {
                [self.container addObject:v];
            } else {
                if (!key.length) return;  // dictionary insertion always has a validated key
                NSMutableDictionary *dictionary = self.container;
                dictionary[key] = v;
            }
            [self changed];
        };
        if (t == HDPTypeDictionary || t == HDPTypeArray || t == HDPTypeBoolean) { put(value); return; }
        [self editValueOfType:t current:value title:key ? HDVerbatim(key) : @"New Item" done:put];
    };
    if (self.isArray) { insert(nil); return; }
    [self askKey:nil title:@"Key" done:insert];
}

- (void)askKey:(NSString *)current title:(NSString *)title done:(void (^)(NSString *key))done
{
    if (self.doc.readOnly || self.doc.edit.saving) return;
    UIAlertController *a = hd_alert_controller(title, nil, UIAlertControllerStyleAlert);
    [a addTextFieldWithConfigurationHandler:^(UITextField *f) {
        f.text = current;
        f.placeholder = HDLocalizedNullable(@"Key");
        f.autocapitalizationType = UITextAutocapitalizationTypeNone;
        f.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [a addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    [a addAction:hd_alert_action(@"OK", UIAlertActionStyleDefault, ^(UIAlertAction *__unused x) {
        NSString *key = a.textFields.firstObject.text ?: @"";
        if (key.length == 0) return;
        if (![key isEqualToString:current] && self.container[key]) {
            wqp_alert(self, @"Key exists", HDVerbatim(HDLocalizedFormat(@"There is already a key named \"%@\".", key)));
            return;
        }
        done(key);
    })];
    [self presentViewController:a animated:YES completion:nil];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
{
    if (self.doc.readOnly || self.doc.edit.saving) return nil;
    NSInteger row = indexPath.row;
    UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:HDLocalizedNullable(@"Delete")
        handler:^(UIContextualAction *__unused action, UIView *__unused view, void (^completion)(BOOL)) {
        if (self.doc.readOnly || self.doc.edit.saving) { completion(NO); return; }
        if (self.isArray) [self.container removeObjectAtIndex:(NSUInteger)row];
        else [self.container removeObjectForKey:self.keys[(NSUInteger)row]];
        [self changed];
        completion(YES);
    }];
    if (self.isArray) return [UISwipeActionsConfiguration configurationWithActions:@[del]];
    UIContextualAction *rename = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:HDLocalizedNullable(@"Rename")
        handler:^(UIContextualAction *__unused action, UIView *__unused view, void (^completion)(BOOL)) {
        if (self.doc.readOnly || self.doc.edit.saving) { completion(NO); return; }
        NSString *old = self.keys[(NSUInteger)row];
        [self askKey:old title:@"Rename Key" done:^(NSString *key) {
            if (self.doc.readOnly || self.doc.edit.saving) return;
            if ([key isEqualToString:old]) return;
            id v = self.container[old];
            [self.container removeObjectForKey:old];
            self.container[key] = v;
            [self changed];
        }];
        completion(YES);
    }];
    return [UISwipeActionsConfiguration configurationWithActions:@[del, rename]];
}

- (BOOL)tableView:(UITableView *)tableView canMoveRowAtIndexPath:(NSIndexPath *)indexPath
{
    return self.isArray && !self.doc.readOnly && !self.doc.edit.saving;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath
{
    return UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)tableView shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)indexPath
{
    return NO;
}

- (void)tableView:(UITableView *)tableView moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to
{
    if (self.doc.readOnly || self.doc.edit.saving) return;
    id v = self.container[(NSUInteger)from.row];
    [self.container removeObjectAtIndex:(NSUInteger)from.row];
    [self.container insertObject:v atIndex:(NSUInteger)to.row];
    [self.doc.edit noteChange];
    dispatch_async(dispatch_get_main_queue(), ^{ [self refresh]; });
}

@end
