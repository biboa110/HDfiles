#import <Foundation/Foundation.h>
#import "HDStoreIconsSupport.h"

static int failures;

#define HDCheck(condition) do { \
    if (!(condition)) { \
        fprintf(stderr, "FAIL %s:%d: %s\n", __func__, __LINE__, #condition); \
        failures++; \
    } \
} while (0)

static void TestEligible(void)
{
    HDCheck(HDStoreIconsEligible(@"com.facebook.Facebook"));
    HDCheck(HDStoreIconsEligible(@"pinterest"));
    HDCheck(!HDStoreIconsEligible(@"com.apple.mobilesafari"));
    HDCheck(!HDStoreIconsEligible(@"COM.APPLE.Music"));
    HDCheck(!HDStoreIconsEligible(@"group.net.whatsapp.WhatsApp.shared"));
    HDCheck(!HDStoreIconsEligible(@"systemgroup.com.apple.configurationprofiles"));
    HDCheck(!HDStoreIconsEligible(@"../escape"));
    HDCheck(!HDStoreIconsEligible(@"a,b"));        // would split the lookup list
    HDCheck(!HDStoreIconsEligible(nil));
}

static void TestCountry(void)
{
    HDCheck([HDStoreIconsCountry(@"DE") isEqualToString:@"de"]);
    HDCheck([HDStoreIconsCountry(@"sa") isEqualToString:@"sa"]);
    HDCheck([HDStoreIconsCountry(nil) isEqualToString:@"us"]);
    HDCheck([HDStoreIconsCountry(@"419") isEqualToString:@"us"]);
    HDCheck([HDStoreIconsCountry(@"deu") isEqualToString:@"us"]);
    HDCheck([HDStoreIconsCountry(@"d&") isEqualToString:@"us"]);
}

static void TestLanguageCountry(void)
{
    HDCheck([HDStoreIconsLanguageCountry(@"zh-Hans-US") isEqualToString:@"cn"]);
    HDCheck([HDStoreIconsLanguageCountry(@"zh-Hans") isEqualToString:@"cn"]);
    HDCheck([HDStoreIconsLanguageCountry(@"zh_CN") isEqualToString:@"cn"]);
    HDCheck([HDStoreIconsLanguageCountry(@"zh-Hant-US") isEqualToString:@"tw"]);
    HDCheck([HDStoreIconsLanguageCountry(@"zh-Hant-HK") isEqualToString:@"hk"]);
    HDCheck([HDStoreIconsLanguageCountry(@"zh-HK") isEqualToString:@"hk"]);
    HDCheck([HDStoreIconsLanguageCountry(@"ja-US") isEqualToString:@"jp"]);
    HDCheck([HDStoreIconsLanguageCountry(@"fil") isEqualToString:@"ph"]);
    HDCheck(HDStoreIconsLanguageCountry(@"en-US") == nil);
    HDCheck(HDStoreIconsLanguageCountry(@"") == nil);
    HDCheck(HDStoreIconsLanguageCountry(nil) == nil);
    HDCheck(HDStoreIconsLanguageCountry((NSString *)@42) == nil);
}

static void TestFallbackCountries(void)
{
    // US region, Chinese device language: China store, then nothing else new.
    HDCheck(([HDStoreIconsFallbackCountries(@"US", @[@"zh-Hans-US", @"en-US"]) isEqualToArray:@[@"cn"]]));
    HDCheck(([HDStoreIconsFallbackCountries(@"CN", @[@"zh-Hans-CN"]) isEqualToArray:@[@"us"]]));
    HDCheck(([HDStoreIconsFallbackCountries(@"DE", @[@"en-DE", @"ja-DE"]) isEqualToArray:@[@"jp", @"us"]]));
    HDCheck(([HDStoreIconsFallbackCountries(@"US", @[@"en-US"]) isEqualToArray:@[]]));
    HDCheck(([HDStoreIconsFallbackCountries(nil, nil) isEqualToArray:@[]]));
    // Only the first two languages count.
    HDCheck(([HDStoreIconsFallbackCountries(@"GB", @[@"en", @"fr", @"ko"]) isEqualToArray:@[@"fr", @"us"]]));
}

