// 核心逻辑测试：用一台模拟显示器检查音量指令，再检查换算、声音处理和声音点阵。
// 编译时由 build.sh 自动运行，也可以单独运行：cc -o t Tests/core_test.c -lm && ./t
#undef NDEBUG
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include "../Sources/core.h"

// ---- 模拟显示器

enum { OK, UNSUPPORTED, SILENT, WRITE_FAILS, ODD_LENGTH_BYTE, READ_FAILS, CORRUPT_TWICE };

typedef struct { int volume, max, mode, corrupted, otherCode; uint32_t chip; uint8_t last[8]; } Monitor;

static int monitorWrite(void *service, uint32_t chip, uint32_t offset, void *buf, uint32_t len) {
    Monitor *m = service;
    uint8_t *p = buf, sum = 0x6E ^ 0x51;
    if (m->mode == WRITE_FAILS || chip != m->chip || offset != 0x51) return -1;
    for (uint32_t i = 0; i + 1 < len; i++) sum ^= p[i];
    assert(sum == p[len - 1]);
    assert((uint32_t)(p[0] & 0x7F) == len - 2);
    if (p[1] == 0x03) {
        if (p[2] == VCP_VOLUME) m->volume = p[3] << 8 | p[4];
        else m->otherCode = 1;
    }
    memcpy(m->last, p, len);
    return 0;
}

static int monitorRead(void *service, uint32_t chip, uint32_t offset, void *buf, uint32_t len) {
    Monitor *m = service;
    if (m->mode == READ_FAILS) return -1;
    if (m->mode == SILENT) return 0;
    uint8_t r[11] = { 0x6E, 0x88, 0x02, m->mode == UNSUPPORTED, m->last[2], 0,
                      (uint8_t)(m->max >> 8), (uint8_t)m->max, (uint8_t)(m->volume >> 8), (uint8_t)m->volume, 0 };
    uint8_t sum = 0x50;
    for (int i = 0; i < 10; i++) sum ^= r[i];
    r[10] = sum;
    if (m->mode == ODD_LENGTH_BYTE) r[1] = 0x51;
    if (m->mode == CORRUPT_TWICE && m->corrupted++ < 2) r[10] ^= 0x55;
    memcpy(buf, r, sizeof r);
    return 0;
}

static void testDDC(void) {
    const int expected[] = { DDC_OK, DDC_UNSUPPORTED, DDC_NO_REPLY, DDC_IO_ERROR, DDC_OK, DDC_NO_REPLY, DDC_OK };
    const uint32_t chips[] = { 0x37, 0xB7 };
    for (int k = 0; k < 2; k++) {
        for (int mode = OK; mode <= CORRUPT_TWICE; mode++) {
            Monitor m = { .volume = 35, .max = 100, .mode = mode, .chip = chips[k] };
            ddc_bus bus = { monitorRead, monitorWrite, &m, chips[k] };
            int cur = -1, max = -1;
            int result = ddc_get(&bus, VCP_VOLUME, &cur, &max);
            assert(result == expected[mode]);
            if (result == DDC_OK) assert(cur == 35 && max == 100);
            assert(m.volume == 35);                         // 读取不能改变音量
            result = ddc_set(&bus, VCP_VOLUME, 60);
            assert((result == DDC_OK) == (mode != WRITE_FAILS));
            if (mode != WRITE_FAILS) assert(m.volume == 60);
            assert(!m.otherCode);                           // 不能碰其他设置
        }
    }
    for (int max = 1; max <= 1000; max++) {
        int prev = 0;
        assert(percent_to_raw(0, max) == 0 && percent_to_raw(100, max) == max);
        for (int p = 0; p <= 100; p++) {
            int raw = percent_to_raw(p, max);
            assert(raw >= prev && raw <= max);
            prev = raw;
            if (max >= 100) assert(raw_to_percent(raw, max) == p);
        }
    }
}

