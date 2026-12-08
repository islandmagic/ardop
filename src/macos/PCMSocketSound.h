// PCM socket capture/playback for loopback tests (macOS).
//
// Device name: PCMSOCKET:<port>
// Wire format: continuous 48 kHz signed 16-bit little-endian mono.
// ardopcf listens; the peer (RadioMail) connects. CAPTURE and PLAYBACK must
// use the same port so TX and RX share one bidirectional TCP connection.
//
// Modem audio is 12 kHz; this module converts 12 ↔ 48 (exact 4×).

#pragma once

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

bool pcm_socket_is_device(const char *devstr);

/// Opens (or joins) the PCM socket for playback. Returns false on a bad port.
bool pcm_socket_open_playback(const char *devstr);
/// Opens (or joins) the PCM socket for capture. Returns false on a bad port.
bool pcm_socket_open_capture(const char *devstr);

void pcm_socket_close_playback(void);
void pcm_socket_close_capture(void);

bool pcm_socket_playback_active(void);
bool pcm_socket_capture_active(void);

/// Stages `n` samples of 12 kHz S16 from `txbuffer[TxIndex]` onto the socket.
bool pcm_socket_sendto_card(int n);

/// Reads available peer audio and feeds the modem via MacVirtualCaptureFeed.
void pcm_socket_poll_received(void);

/// Blocks until staged TX has had time to play out on the peer.
bool pcm_socket_sound_flush(void);

#ifdef __cplusplus
}
#endif
