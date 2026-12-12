//
//  HDSyntaxTests.m
//  Tokenizer checks for the text viewer's syntax highlighting.
//

#import <Foundation/Foundation.h>
#import "HDSyntax.h"

static int failures;
#define CHECK(cond) do { if (!(cond)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #cond); failures++; } } while (0)

// The kind of the token covering text[at], or 0.
static HDSyntaxKind KindAt(NSString *text, NSString *language, NSString *needle)
{
    NSData *data = hd_syntax_tokens(text, language, nil);
    NSRange where = [text rangeOfString:needle];
    if (!data || where.location == NSNotFound) return 0;
    const HDSyntaxToken *t = data.bytes;
    for (NSUInteger i = 0; i < data.length / sizeof(HDSyntaxToken); i++)
        if (NSLocationInRange(where.location, t[i].range) && NSMaxRange(where) <= NSMaxRange(t[i].range)) return t[i].kind;
    return 0;
}

static void TestLanguages(void)
{
    CHECK([hd_syntax_language(@"Info.plist", nil) isEqualToString:@"xml"]);
    CHECK([hd_syntax_language(@"a.JSON", nil) isEqualToString:@"json"]);
    CHECK([hd_syntax_language(@"main.m", nil) isEqualToString:@"c"]);
    CHECK([hd_syntax_language(@".zshrc", nil) isEqualToString:@"shell"]);
    CHECK([hd_syntax_language(@"run", @"#!/usr/bin/env python3\nprint(1)") isEqualToString:@"python"]);
    CHECK([hd_syntax_language(@"run", @"#!/bin/sh\necho hi") isEqualToString:@"shell"]);
    CHECK([hd_syntax_language(@"data", @"  {\"a\": 1}") isEqualToString:@"json"]);
    CHECK([hd_syntax_language(@"data", @"<?xml version=\"1.0\"?><a/>") isEqualToString:@"xml"]);
    CHECK(hd_syntax_language(@"notes.txt", @"hello") == nil);
    CHECK(hd_syntax_language(@"data", @"{ not json") == nil);
}

