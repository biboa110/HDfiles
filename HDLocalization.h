//
//  HDLocalization.h
//  HD Files
//
//  Shared runtime localization helpers. English source strings are the keys;
//  the <lang>.lproj tables supply the translations and en.lproj is the
//  identity fallback.
//
//  Keys and presentation text are different things. HDLocalized and every
//  helper that takes a key (hd_alert_controller, hd_alert_action, hd_alert,
//  HDLocalizedNullable) look the text up. Text that is already localized, or
//  raw data (file, plist key, column, app names, error strings), must be
//  wrapped in HDVerbatim so it is shown exactly as it is: in Italian "Date"
//  becomes "Data", which would otherwise be translated again to "Dati".
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// The language picked in HD Files' Settings is stored under this key. Its
// table is loaded directly, so the choice doesn't depend on iOS applying
// AppleLanguages at launch: an app run inside another app's process
// (LiveContainer) starts in the host's language whatever it stored (#77).
extern NSString *const HDLanguageDefaultsKey;

// The language whose table HDLocalized reads: the picked one when the app
// ships it, otherwise the one iOS launched the app in. Fixed at first use;
// a new pick applies at the next start.
NSString *HDLanguageInUse(void);

NSString *HDLocalized(NSString *key);
NSString *_Nullable HDLocalizedNullable(NSString *_Nullable text);
NSString *HDLocalizedFormat(NSString *key, ...) NS_FORMAT_FUNCTION(1, 2);

// Marks text as final presentation text: the key-taking helpers return it
// unchanged. The mark is kept by -copy but not by derived strings
// (appending, formatting), so wrap the final string.
NSString *_Nullable HDVerbatim(NSString *_Nullable text);
BOOL HDIsVerbatim(NSString *_Nullable text);

NS_ASSUME_NONNULL_END
