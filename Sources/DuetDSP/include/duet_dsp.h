#ifndef DUET_DSP_H
#define DUET_DSP_H

#include <stdbool.h>
#include <stdint.h>

#define DUET_CHUNK_FRAMES 128
#define DUET_CHANNELS 2
#define DUET_CHUNK_SAMPLES (DUET_CHUNK_FRAMES * DUET_CHANNELS)

/*
 A stream is a run of fixed-size chunks. Chunk k holds frames [k*128, k*128+128) and carries the
 sender's host-clock time (ns) of its first frame. Every Mac in a session plays frame f of the stream
 when its local clock reads  stream_time(f) + offset + delay.
*/

typedef struct duet_ring duet_ring;
typedef struct duet_player duet_player;
typedef struct duet_capture duet_capture;

typedef struct {
    uint64_t chunk_index;
    uint64_t host_ns;
    uint32_t epoch;  /* bumps whenever chunk numbering restarts; part of the stream identity */
    uint32_t rate;
    int16_t pcm[DUET_CHUNK_SAMPLES];
} duet_chunk;

/* Ring: written by one thread (network or capture), read by the output render thread. */
duet_ring *duet_ring_create(uint32_t capacity_chunks_pow2);
void duet_ring_destroy(duet_ring *ring);
/* Starts a new stream. Chunks written under older generations are never read again. */
void duet_ring_begin_stream(duet_ring *ring, uint32_t generation);
uint32_t duet_ring_generation(const duet_ring *ring);
bool duet_ring_write_i16(duet_ring *ring, uint64_t chunk_index, uint64_t host_ns, const int16_t *pcm);
bool duet_ring_write_f32(duet_ring *ring, uint64_t chunk_index, uint64_t host_ns, const float *pcm);
bool duet_ring_write_silence(duet_ring *ring, uint64_t chunk_index, uint64_t host_ns);
bool duet_ring_has(const duet_ring *ring, uint64_t chunk_index);

/* Player: renders a ring onto an output device, locked to the shared timeline. */
duet_player *duet_player_create(duet_ring *ring);
void duet_player_destroy(duet_player *player);
/* Rings live for the whole process; switching rings makes the player re-lock on the new stream. */
void duet_player_set_ring(duet_player *player, duet_ring *ring);
void duet_player_set_device_rate(duet_player *player, double device_rate);
void duet_player_set_stream_rate(duet_player *player, double stream_rate);
/* local_clock = stream_clock + offset_ns. delay_ns is the shared playout delay.
   output_latency_ns is the time from the render timestamp to sound leaving the speaker, nudge included. */
void duet_player_set_timing(duet_player *player, int64_t offset_ns, int64_t delay_ns, int64_t output_latency_ns);
void duet_player_set_active(duet_player *player, bool active);
void duet_player_set_muffle(duet_player *player, float amount);
void duet_player_set_gain(duet_player *player, float gain);
/* Real-time safe. Writes `frames` frames to two non-interleaved channel buffers. */
void duet_player_render(duet_player *player, float *left, float *right, uint32_t frames, uint64_t output_host_ns);

typedef struct {
    int64_t sync_error_ns;     /* last measured (target - actual) stream time at the read head */
    uint64_t seeks;
    uint64_t missing_chunks;
    uint64_t rendered_frames;
    int64_t read_frame;        /* stream frame at the read head */
    double rate_adjust;        /* fractional speed correction now applied */
    float level;               /* recent output peak, 0..1 */
    float muffle;              /* muffle amount now applied */
    bool locked;
} duet_player_stats;
void duet_player_get_stats(const duet_player *player, duet_player_stats *out);

/* Capture: cuts tap buffers into chunks, feeds an optional local ring and an outbox for the network. */
duet_capture *duet_capture_create(uint32_t outbox_capacity_pow2);
void duet_capture_destroy(duet_capture *capture);
void duet_capture_begin_stream(duet_capture *capture, double rate);
void duet_capture_set_local_ring(duet_capture *capture, duet_ring *ring);
void duet_capture_set_outbox_enabled(duet_capture *capture, bool enabled);
/* Real-time safe. `interleaved` holds frames*channels floats. host_ns is the time of its first frame. */
void duet_capture_push(duet_capture *capture, const float *interleaved, uint32_t channels, uint32_t frames, uint64_t host_ns);
/* Waits up to timeout_ms for a chunk. Returns false on timeout. */
bool duet_capture_pop(duet_capture *capture, duet_chunk *out, uint32_t timeout_ms);
float duet_capture_level(const duet_capture *capture);
double duet_capture_rate(const duet_capture *capture);

bool duet_chunk_is_silent(const duet_chunk *chunk);

/* Host clock in nanoseconds (mach_absolute_time scaled), the clock Core Audio timestamps use. */
uint64_t duet_now_ns(void);
uint64_t duet_host_ticks_to_ns(uint64_t ticks);
/* Test hook: shifts this process's host clock so one Mac can stand in for two. */
void duet_set_clock_skew_ns(int64_t skew);

#endif
