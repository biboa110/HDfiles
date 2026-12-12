//
//  HDTheme.m
//  HD Files
//

#import "HDTheme.h"
#import "HDUI.h"
#import "HDAccess.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

NSString *const HDThemeChangedNotification = @"HDPrismBackgroundChanged";   // the backdrop listens to it
NSString *const HDThemeDefault = @"default";
NSString *const HDThemeCustomColor = @"color";

static NSString *const kHDThemePref = @"HDTheme";
static const NSUInteger kHDThemeMaxBytes = 64 * 1024;

@implementation HDThemeAppearance
@end

@interface HDTheme ()
@property (nonatomic, copy, readwrite) NSString *identifier, *name;
@property (nonatomic, copy, readwrite, nullable) NSString *author;
@property (nonatomic, readwrite) BOOL builtIn;
@property (nonatomic, copy, readwrite, nullable) NSDictionary<NSString *, NSArray<UIColor *> *> *tiles;
@property (nonatomic, strong) HDThemeAppearance *dark, *light;
@end

@implementation HDTheme
- (HDThemeAppearance *)appearanceDark:(BOOL)dark
{
    return dark ? self.dark : self.light;
}
@end

#pragma mark Parsing

static UIColor *HDThemeColor(id value)
{
    if (![value isKindOfClass:NSString.class]) return nil;
    NSString *hex = [(NSString *)value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (![hex hasPrefix:@"#"] || (hex.length != 7 && hex.length != 9)) return nil;
    unsigned long long n = 0;
    NSScanner *scanner = [NSScanner scannerWithString:[hex substringFromIndex:1]];
    if (![scanner scanHexLongLong:&n] || !scanner.isAtEnd) return nil;
    if (hex.length == 7) n = (n << 8) | 0xff;
    return [UIColor colorWithRed:((n >> 24) & 0xff) / 255.0 green:((n >> 16) & 0xff) / 255.0
                            blue:((n >> 8) & 0xff) / 255.0 alpha:(n & 0xff) / 255.0];
}

static NSString *HDThemeHex(UIColor *color)
{
    CGFloat r = 0, g = 0, b = 0, a = 0;
    [color getRed:&r green:&g blue:&b alpha:&a];
    int (^byte)(CGFloat) = ^int(CGFloat v) { return (int)lround(MIN(1, MAX(0, v)) * 255); };
    return a >= 0.999 ? [NSString stringWithFormat:@"#%02X%02X%02X", byte(r), byte(g), byte(b)]
                      : [NSString stringWithFormat:@"#%02X%02X%02X%02X", byte(r), byte(g), byte(b), byte(a)];
}

static HDThemeAppearance *HDThemeParseAppearance(id raw, NSString *which, NSString **error)
{
    if (![raw isKindOfClass:NSDictionary.class]) {
        *error = HDLocalizedFormat(@"“%@” must be an object.", which);
        return nil;
    }
    NSDictionary *dict = raw;
    HDThemeAppearance *a = [HDThemeAppearance new];
    id background = dict[@"background"];
    NSArray *stops = [background isKindOfClass:NSArray.class] ? background : (background ? @[background] : @[]);
    if (stops.count < 1 || stops.count > 2) {
        *error = HDLocalizedFormat(@"“%@” needs a background: one color or two.", which);
        return nil;
    }
    a.baseTop = HDThemeColor(stops.firstObject);
    a.baseBottom = HDThemeColor(stops.lastObject);
    NSMutableArray<UIColor *> *glows = [NSMutableArray new];
    id rawGlows = dict[@"glows"] ?: @[];
    if (![rawGlows isKindOfClass:NSArray.class] || [rawGlows count] > 4) {
        *error = HDLocalizedFormat(@"“%@”: glows must be a list of up to four colors.", which);
        return nil;
    }
    for (id g in rawGlows) {
        UIColor *c = HDThemeColor(g);
        if (!c) { *error = HDLocalizedFormat(@"“%@”: not a color: %@", which, g); return nil; }
        [glows addObject:c];
    }
    a.glows = glows;
    if (!a.baseTop || !a.baseBottom) {
        *error = HDLocalizedFormat(@"“%@”: not a color: %@", which, stops.firstObject);
        return nil;
    }
    for (NSString *key in @[@"accent", @"card", @"plain"]) {
        if (!dict[key]) continue;
        UIColor *c = HDThemeColor(dict[key]);
        if (!c) { *error = HDLocalizedFormat(@"“%@”: not a color: %@", which, dict[key]); return nil; }
        [a setValue:c forKey:key];
    }
    return a;
}

static NSString *HDThemeIdentifier(NSString *name)
{
    NSMutableString *id_ = [NSMutableString new];
    for (NSUInteger i = 0; i < name.length; i++) {
        unichar c = [name characterAtIndex:i];
        if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) [id_ appendFormat:@"%C", c];
        else if (c >= 'A' && c <= 'Z') [id_ appendFormat:@"%C", (unichar)(c + 32)];
        else if (id_.length && ![id_ hasSuffix:@"-"]) [id_ appendString:@"-"];
    }
    while ([id_ hasSuffix:@"-"]) [id_ deleteCharactersInRange:NSMakeRange(id_.length - 1, 1)];
    // "Default" and "Color" are the built-in choices' ids: a theme file with
    // such a name would be saved and listed but could never be the active one.
    if ([id_ isEqualToString:HDThemeDefault] || [id_ isEqualToString:HDThemeCustomColor]) [id_ appendString:@"-theme"];
    // Names in other scripts: a stable id from the name's hash.
    return id_.length ? id_ : [NSString stringWithFormat:@"theme-%lx", (unsigned long)name.hash];
}

