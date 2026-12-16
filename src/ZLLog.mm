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
    NSString *candidates[] = {
      @"/var/jb/var/mobile/Library/ZakaLuaLoader",  // rootless
      @"/var/mobile/Library/ZakaLuaLoader",         // rootful
      [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject
          stringByAppendingPathComponent:@"ZakaLuaLoader"],
      [NSTemporaryDirectory() stringByAppendingPathComponent:@"ZakaLuaLoader"],
    };
    const int candidateCount = (int)(sizeof(candidates) / sizeof(candidates[0]));
    for (int i = 0; i < candidateCount; i++) {
      NSString *dir = candidates[i];
      if (!dir) continue;
      NSError *err = nil;
      if (![fm fileExistsAtPath:dir]) {
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&err];
      }
      // نتأكد إننا نقدر نكتب فعلاً، مش بس إن المجلد انعمل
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
  if (!fh) { [data writeToFile:path atomically:NO]; return; }
  @try {
    [fh seekToEndOfFile];
    [fh writeData:data];
  } @catch (__unused NSException *e) {
  } @finally {
    [fh closeFile];
  }
}

void ZLLog(NSString *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
  va_end(ap);

  [gLock lock];
  NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [gFmt stringFromDate:[NSDate date]], msg];
  ZLWriteLogLine(line);
  [gLock unlock];

  NSLog(@"[ZakaLuaLoader] %@", msg);
}
