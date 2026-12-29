#undef _FORTIFY_SOURCE
#define _FORTIFY_SOURCE 0
#include <errno.h>
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/error.h>
#include <libavutil/channel_layout.h>
#include <libavutil/iamf.h>
#include <libavutil/opt.h>
#include <libswresample/swresample.h>
enum {
    FA_AVERROR_EAGAIN = AVERROR(EAGAIN),
    FA_AVERROR_EOVERFLOW = AVERROR(EOVERFLOW),
    FA_AVERROR_EINVAL = AVERROR(EINVAL),
    FA_AVERROR_EIO = AVERROR(EIO),
};
#include <stdio.h>
#include "device.h"
#ifdef __ANDROID__
#include <jni.h>
#endif
