/*
 * 12 kHz ↔ 48 kHz conversion for ArdopKit external audio (network / null radio).
 *
 * Radio mode uses linear TX interpolation and a 4-sample boxcar on RX so the
 * baseband stays clean for real transmitters (no strong images near 10.5/13.5 kHz).
 *
 * Null-modem mode matches ardopcf PCMSOCKET (repeat-4 TX, take every 4th RX)
 * and is only for the simulator loopback gate.
 */

#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
	ArdopExtAudioModeRadio = 0,
	ArdopExtAudioModeNullModem = 1,
} ArdopExtAudioMode;

void ArdopExtAudioSetMode(ArdopExtAudioMode mode);
ArdopExtAudioMode ArdopExtAudioGetMode(void);

/* True when loopback/null-modem quirks are active (keep RX across TX, no PTT tail). */
int ArdopExtAudioIsNullModem(void);

/*
 * Upsample PCM16 mono 12 kHz → 48 kHz.
 * out_cap is the capacity of out48k in samples; returns samples written (n*4),
 * or 0 on error. state_last / state_has_last carry the previous sample across
 * calls (linear mode); pass NULL to treat each buffer independently.
 */
size_t ArdopExtAudioUpsample12kTo48k(
	const int16_t *samples12k,
	size_t n,
	int16_t *out48k,
	size_t out_cap,
	ArdopExtAudioMode mode,
	int16_t *state_last,
	int *state_has_last);

/*
 * Downsample PCM16 mono 48 kHz → 12 kHz into out12k.
 * *carry_sum / *carry_count hold boxcar state across calls (radio mode).
 * *phase holds the take-every-4th phase (null-modem mode), 0..3.
 * Returns samples written to out12k.
 */
size_t ArdopExtAudioDownsample48kTo12k(
	const int16_t *pcm48k,
	size_t count,
	int16_t *out12k,
	size_t out_cap,
	ArdopExtAudioMode mode,
	int32_t *carry_sum,
	int *carry_count,
	int *phase);

#ifdef __cplusplus
}
#endif
