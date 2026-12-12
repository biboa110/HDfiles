//
//  HDPlistEditorSupportTests.m
//  HD Files regression tests
//

#import <Foundation/Foundation.h>
#import "HDPlistEditorSupport.h"

static int failures;

#define HDCheck(condition) do { \
    if (!(condition)) { \
        fprintf(stderr, "FAIL %s:%d: %s\n", __func__, __LINE__, #condition); \
        failures++; \
    } \
} while (0)

static void TestInputLimits(void)
{
    NSString *stringLimit = [@"" stringByPaddingToLength:HDPMaxStringInputCharacters
                                               withString:@"x"
                                          startingAtIndex:0];
    NSString *stringOver = [stringLimit stringByAppendingString:@"x"];
    NSString *dataLimit = [@"" stringByPaddingToLength:HDPMaxDataInputCharacters
                                             withString:@"0"
                                        startingAtIndex:0];
    NSString *dataOver = [dataLimit stringByAppendingString:@"0"];

    HDCheck(HDPStringInputWithinLimit(stringLimit));
    HDCheck(!HDPStringInputWithinLimit(stringOver));
    HDCheck(HDPDataInputWithinLimit(dataLimit));
    HDCheck(!HDPDataInputWithinLimit(dataOver));
}

static void TestPreviewAndSerializedLimits(void)
{
    NSString *longString = [@"" stringByPaddingToLength:HDPMaxDisplayedStringCharacters + 200
                                             withString:@"a"
                                        startingAtIndex:0];
    NSString *preview = HDPBoundedStringPreview(longString);
    HDCheck(preview.length <= HDPMaxDisplayedStringCharacters);
    HDCheck([preview containsString:@"…"]);
    HDCheck([HDPBoundedStringPreview(@"") isEqualToString:@"(empty)"]);
    HDCheck(HDPBoundedStringPreview(@"short").length == 5);

    NSData *atLimit = [NSMutableData dataWithLength:HDPMaxSerializedBytes];
    NSData *overLimit = [NSMutableData dataWithLength:HDPMaxSerializedBytes + 1];
    HDCheck(HDPSerializedDataWithinLimit(atLimit));
    HDCheck(!HDPSerializedDataWithinLimit(overLimit));
}

static void TestFormatPolicy(void)
{
    HDCheck(HDPlistFormatIsWritable(NSPropertyListXMLFormat_v1_0));
    HDCheck(HDPlistFormatIsWritable(NSPropertyListBinaryFormat_v1_0));
    HDCheck(!HDPlistFormatIsWritable(NSPropertyListOpenStepFormat));
    HDCheck([HDPlistFormatName(NSPropertyListOpenStepFormat) isEqualToString:@"OpenStep"]);
    HDCheck([HDPlistFormatName(NSPropertyListXMLFormat_v1_0) isEqualToString:@"XML"]);
    NSData *openStep = [@"{ foo = bar; }" dataUsingEncoding:NSUTF8StringEncoding];
    NSPropertyListFormat format = 0;
    id plist = [NSPropertyListSerialization propertyListWithData:openStep options:0 format:&format error:nil];
    HDCheck(plist != nil);
    HDCheck(!HDPlistFormatIsWritable(format));
}

