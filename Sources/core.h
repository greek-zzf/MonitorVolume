// 与系统界面无关的核心逻辑：DDC/CI 协议、音量换算、声音处理、声音点阵。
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

// “只在 Mac 里调”：显示器不听指令时，从 0 到 100 全靠 Mac 减弱，100 就是原来的响度
static float mac_gain(int x) {
    if (x <= 0) return 0.0f;
    if (x >= 100) return 1.0f;
    float t = x / 100.0f;
    return t * t;
}

// 该不该只在 Mac 里调。条件从左到右：声音走显示器、系统支持减弱声音、用户自己选了、
// 现在能给显示器发指令、以前确认过它听指令、以前确认过它不听、连续失败的次数
static int should_use_mac_only(int onMonitor, int supported, int chosen, int connected, int listens, int deaf, int failures) {
    if (!onMonitor || !supported) return 0;
    if (chosen) return 1;
    if (connected || listens) return 0;           // 听指令的显示器偶尔没回应，不换方式
    return deaf || failures >= 2;
}

// 算不算真的能给显示器发指令。发出去却没有回答时说不准：可能是只听不答的显示器，也可能是根本不理的电视。
// 只有确认过它听（trusted），或者没有别的办法（supported 为 0）时，才当它听
static int monitor_listens(int found, int reply, int trusted, int supported) {
    if (!found) return 0;
    if (reply == DDC_OK) return 1;
    return reply == DDC_NO_REPLY && (trusted || !supported);
}

static int soft_from_hardware(int hw) {
    if (hw <= 0) return 0;
    if (hw >= 100) return 100;
    if (hw < hw_floor) return (int)lround(50.0 * sqrt((double)hw / hw_floor));
    return (int)lround(50.0 + 50.0 * log((double)hw / hw_floor) / log(100.0 / hw_floor));
}

