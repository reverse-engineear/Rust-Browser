#ifndef WATERFOX_CUSTOM_PLAYER_H
#define WATERFOX_CUSTOM_PLAYER_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define WATERFOX_CUSTOM_PLAYER_ABI_VERSION 1u

typedef struct WaterfoxCustomPlayer WaterfoxCustomPlayer;

typedef enum WaterfoxCustomPlayerStatus {
  WATERFOX_CUSTOM_PLAYER_OK = 0,
  WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT = -1,
  WATERFOX_CUSTOM_PLAYER_ERR_INVALID_STATE = -2,
  WATERFOX_CUSTOM_PLAYER_ERR_CLOSED = -3,
  WATERFOX_CUSTOM_PLAYER_ERR_NO_SOURCE = -4,
  WATERFOX_CUSTOM_PLAYER_ERR_LOAD_FAILED = -5,
  WATERFOX_CUSTOM_PLAYER_ERR_DECODER_FAILED = -6,
  WATERFOX_CUSTOM_PLAYER_ERR_FRAME_HELD = -7,
  WATERFOX_CUSTOM_PLAYER_ERR_INTERNAL = -8
} WaterfoxCustomPlayerStatus;

typedef enum WaterfoxCustomPlayerState {
  WATERFOX_CUSTOM_PLAYER_STATE_EMPTY = 0,
  WATERFOX_CUSTOM_PLAYER_STATE_LOADING = 1,
  WATERFOX_CUSTOM_PLAYER_STATE_READY = 2,
  WATERFOX_CUSTOM_PLAYER_STATE_PLAYING = 3,
  WATERFOX_CUSTOM_PLAYER_STATE_PAUSED = 4,
  WATERFOX_CUSTOM_PLAYER_STATE_ENDED = 5,
  WATERFOX_CUSTOM_PLAYER_STATE_STOPPED = 6,
  WATERFOX_CUSTOM_PLAYER_STATE_CLOSED = 7,
  WATERFOX_CUSTOM_PLAYER_STATE_ERROR = 8
} WaterfoxCustomPlayerState;

/*
 * Frame layout is packed RGBA (stride >= width * 4). data points into the
 * player-owned frame and stays valid until release_frame or destroy.
 */
typedef struct WaterfoxCustomFrameInfo {
  uint32_t width;
  uint32_t height;
  uint32_t stride;
  uint64_t serial;
  double pts_ms;
  double duration_ms;
  const uint8_t* data;
  size_t data_len;
} WaterfoxCustomFrameInfo;

/*
 * Passing NULL for config uses defaults. Zero fields use defaults:
 * ffmpeg_bin = "ffmpeg", ring_capacity = 8, max_width/max_height = unlimited
 * (up to the engine's built-in 16384 pixel dimension limit).
 * extra_args passed to load is a whitespace-separated list of trusted FFmpeg
 * input/global options inserted before "-i"; NULL or empty means none.
 */
typedef struct WaterfoxCustomPlayerConfig {
  const char* ffmpeg_bin;
  uint32_t ring_capacity;
  uint32_t max_width;
  uint32_t max_height;
} WaterfoxCustomPlayerConfig;

uint32_t waterfox_custom_player_abi_version(void);

WaterfoxCustomPlayer* waterfox_custom_player_create(
    const WaterfoxCustomPlayerConfig* config);
void waterfox_custom_player_destroy(WaterfoxCustomPlayer* player);

int32_t waterfox_custom_player_load(WaterfoxCustomPlayer* player,
                                    const char* source,
                                    const char* extra_args);
int32_t waterfox_custom_player_play(WaterfoxCustomPlayer* player);
int32_t waterfox_custom_player_pause(WaterfoxCustomPlayer* player);
int32_t waterfox_custom_player_stop(WaterfoxCustomPlayer* player);
int32_t waterfox_custom_player_seek(WaterfoxCustomPlayer* player,
                                    double position_ms);
int32_t waterfox_custom_player_set_rate(WaterfoxCustomPlayer* player,
                                        double rate);
int32_t waterfox_custom_player_set_volume(WaterfoxCustomPlayer* player,
                                          double volume);
int32_t waterfox_custom_player_close(WaterfoxCustomPlayer* player);

/*
 * Non-blocking, single-consumer frame access over the bounded ring.
 * Returns 1 and fills out when a frame newer than the last delivered serial
 * is in the ring, 0 when no new frame is available (out is zeroed), or a
 * negative status on error. Only one frame may be held at a time; call
 * waterfox_custom_player_release_frame before acquiring another.
 */
int32_t waterfox_custom_player_acquire_frame(
    WaterfoxCustomPlayer* player, WaterfoxCustomFrameInfo* out);
void waterfox_custom_player_release_frame(WaterfoxCustomPlayer* player);

int32_t waterfox_custom_player_state(WaterfoxCustomPlayer* player);
const char* waterfox_custom_player_state_name(int32_t state);
double waterfox_custom_player_position_ms(WaterfoxCustomPlayer* player);
double waterfox_custom_player_duration_ms(WaterfoxCustomPlayer* player);
double waterfox_custom_player_rate(WaterfoxCustomPlayer* player);
double waterfox_custom_player_volume(WaterfoxCustomPlayer* player);

/*
 * Returns an empty string when there is no error. The returned pointer stays
 * valid until the next call on the same player or destroy.
 */
const char* waterfox_custom_player_last_error(WaterfoxCustomPlayer* player);

#ifdef __cplusplus
}
#endif

#endif
