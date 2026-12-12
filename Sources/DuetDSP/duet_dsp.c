#include "duet_dsp.h"

#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/semaphore.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define F DUET_CHUNK_FRAMES
#define TAG_INDEX_BITS 48
#define TAG_INDEX_MASK ((1ULL << TAG_INDEX_BITS) - 1)

/* ---------- clock ---------- */

static mach_timebase_info_data_t timebase;
static int64_t clock_skew_ns;

void duet_set_clock_skew_ns(int64_t skew) { clock_skew_ns = skew; }

uint64_t duet_host_ticks_to_ns(uint64_t ticks) {
    if (timebase.denom == 0) mach_timebase_info(&timebase);
    return (uint64_t)(((__uint128_t)ticks * timebase.numer) / timebase.denom) + (uint64_t)clock_skew_ns;
}

uint64_t duet_now_ns(void) { return duet_host_ticks_to_ns(mach_absolute_time()); }

/* ---------- ring ---------- */

struct duet_ring {
    uint32_t mask;
    _Atomic uint32_t generation;
    _Atomic uint64_t *tags;
    uint64_t *host_ns;
    float *data;
    _Atomic uint64_t latest; /* highest chunk index written + 1, 0 when empty */
};

static inline uint64_t make_tag(uint32_t gen, uint64_t index) {
    return ((uint64_t)(gen & 0xFFFF) << TAG_INDEX_BITS) | ((index + 1) & TAG_INDEX_MASK);
}

duet_ring *duet_ring_create(uint32_t capacity) {
    if (capacity == 0 || (capacity & (capacity - 1)) != 0) return NULL;
    duet_ring *r = calloc(1, sizeof(duet_ring));
    r->mask = capacity - 1;
    r->tags = calloc(capacity, sizeof(_Atomic uint64_t));
    r->host_ns = calloc(capacity, sizeof(uint64_t));
    r->data = calloc((size_t)capacity * DUET_CHUNK_SAMPLES, sizeof(float));
    return r;
}

void duet_ring_destroy(duet_ring *r) {
    if (!r) return;
    free((void *)r->tags);
    free(r->host_ns);
    free(r->data);
    free(r);
}

void duet_ring_begin_stream(duet_ring *r, uint32_t generation) {
    atomic_store_explicit(&r->latest, 0, memory_order_relaxed);
    atomic_store_explicit(&r->generation, generation, memory_order_release);
}

uint32_t duet_ring_generation(const duet_ring *r) {
    return atomic_load_explicit(&((duet_ring *)r)->generation, memory_order_acquire);
}

static float *ring_claim(duet_ring *r, uint64_t index, uint64_t *tag_out) {
    uint32_t gen = atomic_load_explicit(&r->generation, memory_order_acquire);
    uint64_t tag = make_tag(gen, index);
    uint32_t slot = (uint32_t)(index & r->mask);
    if (atomic_load_explicit(&r->tags[slot], memory_order_acquire) == tag) return NULL;
    atomic_store_explicit(&r->tags[slot], 0, memory_order_release);
    *tag_out = tag;
    return r->data + (size_t)slot * DUET_CHUNK_SAMPLES;
}

static void ring_publish(duet_ring *r, uint64_t index, uint64_t host_ns, uint64_t tag) {
    uint32_t slot = (uint32_t)(index & r->mask);
    r->host_ns[slot] = host_ns;
    atomic_store_explicit(&r->tags[slot], tag, memory_order_release);
    uint64_t want = index + 1;
    uint64_t cur = atomic_load_explicit(&r->latest, memory_order_relaxed);
    while (want > cur && !atomic_compare_exchange_weak_explicit(&r->latest, &cur, want, memory_order_release, memory_order_relaxed)) {
    }
}

bool duet_ring_write_i16(duet_ring *r, uint64_t index, uint64_t host_ns, const int16_t *pcm) {
    uint64_t tag;
    float *dst = ring_claim(r, index, &tag);
    if (!dst) return false;
    const float scale = 1.0f / 32768.0f;
    for (int i = 0; i < DUET_CHUNK_SAMPLES; i++) dst[i] = (float)pcm[i] * scale;
    ring_publish(r, index, host_ns, tag);
    return true;
}

