// ArdopKit - minimal embedded interface for iOS apps.

#import "ArdopKit.h"

#import <Foundation/Foundation.h>

extern "C" {
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <pthread.h>
#include <unistd.h>

#include "ios/ardop_embedded_host.h"
#include "ios/external_audio_resample.h"
#include "common/ARDOPC.h"
#include "common/log.h"
#include "rockliff/rrs.h"
}

extern "C" bool blnClosing;
extern "C" bool SoundIsPlaying;
extern "C" bool Capturing;
extern "C" bool blnEnbARQRpt;
extern "C" bool blnDISCRepeating;
extern "C" bool KeyPTT(bool State);
extern "C" void CloseSoundCapture(bool do_getdevices);
extern "C" void CloseSoundPlayback(bool do_getdevices);
extern "C" void InitializeConnection(void);

// External audio hooks implemented in IOSAudioEngine.mm.
typedef void (*ardop_external_tx_fn)(const short *pcm48k, size_t count, void *ctx);
typedef bool (*ardop_external_tx_drained_fn)(void *ctx);
extern "C" void ArdopSetExternalAudio(ardop_external_tx_fn tx, ardop_external_tx_drained_fn drained, void *ctx);
extern "C" void ArdopClearExternalAudio(void);
extern "C" void ArdopSetExternalAudioReleaseDelayMs(unsigned int ms);
extern "C" void ArdopExternalAudioFeedRx(const short *pcm48k, size_t count);

// One external sink at a time (ArdopKit is effectively a singleton around ardopmain()).
static ArdopKit *g_externalAudioKit = nil;
static id<ArdopKitExternalAudioSink> g_externalAudioSink = nil;
/// Kit that owns the sync PTT hook (independent of external-audio enable).
static ArdopKit *g_pttHandlerKit = nil;
/// Process-wide owner of ardopmain() / pump threads. A second ArdopKit must not
/// start while another is running — Modulate.c globals are not re-entrant.
static pthread_mutex_t g_activeModemMu = PTHREAD_MUTEX_INITIALIZER;
static ArdopKit *g_activeModemKit = nil;

static void ardopkit_ptt_trampoline(bool on, void *ctx)
{
	(void)ctx;
	ArdopKit *kit = g_pttHandlerKit;
	ArdopKitPTTHandler handler = nil;
	if (kit != nil)
		handler = kit.pttHandler;
	if (handler == nil)
		return;
	@autoreleasepool {
		handler(on ? YES : NO);
	}
}

static void ardopkit_external_tx_trampoline(const short *pcm48k, size_t count, void *ctx)
{
	(void)ctx;
	id<ArdopKitExternalAudioSink> sink = g_externalAudioSink;
	ArdopKit *kit = g_externalAudioKit;
	if (sink == nil || kit == nil || pcm48k == NULL || count == 0)
		return;
	@autoreleasepool {
		NSData *data = [NSData dataWithBytes:pcm48k length:count * sizeof(short)];
		[sink ardopKit:kit transmitAudio:data];
	}
}

static bool ardopkit_external_tx_drained_trampoline(void *ctx)
{
	(void)ctx;
	id<ArdopKitExternalAudioSink> sink = g_externalAudioSink;
	ArdopKit *kit = g_externalAudioKit;
	if (sink == nil || kit == nil)
		return true;
	bool drained = true;
	@autoreleasepool {
		drained = [sink ardopKitIsTransmitAudioDrained:kit];
	}
	return drained;
}

@interface ArdopKit ()
{
	pthread_t _workerThread;
	bool _workerRunning;

	pthread_t _pumpThread;
	bool _pumpRunning;
	bool _pumpStop;

	pthread_mutex_t _mu;
	pthread_cond_t _cv;
	bool _stopRequested;
	dispatch_queue_t _callbackQueue;
}
@end

@interface ArdopKitTextMessage ()
@property (nonatomic, assign, readwrite) ArdopHostTextKind kind;
@property (nonatomic, copy, readwrite) NSString *text;
@end

@implementation ArdopKitTextMessage

- (instancetype)initWithText:(NSString *)text kind:(ArdopHostTextKind)kind
{
	self = [super init];
	if (!self) return nil;
	_kind = kind;
	_text = [text copy];
	return self;
}

@end

@interface ArdopKitDataMessage ()
@property (nonatomic, copy, readwrite) NSString *tag;
@property (nonatomic, copy, readwrite) NSData *data;
@end

@implementation ArdopKitDataMessage

