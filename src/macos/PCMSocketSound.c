// Bidirectional PCM TCP peer for ARDOP loopback tests on macOS.
// See PCMSocketSound.h for the wire format and device naming.

#include "PCMSocketSound.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>

#include "common/audio.h"
#include "common/log.h"
#include "common/ardopcommon.h"

extern short txbuffer[2][SendSize];
extern int TxIndex;

enum {
	kPrefixLen = 10, // "PCMSOCKET:"
	kWireRate = 48000,
	kModemRate = 12000,
	kUpsample = kWireRate / kModemRate, // 4
	kRxChunkModem = 240,                // 20 ms at 12 kHz
	kRxChunkWire = kRxChunkModem * kUpsample,
	kListenBacklog = 1,
};

static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_listen_fd = -1;
static int g_client_fd = -1;
static int g_port = 0;
static bool g_playback_open = false;
static bool g_capture_open = false;
static bool g_accept_started = false;
static pthread_t g_accept_thread;
static bool g_accept_thread_running = false;

/// Modem-rate samples written since the current over began (for SoundFlush pacing).
static uint64_t g_tx_modem_samples_pending = 0;
static unsigned int g_tx_over_start_ms = 0;

extern unsigned int getNow(void);

static int parse_port(const char *devstr)
{
	if (!pcm_socket_is_device(devstr))
		return -1;
	const char *port_str = devstr + kPrefixLen;
	if (port_str[0] == '\0')
		return -1;
	char *end = NULL;
	long port = strtol(port_str, &end, 10);
	if (end == port_str || *end != '\0' || port < 1 || port > 65535)
		return -1;
	return (int)port;
}

bool pcm_socket_is_device(const char *devstr)
{
	return devstr != NULL && strncmp(devstr, "PCMSOCKET:", kPrefixLen) == 0;
}

static void set_nonblocking(int fd)
{
	int flags = fcntl(fd, F_GETFL, 0);
	if (flags >= 0)
		fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

static void close_client_locked(void)
{
	if (g_client_fd >= 0)
	{
		close(g_client_fd);
		g_client_fd = -1;
	}
}

static void close_listen_locked(void)
{
	if (g_listen_fd >= 0)
	{
		close(g_listen_fd);
		g_listen_fd = -1;
	}
	g_accept_started = false;
}

static void *accept_main(void *ctx)
{
	(void)ctx;
	for (;;)
	{
		pthread_mutex_lock(&g_mu);
		int listen_fd = g_listen_fd;
		bool keep = g_playback_open || g_capture_open;
		pthread_mutex_unlock(&g_mu);
		if (!keep || listen_fd < 0)
			break;

		struct sockaddr_in addr;
		socklen_t len = sizeof(addr);
		int client = accept(listen_fd, (struct sockaddr *)&addr, &len);
		if (client < 0)
		{
			if (errno == EINTR)
				continue;
			if (errno == EAGAIN || errno == EWOULDBLOCK)
			{
				usleep(20 * 1000);
				continue;
			}
			ZF_LOGW("PCMSOCKET: accept failed (%s)", strerror(errno));
			usleep(100 * 1000);
			continue;
		}

		set_nonblocking(client);
		pthread_mutex_lock(&g_mu);
		if (g_client_fd >= 0)
		{
			// One peer at a time: drop the new connection.
			pthread_mutex_unlock(&g_mu);
			close(client);
			continue;
		}
		g_client_fd = client;
		ZF_LOGI("PCMSOCKET: peer connected on port %d", g_port);
		pthread_mutex_unlock(&g_mu);
	}
	return NULL;
}

static bool ensure_listener_locked(int port)
{
	if (g_listen_fd >= 0)
	{
		if (g_port != port)
		{
			ZF_LOGE("PCMSOCKET: capture/playback ports must match (%d vs %d)", g_port, port);
			return false;
		}
		return true;
	}

	int fd = socket(AF_INET, SOCK_STREAM, 0);
	if (fd < 0)
	{
		ZF_LOGE("PCMSOCKET: socket() failed (%s)", strerror(errno));
		return false;
	}
	int yes = 1;
	setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
	struct sockaddr_in addr;
	memset(&addr, 0, sizeof(addr));
	addr.sin_family = AF_INET;
	addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	addr.sin_port = htons((uint16_t)port);
	if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0)
	{
		ZF_LOGE("PCMSOCKET: bind(%d) failed (%s)", port, strerror(errno));
		close(fd);
		return false;
	}
	if (listen(fd, kListenBacklog) < 0)
	{
		ZF_LOGE("PCMSOCKET: listen(%d) failed (%s)", port, strerror(errno));
		close(fd);
		return false;
	}
	set_nonblocking(fd);
	g_listen_fd = fd;
	g_port = port;
	ZF_LOGI("PCMSOCKET: listening on 127.0.0.1:%d", port);

	if (!g_accept_thread_running)
	{
		g_accept_started = true;
		if (pthread_create(&g_accept_thread, NULL, accept_main, NULL) != 0)
		{
			ZF_LOGE("PCMSOCKET: failed to start accept thread");
			close_listen_locked();
			return false;
		}
		g_accept_thread_running = true;
	}
	return true;
}