// 从“只在 Mac 里调”换回给显示器发指令时，滑块停在哪。显示器自己可能正开得很大，
// 所以取两边较小的，保证换的时候不会突然变响。hw 为 -1 表示不知道显示器现在多大
static int volume_after_mac(int x, int hw, int fine) {
    int limit = hw < 0 ? 20 : fine ? soft_from_hardware(hw) : hw;
    while (fine && limit > 50 && soft_hardware(limit) > hw) limit--;      // 四舍五入可能多出一格
    return x < limit ? x : limit;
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

// 接过来的这一小段声音是否完整（前 skip 个声道不看）：0 全是空白，1 缺了一截，2 完整。
// 正常的声音几乎不会连着很多个采样都正好是 0，连着超过十六分之一就算缺
enum { SOUND_NONE = 0, SOUND_TORN = 1, SOUND_WHOLE = 2 };
static int sound_state(const AudioBufferList *in, UInt32 skip) {
    UInt32 n = channel_count(in), total = 0, run = 0, longest = 0, sounding = 0, s = 0, frames = 0;
    if (n <= skip || !channel_at(in, skip, &s, &total)) return SOUND_NONE;
    for (UInt32 f = 0; f < total; f++) {
        int zero = 1;
        for (UInt32 c = skip; c < n && zero; c++) {
            const float *v = channel_at(in, c, &s, &frames);
            if (v && f < frames && v[f * s] != 0) zero = 0;
        }
        run = zero ? run + 1 : 0;
        if (run > longest) longest = run;
        sounding += !zero;
    }
    return !sounding ? SOUND_NONE : longest * 16 > total ? SOUND_TORN : SOUND_WHOLE;
}

// 有软件在放声音，我们却收不到完整的声音：要不要重新接一次。quiet 是已经多少秒没收到完整的声音，waited 是离上次重接
// （或者离情况变化）多少秒，tries 是这段安静里已经重接过几次。
// 也可能它真的在放“没有声音的声音”（比如网页开着却没出声），所以越试越慢，最慢 30 秒一次。
// 重接后的也可能还是坏的，所以前几次不能等太久
#define QUIET_LIMIT 1.0
static int should_reconnect(double quiet, int playing, double waited, int tries) {
    if (!playing || quiet < QUIET_LIMIT) return 0;
    static const double wait[] = { QUIET_LIMIT, 1, 1, 1, 2, 4, 8, 16, 30 };
    return waited >= wait[tries < 8 ? tries : 8];
}

// 一个会发声或录音的进程；owner 是它所属的软件
typedef struct { int owner, mic, playing, in_call; } audio_process;

// 同一个软件既用麦克风又放声音，就当它在通话；me 是我们自己，不算
static void mark_calls(audio_process *all, int n, int me) {
    for (int i = 0; i < n; i++) {
        int mic = 0, playing = 0;
        for (int j = 0; j < n; j++) if (all[j].owner == all[i].owner) { mic |= all[j].mic; playing |= all[j].playing; }
        all[i].in_call = all[i].owner > 0 && all[i].owner != me && mic && playing;
    }
}

// 通话的声音要不要放过、不去调小它。choice 是用户的选择：1 要，0 不要，-1 还没选过。
// 没选过时，只在听不出区别的情况下才自动放过，否则通话声音会突然变响，要先问一声；用户把音量调小，就马上接回来，
// 不能让他调了没反应。静音时一律接回来，保证真的没有声音
#define BARELY_QUIETER 0.7f
static int should_leave_call(int inCall, int choice, float gain, int already) {
    if (!inCall || gain <= 0) return 0;
    if (choice >= 0) return choice;
    return gain >= (already ? 0.6f : BARELY_QUIETER);       // 留一点余地，免得在分界线上来回换
}

// 把输入乘上音量写到输出；输入的前 skip 个声道不是我们要的，跳过；音量在这一小段里从 from 平滑过渡到 to，避免爆音
static void render_gain(const AudioBufferList *in, UInt32 skip, AudioBufferList *out, float from, float to) {
    UInt32 inputs = channel_count(in) - skip, outputs = channel_count(out);
    for (UInt32 c = 0; c < outputs; c++) {
        UInt32 os = 0, of = 0, is = 0, inf = 0;
        float *o = channel_at(out, c, &os, &of);
        if (!o) continue;
        const float *i = channel_at(in, skip + (inputs == 1 ? 0 : c), &is, &inf);
        float step = of ? (to - from) / of : 0;
        for (UInt32 f = 0; f < of; f++)
            o[f * os] = (i && f < inf) ? i[f * is] * (from + step * (f + 1)) : 0.0f;
    }
}

// ---------------------------------------------------------------- 声音点阵

// 横坐标换算成音量。两边各留一点，方便拖到 0 和 100
static int slider_value(double x, double width, double inset) {
    double span = width - 2 * inset;
    if (span <= 0) return 0;
    double v = (x - inset) / span * 100.0;
    return v <= 0 ? 0 : v >= 100 ? 100 : (int)lround(v);
}

// 反过来：这个音量时，圆钮应该停在哪里
static double slider_x(double value, double width, double inset) {
    return inset + (width - 2 * inset) * value / 100.0;
}

static double clampd(double v, double lo, double hi) { return v < lo ? lo : v > hi ? hi : v; }

// ---- 颜色：越响越烫。在 OKLab 里过渡，中途不会发灰

typedef struct { double at; unsigned rgb; } color_stop;

static const color_stop kGround[] = { {0, 0x0B1413}, {20, 0x06403D}, {50, 0x007F74}, {61, 0x5E7300}, {74, 0xB35C00}, {100, 0xD92B08} };
static const color_stop kInk[]    = { {0, 0x4C6A65}, {12, 0x9FF3E2}, {50, 0xF1FFFB}, {100, 0xFFF3DF} };

static void rgb_to_lab(unsigned rgb, double lab[3]) {
    double c[3];
    for (int i = 0; i < 3; i++) {
        double v = ((rgb >> (16 - 8 * i)) & 0xFF) / 255.0;
        c[i] = v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4);
    }
    double l = cbrt(0.4122214708 * c[0] + 0.5363325363 * c[1] + 0.0514459929 * c[2]);
    double m = cbrt(0.2119034982 * c[0] + 0.6806995451 * c[1] + 0.1073969566 * c[2]);
    double s = cbrt(0.0883024619 * c[0] + 0.2817188376 * c[1] + 0.6299787005 * c[2]);
    lab[0] = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s;
    lab[1] = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s;
    lab[2] = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s;
}

