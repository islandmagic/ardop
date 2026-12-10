#include "external_audio_resample.h"

static ArdopExtAudioMode g_ext_audio_mode = ArdopExtAudioModeRadio;

void ArdopExtAudioSetMode(ArdopExtAudioMode mode)
{
	g_ext_audio_mode = mode;
}

ArdopExtAudioMode ArdopExtAudioGetMode(void)
{
	return g_ext_audio_mode;
}

int ArdopExtAudioIsNullModem(void)
{
	return g_ext_audio_mode == ArdopExtAudioModeNullModem;
}

size_t ArdopExtAudioUpsample12kTo48k(
	const int16_t *samples12k,
	size_t n,
	int16_t *out48k,
	size_t out_cap,
	ArdopExtAudioMode mode,
	int16_t *state_last,
	int *state_has_last)
{
	if (samples12k == NULL || out48k == NULL || n == 0)
		return 0;
	if (out_cap < n * 4)
		return 0;

	size_t outn = 0;
	if (mode == ArdopExtAudioModeNullModem)
	{
		for (size_t i = 0; i < n; i++)
		{
			int16_t cur = samples12k[i];
			for (int k = 0; k < 4; k++)
				out48k[outn++] = cur;
		}
		if (state_last && state_has_last)
		{
			*state_last = samples12k[n - 1];
			*state_has_last = 1;
		}
		return outn;
	}

	/* Radio: linear interpolation between successive 12 kHz samples. */
	int16_t prev = samples12k[0];
	if (state_last && state_has_last && *state_has_last)
		prev = *state_last;

	for (size_t i = 0; i < n; i++)
	{
		int16_t cur = samples12k[i];
		for (int k = 1; k <= 4; k++)
			out48k[outn++] = (int16_t)(prev + ((int)(cur - prev) * k) / 4);
		prev = cur;
	}

	if (state_last && state_has_last)
	{
		*state_last = prev;
		*state_has_last = 1;
	}
	return outn;
}

size_t ArdopExtAudioDownsample48kTo12k(
	const int16_t *pcm48k,
	size_t count,
	int16_t *out12k,
	size_t out_cap,
	ArdopExtAudioMode mode,
	int32_t *carry_sum,
	int *carry_count,
	int *phase)
{
	if (pcm48k == NULL || out12k == NULL || count == 0 || out_cap == 0)
		return 0;

	size_t outn = 0;
	if (mode == ArdopExtAudioModeNullModem)
	{
		int ph = phase ? *phase : 0;
		for (size_t i = 0; i < count; i++)
		{
			if (ph == 0)
			{
				if (outn >= out_cap)
				{
					if (phase)
						*phase = ph;
					return outn;
				}
				out12k[outn++] = pcm48k[i];
			}
			ph = (ph + 1) & 3;
		}
		if (phase)
			*phase = ph;
		return outn;
	}

	/* Radio: 4-sample boxcar (adequate anti-alias for ≤ ~3 kHz baseband). */
	int32_t sum = carry_sum ? *carry_sum : 0;
	int cnt = carry_count ? *carry_count : 0;
	for (size_t i = 0; i < count; i++)
	{
		if (cnt == 0 && outn >= out_cap)
		{
			/* No room for another averaged sample; leave input for next call. */
			if (carry_sum)
				*carry_sum = sum;
			if (carry_count)
				*carry_count = cnt;
			return outn;
		}
		sum += pcm48k[i];
		if (++cnt == 4)
		{
			out12k[outn++] = (int16_t)(sum / 4);
			sum = 0;
			cnt = 0;
		}
	}
	if (carry_sum)
		*carry_sum = sum;
	if (carry_count)
		*carry_count = cnt;
	return outn;
}
