// iOS-only logging shim.
//
// Keep Objective-C out of common C code: common/log.c calls ardop_ios_nslog()
// on iOS targets to emit logs to the unified system log, or to the host app when
// it has set a handler (ArdopKitSetLogHandler).

#import <Foundation/Foundation.h>
#import <os/log.h>
#import <pthread.h>

#import "ArdopKit.h"

static pthread_mutex_t g_logHandlerMu = PTHREAD_MUTEX_INITIALIZER;
static ArdopKitLogHandler g_logHandler = nil;

void ArdopKitSetLogHandler(ArdopKitLogHandler handler)
{
	pthread_mutex_lock(&g_logHandlerMu);
	g_logHandler = [handler copy];
	pthread_mutex_unlock(&g_logHandlerMu);
}

void ardop_ios_nslog(const char *line)
{
	if (!line)
		return;

	pthread_mutex_lock(&g_logHandlerMu);
	ArdopKitLogHandler handler = g_logHandler;
	pthread_mutex_unlock(&g_logHandlerMu);
	if (handler)
	{
		@autoreleasepool {
			// nil when a line is not valid UTF-8 (a callsign or grid decoded from
			// noise): Latin-1 accepts any byte, so the line is not lost.
			NSString *text = [NSString stringWithUTF8String:line]
				?: [NSString stringWithCString:line encoding:NSISOLatin1StringEncoding];
			if (text)
				handler(text);
		}
		return;
	}

	// NSLog(@"%s", line) is redacted to "<private>" when the app runs without a
	// debugger attached, because the line is built at runtime. That hid every
	// modem diagnostic (frame types, leader offset, S:N) in a device console
	// capture. These lines carry no personal data, so mark them public.
	os_log(OS_LOG_DEFAULT, "%{public}s", line);
}