static void lab_to_rgb(const double lab[3], double out[3]) {
    double l = pow(lab[0] + 0.3963377774 * lab[1] + 0.2158037573 * lab[2], 3);
    double m = pow(lab[0] - 0.1055613458 * lab[1] - 0.0638541728 * lab[2], 3);
    double s = pow(lab[0] - 0.0894841775 * lab[1] - 1.2914855480 * lab[2], 3);
    double c[3] = { 4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
                   -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
                   -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s };
    for (int i = 0; i < 3; i++) {
        double v = clampd(c[i], 0, 1);
        out[i] = clampd(v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055, 0, 1);
    }
}

static void color_at(const color_stop *stops, int n, double level, double out[3]) {
    level = clampd(level, stops[0].at, stops[n - 1].at);
    int i = 1;
    while (i < n - 1 && level > stops[i].at) i++;
    double a[3], b[3], mix[3], t = (level - stops[i - 1].at) / (stops[i].at - stops[i - 1].at);
    rgb_to_lab(stops[i - 1].rgb, a);
    rgb_to_lab(stops[i].rgb, b);
    for (int k = 0; k < 3; k++) mix[k] = a[k] + (b[k] - a[k]) * t;
    lab_to_rgb(mix, out);
}

// ---- 数字：自己画的笔画。宽约 1，高 1.5；'v' 是对勾

typedef struct { double x, y; int start; } stroke_point;       // start 为 1 表示新的一笔
#define GLYPH_MAX 64

static int add_point(stroke_point *p, int n, double x, double y, int start) {
    if (n < GLYPH_MAX) p[n++] = (stroke_point){ x, y, start };
    return n;
}

static int add_arc(stroke_point *p, int n, double cx, double cy, double rx, double ry, double a0, double a1, int start) {
    for (int i = 0; i <= 14; i++) {
        double a = (a0 + (a1 - a0) * i / 14) * 3.14159265358979;
        n = add_point(p, n, cx + rx * cos(a), cy + ry * sin(a), start && i == 0);
    }
    return n;
}

static double glyph_width(char c) { return c == '1' ? 0.62 : c == 'v' ? 1.15 : 1.0; }

static int glyph_strokes(char c, stroke_point *p) {
    int n = 0;
    switch (c) {
        case '0':
            n = add_arc(p, n, 0.5, 0.5, 0.33, 0.33, 1, 2, 1);
            n = add_arc(p, n, 0.5, 1.0, 0.33, 0.33, 0, 1, 0);
            return add_point(p, n, 0.17, 0.5, 0);
        case '1':
            n = add_point(p, n, 0.12, 0.42, 1); n = add_point(p, n, 0.42, 0.17, 0);
            return add_point(p, n, 0.42, 1.33, 0);
        case '2':
            n = add_arc(p, n, 0.5, 0.5, 0.33, 0.33, 1, 2.2, 1);
            n = add_point(p, n, 0.17, 1.33, 0);
            return add_point(p, n, 0.85, 1.33, 0);
        case '3':
            n = add_arc(p, n, 0.49, 0.45, 0.30, 0.28, 1.1, 2.5, 1);
            return add_arc(p, n, 0.49, 1.03, 0.34, 0.30, -0.5, 0.9, 1);
        case '4':
            n = add_point(p, n, 0.60, 0.17, 1); n = add_point(p, n, 0.15, 0.98, 0); n = add_point(p, n, 0.88, 0.98, 0);
            n = add_point(p, n, 0.66, 0.62, 1);
            return add_point(p, n, 0.66, 1.33, 0);
        case '5':
            n = add_point(p, n, 0.80, 0.17, 1); n = add_point(p, n, 0.26, 0.17, 0); n = add_point(p, n, 0.20, 0.72, 0);
            return add_arc(p, n, 0.48, 0.96, 0.35, 0.37, -0.78, 0.86, 1);
        case '6': case '9': {
            const double curve[6][2] = { {0.70, 0.17}, {0.50, 0.20}, {0.33, 0.33}, {0.22, 0.54}, {0.17, 0.78}, {0.17, 0.98} };
            for (int i = 0; i < 6; i++) n = add_point(p, n, curve[i][0], curve[i][1], i == 0);
            n = add_arc(p, n, 0.5, 0.98, 0.33, 0.35, 0, 2, 1);
            if (c == '9') for (int i = 0; i < n; i++) { p[i].x = 1 - p[i].x; p[i].y = 1.5 - p[i].y; }
            return n;
        }
        case '7':
            n = add_point(p, n, 0.15, 0.17, 1); n = add_point(p, n, 0.85, 0.17, 0);
            return add_point(p, n, 0.40, 1.33, 0);
        case '8':
            n = add_arc(p, n, 0.5, 0.46, 0.28, 0.29, 0, 2, 1);
            return add_arc(p, n, 0.5, 1.03, 0.34, 0.30, 0, 2, 1);
        case 'v':
            n = add_point(p, n, 0.05, 0.85, 1); n = add_point(p, n, 0.42, 1.20, 0);
            return add_point(p, n, 1.10, 0.40, 0);
    }
    return 0;
}