bool duet_ring_write_f32(duet_ring *r, uint64_t index, uint64_t host_ns, const float *pcm) {
    uint64_t tag;
    float *dst = ring_claim(r, index, &tag);
    if (!dst) return false;
    memcpy(dst, pcm, sizeof(float) * DUET_CHUNK_SAMPLES);
    ring_publish(r, index, host_ns, tag);
    return true;
}

bool duet_ring_write_silence(duet_ring *r, uint64_t index, uint64_t host_ns) {
    uint64_t tag;
    float *dst = ring_claim(r, index, &tag);
    if (!dst) return false;
    memset(dst, 0, sizeof(float) * DUET_CHUNK_SAMPLES);
    ring_publish(r, index, host_ns, tag);
    return true;
}

static inline const float *ring_chunk(const duet_ring *r, uint32_t gen, int64_t index, uint64_t *host_ns) {
    if (index < 0) return NULL;
    uint32_t slot = (uint32_t)((uint64_t)index & r->mask);
    if (atomic_load_explicit(&((duet_ring *)r)->tags[slot], memory_order_acquire) != make_tag(gen, (uint64_t)index)) return NULL;
    if (host_ns) *host_ns = r->host_ns[slot];
    return r->data + (size_t)slot * DUET_CHUNK_SAMPLES;
}

bool duet_ring_has(const duet_ring *r, uint64_t index) {
    return ring_chunk(r, duet_ring_generation(r), (int64_t)index, NULL) != NULL;
}

/* ---------- player ---------- */

typedef struct {
    float b0, b1, b2, a1, a2;
} biquad;

typedef struct {
    float z1, z2;
} biquad_state;

#define SYNC_SEEK_THRESHOLD_NS 8e6
#define SYNC_GAIN_PER_SECOND 0.6
#define SYNC_MAX_ADJUST 0.003
#define CROSSFADE_FRAMES 64
#define MUFFLE_MIN_HZ 650.0f
#define MUFFLE_MAX_HZ 20000.0f
#define MUFFLE_DB (-7.0f)
#define BLOCK 32

struct duet_player {
    _Atomic(duet_ring *) ring;
    _Atomic double device_rate;
    _Atomic double stream_rate;
    _Atomic int64_t offset_ns;
    _Atomic int64_t delay_ns;
    _Atomic int64_t out_latency_ns;
    _Atomic bool active;
    _Atomic float muffle_target;
    _Atomic float gain_target;

    /* render-thread state */
    duet_ring *cur_ring;
    uint32_t cur_gen;
    bool have_pos;
    double x;
    bool anchor_valid;
    double anchor_x;
    double anchor_h;
    double rate_adj;
    float m_cur;
    float g_cur;
    biquad_state filt[2][2];
    int64_t last_missing;
    int64_t cache_index[2];
    const float *cache_ptr[2];
    uint32_t cache_next;

    /* stats */
    _Atomic int64_t st_error;
    _Atomic uint64_t st_seeks;
    _Atomic uint64_t st_missing;
    _Atomic uint64_t st_frames;
    _Atomic int64_t st_read;
    _Atomic double st_adjust;
    _Atomic float st_level;
    _Atomic float st_muffle;
    _Atomic bool st_locked;
};

duet_player *duet_player_create(duet_ring *ring) {
    duet_player *p = calloc(1, sizeof(duet_player));
    atomic_store(&p->ring, ring);
    atomic_store(&p->device_rate, 48000.0);
    atomic_store(&p->stream_rate, 48000.0);
    atomic_store(&p->gain_target, 1.0f);
    p->last_missing = -1;
    p->cache_index[0] = p->cache_index[1] = -1;
    return p;
}

