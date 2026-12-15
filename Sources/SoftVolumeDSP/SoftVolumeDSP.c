#include "SoftVolumeDSP.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

/// HDMI carries at most 8 channels; 64 leaves plenty of room for odd devices.
#define SV_MAX_CHANNELS 64
/// Devices of a multi-output that can be mirrored.
#define SV_MAX_GROUPS 16
/// Close enough to the target to stop gliding (about -100 dB).
#define SV_EPSILON 1e-5f
/// Limiter release time constant.
#define SV_RELEASE_SECONDS 0.15
/// Tone controls: bass shelf, mid peak (frequency selectable), treble shelf.
#define SV_TONE_BANDS 3
#define SV_BASS_HZ 150.0
#define SV_TREBLE_HZ 5000.0
#define SV_MID_Q 0.8

typedef struct { float b0, b1, b2, a1, a2; int active; } SVBiquad;

struct SVRenderState {
    // Written by the main thread, read once per cycle.
    _Atomic float targetGain;
    _Atomic int snapRequested;
    _Atomic float highpassHz;          // 0 = off
    _Atomic int limiterOn;
    _Atomic float ceiling;             // limiter ceiling, linear
    _Atomic float toneBassDB, toneMidDB, toneTrebleDB, toneMidHz;

    // Diagnostics, read (and reset) by the main thread.
    _Atomic unsigned long long underruns;
    _Atomic unsigned long long clippedInput;   // input samples beyond ±1.0
    _Atomic float inputPeak;           // max |input| since last read
    _Atomic float minLimiterGain;      // deepest limiter reduction since last read

    // IOProc only.
    float currentGain;
    float coefficient;                 // gain glide, per frame
    float sampleRate;
    float releaseCoefficient;          // limiter, per frame
    float limiterGain;
    float hpHz;                        // cutoff the coefficients below were made for
    float b0, b1, b2, a1, a2;
    float z1[SV_MAX_CHANNELS], z2[SV_MAX_CHANNELS];
    float toneApplied[4];              // bass, mid, treble dB and mid Hz the coefficients were made for
    SVBiquad tone[SV_TONE_BANDS];
    float tz1[SV_TONE_BANDS][SV_MAX_CHANNELS], tz2[SV_TONE_BANDS][SV_MAX_CHANNELS];
    _Atomic unsigned long long cycles; // IO cycles since Configure
    _Atomic int heardAudio;            // any non-zero input since Configure
    UInt32 groupBuffers[SV_MAX_GROUPS];   // output buffers of each mirrored device (set while stopped)
    UInt32 groupCount;                 // 0 = one device, channels run on across buffers
    UInt32 inputOffset;                // input buffers that are not the tap's (set while stopped)
};

SVRenderState *SVRenderStateCreate(void) {
    SVRenderState *s = calloc(1, sizeof(SVRenderState));
    atomic_store(&s->targetGain, 1.0f);
    atomic_store(&s->snapRequested, 0);
    atomic_store(&s->highpassHz, 0.0f);
    atomic_store(&s->limiterOn, 1);
    atomic_store(&s->ceiling, 0.891f);     // -1 dBFS
    atomic_store(&s->toneBassDB, 0.0f);
    atomic_store(&s->toneMidDB, 0.0f);
    atomic_store(&s->toneTrebleDB, 0.0f);
    atomic_store(&s->toneMidHz, 1000.0f);
    s->toneApplied[3] = -1.0f;             // compute on the first cycle
    atomic_store(&s->underruns, 0);
    atomic_store(&s->clippedInput, 0);
    atomic_store(&s->inputPeak, 0.0f);
    atomic_store(&s->minLimiterGain, 1.0f);
    s->currentGain = 1.0f;
    s->coefficient = 1.0f;
    s->sampleRate = 48000.0f;
    s->releaseCoefficient = (float)(1.0 - exp(-1.0 / (SV_RELEASE_SECONDS * 48000.0)));
    s->limiterGain = 1.0f;
    return s;
}