static double stroke_distance(const stroke_point *p, int n, double x, double y) {
    double best = 9;
    for (int i = 1; i < n; i++) {
        if (p[i].start) continue;
        double dx = p[i].x - p[i - 1].x, dy = p[i].y - p[i - 1].y, len = dx * dx + dy * dy;
        double t = len > 0 ? clampd(((x - p[i - 1].x) * dx + (y - p[i - 1].y) * dy) / len, 0, 1) : 0;
        best = fmin(best, hypot(x - p[i - 1].x - t * dx, y - p[i - 1].y - t * dy));
    }
    return best;
}

// 把文字写进点阵：goal 里每个点 0–1，表示它有多属于笔画。cx、cy 是文字中心，h 是字高
static void dots_spell(const char *text, float *goal, int cols, int rows, double cellW, double cellH,
                       double cx, double cy, double h) {
    // 点越粗，字与字之间要留得越开，不然会粘在一起
    double scale = h / 1.5, gap = 0.12 + (scale > 0 ? 0.9 * fmin(cellW, cellH) / scale : 0), total = 0;
    int count = (int)strlen(text);
    memset(goal, 0, sizeof(float) * (size_t)cols * (size_t)rows);
    if (!count || scale <= 0) return;
    for (int c = 0; c < count; c++) total += glyph_width(text[c]) + (c ? gap : 0);
    double left = cx - total * scale / 2, top = cy - h / 2;
    double soft = clampd(0.62 * fmin(cellW, cellH) / scale, 0.02, 0.2);
    for (int c = 0; c < count; c++) {
        stroke_point p[GLYPH_MAX];
        int n = glyph_strokes(text[c], p);
        double w = glyph_width(text[c]);
        for (int j = 0; n && j < rows; j++) {
            double y = ((j + 0.5) * cellH - top) / scale;
            if (y < -0.2 || y > 1.7) continue;
            for (int i = 0; i < cols; i++) {
                double x = ((i + 0.5) * cellW - left) / scale;
                if (x < -0.2 || x > w + 0.2) continue;
                float v = (float)clampd((0.16 + soft / 2 - stroke_distance(p, n, x, y)) / soft, 0, 1);
                if (v > goal[j * cols + i]) goal[j * cols + i] = v;
            }
        }
        left += (w + gap) * scale;
    }
}

// 从喇叭位置荡开的波纹，在距离 d 处有多强。level 0–100，span 是画面对角线
static double dots_wave(double d, double span, double level, double time) {
    double a = pow(level / 100, 0.8), swell = pow(level / 100, 0.42);
    double wave = sin(d / (span * (0.2 - 0.07 * a)) * 6.28318530717959 - time * (1.6 + 5.2 * a));
    return wave <= 0 ? 0 : wave * wave * exp(-d / (span * (0.22 + 0.7 * a))) * swell;
}

// 一个点的半径，以格子大小为 1。mask 是它属于笔画的程度，wave 是经过它的波纹
static double dots_radius(double mask, double wave, double breathe) {
    return clampd(0.075 + breathe + wave * 0.38 * (1 - mask * 0.55) + mask * (0.365 + 0.05 * wave), 0.03, 0.485);
}

#endif
