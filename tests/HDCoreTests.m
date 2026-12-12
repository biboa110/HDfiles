//
//  HDCoreTests.m
//  HD Files regression tests
//

#import <Foundation/Foundation.h>
#import "HDCore.h"

static int failures;

#define HDCheck(condition) do { \
    if (!(condition)) { \
        fprintf(stderr, "FAIL %s:%d: %s\n", __func__, __LINE__, #condition); \
        failures++; \
    } \
} while (0)

static void TestHexParsing(void)
{
    NSData *parsed = HDParseHex(@"de ad\tbe\nef", NO);
    const uint8_t expected[] = { 0xde, 0xad, 0xbe, 0xef };
    HDCheck([parsed isEqualToData:[NSData dataWithBytes:expected length:sizeof(expected)]]);
    HDCheck([HDParseHex(@"<01 aB>", YES) isEqualToData:HDParseHex(@"01ab", NO)]);
    HDCheck(HDParseHex(@"<01>", NO) == nil);
    HDCheck(HDParseHex(@"abc", NO) == nil);
    HDCheck(HDParseHex(@"00-ff", NO) == nil);
    HDCheck(HDParseHex(@"００", NO) == nil);  // full-width digits are not ASCII hex
    HDCheck(HDParseHex(@" \n\t", NO).length == 0);
    HDCheck([HDParseHex(@"\u2003de\u00a0ad\vbe", NO)
             isEqualToData:HDParseHex(@"deadbe", NO)]);
    HDCheck(HDParseHex(@"aa z", NO) == nil);
    HDCheck(HDParseHex(@"0g", NO) == nil);
    HDCheck(HDParseHex(@"", YES).length == 0);
}

static void TestExactHexParsing(void)
{
    const uint8_t expected[] = { 0xde, 0xad, 0xbe, 0xef };
    NSData *four = [NSData dataWithBytes:expected length:sizeof(expected)];
    HDCheck([HDParseHexExactly(@"de ad be ef", 4) isEqualToData:four]);
    HDCheck([HDParseHexExactly(@" \tdeadbeef\n", 4) isEqualToData:four]);
    HDCheck(HDParseHexExactly(@"de ad be", 4) == nil);       // too few
    HDCheck(HDParseHexExactly(@"de ad be ef 00", 4) == nil); // count + 1 bytes
    HDCheck(HDParseHexExactly(@"de ad be e", 4) == nil);     // odd digit count
    HDCheck(HDParseHexExactly(@"<de ad be ef>", 4) == nil);  // no brackets in the hex editor
    HDCheck(HDParseHexExactly(@"de ad be zz", 4) == nil);
    HDCheck(HDParseHexExactly(@"", 0).length == 0 && HDParseHexExactly(@"", 0) != nil);
    HDCheck(HDParseHexExactly(@"00", 0) == nil);

    // At the textual bound the input is still parsed; one character more is
    // rejected before scanning, even though it is otherwise valid.
    NSUInteger limit = HDHexExactInputCharacterLimit(4);
    NSString *atLimit = [@"deadbeef" stringByPaddingToLength:limit withString:@" " startingAtIndex:0];
    HDCheck([HDParseHexExactly(atLimit, 4) isEqualToData:four]);
    NSString *overLimit = [atLimit stringByAppendingString:@" "];
    HDCheck(HDParseHexExactly(overLimit, 4) == nil);
    HDCheck(HDHexExactInputCharacterLimit(NSUIntegerMax) == NSUIntegerMax);

    // A huge valid paste for a 32-byte row is refused without being parsed.
    NSMutableString *huge = [NSMutableString new];
    for (NSUInteger i = 0; i < 4 * 1024 * 1024; i++) [huge appendString:@"ab"];
    NSDate *start = NSDate.date;
    HDCheck(HDParseHexExactly(huge, 32) == nil);
    HDCheck([NSDate.date timeIntervalSinceDate:start] < 0.5);
    // Within the textual bound, a valid count + 1 input stops at the extra byte.
    NSMutableString *oneMore = [NSMutableString new];
    for (NSUInteger i = 0; i < 33; i++) [oneMore appendString:@"ab "];
    HDCheck(oneMore.length <= HDHexExactInputCharacterLimit(32));
    HDCheck(HDParseHexExactly(oneMore, 32) == nil);
}

static void TestPatchRanges(void)
{
    HDCheck(HDPatchRangeValid(0, 0, 0));
    HDCheck(HDPatchRangeValid(8, 2, 10));
    HDCheck(HDPatchRangeValid(10, 0, 10));
    HDCheck(!HDPatchRangeValid(9, 2, 10));
    HDCheck(!HDPatchRangeValid(11, 0, 10));
    HDCheck(!HDPatchRangeValid(ULLONG_MAX - 1, 2, 10));  // must not wrap around
}

static void TestEditRevisions(void)
{
    HDEditState *state = [HDEditState new];
    HDCheck(!state.dirty && !state.saving && state.revision == 0);

    [state noteChange];
    HDCheck(state.dirty && state.revision == 1);
    NSUInteger saved = [state beginSave];
    HDCheck(state.saving && saved == 1);
    [state finishSave:YES revision:saved];
    HDCheck(!state.saving && !state.dirty);

    [state noteChange];
    saved = [state beginSave];
    [state noteChange];  // a newer revision must survive an older completion
    [state finishSave:YES revision:saved];
    HDCheck(!state.saving && state.dirty);

    saved = [state beginSave];
    [state finishSave:NO revision:saved];
    HDCheck(!state.saving && state.dirty);

    NSUInteger beforeDiscard = state.revision;
    [state discard];
    HDCheck(!state.dirty && state.revision == beforeDiscard + 1);

    [state noteChange];
    saved = [state beginSave];
    NSUInteger discardedRevision = state.revision;
    [state discard];
    [state finishSave:YES revision:saved];
    HDCheck(!state.saving && !state.dirty && state.revision == discardedRevision + 1);
}

static void TestRestorePlanning(void)
{
    NSDictionary *both = HDRestorePlan(YES, YES);
    HDCheck(both.count == 2 && [both[@"Documents"] boolValue] && [both[@"Library"] boolValue]);

    NSDictionary *documentsOnly = HDRestorePlan(YES, NO);
    HDCheck([documentsOnly[@"Documents"] boolValue]);
    HDCheck(![documentsOnly[@"Library"] boolValue]);  // absent Library must be purged

    NSDictionary *libraryOnly = HDRestorePlan(NO, YES);
    HDCheck(![libraryOnly[@"Documents"] boolValue]);
    HDCheck([libraryOnly[@"Library"] boolValue]);

    NSDictionary *neither = HDRestorePlan(NO, NO);
    HDCheck(neither.count == 2);
    HDCheck(![neither[@"Documents"] boolValue] && ![neither[@"Library"] boolValue]);
}

int main(void)
{
    @autoreleasepool {
        TestHexParsing();
        TestExactHexParsing();
        TestPatchRanges();
        TestEditRevisions();
        TestRestorePlanning();
        if (failures) {
            fprintf(stderr, "%d regression check(s) failed\n", failures);
            return 1;
        }
        puts("All HDCore regression tests passed.");
    }
    return 0;
}