- (instancetype)initWithData:(NSData *)data tag:(NSString *)tag
{
	self = [super init];
	if (!self) return nil;
	_data = [data copy];
	_tag = [tag copy];
	return self;
}

@end

@implementation ArdopKit

- (instancetype)init
{
	self = [super init];
	if (!self) return nil;
	pthread_mutex_init(&_mu, NULL);
	pthread_cond_init(&_cv, NULL);
	_callbackQueue = dispatch_get_main_queue();
	return self;
}

- (void)dealloc
{
	[self stop];
	pthread_cond_destroy(&_cv);
	pthread_mutex_destroy(&_mu);
}

static void *ardopkit_worker_main(void *ctx)
{
	@autoreleasepool {
		ArdopKit *kit = (__bridge ArdopKit *)ctx;
		(void)kit;
		ardopmain();
	}
	return NULL;
}

static void *ardopkit_pump_main(void *ctx)
{
	@autoreleasepool {
		ArdopKit *kit = (__bridge ArdopKit *)ctx;
		while (1)
		{
			pthread_mutex_lock(&kit->_mu);
			bool stop = kit->_pumpStop;
			pthread_mutex_unlock(&kit->_mu);
			if (stop)
				break;

			// Wait for new outbound data/text (or timeout to re-check stop flag).
			(void)ardop_host_wait_event(250);
			[kit pumpOnce];
		}
	}
	return NULL;
}

- (BOOL)startWithConfiguration:(ArdopKitConfiguration *)configuration
{
	pthread_mutex_lock(&g_activeModemMu);
	pthread_mutex_lock(&_mu);
	if (_workerRunning)
	{
		pthread_mutex_unlock(&_mu);
		pthread_mutex_unlock(&g_activeModemMu);
		return YES;
	}

	// ardopmain() and SampleSink use process-wide C globals. A second kit would
	// race the modulator and crash (EXC_BAD_ACCESS in SampleSink / RemodulateLastFrame).
	if (g_activeModemKit != nil && g_activeModemKit != self)
	{
		pthread_mutex_unlock(&_mu);
		pthread_mutex_unlock(&g_activeModemMu);
		ZF_LOGE("ArdopKit: refusing start — another modem instance is already running");
		return NO;
	}

	// Embedded iOS build bypasses ardopcf main(), so initialize Reed-Solomon here.
	// This must run before any rs_append() calls (IDFrame, ConReq, Ping, etc).
	static bool rs_inited = false;
	if (!rs_inited)
	{
		int rslen_set[] = {2, 4, 8, 16, 32, 36, 50, 64};
		(void)init_rs(rslen_set, 8);
		rs_inited = true;
	}

	// Embedded path also skips ARDOPCommon processargs(), which normally
	// enables the zf_log → NSLog console sink via ardop_log_start().
	static bool log_started = false;
	if (!log_started)
	{
		ardop_log_start(false, false);
		log_started = true;
	}

	_callbackQueue = (configuration && configuration.callbackQueue) ? configuration.callbackQueue : dispatch_get_main_queue();

	ArdopKitExternalAudioMode mode = ArdopKitExternalAudioModeRadio;
	if (configuration)
		mode = configuration.externalAudioMode;
	ArdopExtAudioSetMode(mode == ArdopKitExternalAudioModeNullModem
		? ArdopExtAudioModeNullModem
		: ArdopExtAudioModeRadio);

	_stopRequested = false;
	blnClosing = false;
	_pumpStop = false;

	// Claim ownership before spawning threads so a concurrent start fails closed.
	g_activeModemKit = self;

	// Register the sync PTT hook before the worker starts so the first ConReq
	// KeyPTT(true) is never missed. Independent of external-audio enable.
	g_pttHandlerKit = self;
	ardop_host_set_ptt_handler(ardopkit_ptt_trampoline, NULL);

	int rc = pthread_create(&_workerThread, NULL, ardopkit_worker_main, (__bridge void *)self);
	if (rc != 0)
	{
		g_activeModemKit = nil;
		g_pttHandlerKit = nil;
		ardop_host_set_ptt_handler(NULL, NULL);
		pthread_mutex_unlock(&_mu);
		pthread_mutex_unlock(&g_activeModemMu);
		ZF_LOGE("ArdopKit: failed to create worker thread (%d)", rc);
		return NO;
	}
	_workerRunning = true;
	pthread_mutex_unlock(&_mu);
	pthread_mutex_unlock(&g_activeModemMu);

	rc = pthread_create(&_pumpThread, NULL, ardopkit_pump_main, (__bridge void *)self);
	if (rc == 0)
		_pumpRunning = true;
	else
		ZF_LOGE("ArdopKit: failed to create pump thread (%d)", rc);

	[self notifyRunState:ArdopKitRunStateRunning];
	return YES;
}

