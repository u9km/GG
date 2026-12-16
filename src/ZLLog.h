#import <Foundation/Foundation.h>

/// مجلد الدعم: على جهاز Jailbreak يروح /var/mobile/Library/ZakaLuaLoader
/// وإذا ما كان قابل للكتابة يرجع لمجلد التطبيق نفسه (TrollStore / بدون JB).
NSString *ZLSupportDir(void);

/// سجل بسيط (ملف واحد، يدور عند 1MB) + NSLog.
void ZLLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
