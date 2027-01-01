// WQMusicImport.m
// See WQMusicImport.h for the stage-1 safety contract.

#import "WQMusicImport.h"
#import "WQAccess.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import "WQSQLiteSave.h"
#import <sqlite3.h>
#import <stdlib.h>
#import <limits.h>
#import <CommonCrypto/CommonDigest.h>
#import <sys/stat.h>

@interface WQStorageInspectorViewController : UITableViewController <UISearchResultsUpdating>
@end

static NSString *const kWQMusicDir = @"/private/var/mobile/Media/iTunes_Control/Music";
static NSString *const kWQMediaDatabase =
    @"/private/var/mobile/Media/iTunes_Control/iTunes/MediaLibrary.sqlitedb";


static NSString *WQSHA1Hex(NSData *data) {
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:40];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++)
        [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

@interface WQMusicImportViewController () <UIDocumentPickerDelegate>
@property (nonatomic, strong) UITextView *logView;
@property (nonatomic, copy, nullable) NSURL *pickedSong;
@property (nonatomic, copy, nullable) NSString *stagedSongPath;
@property (nonatomic, copy) NSArray<NSString *> *stagedSongPaths;
@property (nonatomic, strong, nullable) NSDictionary *songMetadata;
@property (nonatomic, copy, nullable) NSURL *lastReportURL;
@property (nonatomic, assign) BOOL skipInspect;
- (NSURL *)documentsURL;
- (NSString *)logFilePath;
- (void)showPreviousLog;
- (void)log:(NSString *)line;
- (BOOL)importPickedSong;
@end

@implementation WQMusicImportViewController

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = @"Music Import";
    self.view.backgroundColor = UIColor.systemBackgroundColor;

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];

    UILayoutGuide *guide = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:guide.topAnchor constant:16],
        [stack.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor constant:-16],
        [stack.bottomAnchor constraintEqualToAnchor:guide.bottomAnchor constant:-16],
    ]];

    UILabel *intro = [[UILabel alloc] init];
    intro.numberOfLines = 0;
    intro.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    intro.text = @"Stage 2: pick a song, then import it into Apple Music by "
                  "cloning the template row your synced song created. A backup "
                  "is saved first. Close the Music app before importing.";
    [stack addArrangedSubview:intro];

    [stack addArrangedSubview:[self buttonWithTitle:@"1. Back Up + Inspect Music Library"
                                             action:@selector(inspectLibrary)]];
    [stack addArrangedSubview:[self buttonWithTitle:@"2. Pick Songs (MP3 / M4A)"
                                             action:@selector(pickSong)]];
    [stack addArrangedSubview:[self buttonWithTitle:@"3. Import Picked Song into Apple Music"
                                             action:@selector(confirmImport)]];
    [stack addArrangedSubview:[self buttonWithTitle:@"Share Schema Report"
                                             action:@selector(shareReport)]];
    [stack addArrangedSubview:[self buttonWithTitle:@"Restore Latest Library Backup"
                                             action:@selector(confirmRestore)]];
    [stack addArrangedSubview:[self buttonWithTitle:@"Delete All Imported Songs"
                                             action:@selector(confirmDeleteAllImported)]];
    [stack addArrangedSubview:[self buttonWithTitle:@"Storage Inspector"
                                             action:@selector(openStorageInspector)]];

    self.logView = [[UITextView alloc] init];
    self.logView.editable = NO;
    self.logView.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    self.logView.layer.borderWidth = 1;
    self.logView.layer.borderColor = UIColor.separatorColor.CGColor;
    self.logView.layer.cornerRadius = 8;
    [stack addArrangedSubview:self.logView];
    [self.logView.heightAnchor constraintGreaterThanOrEqualToConstant:240].active = YES;

    [self showPreviousLog];
    [self log:@"Ready."];
    [self log:[NSString stringWithFormat:@"Music folder: %@", kWQMusicDir]];
    [self log:[NSString stringWithFormat:@"Database: %@", kWQMediaDatabase]];
}

- (UIButton *)buttonWithTitle:(NSString *)title action:(SEL)action
{
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeading;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (NSString *)logFilePath
{
    return [[self documentsURL].path
        stringByAppendingPathComponent:@"MusicImportLog.txt"];
}

// The log is also written to a file as it happens, so if the app crashes
// or is closed mid-batch, reopening this screen shows exactly where the
// last batch stopped instead of losing the log with the app.
- (void)showPreviousLog
{
    NSString *path = [self logFilePath];
    NSString *saved = [NSString stringWithContentsOfFile:path
        encoding:NSUTF8StringEncoding error:nil];
    if (!saved.length) return;
    // Keep the file from growing forever: once it passes ~512 KB, keep
    // only its second half.
    if (saved.length > 512 * 1024) {
        saved = [saved substringFromIndex:saved.length / 2];
        NSRange firstBreak = [saved rangeOfString:@"\n"];
        if (firstBreak.location != NSNotFound)
            saved = [saved substringFromIndex:firstBreak.location + 1];
        [saved writeToFile:path atomically:YES
            encoding:NSUTF8StringEncoding error:nil];
    }
    NSArray<NSString *> *lines = [saved componentsSeparatedByString:@"\n"];
    NSUInteger start = lines.count > 31 ? lines.count - 31 : 0;
    NSArray<NSString *> *tail =
        [lines subarrayWithRange:NSMakeRange(start, lines.count - start)];
    self.logView.text = [NSString stringWithFormat:
        @"--- Previous session (saved log, last lines) ---\n%@\n"
         "--- New session ---\n",
        [tail componentsJoinedByString:@"\n"]];
    NSRange end = NSMakeRange(self.logView.text.length, 0);
    [self.logView scrollRangeToVisible:end];
}

- (void)log:(NSString *)line
{
    NSString *text = self.logView.text ?: @"";
    self.logView.text = [text stringByAppendingFormat:@"%@\n", line];
    NSRange end = NSMakeRange(self.logView.text.length, 0);
    [self.logView scrollRangeToVisible:end];
    NSString *path = [self logFilePath];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!handle) {
        [NSFileManager.defaultManager createFileAtPath:path
            contents:nil attributes:nil];
        handle = [NSFileHandle fileHandleForWritingAtPath:path];
    }
    if (handle) {
        @try {
            [handle seekToEndOfFile];
            [handle writeData:[[line stringByAppendingString:@"\n"]
                dataUsingEncoding:NSUTF8StringEncoding]];
            [handle synchronizeFile];
        } @catch (__unused NSException *exception) {
            // A failed log write must never crash an import.
        }
        [handle closeFile];
    }
}

- (NSURL *)documentsURL
{
    return [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory
                                                inDomains:NSUserDomainMask].firstObject;
}

- (NSString *)timestamp
{
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"yyyyMMdd-HHmmss";
    return [formatter stringFromDate:[NSDate date]];
}

#pragma mark - Inspect

- (void)inspectLibrary
{
    NSFileManager *fm = NSFileManager.defaultManager;
    wq_grant(@"/private/var/mobile/Media");
    wq_grant(@"/private/var/mobile/Media/iTunes_Control/iTunes");
    wq_grant(kWQMusicDir);
    if (![fm fileExistsAtPath:kWQMediaDatabase]) {
        [self log:@"ERROR: MediaLibrary.sqlitedb is not visible from here."];
        [self log:@"Open the Media folder in WQ Files first so the access route is active, then retry."];
        return;
    }

    NSURL *backupDir = [[self documentsURL] URLByAppendingPathComponent:@"MusicImportBackups"
                                                            isDirectory:YES];
    NSError *error = nil;
    [fm createDirectoryAtURL:backupDir withIntermediateDirectories:YES attributes:nil error:&error];
    if (error) {
        [self log:[NSString stringWithFormat:@"ERROR creating backup folder: %@", error.localizedDescription]];
        return;
    }

    NSString *stamp = [self timestamp];
    NSURL *backup = [backupDir URLByAppendingPathComponent:
                     [NSString stringWithFormat:@"MediaLibrary-%@.sqlitedb", stamp]];
    if (![fm copyItemAtPath:kWQMediaDatabase toPath:backup.path error:&error]) {
        [self log:[NSString stringWithFormat:@"ERROR backing up database: %@", error.localizedDescription]];
        return;
    }
    for (NSString *suffix in @[@"-wal", @"-shm"]) {
        NSString *sidecar = [kWQMediaDatabase stringByAppendingString:suffix];
        if ([fm fileExistsAtPath:sidecar]) {
            [fm copyItemAtPath:sidecar
                        toPath:[backup.path stringByAppendingString:suffix]
                         error:nil];
        }
    }
    [self log:[NSString stringWithFormat:@"Backup saved: %@", backup.lastPathComponent]];

    NSDictionary *report = [self schemaReportForDatabaseAtPath:backup.path];
    if (!report) return;

    NSURL *reportURL = [backupDir URLByAppendingPathComponent:
                        [NSString stringWithFormat:@"schema-report-%@.json", stamp]];
    NSData *json = [NSJSONSerialization dataWithJSONObject:report
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:&error];
    if (!json || ![json writeToURL:reportURL options:NSDataWritingAtomic error:&error]) {
        [self log:[NSString stringWithFormat:@"ERROR writing report: %@", error.localizedDescription]];
        return;
    }
    self.lastReportURL = reportURL;
    [self log:[NSString stringWithFormat:@"Tables: %@", report[@"table_count"]]];
    [self log:[NSString stringWithFormat:@"Track locations: %@", report[@"track_location_count"]]];
    [self log:[NSString stringWithFormat:@"Report ready: %@", reportURL.lastPathComponent]];
    [self log:@"Share the report (not the database) to map the import rows for this iOS version."];
}


- (NSArray<NSDictionary *> *)rowsForSQL:(const char *)sql db:(sqlite3 *)db
{
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(db, sql, -1, &stmt, NULL) != SQLITE_OK) {
        sqlite3_finalize(stmt);
        return rows;
    }
    int cols = sqlite3_column_count(stmt);
    while (sqlite3_step(stmt) == SQLITE_ROW) {
        NSMutableDictionary *row = [NSMutableDictionary dictionary];
        for (int i = 0; i < cols; i++) {
            const char *name = sqlite3_column_name(stmt, i);
            NSString *key = name ? [NSString stringWithUTF8String:name] : [NSString stringWithFormat:@"col%d", i];
            int type = sqlite3_column_type(stmt, i);
            if (type == SQLITE_INTEGER) row[key] = @(sqlite3_column_int64(stmt, i));
            else if (type == SQLITE_FLOAT) row[key] = @(sqlite3_column_double(stmt, i));
            else if (type == SQLITE_TEXT) {
                const unsigned char *text = sqlite3_column_text(stmt, i);
                row[key] = text ? [NSString stringWithUTF8String:(const char *)text] : @"";
            } else if (type == SQLITE_BLOB) {
                row[key] = @{@"blob_bytes": @(sqlite3_column_bytes(stmt, i))};
            } else row[key] = [NSNull null];
        }
        [rows addObject:row];
    }
    sqlite3_finalize(stmt);
    return rows;
}

- (NSArray<NSDictionary *> *)redactedRows:(NSArray<NSDictionary *> *)rows
                            allowTextKeys:(NSSet<NSString *> *)allow
{
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *row in rows) {
        NSMutableDictionary *copy = [NSMutableDictionary dictionary];
        for (NSString *key in row) {
            id value = row[key];
            if ([value isKindOfClass:NSString.class] && ![allow containsObject:key]) {
                copy[key] = @{@"text_length": @([(NSString *)value length])};
            } else copy[key] = value;
        }
        [out addObject:copy];
    }
    return out;
}