HDTheme *hd_theme_parse(NSData *data, NSString **errorText)
{
    NSString *error = nil;
    HDTheme *theme = nil;
    do {
        if (data.length > kHDThemeMaxBytes) { error = HDLocalized(@"The file is too large for a theme (64 KB at most)."); break; }
        id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (![json isKindOfClass:NSDictionary.class]) { error = HDLocalized(@"Not a theme file: it must be a JSON object."); break; }
        NSString *name = [json[@"name"] isKindOfClass:NSString.class]
            ? [json[@"name"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : nil;
        if (name.length < 1 || name.length > 40) { error = HDLocalized(@"The theme needs a name (1 to 40 characters)."); break; }
        NSString *author = [json[@"author"] isKindOfClass:NSString.class] ? json[@"author"] : nil;
        if (author.length > 60) author = [author substringToIndex:60];
        HDThemeAppearance *dark = json[@"dark"] ? HDThemeParseAppearance(json[@"dark"], @"dark", &error) : nil;
        if (error) break;
        HDThemeAppearance *light = json[@"light"] ? HDThemeParseAppearance(json[@"light"], @"light", &error) : nil;
        if (error) break;
        if (!dark && !light) { error = HDLocalized(@"The theme needs “dark” or “light” colors."); break; }
        NSMutableDictionary<NSString *, NSArray<UIColor *> *> *tiles = nil;
        id rawTiles = json[@"tiles"];
        if (rawTiles && ![rawTiles isKindOfClass:NSDictionary.class]) { error = HDLocalizedFormat(@"“%@” must be an object.", @"tiles"); break; }
        for (NSString *tone in rawTiles) {
            if (![tone isKindOfClass:NSString.class]) continue;
            id value = rawTiles[tone];
            NSArray *stops = [value isKindOfClass:NSArray.class] ? value : @[value];
            UIColor *top = stops.count >= 1 && stops.count <= 2 ? HDThemeColor(stops.firstObject) : nil;
            UIColor *bottom = top ? HDThemeColor(stops.lastObject) : nil;
            if (!top || !bottom) { error = HDLocalizedFormat(@"“%@”: not a color: %@", @"tiles", stops.firstObject ?: tone); break; }
            if (!tiles) tiles = [NSMutableDictionary new];
            tiles[tone.lowercaseString] = @[top, bottom];
        }
        if (error) break;
        theme = [HDTheme new];
        theme.name = name;
        theme.author = author.length ? author : nil;
        theme.identifier = HDThemeIdentifier(name);
        theme.dark = dark ?: light;
        theme.light = light ?: dark;
        theme.tiles = tiles;
    } while (0);
    if (errorText) *errorText = error;
    return theme;
}

#pragma mark Storage

static NSString *HDThemeDirectory(void)
{
    NSString *base = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [base stringByAppendingPathComponent:@"Themes"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static HDTheme *gActiveTheme;
static NSString *gActiveThemeID;

static void HDThemeChanged(void)
{
    @synchronized (HDTheme.class) { gActiveTheme = nil; gActiveThemeID = nil; }
    [NSNotificationCenter.defaultCenter postNotificationName:HDThemeChangedNotification object:nil];
}

static NSString *HDThemeBundleDirectory(void)
{
    return [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"Themes"];
}

// The file behind an identifier: imported first, else built in.
static NSString *HDThemePath(NSString *identifier, BOOL *builtIn)
{
    NSString *name = [identifier stringByAppendingPathExtension:@"wqtheme"];
    NSString *imported = [HDThemeDirectory() stringByAppendingPathComponent:name];
    if ([NSFileManager.defaultManager fileExistsAtPath:imported]) { if (builtIn) *builtIn = NO; return imported; }
    NSString *bundled = [HDThemeBundleDirectory() stringByAppendingPathComponent:name];
    if ([NSFileManager.defaultManager fileExistsAtPath:bundled]) { if (builtIn) *builtIn = YES; return bundled; }
    return nil;
}

NSArray<HDTheme *> *hd_installed_themes(void)
{
    NSMutableDictionary<NSString *, HDTheme *> *byID = [NSMutableDictionary new];
    for (NSString *dir in @[HDThemeBundleDirectory(), HDThemeDirectory()]) {   // imported ones win
        BOOL bundled = [dir isEqualToString:HDThemeBundleDirectory()];
        for (NSString *file in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]) {
            if (![file.pathExtension isEqualToString:@"wqtheme"]) continue;
            HDTheme *theme = hd_theme_parse([NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:file]] ?: [NSData data], NULL);
            if (!theme) continue;
            theme.identifier = file.stringByDeletingPathExtension;
            theme.builtIn = bundled;
            byID[theme.identifier] = theme;
        }
    }
    NSMutableArray<HDTheme *> *themes = [byID.allValues mutableCopy];
    [themes sortUsingComparator:^NSComparisonResult(HDTheme *a, HDTheme *b) { return [a.name localizedStandardCompare:b.name]; }];
    return themes;
}

NSString *hd_active_theme_id(void)
{
    NSString *stored = [NSUserDefaults.standardUserDefaults stringForKey:kHDThemePref];
    if (stored.length) return stored;
    // Before themes: a picked Background Color meant this.
    return hd_prism_background_color() ? HDThemeCustomColor : HDThemeDefault;
}

HDTheme *hd_active_theme(void)
{
    NSString *identifier = hd_active_theme_id();
    if ([identifier isEqualToString:HDThemeDefault] || [identifier isEqualToString:HDThemeCustomColor]) return nil;
    @synchronized (HDTheme.class) {
        if (gActiveTheme && [gActiveThemeID isEqualToString:identifier]) return gActiveTheme;
    }
    BOOL builtIn = NO;
    NSString *path = HDThemePath(identifier, &builtIn);
    HDTheme *theme = path ? hd_theme_parse([NSData dataWithContentsOfFile:path] ?: [NSData data], NULL) : nil;
    theme.identifier = identifier;
    theme.builtIn = builtIn;
    @synchronized (HDTheme.class) { gActiveTheme = theme; gActiveThemeID = identifier; }
    return theme;   // nil when the file went missing: the default colors are used
}

void hd_set_active_theme_id(NSString *identifier)
{
    [NSUserDefaults.standardUserDefaults setObject:identifier forKey:kHDThemePref];
    HDThemeChanged();
}

HDTheme *hd_install_theme(NSURL *url, NSString **errorText)
{
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:url.path error:nil];
    NSData *data = [attributes fileSize] <= kHDThemeMaxBytes ? [NSData dataWithContentsOfURL:url] : [NSMutableData dataWithLength:kHDThemeMaxBytes + 1];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!data) {
        if (errorText) *errorText = HDLocalized(@"The file could not be read.");
        return nil;
    }
    HDTheme *theme = hd_theme_parse(data, errorText);
    if (!theme) return nil;
    NSString *path = [[HDThemeDirectory() stringByAppendingPathComponent:theme.identifier] stringByAppendingPathExtension:@"wqtheme"];
    if (![data writeToFile:path atomically:YES]) {
        if (errorText) *errorText = HDLocalized(@"The theme could not be saved.");
        return nil;
    }
    hd_log(@"theme: installed %@ (%@)", theme.name, theme.identifier);
    hd_set_active_theme_id(theme.identifier);
    return theme;
}