void duet_player_destroy(duet_player *p) { free(p); }
void duet_player_set_ring(duet_player *p, duet_ring *ring) { atomic_store(&p->ring, ring); }
void duet_player_set_device_rate(duet_player *p, double rate) { atomic_store(&p->device_rate, rate); }
void duet_player_set_stream_rate(duet_player *p, double rate) { atomic_store(&p->stream_rate, rate); }
void duet_player_set_timing(duet_player *p, int64_t offset_ns, int64_t delay_ns, int64_t out_latency_ns) {
    atomic_store(&p->offset_ns, offset_ns);
    atomic_store(&p->delay_ns, delay_ns);
    atomic_store(&p->out_latency_ns, out_latency_ns);
}
void duet_player_set_active(duet_player *p, bool active) { atomic_store(&p->active, active); }
void duet_player_set_muffle(duet_player *p, float amount) {
    atomic_store(&p->muffle_target, amount < 0 ? 0 : (amount > 1 ? 1 : amount));
}
void duet_player_set_gain(duet_player *p, float gain) { atomic_store(&p->gain_target, gain < 0 ? 0 : gain); }

void duet_player_get_stats(const duet_player *cp, duet_player_stats *o) {
    duet_player *p = (duet_player *)cp;
    o->sync_error_ns = atomic_load(&p->st_error);
    o->seeks = atomic_load(&p->st_seeks);
    o->missing_chunks = atomic_load(&p->st_missing);
    o->rendered_frames = atomic_load(&p->st_frames);
    o->read_frame = atomic_load(&p->st_read);
    o->rate_adjust = atomic_load(&p->st_adjust);
    o->level = atomic_load(&p->st_level);
    o->muffle = atomic_load(&p->st_muffle);
    o->locked = atomic_load(&p->st_locked);
}

static inline int64_t floor_div(int64_t a, int64_t b) {
    int64_t q = a / b;
    return (a % b != 0 && ((a < 0) != (b < 0))) ? q - 1 : q;
}

static inline const float *frame_at(duet_player *p, int64_t frame) {
    if (frame < 0) return NULL;
    int64_t chunk = frame / F;
    const float *base;
    if (p->cache_index[0] == chunk) {
        base = p->cache_ptr[0];
    } else if (p->cache_index[1] == chunk) {
        base = p->cache_ptr[1];
    } else {
        base = ring_chunk(p->cur_ring, p->cur_gen, chunk, NULL);
        p->cache_index[p->cache_next] = chunk;
        p->cache_ptr[p->cache_next] = base;
        p->cache_next ^= 1;
    }
    return base ? base + (size_t)(frame - chunk * F) * DUET_CHANNELS : NULL;
}

static inline void sample_at(duet_player *p, double x, float *l, float *r) {
    double fl = floor(x);
    int64_t i0 = (int64_t)fl;
    float t = (float)(x - fl);
    static const float zero[2] = {0, 0};
    const float *ym1 = frame_at(p, i0 - 1), *y0 = frame_at(p, i0), *y1 = frame_at(p, i0 + 1), *y2 = frame_at(p, i0 + 2);
    if (!y0) {
        int64_t chunk = floor_div(i0, F);
        if (chunk >= 0 && chunk != p->last_missing) {
            p->last_missing = chunk;
            atomic_fetch_add_explicit(&p->st_missing, 1, memory_order_relaxed);
        }
    }
    if (!ym1) ym1 = zero;
    if (!y0) y0 = zero;
    if (!y1) y1 = zero;
    if (!y2) y2 = zero;
    for (int c = 0; c < 2; c++) {
        float a = ym1[c], b = y0[c], d = y1[c], e = y2[c];
        float c1 = 0.5f * (d - a);
        float c2 = a - 2.5f * b + 2.0f * d - 0.5f * e;
        float c3 = 0.5f * (e - a) + 1.5f * (b - d);
        float v = ((c3 * t + c2) * t + c1) * t + b;
        if (c == 0) *l = v; else *r = v;
    }
}