- (nullable NSDictionary *)schemaReportForDatabaseAtPath:(NSString *)path
{
    sqlite3 *db = NULL;
    NSString *uri = [NSString stringWithFormat:@"file:%@?mode=ro",
                     [path stringByAddingPercentEncodingWithAllowedCharacters:
                      NSCharacterSet.URLPathAllowedCharacterSet]];
    if (sqlite3_open_v2(uri.UTF8String, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, NULL) != SQLITE_OK) {
        [self log:@"ERROR: could not open the backed-up database read-only."];
        if (db) sqlite3_close(db);
        return nil;
    }

    NSMutableDictionary *tables = [NSMutableDictionary dictionary];
    NSMutableDictionary *columnDetails = [NSMutableDictionary dictionary];
    NSMutableDictionary *rowCounts = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *locations = [NSMutableArray array];

    sqlite3_stmt *stmt = NULL;
    const char *tablesSQL =
        "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name";
    if (sqlite3_prepare_v2(db, tablesSQL, -1, &stmt, NULL) == SQLITE_OK) {
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            const unsigned char *name = sqlite3_column_text(stmt, 0);
            if (!name) continue;
            NSString *table = [NSString stringWithUTF8String:(const char *)name];
            NSMutableArray<NSString *> *columns = [NSMutableArray array];
            NSMutableArray<NSDictionary *> *details = [NSMutableArray array];
            NSString *pragma = [NSString stringWithFormat:@"PRAGMA table_info(\"%@\")", table];
            sqlite3_stmt *colStmt = NULL;
            if (sqlite3_prepare_v2(db, pragma.UTF8String, -1, &colStmt, NULL) == SQLITE_OK) {
                while (sqlite3_step(colStmt) == SQLITE_ROW) {
                    const unsigned char *col = sqlite3_column_text(colStmt, 1);
                    if (col) {
                        NSString *colName = [NSString stringWithUTF8String:(const char *)col];
                        [columns addObject:colName];
                        const unsigned char *type = sqlite3_column_text(colStmt, 2);
                        const unsigned char *dflt = sqlite3_column_text(colStmt, 4);
                        [details addObject:@{
                            @"name": colName,
                            @"type": type ? [NSString stringWithUTF8String:(const char *)type] : @"",
                            @"notnull": @(sqlite3_column_int(colStmt, 3)),
                            @"default": dflt ? [NSString stringWithUTF8String:(const char *)dflt] : [NSNull null],
                            @"pk": @(sqlite3_column_int(colStmt, 5)),
                        }];
                    }
                }
            }
            sqlite3_finalize(colStmt);
            tables[table] = columns;
            columnDetails[table] = details;
            NSString *countSQL = [NSString stringWithFormat:@"SELECT COUNT(*) FROM \"%@\"", table];
            sqlite3_stmt *countStmt = NULL;
            if (sqlite3_prepare_v2(db, countSQL.UTF8String, -1, &countStmt, NULL) == SQLITE_OK &&
                sqlite3_step(countStmt) == SQLITE_ROW) {
                rowCounts[table] = @(sqlite3_column_int64(countStmt, 0));
            }
            sqlite3_finalize(countStmt);

            if ([table isEqualToString:@"item_extra"] && [columns containsObject:@"location"]) {
                sqlite3_stmt *locStmt = NULL;
                const char *locSQL =
                    "SELECT location FROM item_extra WHERE location IS NOT NULL LIMIT 100000";
                if (sqlite3_prepare_v2(db, locSQL, -1, &locStmt, NULL) == SQLITE_OK) {
                    while (sqlite3_step(locStmt) == SQLITE_ROW) {
                        const unsigned char *loc = sqlite3_column_text(locStmt, 0);
                        if (loc) [locations addObject:[NSString stringWithUTF8String:(const char *)loc]];
                    }
                }
                sqlite3_finalize(locStmt);
            }
        }
    }
    sqlite3_finalize(stmt);

    NSArray *itemSamples = [self rowsForSQL:
        "SELECT i.item_pid,i.media_type,i.title_order,i.title_order_section,"
        "i.item_artist_pid,i.album_pid,i.album_artist_pid,i.composer_pid,i.genre_id,"
        "i.disc_number,i.track_number,i.base_location_id,i.remote_location_id,"
        "i.exclude_from_shuffle,i.keep_local,i.keep_local_status,i.in_my_library,"
        "i.is_compilation,i.date_added,i.date_downloaded,i.download_source_container_pid,"
        "e.disc_count,e.track_count,e.total_time_ms,e.year,e.location,e.file_size,"
        "e.integrity,e.date_modified,e.media_kind,e.content_rating,e.content_rating_level,"
        "e.is_user_disabled,e.bpm,e.category_id,e.location_kind_id,e.version,e.is_preorder "
        "FROM item i LEFT JOIN item_extra e ON e.item_pid=i.item_pid "
        "ORDER BY i.item_pid DESC LIMIT 5" db:db];
    NSMutableArray *itemSamplesSafe = [NSMutableArray array];
    for (NSDictionary *row in itemSamples) {
        NSMutableDictionary *copy = [row mutableCopy];
        id loc = copy[@"location"];
        if ([loc isKindOfClass:NSString.class]) {
            NSString *dir = [(NSString *)loc stringByDeletingLastPathComponent];
            NSString *ext = [(NSString *)loc pathExtension];
            copy[@"location"] = [NSString stringWithFormat:@"%@/<file>%@%@", dir,
                                 ext.length ? @"." : @"", ext];
        }
        [itemSamplesSafe addObject:copy];
    }
    NSNumber *samplePid = itemSamplesSafe.firstObject[@"item_pid"];
    NSDictionary *related = @{};
    if ([samplePid isKindOfClass:NSNumber.class]) {
        long long pid = samplePid.longLongValue;
        NSMutableDictionary *rel = [NSMutableDictionary dictionary];
        NSArray<NSString *> *relTables = @[@"item_playback", @"item_stats", @"item_store",
            @"container_item", @"item_search", @"artwork_token"];
        for (NSString *t in relTables) {
            NSString *sql = [NSString stringWithFormat:
                @"SELECT * FROM \"%@\" WHERE item_pid=%lld LIMIT 3", t, pid];
            rel[t] = [self redactedRows:[self rowsForSQL:sql.UTF8String db:db]
                          allowTextKeys:[NSSet set]];
        }
        related = rel;
    }
    NSDictionary *extra = @{
        @"report_version": @2,
        @"column_details": columnDetails,
        @"row_counts": rowCounts,
        @"base_locations": [self rowsForSQL:"SELECT * FROM base_location" db:db],
        @"db_info_safe": [self rowsForSQL:
            "SELECT primary_container_pid, media_folder_url FROM db_info" db:db],
        @"containers_summary": [self rowsForSQL:
            "SELECT distinguished_kind,container_type,contained_media_type,is_hidden,"
            "is_editable,parent_pid,COUNT(*) AS n FROM container "
            "GROUP BY distinguished_kind,container_type,contained_media_type,is_hidden,"
            "is_editable,parent_pid" db:db],
        @"item_distinct": [self rowsForSQL:
            "SELECT i.media_type,e.media_kind,e.location_kind_id,i.base_location_id,"
            "i.in_my_library,i.keep_local,COUNT(*) AS n FROM item i "
            "LEFT JOIN item_extra e ON e.item_pid=i.item_pid "
            "GROUP BY i.media_type,e.media_kind,e.location_kind_id,i.base_location_id,"
            "i.in_my_library,i.keep_local" db:db],
        @"max_pids": [self rowsForSQL:
            "SELECT (SELECT MAX(item_pid) FROM item) AS item_pid,"
            "(SELECT MAX(item_artist_pid) FROM item_artist) AS item_artist_pid,"
            "(SELECT MAX(album_pid) FROM album) AS album_pid,"
            "(SELECT MAX(album_artist_pid) FROM album_artist) AS album_artist_pid,"
            "(SELECT MAX(composer_pid) FROM composer) AS composer_pid,"
            "(SELECT MAX(genre_id) FROM genre) AS genre_id,"
            "(SELECT MAX(container_pid) FROM container) AS container_pid,"
            "(SELECT MAX(container_item_pid) FROM container_item) AS container_item_pid" db:db],
        @"item_samples": itemSamplesSafe,
        @"related_sample": related,
        @"schema_objects": [self rowsForSQL:
            "SELECT type,name,tbl_name,sql FROM sqlite_master "
            "WHERE type IN ('index','trigger','view') ORDER BY type,name" db:db],
        @"sort_map_sample": [self redactedRows:
            [self rowsForSQL:"SELECT * FROM sort_map LIMIT 10" db:db]
            allowTextKeys:[NSSet setWithObject:@"name_section"]],
        // Artwork structure only: types, token/path shapes, and which kind
        // of entity each row points at. No tokens or paths themselves.
        @"artwork_summary": @{
            @"best_by_type": [self rowsForSQL:
                "SELECT entity_type,artwork_type,artwork_variant_type,"
                "fetchable_artwork_source_type,COUNT(*) AS n,"
                "length(available_artwork_token) AS token_len,"
                "EXISTS(SELECT 1 FROM album a WHERE a.album_pid=best_artwork_token.entity_pid) AS is_album,"
                "EXISTS(SELECT 1 FROM item i WHERE i.item_pid=best_artwork_token.entity_pid) AS is_item,"
                "EXISTS(SELECT 1 FROM item_artist ia WHERE ia.item_artist_pid=best_artwork_token.entity_pid) AS is_item_artist,"
                "EXISTS(SELECT 1 FROM album_artist aa WHERE aa.album_artist_pid=best_artwork_token.entity_pid) AS is_album_artist "
                "FROM best_artwork_token GROUP BY entity_type,artwork_type,"
                "artwork_variant_type,fetchable_artwork_source_type,token_len,"
                "is_album,is_item,is_item_artist,is_album_artist" db:db],
            @"token_by_type": [self rowsForSQL:
                "SELECT entity_type,artwork_type,artwork_source_type,"
                "artwork_variant_type,COUNT(*) AS n,"
                "length(artwork_token) AS token_len,"
                "EXISTS(SELECT 1 FROM album a WHERE a.album_pid=artwork_token.entity_pid) AS is_album,"
                "EXISTS(SELECT 1 FROM item i WHERE i.item_pid=artwork_token.entity_pid) AS is_item "
                "FROM artwork_token GROUP BY entity_type,artwork_type,"
                "artwork_source_type,artwork_variant_type,token_len,is_album,is_item" db:db],
            @"artwork_by_type": [self rowsForSQL:
                "SELECT artwork_type,artwork_source_type,artwork_variant_type,"
                "COUNT(*) AS n,length(artwork_token) AS token_len,"
                "length(relative_path) AS path_len,"
                "CASE WHEN relative_path LIKE '%.%' THEN 'has_ext' ELSE 'no_ext' END AS path_ext "
                "FROM artwork GROUP BY artwork_type,artwork_source_type,"
                "artwork_variant_type,token_len,path_len,path_ext" db:db],
        },
    };
    sqlite3_close(db);

    NSUInteger sampleCount = MIN(locations.count, (NSUInteger)10);
    NSMutableDictionary *report = [@{
        @"ios_version": NSProcessInfo.processInfo.operatingSystemVersionString,
        @"table_count": @(tables.count),
        @"tables": tables,
        @"track_location_count": @(locations.count),
        @"sample_locations": [locations subarrayWithRange:NSMakeRange(0, sampleCount)],
    } mutableCopy];
    [report addEntriesFromDictionary:extra];
    return report;
}

#pragma mark - Pick + metadata