void hd_delete_theme(NSString *identifier)
{
    NSString *path = [[HDThemeDirectory() stringByAppendingPathComponent:identifier] stringByAppendingPathExtension:@"wqtheme"];
    [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    // A built-in theme of the same name takes its place again; otherwise
    // the active choice falls back to Default.
    if ([hd_active_theme_id() isEqualToString:identifier] && !HDThemePath(identifier, NULL)) hd_set_active_theme_id(HDThemeDefault);
    else HDThemeChanged();
}

NSURL *hd_theme_file(NSString *identifier)
{
    NSString *path = HDThemePath(identifier, NULL);
    return path ? [NSURL fileURLWithPath:path] : nil;
}

NSData *hd_theme_export_current(NSString *name)
{
    NSMutableDictionary *json = [@{@"name": name, @"author": @""} mutableCopy];
    for (NSNumber *dark in @[@YES, @NO]) {
        HDPrismPalette *p = hd_prism_palette(dark.boolValue);
        UITraitCollection *traits = [UITraitCollection traitCollectionWithUserInterfaceStyle:dark.boolValue ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight];
        NSMutableArray *glows = [NSMutableArray new];
        for (UIColor *g in p.glows) [glows addObject:HDThemeHex(g)];
        NSMutableDictionary *appearance = [@{@"background": @[HDThemeHex(p.baseTop), HDThemeHex(p.baseBottom)], @"glows": glows,
                                             @"accent": HDThemeHex([hd_theme_accent() resolvedColorWithTraitCollection:traits])} mutableCopy];
        UIColor *card = hd_theme_card();
        if (card) appearance[@"card"] = HDThemeHex([card resolvedColorWithTraitCollection:traits]);
        json[dark.boolValue ? @"dark" : @"light"] = appearance;
    }
    HDTheme *active = hd_active_theme();
    if (active.tiles.count) {
        NSMutableDictionary *tiles = [NSMutableDictionary new];
        [active.tiles enumerateKeysAndObjectsUsingBlock:^(NSString *tone, NSArray<UIColor *> *colors, BOOL *__unused stop) {
            tiles[tone] = @[HDThemeHex(colors[0]), HDThemeHex(colors[1])];
        }];
        json[@"tiles"] = tiles;
    }
    return [NSJSONSerialization dataWithJSONObject:json options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil] ?: [NSData data];
}

UIColor *hd_theme_accent(void)
{
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        HDTheme *theme = hd_active_theme();
        UIColor *accent = [theme appearanceDark:traits.userInterfaceStyle == UIUserInterfaceStyleDark].accent;
        return accent ?: [UIColor colorWithRed:0.37 green:0.50 blue:1.0 alpha:1.0];
    }];
}

