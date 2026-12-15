#ifndef SOFTVOLUMEDSP_H
#define SOFTVOLUMEDSP_H

// Real-time half of the software volume: the IOProc that copies the tapped audio to the output with a gain.
// Written in C so the audio thread runs no Swift runtime code: no allocation, no locks, no reference counting.
// The gain is handed over through a C11 atomic.

#include <CoreAudio/CoreAudio.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Opaque render state shared between the main thread (sets the target gain) and the IOProc.
typedef struct SVRenderState SVRenderState;

/// Allocates a render state at unity gain. Call from a normal thread.
SVRenderState *_Nonnull SVRenderStateCreate(void);
void SVRenderStateDestroy(SVRenderState *_Nonnull state);

/// Sets how fast the gain glides to a new target: `seconds` is the time constant (~63% of the way).
/// Call before starting IO, or whenever the sample rate changes (the engine restarts IO then anyway).
void SVRenderStateConfigure(SVRenderState *_Nonnull state, double sampleRate, double seconds);

/// Input buffers to skip before the tap's own (an aggregate lists its sub-devices' inputs first).
/// Set only while IO is stopped.
void SVRenderStateSetInputBufferOffset(SVRenderState *_Nonnull state, UInt32 offset);

/// Multi-output: how many output buffers each device has, in order. Every device then gets the input from
/// channel 0 (the same left/right everywhere). count 0 = a single device. Returns 0 if there are too many
/// devices. Set only while IO is stopped.
int SVRenderStateSetMirrorGroups(SVRenderState *_Nonnull state, const UInt32 *_Nullable buffersPerDevice, UInt32 count);

/// Since SVRenderStateConfigure: IO cycles run, and whether any non-zero sample arrived. Any thread.
unsigned long long SVRenderStateCycles(SVRenderState *_Nonnull state);
int SVRenderStateHeardAudio(SVRenderState *_Nonnull state);

/// Linear amplitude 0...1 (already mapped through the perceptual curve). Lock-free, any thread.
void SVRenderStateSetTargetGain(SVRenderState *_Nonnull state, float gain);
float SVRenderStateGetTargetGain(SVRenderState *_Nonnull state);

/// Jumps straight to the target, for a fresh start (no glide from the previous device's level).
void SVRenderStateSnapToTarget(SVRenderState *_Nonnull state);

/// Bass cut: 2nd-order high-pass at `hz` (0 = off). Small monitor speakers distort on deep bass. Any thread.
void SVRenderStateSetHighpass(SVRenderState *_Nonnull state, float hz);

/// Tone controls after the bass cut, before the limiter: bass shelf (150 Hz), mid peak at `midHz` (wide, Q 0.8)
/// and treble shelf (5 kHz), each ±15 dB, 0 = off. Coefficients change without resetting the filters (no
/// click while dragging a slider). Any thread.
void SVRenderStateSetTone(SVRenderState *_Nonnull state, float bassDB, float midDB, float trebleDB, float midHz);

/// Peak limiter after the gain and the bass cut: the output never goes above `ceiling` (linear, e.g. 0.891 =
/// -1 dBFS). Instant attack, 150 ms release, same gain on every channel. On by default. Any thread.
void SVRenderStateSetLimiter(SVRenderState *_Nonnull state, int enabled, float ceiling);

/// Number of IO cycles where the input had fewer frames than the output (filled with silence). Diagnostics.
unsigned long long SVRenderStateUnderruns(SVRenderState *_Nonnull state);

/// What happened since the previous call (each value resets when read).
typedef struct SVDiagnostics {
    float inputPeak;                 // max |sample| arriving from the tap (above 1.0 = the mix itself clips)
    float minLimiterGain;            // 1.0 = limiter idle; 0.5 = it pulled 6 dB at the worst moment
    unsigned long long clippedInput; // tap samples beyond ±1.0
    unsigned long long underruns;    // IO cycles with missing input frames
} SVDiagnostics;
SVDiagnostics SVRenderStateTakeDiagnostics(SVRenderState *_Nonnull state);

/// The IOProc. `clientData` must be an SVRenderState. Input: the tap's buffers. Output: the real device's.
/// Interleaved or not, any channel count: output channel n takes input channel n; a mono input feeds the
/// first two output channels; channels with no source are silent.
OSStatus SVIOProc(AudioObjectID inDevice,
                  const AudioTimeStamp *_Nonnull inNow,
                  const AudioBufferList *_Nonnull inInputData,
                  const AudioTimeStamp *_Nonnull inInputTime,
                  AudioBufferList *_Nonnull outOutputData,
                  const AudioTimeStamp *_Nonnull inOutputTime,
                  void *_Nullable inClientData);

/// The same processing on plain buffers, for unit tests.
void SVRenderStateProcess(SVRenderState *_Nonnull state,
                          const AudioBufferList *_Nonnull input,
                          AudioBufferList *_Nonnull output);

#ifdef __cplusplus
}
#endif

#endif