/* Stream-clock time (ns) of fractional frame x, from the chunk under it or the last known anchor. */
static bool stream_time_at(duet_player *p, double x, double stream_rate, double *out) {
    int64_t chunk = floor_div((int64_t)floor(x), F);
    uint64_t h;
    if (ring_chunk(p->cur_ring, p->cur_gen, chunk, &h)) {
        p->anchor_valid = true;
        p->anchor_x = (double)(chunk * F);
        p->anchor_h = (double)h;
    }
    if (!p->anchor_valid) return false;
    *out = p->anchor_h + (x - p->anchor_x) * 1e9 / stream_rate;
    return true;
}

static void lowpass(biquad *q, float fc, float fs, float Q) {
    float w0 = 2.0f * (float)M_PI * fc / fs;
    float cw = cosf(w0), sw = sinf(w0);
    float alpha = sw / (2.0f * Q);
    float a0 = 1.0f + alpha;
    q->b0 = (1.0f - cw) * 0.5f / a0;
    q->b1 = (1.0f - cw) / a0;
    q->b2 = q->b0;
    q->a1 = -2.0f * cw / a0;
    q->a2 = (1.0f - alpha) / a0;
}

static inline float run_biquad(const biquad *q, biquad_state *s, float in) {
    float out = q->b0 * in + s->z1;
    s->z1 = q->b1 * in - q->a1 * out + s->z2;
    s->z2 = q->b2 * in - q->a2 * out;
    return out;
}