static void testEDID(void) {
    uint8_t e[128] = { 0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0 }, sum = 0;
    char name[14];
    e[72 + 3] = 0xFC;
    memcpy(e + 77, "TEST 27\n     ", 13);
    for (int i = 0; i < 127; i++) sum += e[i];
    e[127] = (uint8_t)-sum;
    assert(edid_valid(e));
    edid_name(e, name);
    assert(strcmp(name, "TEST 27") == 0);
    e[20] ^= 1;
    assert(!edid_valid(e));
}

static void testMapping(void) {
    const int floors[] = { 1, 2, 4, 6, 10, 15, 20, 30, 50 };
    for (unsigned k = 0; k < sizeof floors / sizeof *floors; k++) {
        hw_floor = floors[k];
        double prevLoudness = -1;
        int prevHardware = -1;
        for (int x = 0; x <= 100; x++) {
            int hw = soft_hardware(x);
            float gain = soft_gain(x);
            assert(hw >= prevHardware && hw <= 100 && gain >= 0 && gain <= 1);
            if (x > 0 && x <= 50) assert(hw == hw_floor && hw * gain > prevLoudness);
            if (x >= 50) assert(gain == 1);
            assert(hw * gain >= prevLoudness);
            prevHardware = hw;
            prevLoudness = hw * gain;
        }
        assert(soft_hardware(0) == 0 && soft_hardware(100) == 100);
        assert(soft_from_hardware(0) == 0 && soft_from_hardware(hw_floor) == 50 && soft_from_hardware(100) == 100);
        for (int hw = 0; hw <= 100; hw++) {
            int x = soft_from_hardware(hw);
            assert(x >= 0 && x <= 100);
            if (hw >= hw_floor) assert(abs(soft_hardware(x) - hw) <= 5);
        }
    }
}

static void testMacOnly(void) {
    assert(mac_gain(0) == 0 && mac_gain(100) == 1 && mac_gain(-5) == 0 && mac_gain(200) == 1);
    for (int x = 1; x <= 100; x++) assert(mac_gain(x) > mac_gain(x - 1) && mac_gain(x) <= 1);     // 只减弱，绝不放大
}

static void testMode(void) {
    //                         显示器 支持 自选 能连 听过 不听 失败
    assert(should_use_mac_only(1, 1, 0, 1, 1, 0, 0) == 0);      // 正常的电脑显示器
    assert(should_use_mac_only(1, 1, 0, 0, 1, 0, 9) == 0);      // 听指令的显示器一时没回应，不能换
    assert(should_use_mac_only(1, 1, 0, 0, 0, 0, 1) == 0);      // 第一次失败，再等等
    assert(should_use_mac_only(1, 1, 0, 0, 0, 0, 2) == 1);      // 电视：连续两次不行就换
    assert(should_use_mac_only(1, 1, 0, 0, 0, 1, 0) == 1);      // 见过的电视：开机马上就换
    assert(should_use_mac_only(1, 1, 0, 1, 0, 1, 0) == 0);      // 后来打开了 DDC/CI，自动换回来
    assert(should_use_mac_only(1, 1, 1, 1, 1, 0, 0) == 1);      // 用户自己选的，始终照办
    for (int bits = 0; bits < 32; bits++) {                     // 声音不走显示器，或系统不支持时，一律不接管
        assert(should_use_mac_only(0, 1, bits & 1, bits >> 1 & 1, bits >> 2 & 1, bits >> 3 & 1, bits >> 4 ? 5 : 0) == 0);
        assert(should_use_mac_only(1, 0, bits & 1, bits >> 1 & 1, bits >> 2 & 1, bits >> 3 & 1, bits >> 4 ? 5 : 0) == 0);
    }
}

static void testCalls(void) {
    audio_process p[] = {
        { 10, 0, 1, 0 },        // 音乐软件：只放声音
        { 20, 1, 0, 0 },        // 听写：只用麦克风
        { 30, 1, 1, 0 },        // 通话软件
        { 40, 1, 0, 0 },        // 浏览器：用麦克风的进程
        { 40, 0, 1, 0 },        // 浏览器：放声音的进程
        { 40, 0, 0, 0 },        // 浏览器：别的进程，也一起算，免得它中途开始放声音
        { 50, 1, 1, 0 },        // 我们自己
        { 0, 1, 1, 0 },         // 查不到归属
    };
    int want[] = { 0, 0, 1, 1, 1, 1, 0, 0 };
    mark_calls(p, 8, 50);
    for (int i = 0; i < 8; i++) assert(p[i].in_call == want[i]);
}