- (void)stop
{
	pthread_mutex_lock(&_mu);
	if (!_workerRunning)
	{
		pthread_mutex_unlock(&_mu);
		return;
	}
	_stopRequested = true;
	_pumpStop = true;
	pthread_mutex_unlock(&_mu);

	// Wake pump thread if blocked.
	ardop_host_wake();

	blnClosing = true;
	pthread_join(_workerThread, NULL);

	if (_pumpRunning)
		pthread_join(_pumpThread, NULL);

	// Worker is gone — safe to drop C function pointers used by SoundFlush.
	ArdopClearExternalAudio();
	ArdopExtAudioSetMode(ArdopExtAudioModeRadio);
	ardop_host_set_ptt_handler(NULL, NULL);
	g_pttHandlerKit = nil;
	g_externalAudioSink = nil;
	g_externalAudioKit = nil;
	self.pttHandler = nil;

	// Full teardown so the next start() does not inherit stuck TX/RX flags,
	// stale capture buffers, repeat machinery, or stale host queue lines.
	(void)KeyPTT(false);
	SoundIsPlaying = false;
	Capturing = false;
	blnEnbARQRpt = false;
	blnDISCRepeating = false;
	CloseSoundCapture(false);
	CloseSoundPlayback(false);
	InitializeConnection();
	ardop_host_reset();

	pthread_mutex_lock(&g_activeModemMu);
	pthread_mutex_lock(&_mu);
	_workerRunning = false;
	_stopRequested = false;
	_pumpRunning = false;
	if (g_activeModemKit == self)
		g_activeModemKit = nil;
	pthread_mutex_unlock(&_mu);
	pthread_mutex_unlock(&g_activeModemMu);

	[self notifyRunState:ArdopKitRunStateStopped];
}

- (void)notifyRunState:(ArdopKitRunState)state
{
	id<ArdopKitDelegate> del = self.delegate;
	if (!del)
		return;

	dispatch_async(_callbackQueue, ^{
		if ([del respondsToSelector:@selector(ardopKit:didChangeRunState:)])
			[del ardopKit:self didChangeRunState:state];
		if (state == ArdopKitRunStateRunning)
		{
			if ([del respondsToSelector:@selector(ardopKitDidStart:)])
				[del ardopKitDidStart:self];
		}
		else
		{
			if ([del respondsToSelector:@selector(ardopKitDidStop:)])
				[del ardopKitDidStop:self];
		}
	});
}

- (void)pumpOnce
{
	id<ArdopKitDelegate> del = self.delegate;
	if (!del)
		return;

	// Drain text
	for (;;)
	{
		ardop_host_text_kind_t kind;
		char buf[1024];
		int r = ardop_host_pop_text(&kind, buf, sizeof(buf));
		if (r <= 0)
			break;
		ArdopKitTextMessage *msg = [[ArdopKitTextMessage alloc] initWithText:([NSString stringWithUTF8String:buf] ?: @"")
		                                                                kind:(ArdopHostTextKind)kind];
		dispatch_async(_callbackQueue, ^{
			if ([del respondsToSelector:@selector(ardopKit:didReceiveTextMessage:)])
				[del ardopKit:self didReceiveTextMessage:msg];
		});
	}

	// Drain data
	for (;;)
	{
		char tag4[4] = {0,0,0,0};
		uint8_t buf[4096];
		size_t cap = sizeof(buf);
		int r = ardop_host_pop_data(tag4, buf, &cap);
		if (r <= 0)
			break;
		NSData *d = [NSData dataWithBytes:buf length:cap];
		NSString *tag = [NSString stringWithUTF8String:tag4] ?: @"";
		ArdopKitDataMessage *msg = [[ArdopKitDataMessage alloc] initWithData:d tag:tag];
		dispatch_async(_callbackQueue, ^{
			if ([del respondsToSelector:@selector(ardopKit:didReceiveDataMessage:)])
				[del ardopKit:self didReceiveDataMessage:msg];
		});
	}
}

- (BOOL)submitCommand:(NSString *)line
{
	if (!line)
		return NO;
	// Host commands may open AVAudioSession / AVAudioEngine; those APIs must run on
	// the UI main thread. RubyMotion often invokes this from a libdispatch worker.
	__block int rc = -1;
	void (^work)(void) = ^{
		rc = ardop_host_submit_command(line.UTF8String);
	};
	if ([NSThread isMainThread])
		work();
	else
		dispatch_sync(dispatch_get_main_queue(), work);
	return rc == 0;
}