void SVRenderStateDestroy(SVRenderState *state) { free(state); }

void SVRenderStateConfigure(SVRenderState *state, double sampleRate, double seconds) {
    if (sampleRate > 0) {
        state->sampleRate = (float)sampleRate;
        state->releaseCoefficient = (float)(1.0 - exp(-1.0 / (SV_RELEASE_SECONDS * sampleRate)));
    }
    state->coefficient = (sampleRate <= 0 || seconds <= 0) ? 1.0f : (float)(1.0 - exp(-1.0 / (seconds * sampleRate)));
    state->hpHz = -1.0f;   // force new filter coefficients for the new rate
    atomic_store(&state->cycles, 0);
    atomic_store(&state->heardAudio, 0);
    state->toneApplied[3] = -1.0f;
    memset(state->tz1, 0, sizeof(state->tz1));
    memset(state->tz2, 0, sizeof(state->tz2));
    state->limiterGain = 1.0f;
    memset(state->z1, 0, sizeof(state->z1));
    memset(state->z2, 0, sizeof(state->z2));
}

void SVRenderStateSetInputBufferOffset(SVRenderState *state, UInt32 offset) { state->inputOffset = offset; }

int SVRenderStateSetMirrorGroups(SVRenderState *state, const UInt32 *buffersPerDevice, UInt32 count) {
    if (count > SV_MAX_GROUPS) return 0;
    for (UInt32 i = 0; i < count; i++) state->groupBuffers[i] = buffersPerDevice[i];
    state->groupCount = count;
    return 1;
}

unsigned long long SVRenderStateCycles(SVRenderState *state) {
    return atomic_load_explicit(&state->cycles, memory_order_relaxed);
}

int SVRenderStateHeardAudio(SVRenderState *state) {
    return atomic_load_explicit(&state->heardAudio, memory_order_relaxed);
}

void SVRenderStateSetTargetGain(SVRenderState *state, float gain) {
    if (!(gain >= 0.0f)) gain = 0.0f;   // also catches NaN
    if (gain > 1.0f) gain = 1.0f;
    atomic_store_explicit(&state->targetGain, gain, memory_order_relaxed);
}

float SVRenderStateGetTargetGain(SVRenderState *state) {
    return atomic_load_explicit(&state->targetGain, memory_order_relaxed);
}

void SVRenderStateSnapToTarget(SVRenderState *state) {
    atomic_store_explicit(&state->snapRequested, 1, memory_order_relaxed);
}

void SVRenderStateSetHighpass(SVRenderState *state, float hz) {
    if (!(hz > 0.0f)) hz = 0.0f;
    atomic_store_explicit(&state->highpassHz, hz, memory_order_relaxed);
}

void SVRenderStateSetLimiter(SVRenderState *state, int enabled, float ceiling) {
    if (!(ceiling > 0.0f)) ceiling = 0.0f;
    if (ceiling > 1.0f) ceiling = 1.0f;
    atomic_store_explicit(&state->ceiling, ceiling, memory_order_relaxed);
    atomic_store_explicit(&state->limiterOn, enabled ? 1 : 0, memory_order_relaxed);
}

void SVRenderStateSetTone(SVRenderState *state, float bassDB, float midDB, float trebleDB, float midHz) {
    #define SV_CLAMP(v, lo, hi) (!((v) >= (lo)) ? (lo) : ((v) > (hi) ? (hi) : (v)))
    atomic_store_explicit(&state->toneBassDB, SV_CLAMP(bassDB, -15.0f, 15.0f), memory_order_relaxed);
    atomic_store_explicit(&state->toneMidDB, SV_CLAMP(midDB, -15.0f, 15.0f), memory_order_relaxed);
    atomic_store_explicit(&state->toneTrebleDB, SV_CLAMP(trebleDB, -15.0f, 15.0f), memory_order_relaxed);
    atomic_store_explicit(&state->toneMidHz, SV_CLAMP(midHz, 100.0f, 8000.0f), memory_order_relaxed);
    #undef SV_CLAMP
}