static void TestSearch(void)
{
    NSURL *url = HDStoreIconsSearchURL(@"  红果短剧 & co ", @"CN");
    NSURLComponents *parts = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    HDCheck([parts.host isEqualToString:@"itunes.apple.com"] && [parts.path isEqualToString:@"/search"]);
    NSMutableDictionary *query = [NSMutableDictionary new];
    for (NSURLQueryItem *item in parts.queryItems) query[item.name] = item.value;
    HDCheck(([query isEqualToDictionary:@{ @"term": @"红果短剧 & co", @"country": @"cn", @"entity": @"software", @"limit": @"25" }]));
    HDCheck(parts.queryItems.count == 4);   // "&" stayed inside the term
    HDCheck(HDStoreIconsSearchURL(@"   ", @"us") == nil);
    HDCheck(HDStoreIconsSearchURL(nil, @"us") == nil);
    HDCheck(HDStoreIconsSearchURL([@"" stringByPaddingToLength:101 withString:@"a" startingAtIndex:0], @"us") == nil);

    NSDictionary *response = @{ @"results": @[
        @{ @"trackName": @"Spotify", @"sellerName": @"Spotify AB", @"bundleId": @"com.spotify.client",
           @"artworkUrl100": @"https://is1-ssl.mzstatic.com/a/100x100bb.jpg" },
        @{ @"trackName": @"No icon", @"bundleId": @"com.example.noicon", @"artworkUrl100": @"https://evil.example.com/100x100bb.jpg" },
        @{ @"trackName": @"No id", @"artworkUrl100": @"https://is1-ssl.mzstatic.com/b/100x100bb.jpg" },
        @{ @"trackName": @"Spotify again", @"bundleId": @"COM.SPOTIFY.CLIENT", @"artworkUrl100": @"https://is1-ssl.mzstatic.com/c/100x100bb.jpg" },
        @{ @"trackName": @"Seller missing", @"bundleId": @"com.example.app", @"sellerName": @42,
           @"artworkUrl60": @"https://is2-ssl.mzstatic.com/d/60x60bb.jpg" },
        @"junk" ] };
    NSData *json = [NSJSONSerialization dataWithJSONObject:response options:0 error:NULL];
    NSMutableSet *seen = [NSMutableSet new];
    NSArray<NSDictionary *> *results = HDStoreIconsSearchResults(json, seen);
    HDCheck(results.count == 2);
    HDCheck([results.firstObject[@"name"] isEqualToString:@"Spotify"]);
    HDCheck([results.firstObject[@"seller"] isEqualToString:@"Spotify AB"]);
    HDCheck([[results.firstObject[@"artwork"] absoluteString] isEqualToString:@"https://is1-ssl.mzstatic.com/a/120x120bb.png"]);
    HDCheck([results.lastObject[@"seller"] isEqualToString:@""]);
    // A second store's answer leaves out what the first already listed.
    HDCheck(HDStoreIconsSearchResults(json, seen).count == 0);
    // Not an answer (nil) is different from no apps found (empty).
    HDCheck(HDStoreIconsSearchResults(nil, nil) == nil);
    HDCheck(HDStoreIconsSearchResults([@"{\"results\":7}" dataUsingEncoding:NSUTF8StringEncoding], nil) == nil);
    HDCheck(HDStoreIconsSearchResults([@"<html>busy</html>" dataUsingEncoding:NSUTF8StringEncoding], nil) == nil);
    NSArray *none = HDStoreIconsSearchResults([@"{\"resultCount\":0,\"results\":[]}" dataUsingEncoding:NSUTF8StringEncoding], nil);
    HDCheck(none != nil && none.count == 0);
}

static void TestLookupURL(void)
{
    NSURL *url = HDStoreIconsLookupURL(@[@"com.facebook.Facebook", @"pinterest"], @"DE");
    HDCheck([url.absoluteString isEqualToString:@"https://itunes.apple.com/lookup?bundleId=com.facebook.Facebook,pinterest&country=de&entity=software"]);
    HDCheck(HDStoreIconsLookupURL(@[], @"us") == nil);
    HDCheck(HDStoreIconsLookupURL(@[@"com.apple.mobilesafari"], @"us") == nil);
    HDCheck(HDStoreIconsLookupURL(@[@"x&country=zz"], @"us") == nil);
    NSMutableArray *many = [NSMutableArray new];
    for (int i = 0; i <= HDStoreIconsBatch; i++) [many addObject:[NSString stringWithFormat:@"com.example.app%d", i]];
    HDCheck(HDStoreIconsLookupURL(many, @"us") == nil);
}