static void TestTokens(void)
{
    // Every language's expression compiles.
    for (NSString *l in @[@"xml", @"json", @"css", @"sql", @"ini", @"yaml", @"markdown", @"python", @"shell", @"ruby",
                          @"lua", @"c", @"js", @"swift", @"java", @"go", @"rust"])
        CHECK(hd_syntax_tokens(@"x = 1 // y\n", l, nil) != nil);
    CHECK(hd_syntax_tokens(@"x", @"nope", nil) == nil);

    NSString *c = @"#import <Foundation/Foundation.h>\n// note\nNSString *s = @\"http://x // not a comment\";\n"
                   "/* block\n comment */ int n = 0x1F; return YES;";
    CHECK(KindAt(c, @"c", @"#import") == HDSyntaxPreprocessor);
    CHECK(KindAt(c, @"c", @"// note") == HDSyntaxComment);
    CHECK(KindAt(c, @"c", @"// not a comment") == HDSyntaxString);   // inside the string
    CHECK(KindAt(c, @"c", @" comment */") == HDSyntaxComment);
    CHECK(KindAt(c, @"c", @"0x1F") == HDSyntaxNumber);
    CHECK(KindAt(c, @"c", @"return") == HDSyntaxKeyword);
    CHECK(KindAt(c, @"c", @"YES") == HDSyntaxKeyword);
    CHECK(KindAt(@"/* never closed", @"c", @"never") == HDSyntaxComment);

    NSString *json = @"{\"name\": \"value: x\", \"n\": -1.5e3, \"ok\": true, \"none\": null}";
    CHECK(KindAt(json, @"json", @"\"name\"") == HDSyntaxKey);
    CHECK(KindAt(json, @"json", @"\"value: x\"") == HDSyntaxString);
    CHECK(KindAt(json, @"json", @"1.5e3") == HDSyntaxNumber);
    CHECK(KindAt(json, @"json", @"true") == HDSyntaxKeyword);

    NSString *xml = @"<?xml version=\"1.0\"?>\n<!-- c -->\n<dict a=\"1\">\n<key>Name</key><string>a &amp; b</string>\n</dict>";
    CHECK(KindAt(xml, @"xml", @"<?xml") == HDSyntaxPreprocessor);
    CHECK(KindAt(xml, @"xml", @"<!-- c -->") == HDSyntaxComment);
    CHECK(KindAt(xml, @"xml", @"<dict") == HDSyntaxTag);
    CHECK(KindAt(xml, @"xml", @"a=") == HDSyntaxAttribute || KindAt(xml, @"xml", @"a") == HDSyntaxAttribute);
    CHECK(KindAt(xml, @"xml", @"\"1\"") == HDSyntaxString);
    CHECK(KindAt(xml, @"xml", @"&amp;") == HDSyntaxKeyword);
    CHECK(KindAt(xml, @"xml", @"Name") == 0);   // text content stays plain

    NSString *py = @"#!/usr/bin/env python3\n# hi\ndef f(x):\n    return \"a # b\" if x else '''doc\nmore'''\n";
    CHECK(KindAt(py, @"python", @"#!/usr") == HDSyntaxPreprocessor);
    CHECK(KindAt(py, @"python", @"# hi") == HDSyntaxComment);
    CHECK(KindAt(py, @"python", @"def") == HDSyntaxKeyword);
    CHECK(KindAt(py, @"python", @"a # b") == HDSyntaxString);
    CHECK(KindAt(py, @"python", @"more") == HDSyntaxString);

    NSString *sh = @"echo \"$HOME\" # comment\nURL=http://a#b\n";
    CHECK(KindAt(sh, @"shell", @"# comment") == HDSyntaxComment);
    CHECK(KindAt(sh, @"shell", @"#b") == 0);   // not a comment inside a word

    NSString *sql = @"SELECT name FROM t WHERE a = 'it''s' -- c\n";
    CHECK(KindAt(sql, @"sql", @"SELECT") == HDSyntaxKeyword);
    CHECK(KindAt(sql, @"sql", @"'it''s'") == HDSyntaxString);
    CHECK(KindAt(sql, @"sql", @"-- c") == HDSyntaxComment);

    NSString *css = @"body .x { color: #fff; margin: 4px !important; }";
    CHECK(KindAt(css, @"css", @"color") == HDSyntaxKey);
    CHECK(KindAt(css, @"css", @"#fff") == HDSyntaxNumber);
    CHECK(KindAt(css, @"css", @"body") == HDSyntaxTag);
    CHECK(KindAt(css, @"css", @".x") == HDSyntaxTag);
    // A class or id written onto a name keeps its "." or "#".
    NSString *compound = @"div.foo, li#main, .a.b { color: red; }";
    CHECK(KindAt(compound, @"css", @"div") == HDSyntaxTag);
    CHECK(KindAt(compound, @"css", @".foo") == HDSyntaxTag);
    CHECK(KindAt(compound, @"css", @"#main") == HDSyntaxTag);
    CHECK(KindAt(compound, @"css", @".b") == HDSyntaxTag);
    // Long literals and blobs: linear time, and the text after them is still colored.
    NSMutableString *blob = [NSMutableString new];
    while (blob.length < 300000) [blob appendString:@"iVBORw0KGgo/AAAANSUhEUgAA+abcDEF0123456789"];
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    NSString *bigCSS = [NSString stringWithFormat:@"a { background: url(data:image/png;base64,%@); }\nh1 { color: #fff; }", blob];
    CHECK(KindAt(bigCSS, @"css", @"#fff") == HDSyntaxNumber);
    CHECK(KindAt(bigCSS, @"css", @"h1") == HDSyntaxTag);
    NSString *bigJSON = [NSString stringWithFormat:@"{\"blob\": \"%@\", \"n\": true}", blob];
    CHECK(KindAt(bigJSON, @"json", @"true") == HDSyntaxKeyword);
    NSString *bigC = [NSString stringWithFormat:@"char *s = \"%@\"; // tail", blob];
    CHECK(KindAt(bigC, @"c", @"// tail") == HDSyntaxComment);
    CHECK(CFAbsoluteTimeGetCurrent() - t0 < 5.0);

    NSString *yaml = @"name: app # c\nlist:\n  - enabled: true\n";
    CHECK(KindAt(yaml, @"yaml", @"name") == HDSyntaxKey);
    CHECK(KindAt(yaml, @"yaml", @"# c") == HDSyntaxComment);
    CHECK(KindAt(yaml, @"yaml", @"true") == HDSyntaxKeyword);

    // Limits and cancellation.
    NSString *big = [@"" stringByPaddingToLength:kHDSyntaxMaxLength + 1 withString:@"a" startingAtIndex:0];
    CHECK(hd_syntax_tokens(big, @"c", nil) == nil);
    NSMutableString *many = [NSMutableString new];
    for (int i = 0; i < 5000; i++) [many appendString:@"int x = 1;\n"];
    CHECK(hd_syntax_tokens(many, @"c", ^BOOL { return YES; }) == nil);
    NSDate *start = NSDate.date;
    CHECK(hd_syntax_tokens(many, @"c", nil).length > 0);
    CHECK(-start.timeIntervalSinceNow < 2.0);
}

int main(void)
{
    @autoreleasepool {
        TestLanguages();
        TestTokens();
        if (failures) { fprintf(stderr, "%d syntax check(s) failed\n", failures); return 1; }
        puts("All syntax highlighting tests passed.");
    }
    return 0;
}