unsigned long long SVRenderStateUnderruns(SVRenderState *state) {
    return atomic_load_explicit(&state->underruns, memory_order_relaxed);
}

SVDiagnostics SVRenderStateTakeDiagnostics(SVRenderState *state) {
    SVDiagnostics d;
    d.inputPeak = atomic_exchange_explicit(&state->inputPeak, 0.0f, memory_order_relaxed);
    d.minLimiterGain = atomic_exchange_explicit(&state->minLimiterGain, 1.0f, memory_order_relaxed);
    d.clippedInput = atomic_exchange_explicit(&state->clippedInput, 0, memory_order_relaxed);
    d.underruns = atomic_exchange_explicit(&state->underruns, 0, memory_order_relaxed);
    return d;
}

/// RBJ cookbook 2nd-order high-pass (Butterworth Q), recomputed only when the cutoff changes.
static void updateHighpass(SVRenderState *s, float hz) {
    if (hz == s->hpHz) return;
    s->hpHz = hz;
    memset(s->z1, 0, sizeof(s->z1));
    memset(s->z2, 0, sizeof(s->z2));
    if (hz <= 0.0f || hz >= s->sampleRate * 0.45f) return;
    const double w0 = 2.0 * M_PI * hz / s->sampleRate;
    const double cw = cos(w0), alpha = sin(w0) / (2.0 * 0.70710678);
    const double a0 = 1.0 + alpha;
    s->b0 = (float)((1.0 + cw) / 2.0 / a0);
    s->b1 = (float)(-(1.0 + cw) / a0);
    s->b2 = s->b0;
    s->a1 = (float)(-2.0 * cw / a0);
    s->a2 = (float)((1.0 - alpha) / a0);
}

/// RBJ cookbook shelves (slope 1) and peak. 0 dB → inactive (skipped).
static void makeShelf(SVBiquad *q, double sr, double hz, double db, int high) {
    q->active = fabs(db) >= 0.05;
    if (!q->active) return;
    const double A = pow(10.0, db / 40.0), w0 = 2.0 * M_PI * hz / sr;
    const double cw = cos(w0), alpha = sin(w0) / 2.0 * sqrt(2.0), sa = 2.0 * sqrt(A) * alpha;
    double b0, b1, b2, a0, a1, a2;
    if (high) {
        b0 = A * ((A + 1) + (A - 1) * cw + sa);  b1 = -2 * A * ((A - 1) + (A + 1) * cw);  b2 = A * ((A + 1) + (A - 1) * cw - sa);
        a0 = (A + 1) - (A - 1) * cw + sa;        a1 = 2 * ((A - 1) - (A + 1) * cw);       a2 = (A + 1) - (A - 1) * cw - sa;
    } else {
        b0 = A * ((A + 1) - (A - 1) * cw + sa);  b1 = 2 * A * ((A - 1) - (A + 1) * cw);   b2 = A * ((A + 1) - (A - 1) * cw - sa);
        a0 = (A + 1) + (A - 1) * cw + sa;        a1 = -2 * ((A - 1) + (A + 1) * cw);      a2 = (A + 1) + (A - 1) * cw - sa;
    }
    q->b0 = (float)(b0 / a0); q->b1 = (float)(b1 / a0); q->b2 = (float)(b2 / a0);
    q->a1 = (float)(a1 / a0); q->a2 = (float)(a2 / a0);
}

static void makePeak(SVBiquad *q, double sr, double hz, double db, double Q) {
    q->active = fabs(db) >= 0.05;
    if (!q->active) return;
    const double A = pow(10.0, db / 40.0), w0 = 2.0 * M_PI * hz / sr;
    const double cw = cos(w0), alpha = sin(w0) / (2.0 * Q);
    const double a0 = 1 + alpha / A;
    q->b0 = (float)((1 + alpha * A) / a0); q->b1 = (float)(-2 * cw / a0); q->b2 = (float)((1 - alpha * A) / a0);
    q->a1 = (float)(-2 * cw / a0);         q->a2 = (float)((1 - alpha / A) / a0);
}

