//
//  HDHexViewer.h
//  HD Files
//
//  Hex viewer and editor for files of any size: reads in pages on demand,
//  go to offset, find hex or text, overwrite bytes in place (hd_patch, with a
//  backup first). Never changes the file's size.
//

#import <UIKit/UIKit.h>
#import "HDEditing.h"

NS_ASSUME_NONNULL_BEGIN

@interface HDHexViewController : UITableViewController <HDUnsavedEditing>
- (instancetype)initWithPath:(NSString *)path readOnly:(BOOL)readOnly;
@end

NS_ASSUME_NONNULL_END