static void TestArtworkURL(void)
{
    NSURL *url = HDStoreIconsArtworkURL(@"https://is1-ssl.mzstatic.com/image/thumb/Purple221/v4/88/ef/Icon.png/100x100bb.jpg");
    HDCheck([url.absoluteString isEqualToString:@"https://is1-ssl.mzstatic.com/image/thumb/Purple221/v4/88/ef/Icon.png/120x120bb.png"]);
    HDCheck(HDStoreIconsArtworkURL(@"http://is1-ssl.mzstatic.com/a/100x100bb.jpg") == nil);
    HDCheck(HDStoreIconsArtworkURL(@"https://evil.example.com/100x100bb.jpg") == nil);
    HDCheck(HDStoreIconsArtworkURL(@"https://mzstatic.com.evil.example/100x100bb.jpg") == nil);
    HDCheck(HDStoreIconsArtworkURL(@"https://evilmzstatic.com/100x100bb.jpg") == nil);
    HDCheck(HDStoreIconsArtworkURL(@42) == nil);
    HDCheck(HDStoreIconsArtworkURL(nil) == nil);
}

static void TestArtwork(void)
{
    NSDictionary *response = @{ @"resultCount": @4, @"results": @[
        @{ @"bundleId": @"com.facebook.Facebook", @"artworkUrl100": @"https://is1-ssl.mzstatic.com/a/100x100bb.jpg" },
        @{ @"bundleId": @"PINTEREST", @"artworkUrl100": @"https://is2-ssl.mzstatic.com/b/100x100bb.jpg" },
        @{ @"bundleId": @"com.not.asked", @"artworkUrl100": @"https://is1-ssl.mzstatic.com/c/100x100bb.jpg" },
        @{ @"bundleId": @"net.whatsapp.WhatsApp", @"artworkUrl100": @"https://evil.example.com/d/100x100bb.jpg" },
        @"junk" ] };
    NSData *json = [NSJSONSerialization dataWithJSONObject:response options:0 error:NULL];
    NSDictionary *found = HDStoreIconsArtwork(json, @[@"com.facebook.Facebook", @"pinterest", @"net.whatsapp.WhatsApp"]);
    HDCheck(found.count == 2);
    HDCheck([[found[@"com.facebook.Facebook"] absoluteString] hasSuffix:@"/a/120x120bb.png"]);
    HDCheck([[found[@"pinterest"] absoluteString] hasSuffix:@"/b/120x120bb.png"]);   // matched case-insensitively, keyed as asked
    HDCheck(found[@"net.whatsapp.WhatsApp"] == nil);
    // Not a lookup answer: nil, so nothing is recorded as missing for a week.
    HDCheck(HDStoreIconsArtwork([@"not json" dataUsingEncoding:NSUTF8StringEncoding], @[@"pinterest"]) == nil);
    HDCheck(HDStoreIconsArtwork([@"[1,2]" dataUsingEncoding:NSUTF8StringEncoding], @[@"pinterest"]) == nil);
    HDCheck(HDStoreIconsArtwork(nil, @[@"pinterest"]) == nil);
    NSDictionary *none = HDStoreIconsArtwork([@"{\"resultCount\":0,\"results\":[]}" dataUsingEncoding:NSUTF8StringEncoding], @[@"pinterest"]);
    HDCheck(none != nil && none.count == 0);
}

int main(void)
{
    @autoreleasepool {
        TestEligible();
        TestCountry();
        TestLanguageCountry();
    TestFallbackCountries();
    TestSearch();
    TestLookupURL();
        TestArtworkURL();
        TestArtwork();
    }
    if (failures) return 1;
    printf("PASS: store icon lookup helpers\n");
    return 0;
}