static void TestKeyedArchiveUIDs(void)
{
    NSData *archive = [NSKeyedArchiver archivedDataWithRootObject:@{ @"a": @"b" }
                                            requiringSecureCoding:NO error:nil];
    HDCheck(archive.length > 0);
    NSPropertyListFormat format = 0;
    NSError *error = nil;
    id plist = [NSPropertyListSerialization propertyListWithData:archive
                                                         options:NSPropertyListMutableContainersAndLeaves
                                                          format:&format error:&error];
    HDCheck([plist isKindOfClass:NSDictionary.class]);
    id uid = plist[@"$top"][@"root"];
    HDCheck(uid != nil);
    HDCheck(HDPlistIsKeyedArchiveUID(uid));
    HDCheck(!HDPlistIsKeyedArchiveUID(@"plain string"));
    HDCheck(!HDPlistIsKeyedArchiveUID(@1));

    NSString *copyError = nil;
    id copy = HDPlistImmutableCopy(plist, &copyError);
    HDCheck(copy != nil && copyError == nil);
    NSData *encoded = copy ? [NSPropertyListSerialization dataWithPropertyList:copy
                                                                        format:NSPropertyListBinaryFormat_v1_0
                                                                       options:0 error:&error] : nil;
    HDCheck(encoded.length > 0);
    if (encoded) {
        id unarchived = [NSKeyedUnarchiver unarchivedObjectOfClass:NSDictionary.class
                                                          fromData:encoded error:&error];
        HDCheck([unarchived isEqual:@{ @"a": @"b" }]);
    }

    copyError = nil;
    HDCheck(HDPlistImmutableCopy([NSNull null], &copyError) == nil && copyError.length > 0);
}

static id RoundTrip(id value, NSPropertyListFormat format)
{
    NSError *error = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:@{ @"v": value } format:format options:0 error:&error];
    if (!data) return nil;
    NSDictionary *back = [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:&error];
    return back[@"v"];
}

static void TestDateRoundTrips(void)
{
    // 0.75 s is exact in binary, so text -> date must reproduce it exactly.
    NSDate *fractional = [NSDate dateWithTimeIntervalSinceReferenceDate:815000000.75];
    NSString *text = HDPDateText(fractional);
    HDCheck([text containsString:@".750"]);
    NSDate *parsed = HDPParseDate(text);
    HDCheck(parsed && parsed.timeIntervalSinceReferenceDate == fractional.timeIntervalSinceReferenceDate);
    // Binary plists store the double, so the edited date is saved exactly.
    // (XML plist <date> has whole-second precision by format; that loss is
    // the file format's, not the editor's.)
    NSDate *saved = RoundTrip(parsed, NSPropertyListBinaryFormat_v1_0);
    HDCheck(saved && saved.timeIntervalSinceReferenceDate == fractional.timeIntervalSinceReferenceDate);
    NSDate *odd = [NSDate dateWithTimeIntervalSinceReferenceDate:815000000.123456];
    HDCheck(fabs(HDPParseDate(HDPDateText(odd)).timeIntervalSinceReferenceDate - odd.timeIntervalSinceReferenceDate) < 0.001);

    // Whole seconds keep the short form; both forms parse.
    NSDate *whole = [NSDate dateWithTimeIntervalSinceReferenceDate:815000000];
    HDCheck(![HDPDateText(whole) containsString:@"."]);
    HDCheck([HDPParseDate(HDPDateText(whole)) isEqualToDate:whole]);
    HDCheck([HDPParseDate(@"2026-11-09T15:00:00Z") isEqualToDate:HDPParseDate(@"2026-11-09T15:00:00.000Z")]);
    HDCheck(HDPParseDate(@"2026-11-09T15:00:00.250+01:00").timeIntervalSinceReferenceDate
            == HDPParseDate(@"2026-11-09T14:00:00Z").timeIntervalSinceReferenceDate + 0.25);
    HDCheck(HDPParseDate(@"") == nil);
    HDCheck(HDPParseDate(@"yesterday") == nil);
}

