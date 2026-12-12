//
//  HDLocalization.m
//  HD Files
//

#import "HDLocalization.h"

// An immutable string that the lookup helpers recognize and pass through.
@interface HDVerbatimString : NSString
@end

@implementation HDVerbatimString {
    NSString *_text;
}

- (instancetype)initWithText:(NSString *)text
{
    if ((self = [super init])) _text = [text copy];
    return self;
}

- (NSUInteger)length { return _text.length; }
- (unichar)characterAtIndex:(NSUInteger)index { return [_text characterAtIndex:index]; }
- (void)getCharacters:(unichar *)buffer range:(NSRange)range { [_text getCharacters:buffer range:range]; }
- (id)copyWithZone:(NSZone *)__unused zone { return self; }

@end

NSString *HDVerbatim(NSString *text)
{
    if (!text || [text isKindOfClass:HDVerbatimString.class]) return text;
    return [[HDVerbatimString alloc] initWithText:text];
}

BOOL HDIsVerbatim(NSString *text)
{
    return [text isKindOfClass:HDVerbatimString.class];
}

NSString *const HDLanguageDefaultsKey = @"HDLanguage";

static NSString *hd_language_in_use;

// The bundle the strings come from: the picked language's .lproj, or the main
// bundle, which answers in the language iOS launched the app in.
static NSBundle *hd_strings_bundle(void)
{
    static NSBundle *bundle;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSBundle *main = NSBundle.mainBundle;
        bundle = main;
        hd_language_in_use = main.preferredLocalizations.firstObject ?: @"en";
        NSString *code = [NSUserDefaults.standardUserDefaults stringForKey:HDLanguageDefaultsKey];
        // A code is a folder name here: nothing that could leave the bundle.
        if (!code.length || [code containsString:@"/"] || [code hasPrefix:@"."]) return;
        NSString *path = [main pathForResource:code ofType:@"lproj"]
            ?: [main.resourcePath stringByAppendingPathComponent:[code stringByAppendingPathExtension:@"lproj"]];
        NSBundle *picked = path ? [NSBundle bundleWithPath:path] : nil;
        if (![picked pathForResource:@"Localizable" ofType:@"strings"]) return;   // not shipped (any more)
        bundle = picked;
        hd_language_in_use = [code copy];
    });
    return bundle;
}

NSString *HDLanguageInUse(void)
{
    hd_strings_bundle();
    return hd_language_in_use;
}

NSString *HDLocalized(NSString *key)
{
    if (!key.length || HDIsVerbatim(key)) return key;
    return [hd_strings_bundle() localizedStringForKey:key value:nil table:nil];
}

NSString *HDLocalizedNullable(NSString *text)
{
    return text ? HDLocalized(text) : nil;
}

NSString *HDLocalizedFormat(NSString *key, ...)
{
    va_list args;
    va_start(args, key);
    NSString *format = HDLocalized(key);
    NSString *text = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    return text;
}