- (void)pickSong
{
    NSMutableArray<UTType *> *types = [NSMutableArray array];
    UTType *mp3 = [UTType typeWithFilenameExtension:@"mp3"];
    UTType *m4a = [UTType typeWithFilenameExtension:@"m4a"];
    if (mp3) [types addObject:mp3];
    if (m4a) [types addObject:m4a];
    if (types.count == 0) [types addObject:UTTypeAudio];

    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types];
    picker.delegate = self;
    picker.allowsMultipleSelection = YES;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls
{
    (void)controller;
    if (!urls.count) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *stageDir = [[self documentsURL] URLByAppendingPathComponent:@"MusicImportStaged"
                                                            isDirectory:YES];
    [fm createDirectoryAtURL:stageDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSMutableArray<NSString *> *stagedPaths = [NSMutableArray array];
    for (NSURL *url in urls) { @autoreleasepool {
        BOOL scoped = [url startAccessingSecurityScopedResource];
        NSString *name = url.lastPathComponent;
        NSURL *staged = [stageDir URLByAppendingPathComponent:name];
        int suffix = 2;
        while ([fm fileExistsAtPath:staged.path] &&
               [stagedPaths containsObject:staged.path]) {
            staged = [stageDir URLByAppendingPathComponent:
                [NSString stringWithFormat:@"%@-%d.%@",
                    name.stringByDeletingPathExtension, suffix++,
                    name.pathExtension]];
        }
        [fm removeItemAtURL:staged error:nil];
        NSError *error = nil;
        BOOL copied = [fm copyItemAtURL:url toURL:staged error:&error];
        if (scoped) [url stopAccessingSecurityScopedResource];
        if (!copied) {
            [self log:[NSString stringWithFormat:@"ERROR staging %@: %@",
                name, error.localizedDescription]];
            continue;
        }
        [stagedPaths addObject:staged.path];
        NSDictionary *meta = [self metadataForSongAtPath:staged.path];
        [self log:[NSString stringWithFormat:@"Picked: %@ — %@ (%@)",
            meta[@"title"], meta[@"artist"],
            [meta[@"artworkData"] isKindOfClass:NSData.class]
                ? @"artwork found" : @"no artwork"]];
    } }
    if (!stagedPaths.count) return;
    self.stagedSongPaths = stagedPaths;
    self.stagedSongPath = stagedPaths.firstObject;
    self.songMetadata = [self metadataForSongAtPath:stagedPaths.firstObject];
    [self log:[NSString stringWithFormat:
        @"%lu song(s) ready. Now close the Music app, then tap step 3 to import.",
        (unsigned long)stagedPaths.count]];
}

- (NSDictionary *)metadataForSongAtPath:(NSString *)path
{
    NSMutableDictionary *meta = [NSMutableDictionary dictionary];
    NSString *fallbackTitle = [path.lastPathComponent stringByDeletingPathExtension];
    meta[@"title"] = fallbackTitle.length ? fallbackTitle : @"Unknown Title";
    meta[@"artist"] = @"Unknown Artist";
    meta[@"album"] = @"Unknown Album";
    meta[@"albumArtist"] = @"";
    meta[@"composer"] = @"";
    meta[@"genre"] = @"";
    meta[@"year"] = @0;
    meta[@"trackNumber"] = @0;
    meta[@"discNumber"] = @1;
    meta[@"durationMs"] = @0;
    meta[@"sampleRate"] = @44100;
    meta[@"bitRate"] = @0;
    meta[@"artworkData"] = [NSNull null];
    meta[@"artworkExt"] = @"jpg";

    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
    double seconds = CMTimeGetSeconds(asset.duration);
    if (seconds > 0 && isfinite(seconds)) meta[@"durationMs"] = @(seconds * 1000.0);
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
    if (track) {
        if (track.estimatedDataRate > 0) meta[@"bitRate"] = @((long long)(track.estimatedDataRate / 1000.0));
        CMAudioFormatDescriptionRef format =
            (__bridge CMAudioFormatDescriptionRef)track.formatDescriptions.firstObject;
        if (format) {
            const AudioStreamBasicDescription *asbd =
                CMAudioFormatDescriptionGetStreamBasicDescription(format);
            if (asbd && asbd->mSampleRate > 0) meta[@"sampleRate"] = @(asbd->mSampleRate);
        }
    }
    for (AVMetadataItem *item in asset.commonMetadata) {
        if ([item.commonKey isEqualToString:AVMetadataCommonKeyArtwork] && item.dataValue.length) {
            meta[@"artworkData"] = item.dataValue;
            const unsigned char *bytes = item.dataValue.bytes;
            if (item.dataValue.length > 4 && bytes[0] == 0x89 && bytes[1] == 'P')
                meta[@"artworkExt"] = @"png";
            continue;
        }
        NSString *value = item.stringValue;
        if (!value.length) continue;
        if ([item.commonKey isEqualToString:AVMetadataCommonKeyTitle]) meta[@"title"] = value;
        else if ([item.commonKey isEqualToString:AVMetadataCommonKeyArtist]) meta[@"artist"] = value;
        else if ([item.commonKey isEqualToString:AVMetadataCommonKeyAlbumName]) meta[@"album"] = value;
        else if ([item.commonKey isEqualToString:AVMetadataCommonKeyCreator]) meta[@"composer"] = value;
    }
    for (AVMetadataItem *item in asset.metadata) {
        NSString *key = item.key.description.lowercaseString;
        NSString *value = item.stringValue;
        if (!value.length) continue;
        if ([key containsString:@"albumartist"] || [key containsString:@"album_artist"] ||
            [key containsString:@"aart"]) meta[@"albumArtist"] = value;
        else if ([key containsString:@"composer"] || [key containsString:@"tcom"]) meta[@"composer"] = value;
        else if ([key containsString:@"genre"] || [key containsString:@"tcon"]) meta[@"genre"] = value;
        else if ([key containsString:@"year"] || [key containsString:@"tdrc"] ||
                 [key containsString:@"tyer"]) meta[@"year"] = @([value integerValue]);
        else if ([key containsString:@"track"] || [key containsString:@"trck"])
            meta[@"trackNumber"] = @([value integerValue]);
        else if ([key containsString:@"disc"] || [key containsString:@"tpos"])
            meta[@"discNumber"] = @([value integerValue] > 0 ? [value integerValue] : 1);
    }
    if (![meta[@"albumArtist"] length]) meta[@"albumArtist"] = meta[@"artist"];
    return meta;
}

#pragma mark - Import (stage 2: clone the template row)

// Typed row read: values are NSNumber / NSString / NSData / NSNull.
- (nullable NSDictionary *)firstRowForSQL:(NSString *)sql db:(sqlite3 *)db
{
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &stmt, NULL) != SQLITE_OK) {
        sqlite3_finalize(stmt);
        return nil;
    }
    NSDictionary *row = nil;
    if (sqlite3_step(stmt) == SQLITE_ROW) {
        NSMutableDictionary *dict = [NSMutableDictionary dictionary];
        int cols = sqlite3_column_count(stmt);
        for (int i = 0; i < cols; i++) {
            const char *name = sqlite3_column_name(stmt, i);
            NSString *key = name ? [NSString stringWithUTF8String:name] : @"";
            int type = sqlite3_column_type(stmt, i);
            if (type == SQLITE_INTEGER) dict[key] = @(sqlite3_column_int64(stmt, i));
            else if (type == SQLITE_FLOAT) dict[key] = @(sqlite3_column_double(stmt, i));
            else if (type == SQLITE_TEXT) {
                const unsigned char *text = sqlite3_column_text(stmt, i);
                dict[key] = text ? [NSString stringWithUTF8String:(const char *)text] : @"";
            } else if (type == SQLITE_BLOB) {
                const void *bytes = sqlite3_column_blob(stmt, i);
                int length = sqlite3_column_bytes(stmt, i);
                dict[key] = bytes && length > 0 ? [NSData dataWithBytes:bytes length:(NSUInteger)length]
                                                : [NSData data];
            } else dict[key] = [NSNull null];
        }
        row = dict;
    }
    sqlite3_finalize(stmt);
    return row;
}

- (BOOL)execSQL:(NSString *)sql db:(sqlite3 *)db
{
    char *message = NULL;
    int rc = sqlite3_exec(db, sql.UTF8String, NULL, NULL, &message);
    if (rc != SQLITE_OK) {
        [self log:[NSString stringWithFormat:@"SQL error: %s",
                   message ? message : sqlite3_errmsg(db)]];
        sqlite3_free(message);
        return NO;
    }
    return YES;
}

// INSERT a clone of `template` into `table`, applying `overrides`.
- (BOOL)insertCloneInto:(NSString *)table
               template:(NSDictionary *)template
              overrides:(NSDictionary *)overrides
                     db:(sqlite3 *)db
{
    NSMutableDictionary *row = [template mutableCopy];
    [row addEntriesFromDictionary:overrides];
    NSArray<NSString *> *columns = [row.allKeys sortedArrayUsingSelector:@selector(compare:)];
    NSMutableArray<NSString *> *quoted = [NSMutableArray array];
    NSMutableArray<NSString *> *marks = [NSMutableArray array];
    for (NSString *column in columns) {
        [quoted addObject:[NSString stringWithFormat:@"\"%@\"", column]];
        [marks addObject:@"?"];
    }
    NSString *sql = [NSString stringWithFormat:@"INSERT INTO \"%@\" (%@) VALUES (%@)",
                     table, [quoted componentsJoinedByString:@","],
                     [marks componentsJoinedByString:@","]];
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &stmt, NULL) != SQLITE_OK) {
        [self log:[NSString stringWithFormat:@"SQL prepare error (%@): %s", table, sqlite3_errmsg(db)]];
        sqlite3_finalize(stmt);
        return NO;
    }
    for (NSUInteger i = 0; i < columns.count; i++) {
        id value = row[columns[i]];
        int index = (int)i + 1;
        if ([value isKindOfClass:NSNumber.class]) {
            const char *type = [(NSNumber *)value objCType];
            if (type[0] == 'd' || type[0] == 'f')
                sqlite3_bind_double(stmt, index, [(NSNumber *)value doubleValue]);
            else sqlite3_bind_int64(stmt, index, [(NSNumber *)value longLongValue]);
        } else if ([value isKindOfClass:NSString.class]) {
            sqlite3_bind_text(stmt, index, [(NSString *)value UTF8String], -1, SQLITE_TRANSIENT);
        } else if ([value isKindOfClass:NSData.class]) {
            sqlite3_bind_blob(stmt, index, [(NSData *)value bytes],
                              (int)[(NSData *)value length], SQLITE_TRANSIENT);
        } else sqlite3_bind_null(stmt, index);
    }
    BOOL ok = sqlite3_step(stmt) == SQLITE_DONE;
    if (!ok) [self log:[NSString stringWithFormat:@"SQL insert error (%@): %s", table, sqlite3_errmsg(db)]];
    sqlite3_finalize(stmt);
    return ok;
}

- (long long)randomPID
{
    long long pid = 0;
    while (pid == 0 || pid == LLONG_MIN) arc4random_buf(&pid, sizeof(pid));
    return pid;
}

- (long long)orderValueForName:(NSString *)name section:(long long *)section
{
    NSString *upper = name.uppercaseString;
    unichar first = upper.length ? [upper characterAtIndex:0] : 0;
    if (section) *section = (first >= 'A' && first <= 'Z') ? (long long)(first - 'A') : 27;
    // Packed first bytes: approximate alphabetical order, like the real
    // name_order values (which are uint32-range).
    unsigned char bytes[4] = {0, 0, 0, 0};
    NSData *utf8 = [upper dataUsingEncoding:NSUTF8StringEncoding];
    [utf8 getBytes:bytes length:MIN(utf8.length, (NSUInteger)4)];
    return (long long)(((uint32_t)bytes[0] << 24) | ((uint32_t)bytes[1] << 16) |
                       ((uint32_t)bytes[2] << 8) | (uint32_t)bytes[3]);
}

- (void)ensureSortMapName:(NSString *)name order:(long long)order
                  section:(long long)section db:(sqlite3 *)db
{
    if (!name.length) return;
    NSString *escaped = [name stringByReplacingOccurrencesOfString:@"'" withString:@"''"];
    NSDictionary *existing = [self firstRowForSQL:
        [NSString stringWithFormat:@"SELECT name FROM sort_map WHERE name='%@'", escaped] db:db];
    if (existing) return;
    [self execSQL:[NSString stringWithFormat:
        @"INSERT OR IGNORE INTO sort_map (name,name_order,name_section,sort_key) "
         "VALUES ('%@',%lld,%lld,x'')", escaped, order, section] db:db];
}

// Find an entity row by name, or clone the template entity with a new PID.
- (long long)entityPIDForTable:(NSString *)table
                       idColumn:(NSString *)idColumn
                     nameColumn:(NSString *)nameColumn
                           name:(NSString *)name
                   templatePID:(long long)templatePID
                      newItemPID:(long long)newItemPID
                   extraOverrides:(NSDictionary *)extraOverrides
                             db:(sqlite3 *)db
{
    NSString *escaped = [name stringByReplacingOccurrencesOfString:@"'" withString:@"''"];
    NSDictionary *existing = [self firstRowForSQL:[NSString stringWithFormat:
        @"SELECT \"%@\" AS pid FROM \"%@\" WHERE \"%@\"='%@' COLLATE NOCASE LIMIT 1",
        idColumn, table, nameColumn, escaped] db:db];
    if ([existing[@"pid"] isKindOfClass:NSNumber.class])
        return [existing[@"pid"] longLongValue];

    NSDictionary *template = [self firstRowForSQL:[NSString stringWithFormat:
        @"SELECT * FROM \"%@\" WHERE \"%@\"=%lld", table, idColumn, templatePID] db:db];
    if (!template) return 0;
    long long pid = [self randomPID];
    NSMutableDictionary *overrides = [NSMutableDictionary dictionary];
    overrides[idColumn] = @(pid);
    overrides[nameColumn] = name;
    NSString *sortColumn = [@"sort_" stringByAppendingString:nameColumn];
    if (template[sortColumn]) overrides[sortColumn] = [NSNull null];
    if (template[@"grouping_key"]) overrides[@"grouping_key"] = [NSNull null];
    if (template[@"app_data"]) overrides[@"app_data"] = [NSNull null];
    if (template[@"representative_item_pid"]) overrides[@"representative_item_pid"] = @(newItemPID);
    if (template[@"sync_id"]) overrides[@"sync_id"] = @([self randomPID]);
    if (template[@"store_id"]) overrides[@"store_id"] = @0;
    if (template[@"cloud_library_id"]) overrides[@"cloud_library_id"] = @"";
    if (template[@"cloud_universal_library_id"]) overrides[@"cloud_universal_library_id"] = @"";
    [overrides addEntriesFromDictionary:extraOverrides ?: @{}];
    if (![self insertCloneInto:table template:template overrides:overrides db:db]) return 0;
    return pid;
}

- (BOOL)copyFileStreaming:(NSString *)src to:(NSString *)dst
{
    NSString *error = nil;
    return wq_copy_to_local(src, dst, &error);
}


