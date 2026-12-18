cmake_minimum_required(VERSION 3.22.1)
project(orion_frontend C CXX)

# The TFLite Micro audio frontend (Apache-2.0) with kissfft (BSD), the same
# sources and flags as pymicro-features 2.0.2, which made the training
# features of the Orion wake word. FIXED_POINT=16 is what the parity files
# were generated with.
set(MF microfrontend/tensorflow/lite/experimental/microfrontend/lib)

add_library(orion_frontend SHARED
    ${MF}/kiss_fft_int16.cc
    ${MF}/fft.cc
    ${MF}/fft_util.cc
    ${MF}/filterbank.cc
    ${MF}/filterbank_util.cc
    ${MF}/frontend.cc
    ${MF}/frontend_util.cc
    ${MF}/log_lut.cc
    ${MF}/log_scale.cc
    ${MF}/log_scale_util.cc
    ${MF}/noise_reduction.cc
    ${MF}/noise_reduction_util.cc
    ${MF}/pcan_gain_control.cc
    ${MF}/pcan_gain_control_util.cc
    ${MF}/window.cc
    ${MF}/window_util.cc
    microfrontend/kissfft/kiss_fft.cc
    microfrontend/kissfft/tools/kiss_fftr.cc
    wake_frontend_jni.cc
)

target_include_directories(orion_frontend PRIVATE microfrontend microfrontend/kissfft)
target_compile_definitions(orion_frontend PRIVATE FIXED_POINT=16)
target_compile_options(orion_frontend PRIVATE -O2 -fno-exceptions -Wno-unused-function -Wno-unused-variable)
target_link_libraries(orion_frontend log)

# The native compositor's GPU image sources:
# AImageReader windows for Flutter's frame and the passthrough, bound to GL
# only once the producer's fence has signalled.
add_library(orion_compositor SHARED hw_image_source_jni.cc)
target_compile_options(orion_compositor PRIVATE -O2 -fno-exceptions)
target_link_libraries(orion_compositor android mediandk EGL GLESv2 log)