void duet_player_render(duet_player *p, float *left, float *right, uint32_t n, uint64_t output_host_ns) {
    double device_rate = atomic_load_explicit(&p->device_rate, memory_order_relaxed);
    double stream_rate = atomic_load_explicit(&p->stream_rate, memory_order_relaxed);
    bool active = atomic_load_explicit(&p->active, memory_order_relaxed);
    duet_ring *ring = atomic_load_explicit(&p->ring, memory_order_acquire);
    uint32_t gen = ring ? duet_ring_generation(ring) : 0;

    if (ring != p->cur_ring || gen != p->cur_gen) {
        p->cur_ring = ring;
        p->cur_gen = gen;
        p->have_pos = false;
        p->anchor_valid = false;
        p->cache_index[0] = p->cache_index[1] = -1;
    }

    if (!active || !ring) {
        memset(left, 0, n * sizeof(float));
        memset(right, 0, n * sizeof(float));
        p->have_pos = false;
        p->g_cur = 0;
        atomic_store_explicit(&p->st_level, 0, memory_order_relaxed);
        atomic_store_explicit(&p->st_locked, false, memory_order_relaxed);
        return;
    }

    /* The cached chunk pointers are only trusted within one callback: the writer may republish a slot. */
    p->cache_index[0] = p->cache_index[1] = -1;

    int64_t offset = atomic_load_explicit(&p->offset_ns, memory_order_relaxed);
    int64_t delay = atomic_load_explicit(&p->delay_ns, memory_order_relaxed);
    int64_t out_lat = atomic_load_explicit(&p->out_latency_ns, memory_order_relaxed);
    double target = (double)output_host_ns + (double)out_lat - (double)offset - (double)delay;

    bool crossfade = false;
    double old_x = 0, old_step = 0;
    double nominal = stream_rate / device_rate;

    if (!p->have_pos) {
        uint64_t latest = atomic_load_explicit(&ring->latest, memory_order_acquire);
        uint64_t h;
        if (latest == 0 || !ring_chunk(ring, gen, (int64_t)latest - 1, &h)) {
            memset(left, 0, n * sizeof(float));
            memset(right, 0, n * sizeof(float));
            atomic_store_explicit(&p->st_locked, false, memory_order_relaxed);
            return;
        }
        double base = (double)((latest - 1) * F);
        p->x = base + (target - (double)h) * stream_rate / 1e9;
        p->anchor_valid = true;
        p->anchor_x = base;
        p->anchor_h = (double)h;
        p->have_pos = true;
        p->rate_adj = 0;
        p->g_cur = 0;
        atomic_fetch_add_explicit(&p->st_seeks, 1, memory_order_relaxed);
        atomic_store_explicit(&p->st_error, 0, memory_order_relaxed);
    } else {
        double hx;
        if (stream_time_at(p, p->x, stream_rate, &hx)) {
            double err = target - hx;
            atomic_store_explicit(&p->st_error, (int64_t)err, memory_order_relaxed);
            if (fabs(err) > SYNC_SEEK_THRESHOLD_NS) {
                old_x = p->x;
                old_step = nominal * (1.0 + p->rate_adj);
                p->x += err * stream_rate / 1e9;
                p->rate_adj = 0;
                crossfade = true;
                atomic_fetch_add_explicit(&p->st_seeks, 1, memory_order_relaxed);
            } else {
                double adj = SYNC_GAIN_PER_SECOND * err / 1e9;
                p->rate_adj = adj > SYNC_MAX_ADJUST ? SYNC_MAX_ADJUST : (adj < -SYNC_MAX_ADJUST ? -SYNC_MAX_ADJUST : adj);
            }
        }
    }

    double step = nominal * (1.0 + p->rate_adj);
    float peak = 0;
    for (uint32_t i = 0; i < n; i++) {
        float l, r;
        sample_at(p, p->x, &l, &r);
        if (crossfade && i < CROSSFADE_FRAMES) {
            float ol, orr;
            sample_at(p, old_x, &ol, &orr);
            old_x += old_step;
            float w = (float)(i + 1) / (float)(CROSSFADE_FRAMES + 1);
            l = ol + (l - ol) * w;
            r = orr + (r - orr) * w;
        }
        left[i] = l;
        right[i] = r;
        p->x += step;
    }

    /* Muffle (two-stage low-pass sweep plus a gentle level drop) and output gain, in small blocks. */
    float m_target = atomic_load_explicit(&p->muffle_target, memory_order_relaxed);
    float g_target = atomic_load_explicit(&p->gain_target, memory_order_relaxed);
    float fs = (float)device_rate;
    float max_hz = fminf(MUFFLE_MAX_HZ, 0.45f * fs);
    for (uint32_t start = 0; start < n; start += BLOCK) {
        uint32_t end = start + BLOCK < n ? start + BLOCK : n;
        float tau = m_target > p->m_cur ? 0.09f : 0.28f;
        float a = 1.0f - expf(-(float)(end - start) / (fs * tau));
        p->m_cur += (m_target - p->m_cur) * a;
        if (fabsf(m_target - p->m_cur) < 1e-4f) p->m_cur = m_target;

        float g_from = p->g_cur;
        float ga = 1.0f - expf(-(float)(end - start) / (fs * 0.012f));
        float g_to = g_from + (g_target - g_from) * ga;
        if (fabsf(g_target - g_to) < 1e-4f) g_to = g_target;
        p->g_cur = g_to;

        float muffle_gain = powf(10.0f, MUFFLE_DB * p->m_cur / 20.0f);
        bool filtering = p->m_cur > 5e-4f;
        biquad s1, s2;
        if (filtering) {
            float fc = max_hz * powf(MUFFLE_MIN_HZ / max_hz, p->m_cur);
            lowpass(&s1, fc, fs, 0.707f);
            lowpass(&s2, fc, fs, 0.707f);
        } else {
            memset(p->filt, 0, sizeof(p->filt));
        }
        float inv = 1.0f / (float)(end - start);
        for (uint32_t i = start; i < end; i++) {
            float g = (g_from + (g_to - g_from) * (float)(i - start + 1) * inv) * muffle_gain;
            float l = left[i], r = right[i];
            if (filtering) {
                l = run_biquad(&s2, &p->filt[1][0], run_biquad(&s1, &p->filt[0][0], l));
                r = run_biquad(&s2, &p->filt[1][1], run_biquad(&s1, &p->filt[0][1], r));
            }
            l *= g;
            r *= g;
            left[i] = l;
            right[i] = r;
            float al = fabsf(l), ar = fabsf(r);
            if (al > peak) peak = al;
            if (ar > peak) peak = ar;
        }
    }

    float prev = atomic_load_explicit(&p->st_level, memory_order_relaxed);
    float decayed = prev * 0.9f;
    atomic_store_explicit(&p->st_level, peak > decayed ? peak : decayed, memory_order_relaxed);
    atomic_store_explicit(&p->st_muffle, p->m_cur, memory_order_relaxed);
    atomic_store_explicit(&p->st_adjust, p->rate_adj, memory_order_relaxed);
    atomic_store_explicit(&p->st_read, (int64_t)floor(p->x), memory_order_relaxed);
    atomic_fetch_add_explicit(&p->st_frames, n, memory_order_relaxed);
    atomic_store_explicit(&p->st_locked, true, memory_order_relaxed);
}

