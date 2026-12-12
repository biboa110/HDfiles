//
//  HDSQLiteViewer.h
//  HD Files
//
//  SQLite viewer and editor: tables and views, rows, single-row details,
//  SQL queries and CSV export. Works on a private copy of the database (and
//  its -wal file) in HD Files' temporary folder. Edit changes that copy; only
//  Save writes it back over the app's database (see HDSQLiteSave.h).
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface HDSQLiteViewController : UITableViewController
- (instancetype)initWithPath:(NSString *)path;
// readOnly: no Edit (backups, read-only places).
- (instancetype)initWithPath:(NSString *)path readOnly:(BOOL)readOnly;
@end

// Whether the first bytes of a file are an SQLite 3 header.
BOOL hd_is_sqlite_header(NSData *head);

NS_ASSUME_NONNULL_END
