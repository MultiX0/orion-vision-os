// JNI for the micro frontend: the audio features of the Orion wake word.
// One handle holds a FrontendState configured exactly as pymicro-features
// does (30 ms window, 10 ms step, 40 channels, noise reduction, PCAN, log
// scale). Samples go in as 16 kHz int16; every 160 samples give one frame of
// 40 uint8 values, quantised as the training data was: pymicro-features
// returns feature = raw * 0.0390625 and the trainer stored
// clip(rint(feature * 10), 0, 255) (mww_feats_en.py, q8), so the byte is
// raw * 25 / 64 rounded half to even, clipped at 255 (checked against numpy
// for every raw value 0..65535). Until 2026-11-16 this was floor(feature),
// a tenth of the training scale, and the wake word never fired on the phone.

#include <jni.h>

#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <vector>

extern "C" {
#include "tensorflow/lite/experimental/microfrontend/lib/frontend.h"
#include "tensorflow/lite/experimental/microfrontend/lib/frontend_util.h"
}

namespace {

constexpr int kSampleRate = 16000;
constexpr int kStepSamples = 160;  // 10 ms
constexpr int kChannels = 40;

struct Handle {
  FrontendConfig config;
  FrontendState state;
};

void Configure(FrontendConfig* cfg) {
  cfg->window.size_ms = 30;
  cfg->window.step_size_ms = 10;
  cfg->filterbank.num_channels = kChannels;
  cfg->filterbank.lower_band_limit = 125.0f;
  cfg->filterbank.upper_band_limit = 7500.0f;
  cfg->noise_reduction.smoothing_bits = 10;
  cfg->noise_reduction.even_smoothing = 0.025f;
  cfg->noise_reduction.odd_smoothing = 0.06f;
  cfg->noise_reduction.min_signal_remaining = 0.05f;
  cfg->pcan_gain_control.enable_pcan = 1;
  cfg->pcan_gain_control.strength = 0.95f;
  cfg->pcan_gain_control.offset = 80.0f;
  cfg->pcan_gain_control.gain_bits = 21;
  cfg->log_scale.enable_log = 1;
  cfg->log_scale.scale_shift = 6;
}

inline uint8_t Quantise(uint16_t raw) {
  const uint32_t v = static_cast<uint32_t>(raw) * 25u;
  uint32_t q = v >> 6;
  const uint32_t r = v & 63u;
  if (r > 32u || (r == 32u && (q & 1u))) ++q;  // round half to even, as numpy's rint
  return q > 255u ? 255u : static_cast<uint8_t>(q);
}

}  // namespace

extern "C" JNIEXPORT jlong JNICALL
Java_dev_orion_vision_MicroFrontend_nativeCreate(JNIEnv*, jclass) {
  auto* h = static_cast<Handle*>(std::malloc(sizeof(Handle)));
  if (h == nullptr) return 0;
  std::memset(h, 0, sizeof(Handle));
  Configure(&h->config);
  if (!FrontendPopulateState(&h->config, &h->state, kSampleRate)) {
    std::free(h);
    return 0;
  }
  return reinterpret_cast<jlong>(h);
}

extern "C" JNIEXPORT void JNICALL
Java_dev_orion_vision_MicroFrontend_nativeReset(JNIEnv*, jclass, jlong handle) {
  auto* h = reinterpret_cast<Handle*>(handle);
  if (h == nullptr) return;
  FrontendFreeStateContents(&h->state);
  std::memset(&h->state, 0, sizeof(h->state));
  FrontendPopulateState(&h->config, &h->state, kSampleRate);
}

extern "C" JNIEXPORT void JNICALL
Java_dev_orion_vision_MicroFrontend_nativeDestroy(JNIEnv*, jclass, jlong handle) {
  auto* h = reinterpret_cast<Handle*>(handle);
  if (h == nullptr) return;
  FrontendFreeStateContents(&h->state);
  std::free(h);
}

// Feeds [count] samples in 160-sample steps and returns every frame produced,
// 40 bytes each, concatenated. A tail shorter than a step is dropped, so
// callers feed multiples of 160.
extern "C" JNIEXPORT jbyteArray JNICALL
Java_dev_orion_vision_MicroFrontend_nativeProcess(JNIEnv* env, jclass, jlong handle, jshortArray samples, jint count) {
  auto* h = reinterpret_cast<Handle*>(handle);
  if (h == nullptr || samples == nullptr || count <= 0) return env->NewByteArray(0);
  const jsize len = env->GetArrayLength(samples);
  if (count > len) count = len;
  jshort* pcm = env->GetShortArrayElements(samples, nullptr);
  std::vector<uint8_t> out;
  out.reserve(static_cast<size_t>(count / kStepSamples + 1) * kChannels);
  int offset = 0;
  while (offset + kStepSamples <= count) {
    size_t consumed = 0;
    const FrontendOutput fo = FrontendProcessSamples(&h->state, reinterpret_cast<const int16_t*>(pcm) + offset,
                                                     kStepSamples, &consumed);
    if (fo.size == static_cast<size_t>(kChannels)) {
      for (int i = 0; i < kChannels; ++i) out.push_back(Quantise(fo.values[i]));
    }
    offset += kStepSamples;
  }
  env->ReleaseShortArrayElements(samples, pcm, JNI_ABORT);
  jbyteArray result = env->NewByteArray(static_cast<jsize>(out.size()));
  if (!out.empty()) env->SetByteArrayRegion(result, 0, static_cast<jsize>(out.size()), reinterpret_cast<const jbyte*>(out.data()));
  return result;
}