static void testLeaveCall(void) {
    for (int c = -1; c <= 1; c++) for (int a = 0; a <= 1; a++) assert(!should_leave_call(0, c, 1, a));
    assert(should_leave_call(1, 1, 0.01f, 0) && !should_leave_call(1, 0, 1, 1));       // 选过就照办
    assert(!should_leave_call(1, -1, 0.1f, 0));             // 没选过、现在很小声：不能突然变响
    assert(should_leave_call(1, -1, 1, 0));                 // 本来就没减弱：放过也听不出区别
    assert(!should_leave_call(1, -1, 0.1f, 1));             // 没选过、中途调小音量：通话声音要跟着变小
    assert(should_leave_call(1, -1, 0.65f, 1) && !should_leave_call(1, -1, 0.65f, 0));      // 分界线附近不来回换
    for (int c = -1; c <= 1; c++) for (int a = 0; a <= 1; a++) assert(!should_leave_call(1, c, 0, a));      // 静音就要真的没声音
}

static void testReconnect(void) {
    assert(!should_reconnect(100, 0, 100, 0));              // 没有软件在放声音，本来就该安静
    assert(!should_reconnect(0.5, 1, 100, 0));              // 歌曲之间的停顿
    assert(should_reconnect(1, 1, 1, 0) && !should_reconnect(1, 1, 0.5, 0));
    for (int n = 0; n < 4; n++) assert(should_reconnect(9, 1, 1, n));               // 前几次很快
    for (int n = 4; n < 40; n++) assert(!should_reconnect(99, 1, 1.5, n) && should_reconnect(99, 1, 30, n));       // 越试越慢，但不会停
    int times = 0;
    double last = 0;
    for (double t = 1; t <= 600; t++) if (should_reconnect(t, 1, t - last, times)) { times++; last = t; }
    assert(times >= 20 && times <= 28);                     // 安静十分钟，也只重接二十来次
}

static void testListens(void) {
    assert(monitor_listens(1, DDC_OK, 0, 1) == 1 && monitor_listens(1, DDC_OK, 0, 0) == 1);
    assert(monitor_listens(1, DDC_NO_REPLY, 0, 1) == 0);        // 电视不回答：不能当它听，否则音量调了没反应
    assert(monitor_listens(1, DDC_NO_REPLY, 1, 1) == 1);        // 以前回答过，这次漏了
    assert(monitor_listens(1, DDC_NO_REPLY, 0, 0) == 1);        // 不能减弱声音时，只能试着发
    for (int t = 0; t < 4; t++) {
        assert(monitor_listens(0, DDC_OK, t & 1, t >> 1) == 0);
        assert(monitor_listens(1, DDC_UNSUPPORTED, t & 1, t >> 1) == 0);
        assert(monitor_listens(1, DDC_IO_ERROR, t & 1, t >> 1) == 0);
    }
}

static void testAfterMac(void) {
    for (hw_floor = 4; hw_floor <= 16; hw_floor += 6)
        for (int x = 0; x <= 100; x++)
            for (int hw = -1; hw <= 100; hw++) {
                int plain = volume_after_mac(x, hw, 0), fine = volume_after_mac(x, hw, 1);
                assert(plain >= 0 && plain <= x && (hw < 0 || plain <= hw));
                assert(fine >= 0 && fine <= x);
                if (hw >= hw_floor) assert(soft_hardware(fine) <= hw);      // 发给显示器的音量不会比现在大
            }
}

static AudioBufferList *bufferList(int buffers, int channels, int frames) {
    AudioBufferList *l = calloc(1, sizeof(AudioBufferList) + sizeof(AudioBuffer) * 8);
    l->mNumberBuffers = (UInt32)buffers;
    for (int b = 0; b < buffers; b++) {
        l->mBuffers[b].mNumberChannels = (UInt32)channels;
        l->mBuffers[b].mDataByteSize = (UInt32)(channels * frames * sizeof(float));
        l->mBuffers[b].mData = malloc(l->mBuffers[b].mDataByteSize);
        memset(l->mBuffers[b].mData, 0x7F, l->mBuffers[b].mDataByteSize);      // 预先填满杂音
    }
    return l;
}