NSArray<UIColor *> *hd_theme_tile_colors(NSString *tone)
{
    NSDictionary *tiles = hd_active_theme().tiles;
    return tiles[tone] ?: tiles[@"all"];
}

static NSString *const kHDColoredCardsOffPref = @"HDColoredCardsOff";

BOOL hd_colored_cards(void)
{
    return ![NSUserDefaults.standardUserDefaults boolForKey:kHDColoredCardsOffPref];
}

void hd_set_colored_cards(BOOL on)
{
    [NSUserDefaults.standardUserDefaults setBool:!on forKey:kHDColoredCardsOffPref];
    HDThemeChanged();
}

static NSString *const kHDCardColorPref = @"HDCardColor";

UIColor *hd_card_color(void)
{
    NSArray *rgb = [NSUserDefaults.standardUserDefaults arrayForKey:kHDCardColorPref];
    if (rgb.count != 3) return nil;
    for (id v in rgb) if (![v isKindOfClass:NSNumber.class]) return nil;
    return [UIColor colorWithRed:[rgb[0] doubleValue] green:[rgb[1] doubleValue] blue:[rgb[2] doubleValue] alpha:1];
}

void hd_set_card_color(UIColor *color)
{
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (color && [color getRed:&r green:&g blue:&b alpha:&a])
        [NSUserDefaults.standardUserDefaults setObject:@[@(MIN(1, MAX(0, r))), @(MIN(1, MAX(0, g))), @(MIN(1, MAX(0, b)))]
                                                forKey:kHDCardColorPref];
    else
        [NSUserDefaults.standardUserDefaults removeObjectForKey:kHDCardColorPref];
    HDThemeChanged();
}