// Clone the template album's artwork rows for targetAlbumPID, writing the
// embedded cover into the same artwork cache folder the template uses.
// Returns the created file path, or nil (artwork is optional; import goes on).
- (nullable NSString *)attachArtwork:(NSData *)artworkData
                                 ext:(NSString *)ext
                    templateAlbumPID:(long long)templateAlbumPID
                      targetAlbumPID:(long long)targetAlbumPID
                       albumEntityPID:(long long)albumEntityPID
                                  db:(sqlite3 *)db
{
    if (!artworkData.length || !targetAlbumPID) return nil;
    NSDictionary *best = [self firstRowForSQL:[NSString stringWithFormat:
        @"SELECT * FROM best_artwork_token WHERE entity_pid=%lld LIMIT 1",
        templateAlbumPID] db:db];
    if (!best) best = [self firstRowForSQL:@"SELECT * FROM best_artwork_token LIMIT 1" db:db];
    NSDictionary *tokenRow = [self firstRowForSQL:[NSString stringWithFormat:
        @"SELECT * FROM artwork_token WHERE entity_pid=%lld LIMIT 1",
        templateAlbumPID] db:db];
    if (!tokenRow) tokenRow = [self firstRowForSQL:@"SELECT * FROM artwork_token LIMIT 1" db:db];
    NSString *templateToken = best[@"available_artwork_token"];
    NSDictionary *artworkRow = nil;
    if ([templateToken isKindOfClass:NSString.class] && templateToken.length) {
        NSString *escaped = [templateToken stringByReplacingOccurrencesOfString:@"'"
                                                                     withString:@"''"];
        artworkRow = [self firstRowForSQL:[NSString stringWithFormat:
            @"SELECT * FROM artwork WHERE artwork_token='%@' LIMIT 1", escaped] db:db];
    }
    if (!artworkRow) artworkRow = [self firstRowForSQL:@"SELECT * FROM artwork LIMIT 1" db:db];
    NSString *relativePath = artworkRow[@"relative_path"];
    if (![relativePath isKindOfClass:NSString.class] || !relativePath.length) {
        [self log:@"Artwork: no template artwork path; skipping cover."];
        return nil;
    }
    NSString *templateExt = relativePath.pathExtension.lowercaseString;
    if (templateExt.length &&
        ![@[@"jpg", @"jpeg", @"png"] containsObject:templateExt]) {
        [self log:[NSString stringWithFormat:
            @"Artwork: template cover format .%@ not supported yet; skipping.", templateExt]];
        return nil;
    }
    // Match the template token's exact shape (length + character classes):
    // Apple's own token is only 3 characters, not a UUID, and Music may
    // ignore a token it can't parse.
    NSString *token = nil;
    if ([templateToken isKindOfClass:NSString.class] && templateToken.length) {
        for (int attempt = 0; attempt < 50 && !token; attempt++) {
            NSMutableString *shaped = [NSMutableString stringWithCapacity:templateToken.length];
            for (NSUInteger i = 0; i < templateToken.length; i++) {
                unichar c = [templateToken characterAtIndex:i];
                if (c >= '0' && c <= '9')
                    [shaped appendFormat:@"%c", '0' + (int)arc4random_uniform(10)];
                else if (c >= 'a' && c <= 'f')
                    [shaped appendFormat:@"%c", "0123456789abcdef"[arc4random_uniform(16)]];
                else if (c >= 'g' && c <= 'z')
                    [shaped appendFormat:@"%c", 'a' + (int)arc4random_uniform(26)];
                else if (c >= 'A' && c <= 'F')
                    [shaped appendFormat:@"%c", "0123456789ABCDEF"[arc4random_uniform(16)]];
                else if (c >= 'G' && c <= 'Z')
                    [shaped appendFormat:@"%c", 'A' + (int)arc4random_uniform(26)];
                else
                    [shaped appendFormat:@"%C", c];
            }
            NSString *escaped = [shaped stringByReplacingOccurrencesOfString:@"'"
                                                                  withString:@"''"];
            NSDictionary *clash = [self firstRowForSQL:[NSString stringWithFormat:
                @"SELECT COUNT(*) AS n FROM artwork WHERE artwork_token='%@'", escaped] db:db];
            if (![clash[@"n"] longLongValue]) token = shaped;
        }
    }
    if (!token) token = NSUUID.UUID.UUIDString.lowercaseString;
    NSString *dir = relativePath.stringByDeletingLastPathComponent;
    // Match the template's naming: stem length and no extension when the
    // template has none.
    NSString *templateStem = relativePath.lastPathComponent.stringByDeletingPathExtension;
    // Apple's artwork filename is the last 38 hex chars of SHA1(token),
    // confirmed on-device. Music computes it from the token, so a random
    // stem is never found.
    NSString *stem = token;
    if (templateStem.length >= 8 && templateStem.length != token.length) {
        NSString *sha = WQSHA1Hex([token dataUsingEncoding:NSUTF8StringEncoding]);
        if (sha.length > templateStem.length) {
            // Directory is the SHA1 prefix, stem is the rest:
            // token 100 -> SHA1 310b86... -> path 31/0b86...
            dir = [sha substringToIndex:sha.length - templateStem.length];
            stem = [sha substringFromIndex:sha.length - templateStem.length];
        } else {
            stem = sha;
        }
    }
    NSString *fileName = templateExt.length
        ? [NSString stringWithFormat:@"%@.%@", stem, ext] : stem;
    [self log:[NSString stringWithFormat:
        @"Artwork: template entity_type %@, token length %lu, cover %lu bytes.",
        best[@"entity_type"] ?: tokenRow[@"entity_type"] ?: @"?",
        (unsigned long)([templateToken isKindOfClass:NSString.class]
            ? templateToken.length : 0),
        (unsigned long)artworkData.length]];
    NSString *newRelative = [dir stringByAppendingPathComponent:fileName];
    [self log:[NSString stringWithFormat:@"Artwork: writing cover to %@/", dir]];
    // relative_path is like "31/<hash>", relative to the artwork cache root.
    // Find the root where the template cover actually lives.
    NSArray<NSString *> *roots = @[
        @"/private/var/mobile/Media/iTunes_Control/iTunes/Artwork",
        @"/private/var/mobile/Media/iTunes_Control/Artwork",
        @"/private/var/mobile/Media/Artwork",
        @"/private/var/mobile/Media/iTunes_Control/iTunes",
        @"/private/var/mobile/Media",
    ];
    NSString *root = roots.firstObject;
    for (NSString *candidate in roots) {
        wq_grant(candidate);
        NSString *templateFile = [candidate stringByAppendingPathComponent:relativePath];
        wq_grant(templateFile.stringByDeletingLastPathComponent);
        wq_grant(templateFile);
        struct stat st;
        BOOL found = wq_stat(templateFile, &st) && S_ISREG(st.st_mode);
        NSString *listError = nil;
        NSArray<NSString *> *entries = wq_list(candidate, &listError);
        [self log:[NSString stringWithFormat:@"Artwork: root %@ entries %lu%@%@",
            candidate.lastPathComponent, (unsigned long)entries.count,
            entries.count ? [NSString stringWithFormat:@" (%@)",
                [[entries subarrayWithRange:NSMakeRange(0, MIN(entries.count, 4))]
                    componentsJoinedByString:@", "]] : @"",
            found ? @" TEMPLATE FOUND" : @""]];
        if (found) { root = candidate; break; }
        // One level down: maybe relative_path sits under a subfolder.
        for (NSString *entry in entries ?: @[]) {
            NSString *sub = [candidate stringByAppendingPathComponent:entry];
            NSString *nested = [sub stringByAppendingPathComponent:relativePath];
            wq_grant(sub);
            wq_grant(nested.stringByDeletingLastPathComponent);
            struct stat nst;
            if (wq_stat(nested, &nst) && S_ISREG(nst.st_mode)) {
                root = sub;
                [self log:[NSString stringWithFormat:
                    @"Artwork: template found under %@", sub]];
                found = YES;
                break;
            }
        }
        if (found) break;
    }
    NSString *destPath = [root stringByAppendingPathComponent:newRelative];
    wq_grant(root);
    wq_grant(destPath.stringByDeletingLastPathComponent);
    NSString *dirError = nil;
    wq_create_dir(destPath.stringByDeletingLastPathComponent, &dirError);
    [self log:[NSString stringWithFormat:@"Artwork: cache root %@", root]];
    // Match Apple's own cover file: same format and pixel dimensions.
    NSString *templateFile = [root stringByAppendingPathComponent:relativePath];
    NSString *readError = nil;
    NSData *templateData = wq_read(templateFile, 8 * 1024 * 1024, &readError);
    UIImage *templateCover = templateData ? [UIImage imageWithData:templateData] : nil;
    UIImage *cover = [UIImage imageWithData:artworkData];
    const unsigned char *tb = templateData.bytes;
    NSString *templateFormat = @"unknown";
    if (templateData.length > 3 && tb[0] == 0xFF && tb[1] == 0xD8) templateFormat = @"jpeg";
    else if (templateData.length > 4 && tb[0] == 0x89 && tb[1] == 'P') templateFormat = @"png";
    [self log:[NSString stringWithFormat:
        @"Artwork: template file %lu bytes %@ %.0fx%.0f, ours %.0fx%.0f.",
        (unsigned long)templateData.length, templateFormat,
        templateCover.size.width, templateCover.size.height,
        cover.size.width, cover.size.height]];

    {
        NSString *stemLower = relativePath.lastPathComponent
            .stringByDeletingPathExtension.lowercaseString;
        NSString *cacheStem = @"0b86e0b62b828562fc91c7be5380a992b2786a";
        NSMutableArray<NSString *> *candidateNames = [NSMutableArray array];
        NSMutableArray<NSData *> *candidateData = [NSMutableArray array];
        void (^addCandidate)(NSString *, NSString *) = ^(NSString *name, NSString *value) {
            if (!value) return;
            [candidateNames addObject:name];
            [candidateData addObject:[value dataUsingEncoding:NSUTF8StringEncoding]
                ?: NSData.data];
        };
        addCandidate(@"token", templateToken);
        addCandidate(@"relative_path", relativePath);
        addCandidate(@"stem", stemLower);
        addCandidate(@"dir/stem", [NSString stringWithFormat:@"%@/%@", dir, stemLower]);
        addCandidate(@"Originals/relative",
            [NSString stringWithFormat:@"Originals/%@", relativePath]);
        addCandidate(@"full_originals_path", [NSString stringWithFormat:
            @"/private/var/mobile/Media/iTunes_Control/iTunes/Artwork/Originals/%@",
            relativePath]);
        addCandidate(@"full_artwork_path", [NSString stringWithFormat:
            @"/private/var/mobile/Media/iTunes_Control/iTunes/Artwork/%@",
            relativePath]);
        addCandidate(@"template_pid", [NSString stringWithFormat:@"%lld",
            templateAlbumPID]);
        addCandidate(@"token+pid", [NSString stringWithFormat:@"%@%lld",
            templateToken, templateAlbumPID]);
        addCandidate(@"pid+token", [NSString stringWithFormat:@"%lld%@",
            templateAlbumPID, templateToken]);
        addCandidate(@"token+source", [NSString stringWithFormat:@"%@%@",
            templateToken, artworkRow[@"artwork_source_type"] ?: @""]);
        addCandidate(@"source+token", [NSString stringWithFormat:@"%@%@",
            artworkRow[@"artwork_source_type"] ?: @"", templateToken]);
        [candidateNames addObject:@"image_data"];
        [candidateData addObject:templateData ?: NSData.data];
        [candidateNames addObject:@"interest_data"];
        id interest = artworkRow[@"interest_data"];
        [candidateData addObject:[interest isKindOfClass:NSData.class]
            ? interest : NSData.data];
        [self log:[NSString stringWithFormat:
            @"Artwork: interest_data %@ bytes.",
            [interest isKindOfClass:NSData.class]
                ? @([(NSData *)interest length]) : @"none"]];
        // Apple's stem is 38 hex chars, not SHA1's 40, so also compare
        // truncated forms; a plain SHA1 comparison can never match.
        for (NSUInteger i = 0; i < candidateNames.count; i++) {
            NSString *sha = WQSHA1Hex(candidateData[i]);
            NSString *first38 = [sha substringToIndex:38];
            NSString *last38 = [sha substringFromIndex:2];
            if ([first38 isEqualToString:stemLower])
                [self log:[NSString stringWithFormat:
                    @"Artwork: filename is first38 of SHA1 of %@.", candidateNames[i]]];
            if ([last38 isEqualToString:stemLower])
                [self log:[NSString stringWithFormat:
                    @"Artwork: filename is last38 of SHA1 of %@.", candidateNames[i]]];
            if ([sha isEqualToString:stemLower])
                [self log:[NSString stringWithFormat:
                    @"Artwork: original filename is SHA1 of %@.", candidateNames[i]]];
        }
        (void)cacheStem;
        if ([interest isKindOfClass:NSData.class]) {
            const unsigned char *ib = [(NSData *)interest bytes];
            NSMutableString *hex = [NSMutableString string];
            for (NSUInteger i = 0; i < MIN([(NSData *)interest length], 64); i++)
                [hex appendFormat:@"%02x", ib[i]];
            [self log:[NSString stringWithFormat:
                @"Artwork: interest_data hex %@.", hex]];
        }
        [self log:[NSString stringWithFormat:
            @"Artwork: template token %@, our token %@, relative_path %@.",
            templateToken, token, relativePath]];
        {
            NSString *art31 = @"/private/var/mobile/Media/iTunes_Control/iTunes/Artwork/31";
            wq_grant(art31);
            NSArray<NSString *> *entries31 = wq_list(art31, NULL);
            [self log:[NSString stringWithFormat:
                @"Artwork: Artwork/31 has %lu entries (%@).",
                (unsigned long)entries31.count,
                [[entries31 subarrayWithRange:
                    NSMakeRange(0, MIN(entries31.count, 6))]
                    componentsJoinedByString:@", "]]];
        }
        [self log:[NSString stringWithFormat:
            @"Artwork: template stem length %lu.", (unsigned long)stemLower.length]];
    }
    if (cover && templateCover && templateCover.size.width > 0) {
        CGSize target = templateCover.size;
        UIGraphicsBeginImageContextWithOptions(target, YES, 1.0);
        [cover drawInRect:CGRectMake(0, 0, target.width, target.height)];
        UIImage *resized = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        NSData *encoded = [templateFormat isEqualToString:@"png"]
            ? UIImagePNGRepresentation(resized)
            : UIImageJPEGRepresentation(resized, 0.9);
        if (encoded.length) artworkData = encoded;
    } else if (cover) {
        NSData *jpeg = UIImageJPEGRepresentation(cover, 0.9);
        if (jpeg.length) artworkData = jpeg;
    }
    NSString *createError = nil;
    if (!wq_create_file(destPath, artworkData, &createError)) {
        [self log:[NSString stringWithFormat:@"Artwork: could not write cover: %@",
                   createError ?: @"unknown"]];
        return nil;
    }
    // Music displays from Artwork/Caches thumbnails. Find the template's
    // cache files and write ours beside each, sized to match.
    NSString *artworkBase = root.stringByDeletingLastPathComponent;
    if ([root.lastPathComponent isEqualToString:@"Originals"]) {
        NSString *caches = [artworkBase stringByAppendingPathComponent:@"Caches"];
        wq_grant(caches);
        NSMutableArray<NSString *> *stack = [NSMutableArray arrayWithObject:caches];
        NSMutableArray<NSString *> *cacheFiles = [NSMutableArray array];
        while (stack.count) {
            NSString *dirPath = stack.lastObject;
            [stack removeLastObject];
            wq_grant(dirPath);
            for (NSString *entry in wq_list(dirPath, NULL) ?: @[]) {
                NSString *full = [dirPath stringByAppendingPathComponent:entry];
                struct stat est;
                wq_grant(full);
                if (!wq_stat(full, &est)) continue;
                if (S_ISDIR(est.st_mode)) {
                    if ([full componentsSeparatedByString:@"/"].count <
                        [caches componentsSeparatedByString:@"/"].count + 3)
                        [stack addObject:full];
                } else if (S_ISREG(est.st_mode)) {
                    [cacheFiles addObject:full];
                }
            }
        }
        [self log:[NSString stringWithFormat:@"Artwork: Caches has %lu files.",
                   (unsigned long)cacheFiles.count]];
        NSString *templateStem = relativePath.lastPathComponent
            .stringByDeletingPathExtension;
        for (NSString *cacheFile in cacheFiles) {
            NSString *rel = [cacheFile substringFromIndex:caches.length + 1];
            struct stat cst;
            wq_stat(cacheFile, &cst);
            [self log:[NSString stringWithFormat:@"Artwork: cache %@ (%lld bytes)",
                       rel, (long long)cst.st_size]];
            if (![cacheFile.lastPathComponent containsString:templateStem]) continue;
            NSData *cacheData = wq_read(cacheFile, 8 * 1024 * 1024, NULL);
            UIImage *cacheImage = cacheData ? [UIImage imageWithData:cacheData] : nil;
            NSData *ourCache = artworkData;
            if (cover && cacheImage && cacheImage.size.width > 0) {
                UIGraphicsBeginImageContextWithOptions(cacheImage.size, YES, 1.0);
                [cover drawInRect:CGRectMake(0, 0, cacheImage.size.width,
                                              cacheImage.size.height)];
                UIImage *resized = UIGraphicsGetImageFromCurrentImageContext();
                UIGraphicsEndImageContext();
                const unsigned char *cb = cacheData.bytes;
                NSData *encoded = (cacheData.length > 4 && cb[0] == 0x89 && cb[1] == 'P')
                    ? UIImagePNGRepresentation(resized)
                    : UIImageJPEGRepresentation(resized, 0.9);
                if (encoded.length) ourCache = encoded;
            }
            NSString *ourName = [cacheFile.lastPathComponent
                stringByReplacingOccurrencesOfString:templateStem withString:stem];
            // Cache folder is also the SHA1 prefix dir, like Originals.
            NSString *ourDir = [cacheFile.stringByDeletingLastPathComponent
                .stringByDeletingLastPathComponent
                stringByAppendingPathComponent:dir];
            NSString *ourPath = [ourDir stringByAppendingPathComponent:ourName];
            wq_grant(ourDir.stringByDeletingLastPathComponent);
            wq_grant(ourDir);
            NSString *cacheDirError = nil;
            wq_create_dir(ourDir, &cacheDirError);
            NSString *cacheError = nil;
            if (wq_create_file(ourPath, ourCache, &cacheError))
                [self log:[NSString stringWithFormat:
                    @"Artwork: wrote cache %@", ourName]];
            else
                [self log:[NSString stringWithFormat:
                    @"Artwork: cache write failed: %@", cacheError ?: @"unknown"]];
        }
    }
    // Drop any earlier artwork registration for this album first, so a
    // stale/broken row can't shadow the new cover.
    long long entityType = [best[@"entity_type"] longLongValue];
    [self execSQL:[NSString stringWithFormat:
        @"DELETE FROM best_artwork_token WHERE entity_pid=%lld AND entity_type=%lld",
        targetAlbumPID, entityType] db:db];
    [self execSQL:[NSString stringWithFormat:
        @"DELETE FROM artwork_token WHERE entity_pid=%lld AND entity_type=%lld",
        targetAlbumPID, entityType] db:db];
    BOOL ok = YES;
    if (artworkRow) {
        ok = [self insertCloneInto:@"artwork" template:artworkRow overrides:@{
            @"artwork_token": token, @"relative_path": newRelative} db:db];
    }
    if (ok && tokenRow) {
        ok = [self insertCloneInto:@"artwork_token" template:tokenRow overrides:@{
            @"artwork_token": token, @"entity_pid": @(targetAlbumPID)} db:db];
    }
    if (ok && best) {
        ok = [self insertCloneInto:@"best_artwork_token" template:best overrides:@{
            @"entity_pid": @(targetAlbumPID),
            @"available_artwork_token": token,
            // Apple leaves fetchable empty for local artwork; setting it
            // makes Music try to fetch instead of using the local file.
            @"fetchable_artwork_token": @""} db:db];
    }
    // Album views (Recently Added, album page) look up artwork by the
    // ALBUM entity, while Now Playing uses the item. Register both.
    if (ok && albumEntityPID && tokenRow && best) {
        [self execSQL:[NSString stringWithFormat:
            @"DELETE FROM best_artwork_token WHERE entity_pid=%lld", albumEntityPID] db:db];
        [self execSQL:[NSString stringWithFormat:
            @"DELETE FROM artwork_token WHERE entity_pid=%lld", albumEntityPID] db:db];
        [self insertCloneInto:@"artwork_token" template:tokenRow overrides:@{
            @"artwork_token": token, @"entity_pid": @(albumEntityPID),
            @"entity_type": @1} db:db];
        [self insertCloneInto:@"best_artwork_token" template:best overrides:@{
            @"entity_pid": @(albumEntityPID), @"entity_type": @1,
            @"available_artwork_token": token,
            @"fetchable_artwork_token": @""} db:db];
    }
    if (!ok) {
        [self log:@"Artwork: database rows failed; cover skipped."];
        return destPath; // caller withdraws the file on overall failure only
    }
    [self log:@"Artwork attached."];
    return destPath;
}

