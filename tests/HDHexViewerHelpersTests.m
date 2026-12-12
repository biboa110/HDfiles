#import "../HDHexViewerHelpers.h"

#include <stdio.h>

static void HDCheck(BOOL condition, const char *message)
{
    if (!condition) {
        fprintf(stderr, "FAIL: %s\n", message);
        _exit(1);
    }
}

int main(void)
{
    unsigned long long value = 0;
    HDCheck(HDHexParseOffset(@"0x1a2B", &value) && value == 0x1a2B, "hex offset");
    HDCheck(HDHexParseOffset(@"  42  ", &value) && value == 42, "trimmed decimal offset");
    HDCheck(HDHexParseOffset(@"18446744073709551615", &value) && value == ULLONG_MAX, "maximum offset");
    HDCheck(!HDHexParseOffset(@"", &value), "empty offset rejected");
    HDCheck(!HDHexParseOffset(@"   ", &value), "whitespace-only offset rejected");
    HDCheck(!HDHexParseOffset(@"-1", &value), "negative offset rejected");
    HDCheck(!HDHexParseOffset(@"+1", &value), "positive sign rejected");
    HDCheck(!HDHexParseOffset(@"123junk", &value), "trailing junk rejected");
    HDCheck(!HDHexParseOffset(@"0x", &value), "empty hexadecimal body rejected");
    HDCheck(!HDHexParseOffset(@"0xgg", &value), "invalid hexadecimal digit rejected");
    HDCheck(!HDHexParseOffset(@"18446744073709551616", &value), "decimal overflow rejected");
    HDCheck(!HDHexParseOffset(@"0x10000000000000000", &value), "hex overflow rejected");

    NSString *limit = [@"a" stringByPaddingToLength:HDHexSearchMaximumInputBytes
                                            withString:@"a"
                                       startingAtIndex:0];
    NSString *over = [limit stringByAppendingString:@"a"];
    HDCheck(HDHexSearchInputWithinLimit(limit), "maximum search input accepted");
    HDCheck(!HDHexSearchInputWithinLimit(over), "oversized search input rejected");
    HDCheck(HDHexSearchInputWithinLimit(@"hé"), "valid UTF-8 search input accepted");
    return 0;
}