UIColor *hd_theme_card(void)
{
    HDTheme *theme = hd_active_theme();
    if (!theme.dark.card && !theme.light.card) return nil;
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        UIColor *card = [theme appearanceDark:traits.userInterfaceStyle == UIUserInterfaceStyleDark].card;
        return card ?: [UIColor colorWithWhite:0.42 alpha:0.055];
    }];
}

#pragma mark - Settings → Theme

void hd_import_theme_url(UIViewController *host, NSURL *url)
{
    NSString *error = nil;
    HDTheme *theme = hd_install_theme(url, &error);
    if (!host) return;
    if (theme) hd_alert(host, @"Theme Installed", HDVerbatim(HDLocalizedFormat(@"“%@” is now the active theme. Change it in Settings → Theme.", theme.name)));
    else hd_alert(host, @"Not a Theme", HDVerbatim(error ?: @"?"));
}

typedef NS_ENUM(NSInteger, HDThemeSection) { HDThemeSectionThemes, HDThemeSectionPlain, HDThemeSectionActions, HDThemeSectionCount };

@interface HDThemeViewController : UITableViewController <UIDocumentPickerDelegate>
@end

@implementation HDThemeViewController {
    NSArray<HDTheme *> *_installed;
}

- (instancetype)init
{
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) self.title = HDLocalized(@"Theme");
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(reload) name:HDThemeChangedNotification object:nil];
    [self reload];
}

- (void)dealloc
{
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)reload
{
    _installed = hd_installed_themes();
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return HDThemeSectionCount; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    if (section == HDThemeSectionThemes) return 2 + (NSInteger)_installed.count;
    // Plain Background, Colored Cards, and while cards are colored: Card
    // Color, plus Use Icon Colors once one is picked. Or Import + Export.
    if (section == HDThemeSectionPlain) return !hd_colored_cards() ? 2 : hd_card_color() ? 4 : 3;
    return 2;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    if (section == HDThemeSectionThemes)
        return HDLocalized(@"Tap a theme to use it. Long-press or swipe a theme to share it, or to delete an imported one. Themes also color the Wi-Fi Sharing page.");
    if (section == HDThemeSectionPlain)
        return [NSString stringWithFormat:@"%@\n\n%@", HDLocalized(@"Plain Background: a plain black (or white) background instead of the colored one."),
                HDLocalized(@"Colored Cards: the cards on the start screen take on the color of their icon, or the one color picked under Card Color.")];
    return HDLocalized(@"A theme is a small .wqtheme file (JSON) with colors for dark and light mode. Export Current Colors gives you one to start from; the format is described in the README on GitHub. Open a .wqtheme file with HD Files to install it.");
}

