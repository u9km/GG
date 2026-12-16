// ZLLog.mm — سجل بسيط (ملف + NSLog) ومجلد الدعم.
// يشتغل بدون جلبريك: لو المسارات الخاصة بالجلبريك مو موجودة، يكتب داخل
// مجلد التطبيق (Library/ZakaLuaLoader) — يتفتح بـ Filza أو تطبيق Files.
#import "ZLLog.h"

#include <stdarg.h>

static NSString *gSupportDir = nil;
static NSLock *gLock = nil;
static NSDateFormatter *gFmt = nil;

NSString *ZLSupportDir(void) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    gLock = [NSLock new];
    gFmt = [NSDateFormatter new];
    gFmt.dateFormat = @"yyyy-MM-dd HH:mm:ss.SSS";

    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *candidates = @[
      @"/var/jb/var/mobile/Library/ZakaLuaLoader",  // rootless (لو كان مكسور)
      @"/var/mobile/Library/ZakaLuaLoader",         // rootful (لو كان مكسور)
      // Documents أولاً على الأجهزة بدون جلبريك: يبان من تطبيق Files / Filza
      [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
          stringByAppendingPathComponent:@"ZakaLuaLoader"],
      [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject
          stringByAppendingPathComponent:@"ZakaLuaLoader"],
      [NSTemporaryDirectory() stringByAppendingPathComponent:@"ZakaLuaLoader"],
    ];

    for (NSString *dir in candidates) {
      if (!dir) continue;
      NSError *err = nil;
      if (![fm fileExistsAtPath:dir]) {
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&err];
      }
      // ما نكتفي بنجاح createDirectory — نجرّب كتابة حقيقية
      NSString *probe = [dir stringByAppendingPathComponent:@".zaka_probe"];
      if ([@"ok" writeToFile:probe atomically:YES encoding:NSUTF8StringEncoding error:&err] &&
          [fm fileExistsAtPath:probe]) {
        [fm removeItemAtPath:probe error:nil];
        gSupportDir = dir;
        break;
      }
    }
    if (!gSupportDir) gSupportDir = NSTemporaryDirectory();
  });
  return gSupportDir;
}

static void ZLWriteLogLine(NSString *line) {
  NSString *path = [ZLSupportDir() stringByAppendingPathComponent:@"loader.log"];

  NSFileManager *fm = [NSFileManager defaultManager];
  NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
  if (attrs && [attrs fileSize] > (1024 * 1024)) {
    [fm removeItemAtPath:path error:nil];
  }

  NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
  if (!data) return;
  if (![fm fileExistsAtPath:path]) {
    [data writeToFile:path atomically:NO];
    return;
  }
  NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
  if (!fh) {
    [data writeToFile:path atomically:NO];
    return;
  }
  @try {
    [fh seekToEndOfFile];
    [fh writeData:data];
  } @catch (__unused NSException *e) {
  } @finally {
    [fh closeFile];
  }
}

void ZLLog(NSString *fmt, ...) {
  (void)ZLSupportDir();  // يضمن تهيئة القفل والمُنسّق

  va_list ap;
  va_start(ap, fmt);
  NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
  va_end(ap);

  NSString *stamp = gFmt ? [gFmt stringFromDate:[NSDate date]] : @"-";
  NSString *line = [NSString stringWithFormat:@"[%@] %@\n", stamp, msg];

  if (gLock) [gLock lock];
  ZLWriteLogLine(line);
  if (gLock) [gLock unlock];

  NSLog(@"[ZakaLuaLoader] %@", msg);
}