- (void)confirmImport
{
    if (!self.stagedSongPaths.count && !self.stagedSongPath) {
        [self log:@"Pick a song first (step 2)."];
        return;
    }
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Import into Apple Music?"
        message:@"Close the Music app first. A library backup is saved before "
                 "anything changes, and Restore Latest Library Backup can undo it."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                              style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Import"
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *action) {
        NSArray<NSString *> *paths = weakSelf.stagedSongPaths.count
            ? weakSelf.stagedSongPaths : @[weakSelf.stagedSongPath];
        [weakSelf log:[NSString stringWithFormat:
            @"Batch starting: %lu song(s).", (unsigned long)paths.count]];
        [weakSelf inspectLibrary];
        weakSelf.skipInspect = YES;
        NSUInteger doneCount = 0;
        for (NSUInteger i = 0; i < paths.count; i++) { @autoreleasepool {
            NSString *path = paths[i];
            weakSelf.stagedSongPath = path;
            weakSelf.songMetadata = [weakSelf metadataForSongAtPath:path];
            // Written to the saved log before the song starts, so a crash
            // leaves this line as the exact resume point.
            [weakSelf log:[NSString stringWithFormat:
                @"Importing %lu/%lu: %@", (unsigned long)(i + 1),
                (unsigned long)paths.count, path.lastPathComponent]];
            if ([weakSelf importPickedSong]) {
                doneCount++;
                [weakSelf log:[NSString stringWithFormat:
                    @"Done %lu/%lu: %@", (unsigned long)(i + 1),
                    (unsigned long)paths.count, path.lastPathComponent]];
            } else {
                [weakSelf log:[NSString stringWithFormat:
                    @"Failed %lu/%lu: %@", (unsigned long)(i + 1),
                    (unsigned long)paths.count, path.lastPathComponent]];
            }
        } }
        weakSelf.skipInspect = NO;
        [weakSelf log:[NSString stringWithFormat:
            @"Batch done: %lu of %lu song(s) imported.",
            (unsigned long)doneCount, (unsigned long)paths.count]];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (BOOL)importPickedSong
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *meta = self.songMetadata ?: @{};
    wq_grant(@"/private/var/mobile/Media");
    wq_grant(@"/private/var/mobile/Media/iTunes_Control/iTunes");
    wq_grant(kWQMusicDir);
    if (![fm fileExistsAtPath:kWQMediaDatabase]) {
        [self log:@"ERROR: database not visible. Browse Media/iTunes_Control/iTunes first, then retry."];
        return NO;
    }
    // Fresh backup in our folder before any write.
    if (!self.skipInspect) [self inspectLibrary];

    NSDictionary *state = wq_sqlite_source_state(kWQMediaDatabase);
    if (!state) {
        [self log:@"ERROR: could not read database state. Is the Music app closed?"];
        return NO;
    }
    NSString *tempDir = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [@"wq-music-import-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    [fm createDirectoryAtPath:tempDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *copyPath = [tempDir stringByAppendingPathComponent:@"MediaLibrary.sqlitedb"];
    if (![self copyFileStreaming:kWQMediaDatabase to:copyPath]) {
        [self log:@"ERROR: could not copy the database."];
        [fm removeItemAtPath:tempDir error:nil];
        return NO;
    }
    NSString *walPath = [kWQMediaDatabase stringByAppendingString:@"-wal"];
    struct stat st;
    if (wq_stat(walPath, &st) && S_ISREG(st.st_mode) && st.st_size > 0) {
        if (![self copyFileStreaming:walPath to:[copyPath stringByAppendingString:@"-wal"]]) {
            [self log:@"ERROR: could not copy the database -wal file."];
            [fm removeItemAtPath:tempDir error:nil];
            return NO;
        }
    }
    NSDictionary *stateAfter = wq_sqlite_source_state(kWQMediaDatabase);
    if (![state isEqualToDictionary:stateAfter]) {
        [self log:@"ERROR: database changed while copying (Music app still open?). Close it and retry."];
        [fm removeItemAtPath:tempDir error:nil];
        return NO;
    }

    sqlite3 *db = NULL;
    if (sqlite3_open_v2(copyPath.fileSystemRepresentation, &db,
                        SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, NULL) != SQLITE_OK) {
        [self log:@"ERROR: could not open the database copy."];
        if (db) sqlite3_close(db);
        [fm removeItemAtPath:tempDir error:nil];
        return NO;
    }

    NSDictionary *template = [self firstRowForSQL:
        @"SELECT i.item_pid AS pid, i.base_location_id AS base_id, "
         "b.path AS base_path FROM item i "
         "JOIN item_extra e ON e.item_pid=i.item_pid "
         "LEFT JOIN base_location b ON b.base_location_id=i.base_location_id "
         "WHERE i.media_type=8 AND e.media_kind=1 AND length(e.location) > 0 "
         "ORDER BY i.date_added ASC LIMIT 1" db:db];
    if (!template) {
        [self log:@"ERROR: no template song found. Sync one song with iTunes first, then retry."];
        sqlite3_close(db);
        [fm removeItemAtPath:tempDir error:nil];
        return NO;
    }
    long long templatePID = [template[@"pid"] longLongValue];
    long long baseID = [template[@"base_id"] longLongValue];
    NSString *basePath = template[@"base_path"];
    // base_path is like "iTunes_Control/Music/F21" under Media.
    NSString *destDir = [@"/private/var/mobile/Media" stringByAppendingPathComponent:basePath];
    wq_grant(destDir);

    NSString *ext = self.stagedSongPath.pathExtension.lowercaseString;
    if (!ext.length) ext = @"mp3";
    NSString *alphabet = @"ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    NSString *fileName = nil;
    NSString *destPath = nil;
    for (int attempt = 0; attempt < 10000 && !fileName; attempt++) {
        NSMutableString *stem = [NSMutableString stringWithCapacity:4];
        for (int i = 0; i < 4; i++) {
            NSUInteger idx = arc4random_uniform((uint32_t)alphabet.length);
            [stem appendString:[alphabet substringWithRange:NSMakeRange(idx, 1)]];
        }
        NSString *candidate = [NSString stringWithFormat:@"%@.%@", stem, ext];
        NSString *full = [destDir stringByAppendingPathComponent:candidate];
        NSString *escaped = [candidate
            stringByReplacingOccurrencesOfString:@"'" withString:@"''"];
        NSDictionary *used = [self firstRowForSQL:[NSString stringWithFormat:
            @"SELECT item_pid FROM item_extra WHERE location='%@'", escaped] db:db];
        if (!used && ![fm fileExistsAtPath:full]) {
            fileName = candidate;
            destPath = full;
        }
    }
    if (!fileName) {
        [self log:@"ERROR: could not find a free scrambled filename."];
        sqlite3_close(db);
        [fm removeItemAtPath:tempDir error:nil];
        return NO;
    }

    long long newPID = [self randomPID];
    double now = [NSDate date].timeIntervalSinceReferenceDate;
    long long titleSection = 27, artistSection = 27, albumSection = 27;
    long long titleOrder = [self orderValueForName:meta[@"title"] section:&titleSection];
    long long artistOrder = [self orderValueForName:meta[@"artist"] section:&artistSection];
    long long albumOrder = [self orderValueForName:meta[@"album"] section:&albumSection];
    long long albumArtistOrder = [self orderValueForName:meta[@"albumArtist"] section:NULL];
    long long composerOrder = [self orderValueForName:meta[@"composer"] section:NULL];
    long long genreOrder = [self orderValueForName:meta[@"genre"] section:NULL];

    NSDictionary *itemTemplate = [self firstRowForSQL:[NSString stringWithFormat:
        @"SELECT * FROM item WHERE item_pid=%lld", templatePID] db:db];

    NSString *escapedTitle = [meta[@"title"] stringByReplacingOccurrencesOfString:@"'"
                                                                       withString:@"''"];
    NSDictionary *existingItem = [self firstRowForSQL:[NSString stringWithFormat:
        @"SELECT i.item_pid AS pid, i.album_pid AS album_pid FROM item i "
         "JOIN item_extra e ON e.item_pid=i.item_pid WHERE e.title='%@' COLLATE NOCASE "
         "AND i.item_pid != %lld LIMIT 1", escapedTitle, templatePID] db:db];
    BOOL alreadyImported = existingItem != nil;
    if (alreadyImported)
        [self log:@"Song already in library; updating its artwork only."];

    BOOL ok = [self execSQL:@"BEGIN IMMEDIATE" db:db];
    long long artistPID = 0, albumArtistPID = 0, albumPID = 0, composerPID = 0, genreID = 0;
    if (ok && alreadyImported) albumPID = [existingItem[@"album_pid"] longLongValue];
    if (ok && !alreadyImported) {
        artistPID = [self entityPIDForTable:@"item_artist" idColumn:@"item_artist_pid"
            nameColumn:@"item_artist" name:meta[@"artist"]
            templatePID:[itemTemplate[@"item_artist_pid"] longLongValue]
            newItemPID:newPID extraOverrides:nil db:db];
        albumArtistPID = [self entityPIDForTable:@"album_artist" idColumn:@"album_artist_pid"
            nameColumn:@"album_artist" name:meta[@"albumArtist"]
            templatePID:[itemTemplate[@"album_artist_pid"] longLongValue]
            newItemPID:newPID extraOverrides:@{
                @"sort_order": @(albumArtistOrder), @"name_order": @(albumArtistOrder)} db:db];
        albumPID = [self entityPIDForTable:@"album" idColumn:@"album_pid"
            nameColumn:@"album" name:meta[@"album"]
            templatePID:[itemTemplate[@"album_pid"] longLongValue]
            newItemPID:newPID extraOverrides:@{
                @"album_artist_pid": @(albumArtistPID), @"album_year": meta[@"year"] ?: @0} db:db];
        if ([meta[@"composer"] length]) {
            composerPID = [self entityPIDForTable:@"composer" idColumn:@"composer_pid"
                nameColumn:@"composer" name:meta[@"composer"]
                templatePID:[itemTemplate[@"composer_pid"] longLongValue]
                newItemPID:newPID extraOverrides:nil db:db];
        } else composerPID = [itemTemplate[@"composer_pid"] longLongValue];
        if ([meta[@"genre"] length]) {
            genreID = [self entityPIDForTable:@"genre" idColumn:@"genre_id"
                nameColumn:@"genre" name:meta[@"genre"]
                templatePID:[itemTemplate[@"genre_id"] longLongValue]
                newItemPID:newPID extraOverrides:nil db:db];
        } else genreID = [itemTemplate[@"genre_id"] longLongValue];
        ok = artistPID && albumArtistPID && albumPID && composerPID && genreID;
        if (!ok) [self log:@"ERROR: could not create artist/album rows."];
    }

    NSDictionary *fileAttrs = [fm attributesOfItemAtPath:self.stagedSongPath error:nil];
    long long fileSize = [fileAttrs[NSFileSize] longLongValue];
    double durationMs = [meta[@"durationMs"] doubleValue];
    double sampleRate = [meta[@"sampleRate"] doubleValue];
    long long bitRate = [meta[@"bitRate"] longLongValue];
    if (bitRate <= 0 && durationMs > 0)
        bitRate = (long long)((double)fileSize * 8.0 / (durationMs / 1000.0) / 1000.0);

    NSArray<NSDictionary *> *clones = @[
        @{@"table": @"item", @"overrides": @{
            @"item_pid": @(newPID),
            @"title_order": @(titleOrder), @"title_order_section": @(titleSection),
            @"item_artist_pid": @(artistPID),
            @"item_artist_order": @(artistOrder), @"item_artist_order_section": @(artistSection),
            @"album_pid": @(albumPID),
            @"album_order": @(albumOrder), @"album_order_section": @(albumSection),
            @"album_artist_pid": @(albumArtistPID),
            @"album_artist_order": @(albumArtistOrder),
            @"composer_pid": @(composerPID), @"composer_order": @(composerOrder),
            @"genre_id": @(genreID), @"genre_order": @(genreOrder),
            @"disc_number": meta[@"discNumber"] ?: @1,
            @"track_number": meta[@"trackNumber"] ?: @0,
            @"base_location_id": @(baseID),
            @"date_added": @((long long)now), @"date_downloaded": @(now),
        }},
        @{@"table": @"item_extra", @"overrides": @{
            @"item_pid": @(newPID), @"title": meta[@"title"] ?: @"",
            @"sort_title": [NSNull null], @"total_time_ms": @(durationMs),
            @"year": meta[@"year"] ?: @0,
            @"location": fileName,
            @"file_size": @(fileSize), @"integrity": [NSNull null],
            @"date_modified": @((long long)now), @"genius_id": @0,
            @"comment": [NSNull null], @"grouping": [NSNull null],
            @"description": [NSNull null], @"description_long": [NSNull null],
            @"collection_description": [NSNull null], @"copyright": [NSNull null],
        }},
        @{@"table": @"item_playback", @"overrides": @{
            @"item_pid": @(newPID), @"bit_rate": @(bitRate),
            @"sample_rate": @(sampleRate),
            @"duration": @((long long)(durationMs / 1000.0 * sampleRate)),
            @"gapless_heuristic_info": @0, @"gapless_encoding_delay": @0,
            @"gapless_encoding_drain": @0, @"gapless_last_frame_resynch": @0,
            @"data_url": [NSNull null], @"format": [NSNull null],
            @"eq_preset": [NSNull null],
        }},
        @{@"table": @"item_stats", @"overrides": @{
            @"item_pid": @(newPID), @"user_rating": @0, @"play_count_user": @0,
            @"play_count_recent": @0, @"has_been_played": @0, @"date_played": @0,
            @"date_skipped": @0, @"date_accessed": @(now), @"skip_count_user": @0,
            @"skip_count_recent": @0, @"bookmark_time_ms": @0, @"hidden": @0,
            @"liked_state": @0, @"download_identifier": [NSNull null],
        }},
        @{@"table": @"item_store", @"overrides": @{
            @"item_pid": @(newPID), @"sync_id": @([self randomPID]),
            @"sync_in_my_library": @1,
        }},
        @{@"table": @"item_search", @"overrides": @{
            @"item_pid": @(newPID), @"search_title": @(titleOrder),
            @"search_album": @(albumOrder), @"search_artist": @(artistOrder),
            @"search_composer": @(composerOrder),
            @"search_album_artist": @(albumArtistOrder),
        }},
        @{@"table": @"item_video", @"overrides": @{@"item_pid": @(newPID)}},
        @{@"table": @"lyrics", @"overrides": @{
            @"item_pid": @(newPID), @"checksum": @0, @"pending_checksum": @0,
            @"lyrics": @"", @"store_lyrics_available": @0,
            @"time_synced_lyrics_available": @0,
        }},
        @{@"table": @"chapter", @"overrides": @{@"item_pid": @(newPID), @"chapter_data": [NSNull null]}},
    ];
    for (NSUInteger i = 0; ok && !alreadyImported && i < clones.count; i++) {
        NSDictionary *rowTemplate = [self firstRowForSQL:[NSString stringWithFormat:
            @"SELECT * FROM \"%@\" WHERE item_pid=%lld", clones[i][@"table"], templatePID] db:db];
        if (!rowTemplate) {
            if ([clones[i][@"table"] isEqualToString:@"chapter"] ||
                [clones[i][@"table"] isEqualToString:@"lyrics"] ||
                [clones[i][@"table"] isEqualToString:@"item_video"]) continue;
            [self log:[NSString stringWithFormat:@"ERROR: template row missing in %@.", clones[i][@"table"]]];
            ok = NO;
            break;
        }
        ok = [self insertCloneInto:clones[i][@"table"] template:rowTemplate
                         overrides:clones[i][@"overrides"] db:db];
    }
    if (ok) {
        [self ensureSortMapName:meta[@"title"] order:titleOrder section:titleSection db:db];
        [self ensureSortMapName:meta[@"artist"] order:artistOrder section:artistSection db:db];
        [self ensureSortMapName:meta[@"album"] order:albumOrder section:albumSection db:db];
        if (!alreadyImported) {
            NSDictionary *check = [self firstRowForSQL:[NSString stringWithFormat:
                @"SELECT COUNT(*) AS n FROM item WHERE item_pid=%lld", newPID] db:db];
            ok = [check[@"n"] longLongValue] == 1;
        }
    }
    NSString *artworkPath = nil;
    if (ok && [meta[@"artworkData"] isKindOfClass:NSData.class]) {
        // Apple's artwork rows point at the ITEM (entity_type 0), not the album.
        long long targetItemPID = alreadyImported
            ? [existingItem[@"pid"] longLongValue] : newPID;
        artworkPath = [self attachArtwork:meta[@"artworkData"] ext:meta[@"artworkExt"]
                         templateAlbumPID:templatePID
                           targetAlbumPID:targetItemPID
                            albumEntityPID:albumPID db:db];
    }
    if (ok && !alreadyImported) {
        // Album/artist views use representative_item_pid to find artwork;
        // cloned entities still point at the template song.
        for (NSArray *pair in @[@[@"album", @"album_pid", @(albumPID)],
                                @[@"item_artist", @"item_artist_pid", @(artistPID)],
                                @[@"album_artist", @"album_artist_pid", @(albumArtistPID)],
                                @[@"composer", @"composer_pid", @(composerPID)]]) {
            [self execSQL:[NSString stringWithFormat:
                @"UPDATE %@ SET representative_item_pid=%lld WHERE %@=%lld",
                pair[0], newPID, pair[1], [pair[2] longLongValue]] db:db];
        }
    }
    if (ok && !alreadyImported) {
        // Tell Music the library changed, the way deletions do, so album
        // views refresh without needing a delete to force it.
        NSDictionary *maxRev = [self firstRowForSQL:
            @"SELECT COALESCE(MAX(revision),0) AS m FROM entity_revision" db:db];
        long long rev = [maxRev[@"m"] longLongValue];
        [self execSQL:[NSString stringWithFormat:
            @"INSERT INTO entity_revision (revision, entity_pid, deleted, class, revision_type) VALUES (%lld, %lld, 0, 0, 0)",
            rev + 2, newPID] db:db];
        [self execSQL:[NSString stringWithFormat:
            @"INSERT INTO entity_revision (revision, entity_pid, deleted, class, revision_type) VALUES (%lld, %lld, 0, 1, 0)",
            rev + 4, albumPID] db:db];
    }
    if (ok) ok = [self execSQL:@"COMMIT" db:db];
    else [self execSQL:@"ROLLBACK" db:db];
    if (!ok) {
        [self log:@"Import aborted; library unchanged."];
        sqlite3_close(db);
        [fm removeItemAtPath:tempDir error:nil];
        return NO;
    }
    NSDictionary *integrity = [self firstRowForSQL:@"PRAGMA integrity_check" db:db];
    NSString *integrityResult = integrity.allValues.firstObject;
    if (![integrityResult isEqualToString:@"ok"]) {
        [self log:[NSString stringWithFormat:@"ERROR: integrity check: %@", integrityResult]];
        sqlite3_close(db);
        [fm removeItemAtPath:tempDir error:nil];
        return NO;
    }

    // Copy the song file in first; withdraw it if the database save fails.
    NSString *createError = nil;
    if (!alreadyImported &&
        !wq_create_file_from(destPath, self.stagedSongPath, &createError)) {
        [self log:[NSString stringWithFormat:@"ERROR copying song into Music folder: %@",
                   createError ?: @"unknown"]];
        sqlite3_close(db);
        [fm removeItemAtPath:tempDir error:nil];
        return NO;
    }
    NSDictionary *identity = alreadyImported ? nil : wq_item_identity(destPath);
    NSDictionary *artworkIdentity = artworkPath ? wq_item_identity(artworkPath) : nil;
    NSString *saveError = nil;
    NSDictionary *newState = nil;
    NSString *backupUnit = nil;
    BOOL saved = wq_sqlite_save(db, kWQMediaDatabase, state, &newState, &backupUnit, &saveError);
    sqlite3_close(db);
    [fm removeItemAtPath:tempDir error:nil];
    if (!saved) {
        if (!alreadyImported) wq_withdraw_created(destPath, identity);
        if (artworkPath) wq_withdraw_created(artworkPath, artworkIdentity);
        [self log:[NSString stringWithFormat:@"ERROR saving library database: %@",
                   saveError ?: @"unknown"]];
        [self log:@"Song file withdrawn; library unchanged. Close Music app and retry."];
        return NO;
    }
    [self log:alreadyImported
        ? [NSString stringWithFormat:@"Artwork updated: %@ — %@",
           meta[@"title"], meta[@"artist"]]
        : [NSString stringWithFormat:@"Imported: %@ — %@ (%@)",
           meta[@"title"], meta[@"artist"], fileName]];
    [self log:@"Open Apple Music and check Library / Recently Added. "
               "If anything looks wrong, use Restore Latest Library Backup."];
    return YES;
}


#pragma mark - Delete all imported

- (void)confirmDeleteAllImported
{
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Delete ALL imported songs?"
        message:@"This removes every song in Apple Music except the template "
                 "song, including their files. Close the Music app first. No "
                 "backup is saved before deleting, so this is permanent and "
                 "cannot be undone."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                              style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Delete All"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(__unused UIAlertAction *action) {
        UIAlertController *sure = [UIAlertController
            alertControllerWithTitle:@"Are you absolutely sure?"
            message:@"Every imported song will be deleted from Apple Music. "
                     "Only the template song stays — do not delete that one "
                     "in Apple Music afterwards, the importer needs it. "
                     "No backup is saved, so this cannot be undone."
            preferredStyle:UIAlertControllerStyleAlert];
        [sure addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                                  style:UIAlertActionStyleCancel handler:nil]];
        [sure addAction:[UIAlertAction actionWithTitle:@"Yes, Delete Everything"
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(__unused UIAlertAction *a2) {
            [weakSelf deleteAllImportedSongs];
        }]];
        [weakSelf presentViewController:sure animated:YES completion:nil];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)deleteAllImportedSongs
{
    NSFileManager *fm = NSFileManager.defaultManager;
    wq_grant(@"/private/var/mobile/Media");
    wq_grant(@"/private/var/mobile/Media/iTunes_Control/iTunes");
    wq_grant(kWQMusicDir);
    if (![fm fileExistsAtPath:kWQMediaDatabase]) {
        [self log:@"ERROR: database not visible. Browse Media/iTunes_Control/iTunes first, then retry."];
        return;
    }
    // No backup before delete, per user request.

    NSDictionary *state = wq_sqlite_source_state(kWQMediaDatabase);
    if (!state) {
        [self log:@"ERROR: could not read database state. Is the Music app closed?"];
        return;
    }
    NSString *tempDir = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [@"wq-music-delete-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    [fm createDirectoryAtPath:tempDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *copyPath = [tempDir stringByAppendingPathComponent:@"MediaLibrary.sqlitedb"];
    if (![self copyFileStreaming:kWQMediaDatabase to:copyPath]) {
        [self log:@"ERROR: could not copy the database."];
        [fm removeItemAtPath:tempDir error:nil];
        return;
    }
    NSString *walPath = [kWQMediaDatabase stringByAppendingString:@"-wal"];
    struct stat st;
    if (wq_stat(walPath, &st) && S_ISREG(st.st_mode) && st.st_size > 0) {
        if (![self copyFileStreaming:walPath to:[copyPath stringByAppendingString:@"-wal"]]) {
            [self log:@"ERROR: could not copy the database -wal file."];
            [fm removeItemAtPath:tempDir error:nil];
            return;
        }
    }
    NSDictionary *stateAfter = wq_sqlite_source_state(kWQMediaDatabase);
    if (![state isEqualToDictionary:stateAfter]) {
        [self log:@"ERROR: database changed while copying (Music app still open?). Close it and retry."];
        [fm removeItemAtPath:tempDir error:nil];
        return;
    }

    sqlite3 *db = NULL;
    if (sqlite3_open_v2(copyPath.fileSystemRepresentation, &db,
                        SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, NULL) != SQLITE_OK) {
        [self log:@"ERROR: could not open the database copy."];
        if (db) sqlite3_close(db);
        [fm removeItemAtPath:tempDir error:nil];
        return;
    }

    // Same template selection as import: oldest local song with a location.
    // It is the one song that must survive, since imports clone its rows.
    NSDictionary *template = [self firstRowForSQL:
        @"SELECT i.item_pid AS pid, i.title AS title FROM item i "
         "JOIN item_extra e ON e.item_pid=i.item_pid "
         "WHERE i.media_type=8 AND e.media_kind=1 AND length(e.location) > 0 "
         "ORDER BY i.date_added ASC LIMIT 1" db:db];
    if (!template) {
        [self log:@"ERROR: no template song found. Nothing deleted."];
        sqlite3_close(db);
        [fm removeItemAtPath:tempDir error:nil];
        return;
    }
    long long templatePID = [template[@"pid"] longLongValue];
    id templateTitle = template[@"title"];
    [self log:[NSString stringWithFormat:
        @"Keeping template song: %@ — do not delete it in Apple Music, "
         "the importer needs it.",
        [templateTitle isKindOfClass:NSString.class] && [templateTitle length]
            ? templateTitle : @"(untitled)"]];

    NSString *othersSQL = [NSString stringWithFormat:
        @"SELECT i.item_pid AS pid, e.location AS location, b.path AS base_path "
         "FROM item i "
         "LEFT JOIN item_extra e ON e.item_pid=i.item_pid "
         "LEFT JOIN base_location b ON b.base_location_id=i.base_location_id "
         "WHERE i.item_pid != %lld", templatePID];
    NSArray<NSDictionary *> *others = [self rowsForSQL:othersSQL.UTF8String db:db];
    if (!others.count) {
        [self log:@"Nothing to delete: only the template song is in the library."];
        sqlite3_close(db);
        [fm removeItemAtPath:tempDir error:nil];
        return;
    }
    NSMutableArray<NSString *> *pidList = [NSMutableArray array];
    NSMutableArray<NSString *> *filePaths = [NSMutableArray array];
    for (NSDictionary *row in others) {
        [pidList addObject:[NSString stringWithFormat:@"%lld",
            [row[@"pid"] longLongValue]]];
        id location = row[@"location"];
        id basePath = row[@"base_path"];
        if ([location isKindOfClass:NSString.class] && [location length] &&
            [basePath isKindOfClass:NSString.class] && [basePath length]) {
            NSString *dir = [@"/private/var/mobile/Media"
                stringByAppendingPathComponent:basePath];
            [filePaths addObject:[dir stringByAppendingPathComponent:location]];
        }
    }
    NSString *inList = [pidList componentsJoinedByString:@","];

    BOOL ok = [self execSQL:@"BEGIN IMMEDIATE" db:db];
    NSArray<NSString *> *itemTables = @[
        @"container_item", @"lyrics", @"chapter", @"item_video",
        @"item_search", @"item_store", @"item_stats", @"item_playback",
        @"item_extra", @"item",
    ];
    for (NSString *table in itemTables) {
        if (!ok) break;
        ok = [self execSQL:[NSString stringWithFormat:
            @"DELETE FROM \"%@\" WHERE item_pid IN (%@)", table, inList] db:db];
    }
    for (NSString *table in @[@"artwork_token", @"best_artwork_token"]) {
        if (!ok) break;
        ok = [self execSQL:[NSString stringWithFormat:
            @"DELETE FROM \"%@\" WHERE entity_pid IN (%@)", table, inList] db:db];
    }
    if (ok) {
        // The template must survive the delete; if it somehow did not,
        // roll everything back instead of saving a template-less library.
        NSDictionary *survivor = [self firstRowForSQL:[NSString stringWithFormat:
            @"SELECT COUNT(*) AS n FROM item WHERE item_pid=%lld", templatePID]
            db:db];
        if ([survivor[@"n"] longLongValue] != 1) {
            [self log:@"ERROR: template song would not survive. Delete aborted."];
            ok = NO;
        }
    }
    if (ok) ok = [self execSQL:@"COMMIT" db:db];
    else [self execSQL:@"ROLLBACK" db:db];
    if (!ok) {
        [self log:@"Delete aborted; library unchanged."];
        sqlite3_close(db);
        [fm removeItemAtPath:tempDir error:nil];
        return;
    }
    NSDictionary *integrity = [self firstRowForSQL:@"PRAGMA integrity_check" db:db];
    NSString *integrityResult = integrity.allValues.firstObject;
    if (![integrityResult isEqualToString:@"ok"]) {
        [self log:[NSString stringWithFormat:@"ERROR: integrity check: %@", integrityResult]];
        [self log:@"Delete aborted; library unchanged."];
        sqlite3_close(db);
        [fm removeItemAtPath:tempDir error:nil];
        return;
    }

    NSString *saveError = nil;
    NSDictionary *newState = nil;
    NSString *backupUnit = nil;
    BOOL saved = wq_sqlite_save(db, kWQMediaDatabase, state, &newState, &backupUnit, &saveError);
    sqlite3_close(db);
    [fm removeItemAtPath:tempDir error:nil];
    if (!saved) {
        [self log:[NSString stringWithFormat:@"ERROR saving library database: %@",
                   saveError ?: @"unknown"]];
        [self log:@"Delete aborted; library unchanged. Close Music app and retry."];
        return;
    }

    // Database is saved; now remove the song files themselves.
    NSUInteger filesDeleted = 0;
    NSUInteger filesFailed = 0;
    for (NSString *path in filePaths) { @autoreleasepool {
        wq_grant(path.stringByDeletingLastPathComponent);
        NSString *deleteError = nil;
        if (wq_delete(path, &deleteError)) filesDeleted++;
        else {
            filesFailed++;
            [self log:[NSString stringWithFormat:@"Could not delete file %@: %@",
                path.lastPathComponent, deleteError ?: @"unknown"]];
        }
    } }
    [self log:[NSString stringWithFormat:
        @"Deleted %lu song(s) from Apple Music (%lu file(s) removed%@). "
         "Template song kept. Reopen Apple Music to check.",
        (unsigned long)others.count, (unsigned long)filesDeleted,
        filesFailed ? [NSString stringWithFormat:@", %lu file(s) could not be removed",
            (unsigned long)filesFailed] : @""]];
}

#pragma mark - Restore

- (void)confirmRestore
{
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Restore library backup?"
        message:@"This puts back the newest MediaLibrary backup saved by this "
                 "screen. Close the Music app first. Songs imported after that "
                 "backup will disappear from Apple Music."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                              style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Restore"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(__unused UIAlertAction *action) {
        [weakSelf restoreLatestBackup];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)restoreLatestBackup
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *backupDir = [[self documentsURL] URLByAppendingPathComponent:@"MusicImportBackups"
                                                            isDirectory:YES];
    NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:backupDir.path error:nil];
    NSString *latest = nil;
    for (NSString *file in files) {
        if ([file hasPrefix:@"MediaLibrary-"] && [file hasSuffix:@".sqlitedb"] &&
            (!latest || [file compare:latest] == NSOrderedDescending)) latest = file;
    }
    if (!latest) {
        [self log:@"No library backup found yet. Run step 1 first."];
        return;
    }
    wq_grant(@"/private/var/mobile/Media/iTunes_Control/iTunes");
    NSString *backupPath = [backupDir.path stringByAppendingPathComponent:latest];
    NSMutableArray<NSString *> *units = [NSMutableArray array];
    NSString *error = nil;
    if (wq_restore_file_set(kWQMediaDatabase, backupPath, YES, units, &error)) {
        [self log:[NSString stringWithFormat:@"Restored backup: %@", latest]];
        [self log:@"Reopen Apple Music to check the library."];
    } else {
        [self log:[NSString stringWithFormat:@"ERROR restoring backup: %@", error ?: @"unknown"]];
    }
}