- (NSString *)themeIDAtRow:(NSInteger)row
{
    if (row == 0) return HDThemeDefault;
    if (row == 1) return HDThemeCustomColor;
    return _installed[(NSUInteger)row - 2].identifier;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    UIListContentConfiguration *c = [UIListContentConfiguration subtitleCellConfiguration];
    if (indexPath.section == HDThemeSectionThemes) {
        NSString *identifier = [self themeIDAtRow:indexPath.row];
        BOOL active = [hd_active_theme_id() isEqualToString:identifier];
        c.image = [UIImage systemImageNamed:active ? @"checkmark.circle.fill" : @"circle"];
        c.imageProperties.tintColor = active ? hd_theme_accent() : UIColor.tertiaryLabelColor;
        if (indexPath.row == 0) {
            c.text = HDLocalized(@"Default");
        } else if (indexPath.row == 1) {
            c.text = HDLocalized(@"Custom Color");
            UIColorWell *well = [[UIColorWell alloc] initWithFrame:CGRectMake(0, 0, 32, 32)];
            well.supportsAlpha = NO;
            well.title = HDLocalized(@"Custom Color");
            well.selectedColor = hd_prism_background_color() ?: [UIColor colorWithRed:0.30 green:0.42 blue:0.95 alpha:1];
            [well addAction:[UIAction actionWithHandler:^(UIAction *action) {
                hd_set_prism_background_color(((UIColorWell *)action.sender).selectedColor);
                hd_set_active_theme_id(HDThemeCustomColor);
            }] forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = well;
        } else {
            HDTheme *theme = _installed[(NSUInteger)indexPath.row - 2];
            c.text = HDVerbatim(theme.name);
            c.secondaryText = theme.builtIn ? HDLocalized(@"Built in")
                : theme.author.length ? HDVerbatim(HDLocalizedFormat(@"by %@", theme.author)) : nil;
            // Swatches: its dark background and accent.
            HDThemeAppearance *dark = [theme appearanceDark:YES];
            UIView *swatch = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 44, 26)];
            swatch.layer.cornerRadius = 8;
            swatch.clipsToBounds = YES;
            CAGradientLayer *g = [CAGradientLayer layer];
            g.frame = swatch.bounds;
            NSMutableArray *colors = [NSMutableArray arrayWithObject:(id)dark.baseTop.CGColor];
            for (UIColor *glow in dark.glows) [colors addObject:(id)[glow colorWithAlphaComponent:1].CGColor];
            [colors addObject:(id)(dark.accent ?: dark.baseBottom).CGColor];
            g.colors = colors;
            g.startPoint = CGPointMake(0, 0.5);
            g.endPoint = CGPointMake(1, 0.5);
            [swatch.layer addSublayer:g];
            cell.accessoryView = swatch;
        }
    } else if (indexPath.section == HDThemeSectionPlain && indexPath.row == 2) {
        c.text = HDLocalized(@"Card Color");
        c.secondaryText = HDLocalized(hd_card_color() ? @"One color for every card" : @"Each card in its icon's color");
        c.image = [UIImage systemImageNamed:@"paintpalette"];
        UIColorWell *well = [[UIColorWell alloc] initWithFrame:CGRectMake(0, 0, 32, 32)];
        well.supportsAlpha = NO;
        well.title = HDLocalized(@"Card Color");
        well.selectedColor = hd_card_color() ?: hd_theme_accent();
        __weak typeof(self) weakSelf = self;
        [well addAction:[UIAction actionWithHandler:^(UIAction *action) {
            BOOL had = hd_card_color() != nil;
            hd_set_card_color(((UIColorWell *)action.sender).selectedColor);
            if (!had) [weakSelf.tableView reloadSections:[NSIndexSet indexSetWithIndex:HDThemeSectionPlain] withRowAnimation:UITableViewRowAnimationAutomatic];
        }] forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = well;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if (indexPath.section == HDThemeSectionPlain && indexPath.row == 3) {
        c.text = HDLocalized(@"Use Icon Colors");
        c.image = [UIImage systemImageNamed:@"arrow.uturn.backward"];
        c.textProperties.color = self.view.tintColor;
    } else if (indexPath.section == HDThemeSectionPlain) {
        BOOL plain = indexPath.row == 0;
        c.text = HDLocalized(plain ? @"Plain Background" : @"Colored Cards");
        c.image = [UIImage systemImageNamed:plain ? @"square.fill" : @"square.grid.2x2.fill"];
        UISwitch *toggle = [UISwitch new];
        toggle.on = plain ? hd_prism_plain_background() : hd_colored_cards();
        __weak UITableView *table = tableView;
        [toggle addAction:[UIAction actionWithHandler:^(UIAction *action) {
            BOOL on = ((UISwitch *)action.sender).isOn;
            if (plain) hd_set_prism_plain_background(on);
            else {
                hd_set_colored_cards(on);
                [table reloadSections:[NSIndexSet indexSetWithIndex:HDThemeSectionPlain] withRowAnimation:UITableViewRowAnimationAutomatic];
            }
        }] forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        c.text = HDLocalized(indexPath.row == 0 ? @"Import Theme…" : @"Export Current Colors…");
        c.image = [UIImage systemImageNamed:indexPath.row == 0 ? @"square.and.arrow.down" : @"square.and.arrow.up"];
        c.textProperties.color = self.view.tintColor;
    }
    cell.contentConfiguration = c;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == HDThemeSectionThemes) {
        hd_set_active_theme_id([self themeIDAtRow:indexPath.row]);
    } else if (indexPath.section == HDThemeSectionPlain && indexPath.row == 3) {
        hd_set_card_color(nil);
        [tableView reloadSections:[NSIndexSet indexSetWithIndex:HDThemeSectionPlain] withRowAnimation:UITableViewRowAnimationAutomatic];
    } else if (indexPath.section == HDThemeSectionActions && indexPath.row == 0) {
        NSMutableArray<UTType *> *types = [NSMutableArray arrayWithObject:UTTypeJSON];
        UTType *theme = [UTType typeWithFilenameExtension:@"wqtheme"];
        if (theme) [types insertObject:theme atIndex:0];
        [types addObject:UTTypeData];
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
        picker.delegate = self;
        [self presentViewController:picker animated:YES completion:nil];
    } else if (indexPath.section == HDThemeSectionActions) {
        [self exportCurrent:[tableView cellForRowAtIndexPath:indexPath]];
    }
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls
{
    if (urls.firstObject) hd_import_theme_url(self, urls.firstObject);
}

- (void)share:(NSURL *)file from:(UIView *)source
{
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[file] applicationActivities:nil];
    share.popoverPresentationController.sourceView = source ?: self.view;
    share.popoverPresentationController.sourceRect = source ? source.bounds : CGRectMake(CGRectGetMidX(self.view.bounds), 80, 1, 1);
    // An exported theme sits in its own temporary folder: gone once shared
    // or cancelled (the launch sweep catches what a kill leaves).
    NSString *exportDir = file.path.stringByDeletingLastPathComponent;
    if ([exportDir.lastPathComponent hasPrefix:@"HDTheme-"] && [exportDir.stringByStandardizingPath hasPrefix:NSTemporaryDirectory().stringByStandardizingPath]) {
        share.completionWithItemsHandler = ^(UIActivityType __unused type, BOOL __unused completed, NSArray *__unused items, NSError *__unused error) {
            [NSFileManager.defaultManager removeItemAtPath:exportDir error:nil];
        };
    }
    [self presentViewController:share animated:YES completion:nil];
}

- (void)exportCurrent:(UIView *)source
{
    UIAlertController *alert = hd_alert_controller(@"Export Current Colors…", @"Name of the theme", UIAlertControllerStyleAlert);
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) { field.text = HDLocalized(@"My Theme"); }];
    [alert addAction:hd_alert_action(@"Cancel", UIAlertActionStyleCancel, nil)];
    __weak typeof(self) weakSelf = self;
    __weak UIAlertController *weakAlert = alert;   // the action belongs to the alert
    [alert addAction:hd_alert_action(@"Export", UIAlertActionStyleDefault, ^(UIAlertAction *__unused a) {
        NSString *name = [weakAlert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!name.length) name = HDLocalized(@"My Theme");
        if (name.length > 40) name = [name substringToIndex:40];
        NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"HDTheme-" stringByAppendingString:NSUUID.UUID.UUIDString]];
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *file = [[dir stringByAppendingPathComponent:[name stringByReplacingOccurrencesOfString:@"/" withString:@"-"]]
                          stringByAppendingPathExtension:@"wqtheme"];
        [hd_theme_export_current(name) writeToFile:file atomically:YES];
        [weakSelf share:[NSURL fileURLWithPath:file] from:source];
    })];
    [self presentViewController:alert animated:YES completion:nil];
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath
{
    return indexPath.section == HDThemeSectionThemes && indexPath.row >= 2;   // share; delete only imported ones
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
{
    if (![self tableView:tableView canEditRowAtIndexPath:indexPath]) return nil;
    HDTheme *theme = _installed[(NSUInteger)indexPath.row - 2];
    UIContextualAction *delete = theme.builtIn ? nil : [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:HDLocalized(@"Delete")
        handler:^(UIContextualAction *__unused action, UIView *__unused view, void (^completion)(BOOL)) {
            hd_delete_theme(theme.identifier);
            completion(YES);
        }];
    __weak typeof(self) weakSelf = self;
    UIContextualAction *share = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:HDLocalized(@"Share")
        handler:^(UIContextualAction *__unused action, UIView *view, void (^completion)(BOOL)) {
            NSURL *file = hd_theme_file(theme.identifier);
            if (file) [weakSelf share:file from:view];
            completion(YES);
        }];
    share.backgroundColor = UIColor.systemBlueColor;
    UISwipeActionsConfiguration *config = [UISwipeActionsConfiguration configurationWithActions:delete ? @[delete, share] : @[share]];
    config.performsFirstActionWithFullSwipe = NO;
    return config;
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath point:(CGPoint)point
{
    if (![self tableView:tableView canEditRowAtIndexPath:indexPath]) return nil;
    HDTheme *theme = _installed[(NSUInteger)indexPath.row - 2];
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil actionProvider:^UIMenu *(NSArray *__unused s) {
        UIAction *share = [UIAction actionWithTitle:HDLocalized(@"Share") image:[UIImage systemImageNamed:@"square.and.arrow.up"] identifier:nil
                                            handler:^(UIAction *__unused a) {
            NSURL *file = hd_theme_file(theme.identifier);
            typeof(self) me = weakSelf;
            if (file && me) [me share:file from:[me.tableView cellForRowAtIndexPath:indexPath]];
        }];
        UIAction *delete = [UIAction actionWithTitle:HDLocalized(@"Delete") image:[UIImage systemImageNamed:@"trash"] identifier:nil
                                             handler:^(UIAction *__unused a) { hd_delete_theme(theme.identifier); }];
        delete.attributes = UIMenuElementAttributesDestructive;
        return [UIMenu menuWithTitle:HDVerbatim(theme.name) children:theme.builtIn ? @[share] : @[share, delete]];
    }];
}

@end

UIViewController *hd_theme_settings_controller(void)
{
    return [HDThemeViewController new];
}