static bool open_direction(const char *devstr, bool playback)
{
	int port = parse_port(devstr);
	if (port < 0)
	{
		ZF_LOGE("PCMSOCKET: bad device string '%s'", devstr ? devstr : "(null)");
		return false;
	}

	pthread_mutex_lock(&g_mu);
	if (!ensure_listener_locked(port))
	{
		pthread_mutex_unlock(&g_mu);
		return false;
	}
	if (playback)
		g_playback_open = true;
	else
		g_capture_open = true;
	pthread_mutex_unlock(&g_mu);
	return true;
}

bool pcm_socket_open_playback(const char *devstr)
{
	return open_direction(devstr, true);
}

bool pcm_socket_open_capture(const char *devstr)
{
	return open_direction(devstr, false);
}

static void maybe_shutdown_locked(bool *join_accept)
{
	*join_accept = false;
	if (g_playback_open || g_capture_open)
		return;
	close_client_locked();
	close_listen_locked();
	g_port = 0;
	g_tx_modem_samples_pending = 0;
	g_tx_over_start_ms = 0;
	if (g_accept_thread_running)
	{
		*join_accept = true;
		g_accept_thread_running = false;
	}
}

void pcm_socket_close_playback(void)
{
	bool join_accept = false;
	pthread_mutex_lock(&g_mu);
	g_playback_open = false;
	maybe_shutdown_locked(&join_accept);
	pthread_mutex_unlock(&g_mu);
	if (join_accept)
		pthread_join(g_accept_thread, NULL);
}

void pcm_socket_close_capture(void)
{
	bool join_accept = false;
	pthread_mutex_lock(&g_mu);
	g_capture_open = false;
	maybe_shutdown_locked(&join_accept);
	pthread_mutex_unlock(&g_mu);
	if (join_accept)
		pthread_join(g_accept_thread, NULL);
}

bool pcm_socket_playback_active(void)
{
	pthread_mutex_lock(&g_mu);
	bool active = g_playback_open;
	pthread_mutex_unlock(&g_mu);
	return active;
}

bool pcm_socket_capture_active(void)
{
	pthread_mutex_lock(&g_mu);
	bool active = g_capture_open;
	pthread_mutex_unlock(&g_mu);
	return active;
}

static ssize_t write_all(int fd, const void *buf, size_t len)
{
	const uint8_t *p = buf;
	size_t left = len;
	while (left > 0)
	{
		ssize_t n = write(fd, p, left);
		if (n < 0)
		{
			if (errno == EINTR)
				continue;
			if (errno == EAGAIN || errno == EWOULDBLOCK)
			{
				usleep(1000);
				continue;
			}
			return -1;
		}
		p += n;
		left -= (size_t)n;
	}
	return (ssize_t)len;
}