- (BOOL)pushData:(NSData *)data
{
	if (!data)
		return NO;
	return ardop_host_push_data((const uint8_t *)data.bytes, data.length) == 0;
}

- (BOOL)setMyCall:(NSString *)callsign
{
	if (!callsign.length) return NO;
	return [self submitCommand:[NSString stringWithFormat:@"MYCALL %@", callsign]];
}

- (BOOL)setGridSquare:(NSString *)grid
{
	if (!grid.length) return NO;
	return [self submitCommand:[NSString stringWithFormat:@"GRIDSQUARE %@", grid]];
}

- (BOOL)initializeModem
{
	return [self submitCommand:@"INITIALIZE"];
}

- (void)enableExternalAudioWithSink:(id<ArdopKitExternalAudioSink>)sink
{
	g_externalAudioKit = self;
	g_externalAudioSink = sink;
	ArdopSetExternalAudio(ardopkit_external_tx_trampoline, ardopkit_external_tx_drained_trampoline, NULL);

	NSTimeInterval releaseDelay = 0;
	if ([sink respondsToSelector:@selector(ardopKitTransmitReleaseDelay:)])
		releaseDelay = [sink ardopKitTransmitReleaseDelay:self];
	ArdopSetExternalAudioReleaseDelayMs(releaseDelay > 0 ? (unsigned int)llround(releaseDelay * 1000.0) : 0U);
}

- (void)disableExternalAudio
{
	// Drop the ObjC sink first so in-flight trampolines become no-ops / report
	// drained. Do not clear C function pointers while the worker may still be in
	// SoundFlush — ArdopClearExternalAudio runs in -stop after pthread_join.
	g_externalAudioSink = nil;
	g_externalAudioKit = nil;
	ArdopSetExternalAudioReleaseDelayMs(0);

	pthread_mutex_lock(&_mu);
	bool running = _workerRunning;
	pthread_mutex_unlock(&_mu);
	if (!running)
		ArdopClearExternalAudio();
}

- (void)feedExternalReceivedAudio:(NSData *)pcm48k
{
	if (pcm48k.length < sizeof(short))
		return;
	ArdopExternalAudioFeedRx((const short *)pcm48k.bytes, pcm48k.length / sizeof(short));
}

+ (NSData *)upsample12kTo48k:(NSData *)pcm12k mode:(ArdopKitExternalAudioMode)mode
{
	if (pcm12k.length < sizeof(int16_t))
		return [NSData data];
	size_t n = pcm12k.length / sizeof(int16_t);
	NSMutableData *out = [NSMutableData dataWithLength:n * 4 * sizeof(int16_t)];
	int16_t last = 0;
	int has_last = 0;
	size_t written = ArdopExtAudioUpsample12kTo48k(
		(const int16_t *)pcm12k.bytes,
		n,
		(int16_t *)out.mutableBytes,
		n * 4,
		mode == ArdopKitExternalAudioModeNullModem ? ArdopExtAudioModeNullModem : ArdopExtAudioModeRadio,
		&last,
		&has_last);
	out.length = written * sizeof(int16_t);
	return out;
}

+ (NSData *)downsample48kTo12k:(NSData *)pcm48k mode:(ArdopKitExternalAudioMode)mode
{
	if (pcm48k.length < sizeof(int16_t))
		return [NSData data];
	size_t count = pcm48k.length / sizeof(int16_t);
	size_t out_cap = count / 4 + 2;
	NSMutableData *out = [NSMutableData dataWithLength:out_cap * sizeof(int16_t)];
	int32_t carry_sum = 0;
	int carry_count = 0;
	int phase = 0;
	size_t written = ArdopExtAudioDownsample48kTo12k(
		(const int16_t *)pcm48k.bytes,
		count,
		(int16_t *)out.mutableBytes,
		out_cap,
		mode == ArdopKitExternalAudioModeNullModem ? ArdopExtAudioModeNullModem : ArdopExtAudioModeRadio,
		&carry_sum,
		&carry_count,
		&phase);
	out.length = written * sizeof(int16_t);
	return out;
}

@end

@implementation ArdopKitConfiguration

- (instancetype)init
{
	self = [super init];
	if (!self) return nil;
	_externalAudioMode = ArdopKitExternalAudioModeRadio;
	return self;
}

@end