- (void)openStorageInspector
{
    WQStorageInspectorViewController *vc =
        [[WQStorageInspectorViewController alloc] initWithStyle:UITableViewStylePlain];
    [self.navigationController pushViewController:vc animated:YES];
}

#pragma mark - Share

- (void)shareReport
{
    if (!self.lastReportURL) {
        [self log:@"No report yet. Run step 1 first."];
        return;
    }
    UIActivityViewController *share =
        [[UIActivityViewController alloc] initWithActivityItems:@[self.lastReportURL]
                                          applicationActivities:nil];
    share.popoverPresentationController.sourceView = self.view;
    [self presentViewController:share animated:YES completion:nil];
}

@end

#pragma mark - Storage Inspector

@interface WQStorageInspectorViewController ()
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *entries;
@property (nonatomic, strong) NSArray<NSDictionary *> *filtered;
@property (nonatomic, strong) UILabel *totalLabel;
@property (nonatomic, assign) BOOL cancelled;
@end

@implementation WQStorageInspectorViewController

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = @"Storage Inspector";
    self.entries = [NSMutableArray array];
    self.filtered = @[];
    [self.tableView registerClass:UITableViewCell.class
           forCellReuseIdentifier:@"app"];

    self.totalLabel = [[UILabel alloc] initWithFrame:CGRectMake(16, 0, 320, 44)];
    self.totalLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    self.totalLabel.text = @"Scanning…";
    self.tableView.tableHeaderView = self.totalLabel;

    UISearchController *search =
        [[UISearchController alloc] initWithSearchResultsController:nil];
    search.searchResultsUpdater = self;
    search.obscuresBackgroundDuringPresentation = NO;
    search.searchBar.placeholder = @"Search apps";
    self.navigationItem.searchController = search;
    self.definesPresentationContext = YES;

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [weakSelf scan];
    });
}

