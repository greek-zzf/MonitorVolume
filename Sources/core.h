// 与系统界面无关的核心逻辑：DDC/CI 协议、音量换算、声音处理、滑块位置。
// 这里只有纯 C 代码，可以脱离 Mac 单独测试（见 Tests/core_test.c）。
#ifndef MONITOR_VOLUME_CORE_H
#define MONITOR_VOLUME_CORE_H

#include <math.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>

#ifdef __APPLE__
#include <CoreAudio/CoreAudio.h>
#else
typedef uint32_t UInt32;
typedef struct { UInt32 mNumberChannels, mDataByteSize; void *mData; } AudioBuffer;
typedef struct { UInt32 mNumberBuffers; AudioBuffer mBuffers[8]; } AudioBufferList;
#endif

// ---------------------------------------------------------------- DDC/CI

// DDC/CI 协议部分。只有音量（VCP 0x62）会被写入，不会改动显示器的其他设置。

#define VCP_VOLUME 0x62
#define DDC_HOST   0x51
#define DDC_DEST   0x6E

typedef int (*ddc_io)(void *service, uint32_t chip, uint32_t offset, void *buf, uint32_t len);
typedef struct { ddc_io read, write; void *service; uint32_t chip; } ddc_bus;
enum { DDC_OK = 0, DDC_UNSUPPORTED, DDC_NO_REPLY, DDC_IO_ERROR };

static uint8_t ddc_checksum(uint8_t seed, const uint8_t *p, int n) {
    for (int i = 0; i < n; i++) seed ^= p[i];
    return seed;
}

static int ddc_send(const ddc_bus *bus, uint8_t *msg, uint32_t len) {
    int err = 0;
    for (int i = 0; i < 2; i++) {          // 每条指令发两遍，个别显示器会漏掉第一遍
        usleep(10000);
        err = bus->write(bus->service, bus->chip, DDC_HOST, msg, len);
        if (err) return err;
    }
    return 0;
}

static int ddc_set(const ddc_bus *bus, uint8_t code, int value) {
    uint8_t m[6] = { 0x84, 0x03, code, (uint8_t)(value >> 8), (uint8_t)(value & 0xFF), 0 };
    m[5] = ddc_checksum(DDC_DEST ^ DDC_HOST, m, 5);
    return ddc_send(bus, m, sizeof m) ? DDC_IO_ERROR : DDC_OK;
}

static int ddc_get(const ddc_bus *bus, uint8_t code, int *cur, int *max) {
    int result = DDC_NO_REPLY;
    for (int attempt = 0; attempt < 4; attempt++) {
        if (attempt) usleep(50000);
        uint8_t m[4] = { 0x82, 0x01, code, 0 };
        m[3] = ddc_checksum(DDC_DEST ^ DDC_HOST, m, 3);
        if (ddc_send(bus, m, sizeof m)) { result = DDC_IO_ERROR; continue; }
        usleep(50000);
        uint8_t r[12] = { 0 };
        // 发得出去但读不回来，按“没有回应”算：这种情况下调音量往往仍然有效
        result = DDC_NO_REPLY;
        if (bus->read(bus->service, bus->chip, DDC_HOST, r, sizeof r)) continue;
        // 有些显示器会把第 2 个字节写成 0x51，校验和仍按 0x88 计算
        if (r[0] != 0x6E || (r[1] != 0x88 && r[1] != DDC_HOST) || r[2] != 0x02 || r[4] != code) continue;
        if (ddc_checksum(0x50 ^ 0x6E ^ 0x88, r + 2, 8) != r[10]) continue;
        if (r[3] == 0x01) return DDC_UNSUPPORTED;
        if (r[3] != 0x00) continue;
        *max = (r[6] << 8) | r[7];
        *cur = (r[8] << 8) | r[9];
        return DDC_OK;
    }
    return result;
}

static int percent_to_raw(int percent, int max) {
    if (max <= 0) max = 100;
    if (percent <= 0) return 0;
    if (percent >= 100) return max;
    int raw = (percent * max + 50) / 100;
    return raw < 1 ? 1 : raw;
}

static int raw_to_percent(int raw, int max) {
    if (max <= 0) max = 100;
    int p = (raw * 100 + max / 2) / max;
    return p < 0 ? 0 : (p > 100 ? 100 : p);
}

static int edid_valid(const uint8_t *e) {
    static const uint8_t head[8] = { 0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0 };
    uint8_t sum = 0;
    for (int i = 0; i < 128; i++) sum += e[i];
    return memcmp(e, head, 8) == 0 && sum == 0;
}