static void freeList(AudioBufferList *l) {
    for (UInt32 b = 0; b < l->mNumberBuffers; b++) free(l->mBuffers[b].mData);
    free(l);
}

static void testAudio(void) {
    enum { FRAMES = 480 };
    AudioBufferList *in = bufferList(1, 2, FRAMES), *out = bufferList(1, 2, FRAMES);
    float *i = in->mBuffers[0].mData, *o = out->mBuffers[0].mData;
    for (int f = 0; f < FRAMES; f++) { i[2 * f] = 1; i[2 * f + 1] = -1; }

    render_gain(in, 0, out, 0, 0.25f);                         // 平滑过渡，没有突变
    assert(o[0] > 0 && o[0] < 0.001f);
    assert(fabsf(o[2 * FRAMES - 2] - 0.25f) < 1e-5f && fabsf(o[2 * FRAMES - 1] + 0.25f) < 1e-5f);
    for (int f = 1; f < FRAMES; f++) assert(fabsf(o[2 * f] - o[2 * f - 2]) < 0.001f);

    AudioBufferList *split = bufferList(2, 1, FRAMES);      // 左右声道分开存放
    render_gain(in, 0, split, 0.5f, 0.5f);
    assert(((float *)split->mBuffers[0].mData)[7] == 0.5f && ((float *)split->mBuffers[1].mData)[7] == -0.5f);

    AudioBufferList *wide = bufferList(1, 8, FRAMES);       // 多出来的声道必须是静音
    render_gain(in, 0, wide, 1, 1);
    for (int f = 0; f < FRAMES; f++) {
        float *frame = (float *)wide->mBuffers[0].mData + 8 * f;
        assert(frame[0] == 1 && frame[1] == -1);
        for (int c = 2; c < 8; c++) assert(frame[c] == 0);
    }

    in->mBuffers[0].mDataByteSize /= 2;                     // 数据不够时补静音，不能读越界
    render_gain(in, 0, out, 1, 1);
    assert(o[FRAMES - 2] == 1 && o[FRAMES] == 0 && o[2 * FRAMES - 1] == 0);

    AudioBufferList *none = bufferList(0, 0, 0);            // 没有输入时输出静音
    render_gain(none, 0, out, 1, 1);
    for (int f = 0; f < 2 * FRAMES; f++) assert(o[f] == 0);

    AudioBufferList *mic = bufferList(2, 2, FRAMES);        // 设备自带的输入排在前面，不能把它放出来
    for (int f = 0; f < 2 * FRAMES; f++) { ((float *)mic->mBuffers[0].mData)[f] = 9; ((float *)mic->mBuffers[1].mData)[f] = 0.5f; }
    render_gain(mic, 2, out, 1, 1);
    for (int f = 0; f < 2 * FRAMES; f++) assert(o[f] == 0.5f);
    float *tapped = mic->mBuffers[1].mData;
    assert(sound_state(mic, 2) == SOUND_WHOLE);
    memset(tapped, 0, sizeof(float) * 2 * (FRAMES / 5));    // 每一段都缺了五分之一
    assert(sound_state(mic, 2) == SOUND_TORN);
    for (int f = 0; f < 2 * FRAMES; f++) tapped[f] = f % 2 ? 0 : 0.1f * (f % 9);       // 只有左声道，偶尔碰到 0：完整
    assert(sound_state(mic, 2) == SOUND_WHOLE);
    memset(tapped, 0, mic->mBuffers[1].mDataByteSize);
    assert(sound_state(mic, 0) == SOUND_WHOLE && sound_state(mic, 2) == SOUND_NONE);   // 设备自带的输入不算
    freeList(mic);

    freeList(in); freeList(out); freeList(split); freeList(wide); freeList(none);
}