- (void)viewWillDisappear:(BOOL)animated
{
    [super viewWillDisappear:animated];
    if (self.isMovingFromParentViewController) self.cancelled = YES;
}

- (NSDictionary *)plistAtPath:(NSString *)path
{
    NSData *data = wq_read(path, 4 * 1024 * 1024, NULL);
    if (!data) data = [NSData dataWithContentsOfFile:path];
    if (!data) return nil;
    id plist = [NSPropertyListSerialization propertyListWithData:data
        options:0 format:nil error:nil];
    return [plist isKindOfClass:NSDictionary.class] ? plist : nil;
}

- (unsigned long long)sizeOfPath:(NSString *)path
{
    unsigned long long total = 0;
    NSMutableArray<NSString *> *stack = [NSMutableArray arrayWithObject:path];
    while (stack.count && !self.cancelled) {
        NSString *dir = stack.lastObject;
        [stack removeLastObject];
        for (NSString *name in wq_list(dir, NULL) ?: @[]) {
            NSString *child = [dir stringByAppendingPathComponent:name];
            struct stat st;
            if (!wq_stat(child, &st)) continue;
            if (S_ISDIR(st.st_mode)) [stack addObject:child];
            else total += (unsigned long long)st.st_size;
        }
    }
    return total;
}

- (void)scan
{
    NSString *dataRoot = @"/private/var/mobile/Containers/Data/Application";
    NSString *bundleRoot = @"/private/var/mobile/Containers/Bundle/Application";
    wq_grant(@"/private/var/mobile/Containers");
    wq_grant(dataRoot);
    wq_grant(bundleRoot);

    NSMutableDictionary<NSString *, NSMutableDictionary *> *byBundle =
        [NSMutableDictionary dictionary];
    NSUInteger done = 0;
    NSUInteger totalCount = 0;

    // App bundles first: names + bundle ids + .app size.
    NSArray<NSString *> *bundleDirs = wq_list(bundleRoot, NULL) ?: @[];
    NSArray<NSString *> *dataDirs = wq_list(dataRoot, NULL) ?: @[];
    totalCount = bundleDirs.count + dataDirs.count;

    for (NSString *dir in bundleDirs) { @autoreleasepool {
        if (self.cancelled) return;
        NSString *container = [bundleRoot stringByAppendingPathComponent:dir];
        wq_grant(container);
        NSString *appPath = nil;
        for (NSString *name in wq_list(container, NULL) ?: @[]) {
            if ([name.pathExtension isEqualToString:@"app"]) {
                appPath = [container stringByAppendingPathComponent:name];
                break;
            }
        }
        if (!appPath) continue;
        NSDictionary *info = [self plistAtPath:
            [appPath stringByAppendingPathComponent:@"Info.plist"]];
        NSString *bundleID = info[@"CFBundleIdentifier"] ?: dir;
        NSString *name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"]
            ?: appPath.lastPathComponent.stringByDeletingPathExtension;
        unsigned long long size = [self sizeOfPath:container];
        byBundle[bundleID] = [@{
            @"name": name, @"bundle": bundleID, @"bundlePath": container,
            @"appSize": @(size), @"size": @(size),
            @"docs": @0, @"lib": @0, @"tmp": @0,
        } mutableCopy];
        if (++done % 20 == 0) [self publish:byBundle done:done total:totalCount];
    } }

    // Data containers: Documents/Library/tmp + total, merged by bundle id.
    for (NSString *dir in dataDirs) { @autoreleasepool {
        if (self.cancelled) return;
        NSString *container = [dataRoot stringByAppendingPathComponent:dir];
        wq_grant(container);
        NSDictionary *meta = [self plistAtPath:[container
            stringByAppendingPathComponent:
                @".com.apple.mobile_container_manager.metadata.plist"]];
        NSString *bundleID = meta[@"MCMMetadataIdentifier"] ?: dir;
        unsigned long long docs = [self sizeOfPath:
            [container stringByAppendingPathComponent:@"Documents"]];
        unsigned long long lib = [self sizeOfPath:
            [container stringByAppendingPathComponent:@"Library"]];
        unsigned long long tmp = [self sizeOfPath:
            [container stringByAppendingPathComponent:@"tmp"]];
        unsigned long long dataSize = [self sizeOfPath:container];
        NSMutableDictionary *entry = byBundle[bundleID];
        if (!entry) {
            entry = [@{@"name": bundleID, @"bundle": bundleID,
                       @"appSize": @0, @"size": @0} mutableCopy];
            byBundle[bundleID] = entry;
        }
        entry[@"dataPath"] = container;
        entry[@"docs"] = @(docs);
        entry[@"lib"] = @(lib);
        entry[@"tmp"] = @(tmp);
        entry[@"size"] = @([entry[@"appSize"] unsignedLongLongValue] + dataSize);
        if (++done % 20 == 0) [self publish:byBundle done:done total:totalCount];
    } }

    [self publish:byBundle done:done total:totalCount];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.cancelled) self.title = @"Storage Inspector";
    });
}