static void TestIntegerParsing(void)
{
    HDCheck([HDPParseInteger(@"42") isEqualToNumber:@42]);
    HDCheck([HDPParseReal(@"1.5") isEqualToNumber:@1.5]);
    HDCheck([HDPParseReal(@"1,5") isEqualToNumber:@1.5]);
    HDCheck([HDPParseReal(@" -2.25e3 ") isEqualToNumber:@(-2250.0)]);
    HDCheck(HDPParseReal(@"1e999") == nil);
    HDCheck(HDPParseReal(@"1,2,3") == nil);
    HDCheck(HDPParseReal(@"1.5x") == nil);
    HDCheck(HDPParseReal(@"") == nil);
    HDCheck([HDPParseInteger(@" -7 ") isEqualToNumber:@(-7)]);
    HDCheck([HDPParseInteger(@"+5") isEqualToNumber:@5]);
    HDCheck([HDPParseInteger(@"9223372036854775807") isEqualToNumber:@(LLONG_MAX)]);
    HDCheck([HDPParseInteger(@"-9223372036854775808") isEqualToNumber:@(LLONG_MIN)]);
    HDCheck(HDPParseInteger(@"-9223372036854775809") == nil);   // below LLONG_MIN: rejected, not clamped

    NSNumber *above = HDPParseInteger(@"9223372036854775808");
    HDCheck(above && above.unsignedLongLongValue == (unsigned long long)LLONG_MAX + 1);
    NSNumber *max = HDPParseInteger(@"18446744073709551615");
    HDCheck(max && max.unsignedLongLongValue == ULLONG_MAX);
    HDCheck(max && ![max isEqualToNumber:@(LLONG_MAX)]);
    HDCheck([max.stringValue isEqualToString:@"18446744073709551615"]);
    HDCheck(HDPParseInteger(@"18446744073709551616") == nil);   // above ULLONG_MAX: rejected
    HDCheck(HDPParseInteger(@"99999999999999999999999") == nil);

    HDCheck(HDPParseInteger(@"") == nil);
    HDCheck(HDPParseInteger(@"-") == nil);
    HDCheck(HDPParseInteger(@"12a") == nil);
    HDCheck(HDPParseInteger(@"1.5") == nil);
    HDCheck(HDPParseInteger(@"0x10") == nil);
    HDCheck(HDPParseInteger(@"１２") == nil);   // full-width digits

    // The displayed text of a ULLONG_MAX leaf re-parses to the same value and
    // survives XML and binary serialization.
    NSNumber *leaf = [NSNumber numberWithUnsignedLongLong:ULLONG_MAX];
    HDCheck([HDPParseInteger(leaf.stringValue) isEqualToNumber:leaf]);
    for (NSNumber *format in @[ @(NSPropertyListXMLFormat_v1_0), @(NSPropertyListBinaryFormat_v1_0) ]) {
        NSNumber *saved = RoundTrip(max, (NSPropertyListFormat)format.unsignedIntegerValue);
        HDCheck(saved && saved.unsignedLongLongValue == ULLONG_MAX);
        HDCheck([saved.stringValue isEqualToString:@"18446744073709551615"]);
        NSNumber *signedMax = RoundTrip(HDPParseInteger(@"9223372036854775807"), (NSPropertyListFormat)format.unsignedIntegerValue);
        HDCheck(signedMax && signedMax.longLongValue == LLONG_MAX);
        NSNumber *signedMin = RoundTrip(HDPParseInteger(@"-9223372036854775808"), (NSPropertyListFormat)format.unsignedIntegerValue);
        HDCheck(signedMin && signedMin.longLongValue == LLONG_MIN);
    }
}

static void TestFractionalDates(void)
{
    NSDate *whole = [NSDate dateWithTimeIntervalSinceReferenceDate:1000];
    NSDate *fraction = [NSDate dateWithTimeIntervalSinceReferenceDate:1000.75];
    HDCheck(!HDPHasFractionalDate(whole));
    HDCheck(HDPHasFractionalDate(fraction));
    HDCheck(!HDPHasFractionalDate(@{@"a": @[whole, @1, @"x"]}));
    HDCheck(HDPHasFractionalDate(@{@"a": @[@{@"b": fraction}]}));
}

int main(void)
{
    @autoreleasepool {
        TestInputLimits();
        TestFractionalDates();
        TestPreviewAndSerializedLimits();
        TestFormatPolicy();
        TestKeyedArchiveUIDs();
        TestDateRoundTrips();
        TestIntegerParsing();
        if (failures) {
            fprintf(stderr, "%d plist support regression check(s) failed\n", failures);
            return 1;
        }
        puts("All HDPlistEditorSupport regression tests passed.");
    }
    return 0;
}