/// New tone coefficients when a setting changed. The filter state is kept, so a slider move doesn't click.
static void updateTone(SVRenderState *s) {
    const float v[4] = {
        atomic_load_explicit(&s->toneBassDB, memory_order_relaxed),
        atomic_load_explicit(&s->toneMidDB, memory_order_relaxed),
        atomic_load_explicit(&s->toneTrebleDB, memory_order_relaxed),
        atomic_load_explicit(&s->toneMidHz, memory_order_relaxed),
    };
    if (memcmp(v, s->toneApplied, sizeof(v)) == 0) return;
    memcpy(s->toneApplied, v, sizeof(v));
    const double sr = s->sampleRate, nyq = sr * 0.45;
    makeShelf(&s->tone[0], sr, SV_BASS_HZ, v[0], 0);
    makePeak(&s->tone[1], sr, v[3] < nyq ? v[3] : nyq, v[1], SV_MID_Q);
    makeShelf(&s->tone[2], sr, SV_TREBLE_HZ < nyq ? SV_TREBLE_HZ : nyq, v[2], 1);
    for (int b = 0; b < SV_TONE_BANDS; b++) {
        if (!s->tone[b].active) {   // idle band: start clean when it comes back
            memset(s->tz1[b], 0, sizeof(s->tz1[b]));
            memset(s->tz2[b], 0, sizeof(s->tz2[b]));
        }
    }
}

/// Runs one biquad over one channel of an interleaved buffer (transposed direct form II).
static void runBiquad(const SVBiquad *q, float *z1p, float *z2p, float *data, UInt32 frames, UInt32 stride) {
    float z1 = *z1p, z2 = *z2p;
    for (UInt32 f = 0; f < frames; f++) {
        float *p = data + (size_t)f * stride;
        const float x = *p;
        const float y = q->b0 * x + z1;
        z1 = q->b1 * x - q->a1 * y + z2;
        z2 = q->b2 * x - q->a2 * y;
        *p = y;
    }
    // Flush denormals so a silent stream can't make the filter slow.
    *z1p = fabsf(z1) < 1e-20f ? 0.0f : z1;
    *z2p = fabsf(z2) < 1e-20f ? 0.0f : z2;
}

/// Finds input channel `channel` (counted across the tap's input buffers).
static int locateInput(const AudioBufferList *input, UInt32 firstBuffer, UInt32 channel,
                       const float **data, UInt32 *stride, UInt32 *frames) {
    for (UInt32 b = firstBuffer; b < input->mNumberBuffers; b++) {
        const AudioBuffer *buf = &input->mBuffers[b];
        UInt32 n = buf->mNumberChannels;
        if (n == 0) continue;
        if (channel < n) {
            if (buf->mData == NULL) return 0;
            *data = (const float *)buf->mData + channel;
            *stride = n;
            *frames = buf->mDataByteSize / (UInt32)(sizeof(float) * n);
            return 1;
        }
        channel -= n;
    }
    return 0;
}

static inline void atomicMaxFloat(_Atomic float *slot, float v) {
    float cur = atomic_load_explicit(slot, memory_order_relaxed);
    while (v > cur && !atomic_compare_exchange_weak_explicit(slot, &cur, v, memory_order_relaxed, memory_order_relaxed)) {}
}

static inline void atomicMinFloat(_Atomic float *slot, float v) {
    float cur = atomic_load_explicit(slot, memory_order_relaxed);
    while (v < cur && !atomic_compare_exchange_weak_explicit(slot, &cur, v, memory_order_relaxed, memory_order_relaxed)) {}
}

