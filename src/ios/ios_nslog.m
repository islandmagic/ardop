// iOS-only logging shim.
//
// Keep Objective-C out of common C code: common/log.c calls ardop_ios_nslog()
// on iOS targets to emit logs to the unified system log.

#import <Foundation/Foundation.h>
#import <os/log.h>

void ardop_ios_nslog(const char *line)
{
	if (!line)
		return;
	// NSLog(@"%s", line) is redacted to "<private>" when the app runs without a
	// debugger attached, because the line is built at runtime. That hid every
	// modem diagnostic (frame types, leader offset, S:N) in a device console
	// capture. These lines carry no personal data, so mark them public.
	os_log(OS_LOG_DEFAULT, "%{public}s", line);
}
