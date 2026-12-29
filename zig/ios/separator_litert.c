/* Native, double-state Bell separator adapter. Invoked only by Foundation's
 * non-RT DSP worker; no PCM/tensor/closure crosses Swift or KMP. */
#include "foundation_audio_ios.h"

__attribute__((visibility("hidden"))) extern uint32_t fa_ios_separator_graph_state(fa_engine *);
__attribute__((visibility("hidden"))) extern uint32_t fa_ios_install_separator_pair(
    fa_engine *, const fa_separator_model *, const fa_separator_model *);

#ifdef FA_IOS_WITH_LITERT
#include <CommonCrypto/CommonDigest.h>
#include <tensorflow/lite/c/c_api.h>
#include <errno.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

enum {
    kTensors = 29,
    kInputs = 1 * 8 * 4 * 1024,
    kOutputs = 1 * 8 * 16 * 1024,
    kBellModelBytes = 4902660,
    kMaxRecurrentState = 2 * 1024 * 1024
};
static const uint8_t bell_model_digest[CC_SHA256_DIGEST_LENGTH] = {
    0x5c, 0x26, 0x86, 0x21, 0x81, 0xc2, 0x9c, 0xc2,
    0x4d, 0x0f, 0x39, 0xc2, 0x47, 0x91, 0x01, 0x95,
    0xea, 0xf1, 0xfa, 0x68, 0x54, 0x51, 0xb8, 0x87,
    0x48, 0xc4, 0x97, 0xdb, 0xa7, 0xb6, 0x64, 0xe5
};

typedef struct {
    uint8_t *bytes;
    TfLiteModel *model;
    atomic_uint refs;
} FABellModel;

typedef struct {
    FABellModel *shared;
    TfLiteInterpreter *interpreter;
    uint8_t *state[2];
    size_t sizes[kTensors - 1], offsets[kTensors - 1], state_size;
    unsigned present;
    bool valid_state;
} FABellLane;

static void releaseModel(FABellModel *shared) {
    if (atomic_fetch_sub_explicit(&shared->refs, 1, memory_order_acq_rel) != 1) return;
    if (shared->model) TfLiteModelDelete(shared->model);
    free(shared->bytes);
    free(shared);
}
static FABellModel *readModel(const char *path) {
    if (!path || path[0] != '/') return NULL;
    const int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return NULL;
    struct stat status;
    if (fstat(fd, &status) != 0 || !S_ISREG(status.st_mode) || status.st_size != kBellModelBytes) {
        close(fd);
        return NULL;
    }
    FABellModel *shared = calloc(1, sizeof(*shared));
    if (!shared) {
        close(fd);
        return NULL;
    }
    atomic_init(&shared->refs, 1);
    shared->bytes = malloc(kBellModelBytes);
    size_t offset = 0;
    while (shared->bytes && offset < kBellModelBytes) {
        const ssize_t count = read(fd, shared->bytes + offset, kBellModelBytes - offset);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) break;
        offset += (size_t)count;
    }
    close(fd);
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    if (offset != kBellModelBytes || !CC_SHA256(shared->bytes, kBellModelBytes, digest) ||
        memcmp(digest, bell_model_digest, sizeof(digest)) != 0) {
        releaseModel(shared);
        return NULL;
    }
    // TfLiteModel and both interpreters borrow the same fixed model bytes.
    return shared;
}

static void closeLane(void *context) {
    FABellLane *lane = context;
    if (lane->interpreter) TfLiteInterpreterDelete(lane->interpreter);
    free(lane->state[0]);
    free(lane->state[1]);
    releaseModel(lane->shared);
    free(lane);
}
static bool mainShape(const TfLiteTensor *tensor, int makingOutput) {
    return tensor && TfLiteTensorType(tensor) == kTfLiteFloat32 &&
        TfLiteTensorNumDims(tensor) == 4 && TfLiteTensorDim(tensor, 0) == 1 &&
        TfLiteTensorDim(tensor, 1) == 8 && TfLiteTensorDim(tensor, 2) == (makingOutput ? 16 : 4) &&
        TfLiteTensorDim(tensor, 3) == 1024 &&
        TfLiteTensorByteSize(tensor) == (makingOutput ? kOutputs : kInputs) * sizeof(float);
}
static size_t stateShape(const TfLiteTensor *input, const TfLiteTensor *output) {
    if (!input || !output || TfLiteTensorType(input) != kTfLiteFloat32 ||
        TfLiteTensorType(output) != kTfLiteFloat32) return 0;
    const int dimensions = TfLiteTensorNumDims(input);
    if (dimensions < 0 || dimensions > 8 || dimensions != TfLiteTensorNumDims(output)) return 0;
    for (int i = 0; i < dimensions; ++i) {
        const int dimension = TfLiteTensorDim(input, i);
        if (dimension <= 0 || dimension != TfLiteTensorDim(output, i)) return 0;
    }
    const size_t size = TfLiteTensorByteSize(input);
    if (size % sizeof(float) != 0 || size != TfLiteTensorByteSize(output)) return 0;
    return size;
}
static FABellLane *createLane(FABellModel *shared) {
    FABellLane *lane = calloc(1, sizeof(*lane));
    if (!lane) return NULL;
    lane->shared = shared;
    atomic_fetch_add_explicit(&shared->refs, 1, memory_order_relaxed);
    TfLiteInterpreterOptions *options = TfLiteInterpreterOptionsCreate();
    if (!options) goto fail;
    // Match the stock Android asset profile: single CPU inference thread
    // per independent track. No GPU/Metal/CoreML delegate is assumed.
    TfLiteInterpreterOptionsSetNumThreads(options, 1);
    lane->interpreter = TfLiteInterpreterCreate(shared->model, options);
    TfLiteInterpreterOptionsDelete(options);
    if (!lane->interpreter || TfLiteInterpreterAllocateTensors(lane->interpreter) != kTfLiteOk ||
        TfLiteInterpreterGetInputTensorCount(lane->interpreter) != kTensors ||
        TfLiteInterpreterGetOutputTensorCount(lane->interpreter) != kTensors ||
        !mainShape(TfLiteInterpreterGetInputTensor(lane->interpreter, 0), 0) ||
        !mainShape(TfLiteInterpreterGetOutputTensor(lane->interpreter, 0), 1)) goto fail;
    for (int i = 0; i < kTensors - 1; ++i) {
        const size_t size = stateShape(TfLiteInterpreterGetInputTensor(lane->interpreter, i + 1),
                                       TfLiteInterpreterGetOutputTensor(lane->interpreter, i + 1));
        if (size == 0 || size > kMaxRecurrentState - lane->state_size) goto fail;
        lane->offsets[i] = lane->state_size;
        lane->sizes[i] = size;
        lane->state_size += size;
    }
    lane->state[0] = calloc(1, lane->state_size);
    lane->state[1] = malloc(lane->state_size);
    if (!lane->state[0] || !lane->state[1]) goto fail;
    return lane;
fail:
    closeLane(lane);
    return NULL;
}