- (void)publish:(NSDictionary<NSString *, NSMutableDictionary *> *)byBundle
           done:(NSUInteger)done total:(NSUInteger)total
{
    NSArray<NSDictionary *> *snapshot = [byBundle.allValues
        sortedArrayUsingComparator:^NSComparisonResult(id aObj, id bObj) {
            NSDictionary *a = aObj;
            NSDictionary *b = bObj;
            unsigned long long sa = [a[@"size"] unsignedLongLongValue];
            unsigned long long sb = [b[@"size"] unsignedLongLongValue];
            return sa < sb ? NSOrderedDescending
                 : sa > sb ? NSOrderedAscending : NSOrderedSame;
        }];
    // Deep-copy dicts: background keeps mutating the originals.
    NSMutableArray<NSDictionary *> *copies = [NSMutableArray array];
    unsigned long long grand = 0;
    for (NSDictionary *e in snapshot) {
        [copies addObject:[e copy]];
        grand += [e[@"size"] unsignedLongLongValue];
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.cancelled) return;
        self.entries = copies;
        [self applyFilter];
        self.totalLabel.text = [NSString stringWithFormat:@"%@ apps · %@ total",
            @(copies.count),
            [NSByteCountFormatter stringFromByteCount:(long long)grand
                                           countStyle:NSByteCountFormatterCountStyleFile]];
        if (done < total)
            self.title = [NSString stringWithFormat:@"Scanning %lu/%lu…",
                (unsigned long)done, (unsigned long)total];
        [self.tableView reloadData];
    });
}

- (void)applyFilter
{
    NSString *q = self.navigationItem.searchController.searchBar.text;
    if (!q.length) { self.filtered = self.entries; return; }
    self.filtered = [self.entries filteredArrayUsingPredicate:
        [NSPredicate predicateWithBlock:^BOOL(id evaluatedObject,
                                              NSDictionary *bindings) {
            (void)bindings;
            NSDictionary *e = evaluatedObject;
            return [e[@"name"] localizedCaseInsensitiveContainsString:q] ||
                   [e[@"bundle"] localizedCaseInsensitiveContainsString:q];
        }]];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)controller
{
    (void)controller;
    [self applyFilter];
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section
{
    (void)tableView;
    (void)section;
    return (NSInteger)self.filtered.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"app"
                                                            forIndexPath:indexPath];
    NSDictionary *e = self.filtered[(NSUInteger)indexPath.row];
    UIListContentConfiguration *content = cell.defaultContentConfiguration;
    content.text = e[@"name"];
    content.secondaryText = [NSString stringWithFormat:@"%@ · %@",
        [NSByteCountFormatter stringFromByteCount:
            (long long)[e[@"size"] unsignedLongLongValue]
            countStyle:NSByteCountFormatterCountStyleFile],
        e[@"bundle"]];
    cell.contentConfiguration = content;
    return cell;
}

- (void)tableView:(UITableView *)tableView
    didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *e = self.filtered[(NSUInteger)indexPath.row];
    NSString *(^fmt)(NSString *) = ^NSString *(NSString *key) {
        return [NSByteCountFormatter stringFromByteCount:
            (long long)[e[key] unsignedLongLongValue]
            countStyle:NSByteCountFormatterCountStyleFile];
    };
    NSString *message = [NSString stringWithFormat:
        @"Bundle ID: %@\nTotal: %@\nApp: %@\nDocuments: %@\nLibrary: %@\ntmp: %@\n\nData: %@\nBundle: %@",
        e[@"bundle"], fmt(@"size"), fmt(@"appSize"), fmt(@"docs"),
        fmt(@"lib"), fmt(@"tmp"),
        e[@"dataPath"] ?: @"—", e[@"bundlePath"] ?: @"—"];
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:e[@"name"] message:message
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK"
        style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
