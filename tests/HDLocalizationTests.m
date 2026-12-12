//
//  HDLocalizationTests.m
//  HD Files regression tests
//
//  Runs against the real <lang>.lproj tables (run_localization_tests.sh copies
//  them next to the binary and passes -AppleLanguages, and -HDLanguage for the
//  language picked in the app). Checks that keys are
//  localized exactly once and that HDVerbatim text is never looked up.
//

#import <Foundation/Foundation.h>
#import "HDLocalization.h"

static int failures;

#define HDCheck(...) do { const BOOL hd_ok = (__VA_ARGS__); \
    if (!hd_ok) { \
        fprintf(stderr, "FAIL [%s] %s:%d: %s\n", language.UTF8String, __func__, __LINE__, #__VA_ARGS__); \
        failures++; \
    } \
} while (0)

static void TestVerbatimMarker(NSString *language)
{
    HDCheck(HDVerbatim(nil) == nil);
    HDCheck(HDLocalizedNullable(nil) == nil);
    for (NSString *raw in @[ @"Delete", @"Files", @"Date", @"Data", @"Cancel", @"OK" ]) {
        NSString *verbatim = HDVerbatim(raw);
        HDCheck(HDIsVerbatim(verbatim) && !HDIsVerbatim(raw));
        HDCheck([verbatim isEqualToString:raw] && [raw isEqualToString:verbatim] && verbatim.hash == raw.hash);
        HDCheck([HDLocalized(verbatim) isEqualToString:raw]);
        HDCheck([HDLocalizedNullable(verbatim) isEqualToString:raw]);
        HDCheck(HDIsVerbatim([verbatim copy]));
        HDCheck(HDVerbatim(verbatim) == verbatim);
        HDCheck([[NSString stringWithFormat:@"<%@>", verbatim] isEqualToString:[NSString stringWithFormat:@"<%@>", raw]]);
    }
    HDCheck([HDLocalizedFormat(HDVerbatim(@"Delete %@"), @"x") isEqualToString:@"Delete x"]);
}

static void TestTypeNamesLocalizeOnce(NSString *language)
{
    // The plist Add sheet passes the type key to the key-taking action helper,
    // and embeds already-localized names as HDVerbatim.
    NSString *date = HDLocalized(@"Date"), *data = HDLocalized(@"Data");
    HDCheck(![date isEqualToString:data]);
    HDCheck([HDLocalized(HDVerbatim(date)) isEqualToString:date]);
    HDCheck(![HDLocalized(HDVerbatim(date)) isEqualToString:HDLocalized(HDVerbatim(data))]);
    if ([@[ @"it", @"pl", @"pt-BR" ] containsObject:language]) {
        // The hazard HDVerbatim prevents: a second lookup turns Date into Data.
        HDCheck([date isEqualToString:@"Data"]);
        HDCheck([HDLocalized(date) isEqualToString:data]);
    }
}

static void TestRawTextIsNotTranslated(NSString *language)
{
    if (![language isEqualToString:@"en"]) HDCheck(![HDLocalized(@"Delete") isEqualToString:@"Delete"]);
    // A plist key, SQLite column or app named "Delete" stays "Delete".
    HDCheck([HDLocalized(HDVerbatim(@"Delete")) isEqualToString:@"Delete"]);
}

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        if (argc < 2) { fprintf(stderr, "usage: %s <language> -AppleLanguages '(<language>)'\n", argv[0]); return 2; }
        NSString *language = @(argv[1]);
        // The tables are really in use: the launch language, or the one picked
        // in HD Files (-HDLanguage) whatever the launch language is.
        HDCheck([HDLanguageInUse() isEqualToString:language]);
        NSString *picked = [NSUserDefaults.standardUserDefaults stringForKey:HDLanguageDefaultsKey];
        if ([picked isEqualToString:language])
            HDCheck(![NSBundle.mainBundle.preferredLocalizations.firstObject isEqualToString:language]);
        TestVerbatimMarker(language);
        TestTypeNamesLocalizeOnce(language);
        TestRawTextIsNotTranslated(language);
        if (failures) {
            fprintf(stderr, "%d localization runtime check(s) failed for %s\n", failures, argv[1]);
            return 1;
        }
        printf("Localization runtime checks passed for %s.\n", argv[1]);
    }
    return 0;
}