static void edid_name(const uint8_t *e, char out[14]) {
    memset(out, 0, 14);
    for (int d = 54; d <= 108; d += 18) {
        if (e[d] || e[d + 1] || e[d + 2] || e[d + 3] != 0xFC) continue;
        int n = 0;
        for (int k = 5; k < 18 && e[d + k] != 0x0A; k++)
            out[n++] = (e[d + k] >= 0x20 && e[d + k] < 0x7F) ? (char)e[d + k] : '?';
        while (n > 0 && out[n - 1] == ' ') out[--n] = 0;
        return;
    }
}

// ---------------------------------------------------------------- 音量换算与声音处理

// “低音量细调”：滑块 1%–50% 时显示器固定在 hw_floor，由 Mac 把声音减弱；
// 50% 时 Mac 不减弱；50% 以上才调高显示器。
// 显示器始终停在不超过需要的音量，所以就算程序退出，声音也不会突然变得很响。
// 每台显示器的喇叭响度不同，hw_floor 可以在设置里改。只在主线程读写。
static int hw_floor = 10;

static int soft_hardware(int x) {
    if (x <= 0) return 0;
    if (x <= 50) return hw_floor;
    if (x >= 100) return 100;
    return (int)lround(hw_floor * pow(100.0 / hw_floor, (x - 50) / 50.0));
}

static float soft_gain(int x) {
    if (x <= 0) return 0.0f;
    if (x >= 50) return 1.0f;
    float t = x / 50.0f;
    return t * t;
}

static int soft_from_hardware(int hw) {
    if (hw <= 0) return 0;
    if (hw >= 100) return 100;
    if (hw < hw_floor) return (int)lround(50.0 * sqrt((double)hw / hw_floor));
    return (int)lround(50.0 + 50.0 * log((double)hw / hw_floor) / log(100.0 / hw_floor));
}

static float *channel_at(const AudioBufferList *list, UInt32 c, UInt32 *stride, UInt32 *frames) {
    for (UInt32 b = 0; b < list->mNumberBuffers; b++) {
        const AudioBuffer *buf = &list->mBuffers[b];
        if (c < buf->mNumberChannels) {
            if (!buf->mData) return NULL;
            *stride = buf->mNumberChannels;
            *frames = buf->mDataByteSize / (UInt32)(sizeof(float) * buf->mNumberChannels);
            return (float *)buf->mData + c;
        }
        c -= buf->mNumberChannels;
    }
    return NULL;
}

static UInt32 channel_count(const AudioBufferList *list) {
    UInt32 n = 0;
    for (UInt32 b = 0; b < list->mNumberBuffers; b++) n += list->mBuffers[b].mNumberChannels;
    return n;
}

// 把输入乘上音量写到输出；音量在这一小段里从 from 平滑过渡到 to，避免爆音
static void render_gain(const AudioBufferList *in, AudioBufferList *out, float from, float to) {
    UInt32 inputs = channel_count(in), outputs = channel_count(out);
    for (UInt32 c = 0; c < outputs; c++) {
        UInt32 os = 0, of = 0, is = 0, inf = 0;
        float *o = channel_at(out, c, &os, &of);
        if (!o) continue;
        const float *i = channel_at(in, inputs == 1 ? 0 : c, &is, &inf);
        float step = of ? (to - from) / of : 0;
        for (UInt32 f = 0; f < of; f++)
            o[f * os] = (i && f < inf) ? i[f * is] * (from + step * (f + 1)) : 0.0f;
    }
}

// ---------------------------------------------------------------- 音量阶梯

// 横坐标换算成音量。inset 是第一个和最后一个小条的中心离边缘的距离
static int slider_value(double x, double width, double inset) {
    double span = width - 2 * inset;
    if (span <= 0) return 0;
    double v = (x - inset) / span * 100.0;
    return v <= 0 ? 0 : v >= 100 ? 100 : (int)lround(v);
}

// 第 i 根小条（共 n 根）的左边位置、高度，以及在这个音量下要不要点亮
static double bar_left(int i, int n, double width, double barWidth) {
    return n > 1 ? (width - barWidth) * i / (n - 1) : 0;
}

static double bar_height(int i, int n, double lowest, double highest) {
    return n > 1 ? lowest + (highest - lowest) * pow((double)i / (n - 1), 1.35) : highest;
}

static int bar_lit(int i, int n, int value) {
    return value > 0 && i <= (int)lround(value / 100.0 * (n - 1));
}

#endif