bool pcm_socket_sendto_card(int n)
{
	if (n <= 0)
		return true;

	pthread_mutex_lock(&g_mu);
	int fd = g_client_fd;
	bool open = g_playback_open;
	pthread_mutex_unlock(&g_mu);
	if (!open)
		return false;
	if (fd < 0)
	{
		// Peer not connected yet: drop this over rather than blocking the modem forever.
		ZF_LOGW("PCMSOCKET: SendtoCard with no peer; dropping %d samples", n);
		return true;
	}

	// Upsample 12 kHz → 48 kHz (repeat each sample 4×).
	size_t wire_count = (size_t)n * kUpsample;
	short *wire = (short *)malloc(wire_count * sizeof(short));
	if (wire == NULL)
		return false;
	const short *src = &txbuffer[TxIndex][0];
	for (int i = 0; i < n; i++)
	{
		short s = src[i];
		for (int u = 0; u < kUpsample; u++)
			wire[(size_t)i * kUpsample + (size_t)u] = s;
	}

	ssize_t wrote = write_all(fd, wire, wire_count * sizeof(short));
	free(wire);
	if (wrote < 0)
	{
		ZF_LOGW("PCMSOCKET: TX write failed (%s)", strerror(errno));
		pthread_mutex_lock(&g_mu);
		close_client_locked();
		pthread_mutex_unlock(&g_mu);
		return false;
	}

	pthread_mutex_lock(&g_mu);
	if (g_tx_modem_samples_pending == 0)
		g_tx_over_start_ms = getNow();
	g_tx_modem_samples_pending += (uint64_t)n;
	pthread_mutex_unlock(&g_mu);
	SoundIsPlaying = true;
	return true;
}

void pcm_socket_poll_received(void)
{
	pthread_mutex_lock(&g_mu);
	int fd = g_client_fd;
	bool open = g_capture_open;
	pthread_mutex_unlock(&g_mu);
	if (!open || fd < 0)
		return;

	short wire[kRxChunkWire];
	for (;;)
	{
		ssize_t got = read(fd, wire, sizeof(wire));
		if (got < 0)
		{
			if (errno == EINTR)
				continue;
			if (errno == EAGAIN || errno == EWOULDBLOCK)
				return;
			ZF_LOGW("PCMSOCKET: RX read failed (%s)", strerror(errno));
			pthread_mutex_lock(&g_mu);
			close_client_locked();
			pthread_mutex_unlock(&g_mu);
			return;
		}
		if (got == 0)
		{
			pthread_mutex_lock(&g_mu);
			close_client_locked();
			pthread_mutex_unlock(&g_mu);
			return;
		}
		size_t sample_count = (size_t)got / sizeof(short);
		// Downsample 48 kHz → 12 kHz by taking every 4th sample.
		size_t modem_count = sample_count / kUpsample;
		if (modem_count == 0)
			return;
		short modem[kRxChunkModem];
		if (modem_count > kRxChunkModem)
			modem_count = kRxChunkModem;
		for (size_t i = 0; i < modem_count; i++)
			modem[i] = wire[i * kUpsample];
		MacVirtualCaptureFeed(modem, modem_count);
		if (got < (ssize_t)sizeof(wire))
			return;
	}
}

bool pcm_socket_sound_flush(void)
{
	pthread_mutex_lock(&g_mu);
	uint64_t pending = g_tx_modem_samples_pending;
	unsigned int start_ms = g_tx_over_start_ms;
	pthread_mutex_unlock(&g_mu);

	if (pending > 0)
	{
		unsigned int need_ms = (unsigned int)((pending * 1000ULL) / (uint64_t)kModemRate) + 20;
		unsigned int deadline = start_ms + need_ms;
		while ((int)(deadline - getNow()) > 0)
			usleep(1000);
	}

	pthread_mutex_lock(&g_mu);
	g_tx_modem_samples_pending = 0;
	g_tx_over_start_ms = 0;
	pthread_mutex_unlock(&g_mu);
	SoundIsPlaying = false;
	return true;
}