static void testColors(void) {
    double c[3], prev[3];
    for (int i = 0; i < 6; i++) {                           // 过渡经过的每个颜色都要准确
        color_at(kGround, 6, kGround[i].at, c);
        for (int k = 0; k < 3; k++) assert(fabs(c[k] - ((kGround[i].rgb >> (16 - 8 * k)) & 0xFF) / 255.0) < 0.004);
    }
    color_at(kGround, 6, 0, prev);
    for (int v = 1; v <= 100; v++) {                        // 相邻音量之间颜色不能跳变
        color_at(kGround, 6, v, c);
        for (int k = 0; k < 3; k++) { assert(c[k] >= 0 && c[k] <= 1 && fabs(c[k] - prev[k]) < 0.16); prev[k] = c[k]; }
        color_at(kInk, 4, v, c);
        for (int k = 0; k < 3; k++) assert(c[k] >= 0 && c[k] <= 1);
    }
    color_at(kGround, 6, -5, c);
    color_at(kGround, 6, 500, c);
}

static void testDots(void) {
    enum { COLS = 60, ROWS = 40 };
    static float goal[COLS * ROWS], other[COLS * ROWS];
    const char *glyphs = "0123456789v";
    for (const char *g = glyphs; *g; g++) {
        char text[2] = { *g, 0 };
        int lit = 0;
        dots_spell(text, goal, COLS, ROWS, 1, 1, 30, 20, 30);
        for (int k = 0; k < COLS * ROWS; k++) {
            assert(goal[k] >= 0 && goal[k] <= 1);
            int x = k % COLS, y = k / COLS;
            if (goal[k] > 0.5f) { lit++; assert(x >= 14 && x <= 46 && y >= 3 && y <= 36); }     // 不能画到格外
        }
        assert(lit > 60 && lit < 500);
        for (const char *h = glyphs; *h; h++) {             // 每个数字都要能区分
            if (h == g) continue;
            char second[2] = { *h, 0 };
            int differ = 0;
            dots_spell(second, other, COLS, ROWS, 1, 1, 30, 20, 30);
            for (int k = 0; k < COLS * ROWS; k++) differ += fabsf(goal[k] - other[k]) > 0.5f;
            assert(differ > 25);
        }
    }
    dots_spell("0", goal, COLS, ROWS, 1, 1, 30, 20, 30);
    assert(goal[20 * COLS + 30] == 0);                      // 0 的中间是空的
    dots_spell("", goal, COLS, ROWS, 1, 1, 30, 20, 30);
    for (int k = 0; k < COLS * ROWS; k++) assert(goal[k] == 0);
    dots_spell("100", goal, COLS, ROWS, 1, 1, 30, 20, 22);

    for (int level = 0; level <= 100; level += 5) {
        double peak = 0;
        for (double d = 0; d < 400; d += 1)
            for (double time = 0; time < 5; time += 0.21) {
                double w = dots_wave(d, 400, level, time);
                assert(w >= 0 && w <= 1);
                if (w > peak) peak = w;
                for (double m = 0; m <= 1; m += 0.5) { double r = dots_radius(m, w, 0.012); assert(r >= 0.03 && r <= 0.485); }
            }
        assert(level ? peak > 0.02 : peak == 0);            // 静音时水面必须是平的
    }

    int prev = -1;
    for (double x = -50; x < 400; x += 0.5) {
        int v = slider_value(x, 360, 24);
        assert(v >= prev && v >= 0 && v <= 100);
        prev = v;
    }
    for (int v = 0; v <= 100; v++) assert(slider_value(slider_x(v, 360, 24), 360, 24) == v);   // 圆钮必须停在手指下面
    assert(slider_value(24, 360, 24) == 0 && slider_value(336, 360, 24) == 100 && slider_value(5, 4, 3) == 0);
}

int main(void) {
    testDDC();
    testEDID();
    testMapping();
    testMacOnly();
    testMode();
    testListens();
    testCalls();
    testReconnect();
    testLeaveCall();
    testAfterMac();
    testAudio();
    testColors();
    testDots();
    puts("    全部通过");
    return 0;
}