static bool inferLane(void *context, const float *spectrogram, float *stems, bool reset) {
    FABellLane *lane = context;
    TfLiteInterpreter *interpreter = lane->interpreter;
    if (reset || !lane->valid_state) {
        lane->present = 0;
        memset(lane->state[0], 0, lane->state_size);
    }
    lane->valid_state = false;
    const unsigned next = lane->present ^ 1;
    if (TfLiteTensorCopyFromBuffer(TfLiteInterpreterGetInputTensor(interpreter, 0),
                                   spectrogram, kInputs * sizeof(float)) != kTfLiteOk) return false;
    for (int i = 0; i < kTensors - 1; ++i) {
        if (TfLiteTensorCopyFromBuffer(TfLiteInterpreterGetInputTensor(interpreter, i + 1),
                lane->state[lane->present] + lane->offsets[i], lane->sizes[i]) != kTfLiteOk) return false;
    }
    if (TfLiteInterpreterInvoke(interpreter) != kTfLiteOk) return false;
    for (int i = 0; i < kTensors - 1; ++i) {
        if (TfLiteTensorCopyToBuffer(TfLiteInterpreterGetOutputTensor(interpreter, i + 1),
                lane->state[next] + lane->offsets[i], lane->sizes[i]) != kTfLiteOk) return false;
    }
    if (TfLiteTensorCopyToBuffer(TfLiteInterpreterGetOutputTensor(interpreter, 0),
                                 stems, kOutputs * sizeof(float)) != kTfLiteOk) return false;
    lane->present = next;
    lane->valid_state = true;
    return true;
}
#endif

uint32_t fa_ios_engine_separator_status_v1(fa_engine *engine) {
    if (!engine) return 0;
    const uint32_t graph = fa_ios_separator_graph_state(engine);
#ifdef FA_IOS_WITH_LITERT
    return graph | FA_IOS_SEPARATOR_RUNTIME;
#else
    return graph;
#endif
}

uint32_t fa_ios_engine_configure_separator_v1(fa_engine *engine, const char *path) {
    if (!engine) return FA_IOS_SEPARATOR_INSTALL_REJECTED;
    if (!path)
        return (fa_ios_install_separator_pair(engine, NULL, NULL) & 4u) ?
            FA_IOS_SEPARATOR_OK : FA_IOS_SEPARATOR_INSTALL_REJECTED;
#ifndef FA_IOS_WITH_LITERT
    return FA_IOS_SEPARATOR_RUNTIME_UNAVAILABLE;
#else
    const uint32_t status = fa_ios_separator_graph_state(engine);
    if (status & FA_IOS_SEPARATOR_MODELS_BOUND) return FA_IOS_SEPARATOR_OK;
    if (!(status & FA_IOS_SEPARATOR_STEREO_PROGRAM)) return FA_IOS_SEPARATOR_INSTALL_REJECTED;
    FABellModel *shared = readModel(path);
    if (!shared) return FA_IOS_SEPARATOR_ASSET_REJECTED;
    shared->model = TfLiteModelCreate(shared->bytes, kBellModelBytes);
    FABellLane *lead = shared->model ? createLane(shared) : NULL;
    FABellLane *follow = lead ? createLane(shared) : NULL;
    releaseModel(shared);
    if (!follow) {
        if (lead) closeLane(lead);
        return FA_IOS_SEPARATOR_MODEL_UNUSABLE;
    }
    const fa_separator_model a = { lead, inferLane, closeLane };
    const fa_separator_model b = { follow, inferLane, closeLane };
    const uint32_t result = fa_ios_install_separator_pair(engine, &a, &b);
    if (!(result & 1u)) closeLane(lead);
    if (!(result & 2u)) closeLane(follow);
    return (result & 4u) ? FA_IOS_SEPARATOR_OK : FA_IOS_SEPARATOR_INSTALL_REJECTED;
#endif
}