/* ---------- capture ---------- */

struct duet_capture {
    _Atomic(duet_ring *) local_ring;
    _Atomic bool outbox_enabled;
    _Atomic bool flush_pending;
    _Atomic bool reset_pending;
    _Atomic double pending_rate;
    _Atomic double rate;
    _Atomic float level;

    float staging[DUET_CHUNK_SAMPLES];
    uint32_t staged;
    uint64_t staging_host_ns;
    uint64_t next_chunk;
    double cur_rate;
    uint32_t epoch;
    bool have_last;
    uint64_t expected_host_ns;

    duet_chunk *slots;
    uint32_t mask;
    _Atomic uint32_t head;
    _Atomic uint32_t tail;
    semaphore_t sem;
};

duet_capture *duet_capture_create(uint32_t capacity) {
    if (capacity == 0 || (capacity & (capacity - 1)) != 0) return NULL;
    duet_capture *c = calloc(1, sizeof(duet_capture));
    c->slots = calloc(capacity, sizeof(duet_chunk));
    c->mask = capacity - 1;
    c->cur_rate = 48000;
    atomic_store(&c->rate, 48000.0);
    semaphore_create(mach_task_self(), &c->sem, SYNC_POLICY_FIFO, 0);
    return c;
}

void duet_capture_destroy(duet_capture *c) {
    if (!c) return;
    semaphore_destroy(mach_task_self(), c->sem);
    free(c->slots);
    free(c);
}

void duet_capture_begin_stream(duet_capture *c, double rate) {
    atomic_store(&c->pending_rate, rate);
    atomic_store(&c->rate, rate);
    atomic_store_explicit(&c->reset_pending, true, memory_order_release);
}

void duet_capture_set_local_ring(duet_capture *c, duet_ring *ring) { atomic_store(&c->local_ring, ring); }
void duet_capture_set_outbox_enabled(duet_capture *c, bool enabled) {
    /* Chunks left from an earlier share must not reach new listeners; the consumer drops them. */
    if (enabled && !atomic_load(&c->outbox_enabled)) atomic_store(&c->flush_pending, true);
    atomic_store(&c->outbox_enabled, enabled);
}
float duet_capture_level(const duet_capture *c) { return atomic_load(&((duet_capture *)c)->level); }
double duet_capture_rate(const duet_capture *c) { return atomic_load(&((duet_capture *)c)->rate); }

static void capture_emit(duet_capture *c) {
    duet_ring *ring = atomic_load_explicit(&c->local_ring, memory_order_acquire);
    if (ring) duet_ring_write_f32(ring, c->next_chunk, c->staging_host_ns, c->staging);
    if (atomic_load_explicit(&c->outbox_enabled, memory_order_relaxed)) {
        uint32_t head = atomic_load_explicit(&c->head, memory_order_relaxed);
        uint32_t tail = atomic_load_explicit(&c->tail, memory_order_acquire);
        if (head - tail <= c->mask) {
            duet_chunk *slot = &c->slots[head & c->mask];
            slot->chunk_index = c->next_chunk;
            slot->host_ns = c->staging_host_ns;
            slot->epoch = c->epoch;
            slot->rate = (uint32_t)llround(c->cur_rate);
            for (int i = 0; i < DUET_CHUNK_SAMPLES; i++) {
                float v = c->staging[i] * 32767.0f;
                v = v > 32767.0f ? 32767.0f : (v < -32768.0f ? -32768.0f : v);
                slot->pcm[i] = (int16_t)lrintf(v);
            }
            atomic_store_explicit(&c->head, head + 1, memory_order_release);
            semaphore_signal(c->sem);
        }
    }
    c->next_chunk++;
    c->staged = 0;
}

