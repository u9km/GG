// main.mm - نقطة تحميل الـ dylib داخل عملية اللعبة.

#import <Foundation/Foundation.h>
#import "ZLLog.h"
#import "ZLLua.h"

static NSArray<NSString *> *ZLDefaultBundles(void) {
  return @[
    @"com.tencent.ig",          // PUBG MOBILE - Global
    @"com.rekoo.pubgm",         // PUBG MOBILE - TW/HK
    @"com.pubg.krmobile",       // PUBG MOBILE - KR
    @"com.vng.pubgmobile",      // PUBG MOBILE - VN
    @"com.tencent.tmgp.pubgmhd",// PUBG MOBILE - CN (和平精英)
    @"com.tencent.iglite",      // PUBG MOBILE LITE
    @"com.pubg.imobile",
  ];
}

static BOOL ZLAllowed(NSString *bid) {
  if (!bid) return NO;

  NSString *support = ZLSupportDir();

  // AllowAll في config.plist
  NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:
      [support stringByAppendingPathComponent:@"config.plist"]];
  if ([cfg[@"AllowAll"] boolValue]) return YES;

  // bundles.txt: كل سطر bundle id إضافي
  NSString *listPath = [support stringByAppendingPathComponent:@"bundles.txt"];
  NSString *list = [NSString stringWithContentsOfFile:listPath
                                             encoding:NSUTF8StringEncoding
                                                error:nil];
  if (list.length) {
    for (NSString *raw in [list componentsSeparatedByCharactersInSet:
             [NSCharacterSet newlineCharacterSet]]) {
      NSString *line = [raw stringByTrimmingCharactersInSet:
          [NSCharacterSet whitespaceCharacterSet]];
      if (line.length && [line isEqualToString:bid]) return YES;
    }
  }

  return [ZLDefaultBundles() containsObject:bid];
}

__attribute__((constructor)) static void ZLInit(void) {
  @autoreleasepool {
    NSString *bid = [NSBundle mainBundle].bundleIdentifier ?: @"(nil)";
    if (!ZLAllowed(bid)) {
      ZLLog(@"تجاهلت التطبيق %@ (مو ضمن القائمة)", bid);
      return;
    }
    ZLLog(@"تحميل داخل %@", bid);
    zllua::Start();
  }
}