void SVRenderStateProcess(SVRenderState *state, const AudioBufferList *input, AudioBufferList *output) {
    const float target = atomic_load_explicit(&state->targetGain, memory_order_relaxed);
    if (atomic_exchange_explicit(&state->snapRequested, 0, memory_order_relaxed)) {
        state->currentGain = target;
    }
    updateHighpass(state, atomic_load_explicit(&state->highpassHz, memory_order_relaxed));
    const int highpass = state->hpHz > 0.0f && state->hpHz < state->sampleRate * 0.45f;
    updateTone(state);
    const int limiter = atomic_load_explicit(&state->limiterOn, memory_order_relaxed);
    const float ceiling = atomic_load_explicit(&state->ceiling, memory_order_relaxed);

    const float start = state->currentGain;
    const float k = state->coefficient;
    const int steady = fabsf(target - start) < SV_EPSILON;
    float end = steady ? target : start;

    const UInt32 firstIn = state->inputOffset < input->mNumberBuffers ? state->inputOffset : input->mNumberBuffers;
    UInt32 inChannels = 0;
    for (UInt32 b = firstIn; b < input->mNumberBuffers; b++) inChannels += input->mBuffers[b].mNumberChannels;

    float peakIn = 0.0f;
    unsigned long long clipped = 0;
    UInt32 commonFrames = UINT32_MAX;   // frames present in every output buffer (for the limiter pass)

    // Pass 1: copy × gain, then the bass cut, per output buffer.
    UInt32 firstChannel = 0;   // global index of this output buffer's first channel (filter state)
    UInt32 sourceChannel = 0;  // input channel it starts at: restarts at 0 for every mirrored device
    UInt32 group = 0, groupLeft = state->groupCount ? state->groupBuffers[0] : UINT32_MAX;
    int underrun = 0;
    for (UInt32 b = 0; b < output->mNumberBuffers; b++) {
        AudioBuffer *ob = &output->mBuffers[b];
        const UInt32 och = ob->mNumberChannels;
        while (groupLeft == 0 && group + 1 < state->groupCount) {
            groupLeft = state->groupBuffers[++group];
            sourceChannel = 0;
        }
        if (groupLeft != UINT32_MAX && groupLeft > 0) groupLeft--;
        const UInt32 firstSource = sourceChannel;
        sourceChannel += och;
        if (och == 0 || ob->mData == NULL) { firstChannel += och; continue; }
        float *out = (float *)ob->mData;
        const UInt32 frames = ob->mDataByteSize / (UInt32)(sizeof(float) * och);
        if (frames < commonFrames) commonFrames = frames;

        const float *src[SV_MAX_CHANNELS];
        UInt32 srcStride[SV_MAX_CHANNELS];
        UInt32 srcFrames[SV_MAX_CHANNELS];
        const UInt32 used = och < SV_MAX_CHANNELS ? och : SV_MAX_CHANNELS;
        for (UInt32 c = 0; c < used; c++) {
            const UInt32 g = firstSource + c;
            UInt32 want = g;
            if (inChannels == 1 && g < 2) want = 0;       // mono tap → left and right
            src[c] = NULL; srcStride[c] = 0; srcFrames[c] = 0;
            if (want < inChannels && !locateInput(input, firstIn, want, &src[c], &srcStride[c], &srcFrames[c])) src[c] = NULL;
            if (src[c] && srcFrames[c] < frames) underrun = 1;
        }

        float gain = start;
        for (UInt32 f = 0; f < frames; f++) {
            if (!steady) gain += (target - gain) * k;
            float *frame = out + (size_t)f * och;
            for (UInt32 c = 0; c < och; c++) {
                float v = 0.0f;
                if (c < used && src[c] && f < srcFrames[c]) {
                    const float x = src[c][(size_t)f * srcStride[c]];
                    const float ax = fabsf(x);
                    if (ax > peakIn) peakIn = ax;
                    if (ax > 1.0f) clipped++;
                    v = x * gain;
                }
                frame[c] = v;
            }
        }
        if (!steady) end = gain;

        // Bass cut, then bass / mid / treble.
        const SVBiquad hp = { state->b0, state->b1, state->b2, state->a1, state->a2, highpass };
        for (UInt32 c = 0; c < used; c++) {
            const UInt32 g = firstChannel + c;
            if (g >= SV_MAX_CHANNELS) break;
            if (hp.active) runBiquad(&hp, &state->z1[g], &state->z2[g], out + c, frames, och);
            for (int b = 0; b < SV_TONE_BANDS; b++) {
                if (state->tone[b].active) runBiquad(&state->tone[b], &state->tz1[b][g], &state->tz2[b][g], out + c, frames, och);
            }
        }
        firstChannel += och;
    }

    // Pass 2: peak limiter across all channels (same gain on every channel, so the stereo image holds), then a
    // hard clamp as the last line of defence.
    if (commonFrames == UINT32_MAX) commonFrames = 0;
    float lg = state->limiterGain, minLg = 1.0f;
    const float rel = state->releaseCoefficient;
    for (UInt32 f = 0; f < commonFrames; f++) {
        if (limiter) {
            float peak = 0.0f;
            for (UInt32 b = 0; b < output->mNumberBuffers; b++) {
                AudioBuffer *ob = &output->mBuffers[b];
                if (ob->mNumberChannels == 0 || ob->mData == NULL) continue;
                const float *frame = (const float *)ob->mData + (size_t)f * ob->mNumberChannels;
                for (UInt32 c = 0; c < ob->mNumberChannels; c++) { const float a = fabsf(frame[c]); if (a > peak) peak = a; }
            }
            const float want = peak > ceiling ? ceiling / peak : 1.0f;
            if (want < lg) lg = want;                 // instant attack: never above the ceiling
            else lg += (want - lg) * rel;              // smooth release
            if (lg < minLg) minLg = lg;
        }
        for (UInt32 b = 0; b < output->mNumberBuffers; b++) {
            AudioBuffer *ob = &output->mBuffers[b];
            if (ob->mNumberChannels == 0 || ob->mData == NULL) continue;
            float *frame = (float *)ob->mData + (size_t)f * ob->mNumberChannels;
            for (UInt32 c = 0; c < ob->mNumberChannels; c++) {
                float v = limiter ? frame[c] * lg : frame[c];
                if (v > 1.0f) v = 1.0f; else if (v < -1.0f) v = -1.0f;
                frame[c] = v;
            }
        }
    }
    state->limiterGain = lg;

    if (!steady && fabsf(target - end) < SV_EPSILON) end = target;
    state->currentGain = end;
    if (underrun) atomic_fetch_add_explicit(&state->underruns, 1, memory_order_relaxed);
    if (clipped) atomic_fetch_add_explicit(&state->clippedInput, clipped, memory_order_relaxed);
    if (peakIn > 0.0f) atomic_store_explicit(&state->heardAudio, 1, memory_order_relaxed);
    atomicMaxFloat(&state->inputPeak, peakIn);
    if (limiter) atomicMinFloat(&state->minLimiterGain, minLg);
}

OSStatus SVIOProc(AudioObjectID inDevice,
                  const AudioTimeStamp *inNow,
                  const AudioBufferList *inInputData,
                  const AudioTimeStamp *inInputTime,
                  AudioBufferList *outOutputData,
                  const AudioTimeStamp *inOutputTime,
                  void *inClientData) {
    (void)inDevice; (void)inNow; (void)inInputTime; (void)inOutputTime;
    if (inClientData == NULL || outOutputData == NULL) return noErr;
    if (inInputData == NULL) {
        for (UInt32 b = 0; b < outOutputData->mNumberBuffers; b++) {
            if (outOutputData->mBuffers[b].mData) memset(outOutputData->mBuffers[b].mData, 0, outOutputData->mBuffers[b].mDataByteSize);
        }
        return noErr;
    }
    SVRenderStateProcess((SVRenderState *)inClientData, inInputData, outOutputData);
    atomic_fetch_add_explicit(&((SVRenderState *)inClientData)->cycles, 1, memory_order_relaxed);
    return noErr;
}