static void capture_restart(duet_capture *c) {
    c->staged = 0;
    c->next_chunk = 0;
    c->epoch++;
    c->have_last = false;
    duet_ring *ring = atomic_load_explicit(&c->local_ring, memory_order_acquire);
    if (ring) duet_ring_begin_stream(ring, duet_ring_generation(ring) + 1);
}

void duet_capture_push(duet_capture *c, const float *in, uint32_t channels, uint32_t frames, uint64_t host_ns) {
    if (atomic_load_explicit(&c->reset_pending, memory_order_acquire)) {
        atomic_store_explicit(&c->reset_pending, false, memory_order_relaxed);
        c->cur_rate = atomic_load(&c->pending_rate);
        capture_restart(c);
    }
    if (channels == 0) return;
    double ns_per_frame = 1e9 / c->cur_rate;
    /* Chunk numbers must stay proportional to time, or a listener's read head (which keeps moving
       through gaps) ends up ahead of the data forever. A gap in the tap's timestamps skips numbers. */
    if (c->have_last) {
        int64_t gap = (int64_t)(host_ns - c->expected_host_ns);
        if (gap < -20000000) {
            capture_restart(c);
        } else if (gap > 20000000) {
            /* Renumber from where chunk next_chunk began (or would have begun), so the new data
               gets the index its timestamp implies and the partial chunk is dropped. */
            double chunk_ns = ns_per_frame * F;
            uint64_t base_ns = c->staged ? c->staging_host_ns : c->expected_host_ns;
            c->next_chunk += (uint64_t)llround((double)(int64_t)(host_ns - base_ns) / chunk_ns);
            c->staged = 0;
        }
    }
    c->have_last = true;
    c->expected_host_ns = host_ns + (uint64_t)llround((double)frames * ns_per_frame);
    float peak = 0;
    uint32_t f = 0;
    while (f < frames) {
        if (c->staged == 0) c->staging_host_ns = host_ns + (uint64_t)llround((double)f * ns_per_frame);
        uint32_t take = frames - f;
        if (take > F - c->staged) take = F - c->staged;
        float *dst = c->staging + c->staged * DUET_CHANNELS;
        const float *src = in + (size_t)f * channels;
        for (uint32_t i = 0; i < take; i++) {
            float l = src[i * channels];
            float r = channels > 1 ? src[i * channels + 1] : l;
            dst[i * 2] = l;
            dst[i * 2 + 1] = r;
            float al = fabsf(l), ar = fabsf(r);
            if (al > peak) peak = al;
            if (ar > peak) peak = ar;
        }
        c->staged += take;
        f += take;
        if (c->staged == F) capture_emit(c);
    }
    float prev = atomic_load_explicit(&c->level, memory_order_relaxed) * 0.9f;
    atomic_store_explicit(&c->level, peak > prev ? peak : prev, memory_order_relaxed);
}

bool duet_capture_pop(duet_capture *c, duet_chunk *out, uint32_t timeout_ms) {
    for (;;) {
        if (atomic_exchange(&c->flush_pending, false)) {
            atomic_store_explicit(&c->tail, atomic_load_explicit(&c->head, memory_order_acquire), memory_order_release);
        }
        uint32_t tail = atomic_load_explicit(&c->tail, memory_order_relaxed);
        uint32_t head = atomic_load_explicit(&c->head, memory_order_acquire);
        if (head != tail) {
            *out = c->slots[tail & c->mask];
            atomic_store_explicit(&c->tail, tail + 1, memory_order_release);
            return true;
        }
        mach_timespec_t ts = {timeout_ms / 1000, (timeout_ms % 1000) * 1000000};
        if (semaphore_timedwait(c->sem, ts) != KERN_SUCCESS) return false;
    }
}

bool duet_chunk_is_silent(const duet_chunk *chunk) {
    for (int i = 0; i < DUET_CHUNK_SAMPLES; i++)
        if (chunk->pcm[i] != 0) return false;
    return true;
}
