// 真的放声音来测：需要一块虚拟声卡（BlackHole，它会把放出去的声音原样送回来），只在自动测试里用。
//
//   audio_test                          跑全部检查
//   audio_test play <频率> [mic|voice]  扮演一个软件：放一个音；mic 同时用麦克风，voice 用系统的通话模式
#include "../Sources/audio.h"
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>

static AudioDeviceID findDevice(NSString *want) {
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, 0 };
    UInt32 size = 0;
    AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &a, 0, NULL, &size);
    AudioDeviceID *list = calloc(1, size + 4), hit = 0;
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &size, list);
    for (UInt32 i = 0; i < size / sizeof *list; i++) {
        CFStringRef name = NULL;
        UInt32 n = sizeof name;
        AudioObjectPropertyAddress b = { kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, 0 };
        AudioObjectGetPropertyData(list[i], &b, 0, NULL, &n, &name);
        NSString *s = CFBridgingRelease(name);
        if ([s containsString:want]) hit = list[i];
    }
    free(list);
    return hit;
}

// ---- 扮演一个软件
static double gFreq, gPhase, gRate;
static float *gSpeech;                   // 有真人声音时放它，没有就放一个音
static unsigned gSpeechLength, gSpeechAt;
static float nextSample(void) {
    if (gSpeech) return gSpeech[gSpeechAt++ % gSpeechLength];
    gPhase += gFreq / gRate;
    if (gPhase >= 1) gPhase -= 1;
    return 0.25f * (float)sin(gPhase * 2 * M_PI);
}
static OSStatus playIO(AudioObjectID d, const AudioTimeStamp *n, const AudioBufferList *in, const AudioTimeStamp *it,
                       AudioBufferList *out, const AudioTimeStamp *ot, void *info) {
    UInt32 os, of;
    float *l = channel_at(out, 0, &os, &of), *r = channel_at(out, 1, &os, &of);
    for (UInt32 f = 0; l && r && f < of; f++) l[f * os] = r[f * os] = nextSample();
    return noErr;
}
static OSStatus micIO(AudioObjectID d, const AudioTimeStamp *n, const AudioBufferList *in, const AudioTimeStamp *it,
                      AudioBufferList *out, const AudioTimeStamp *ot, void *info) { return noErr; }
static OSStatus voiceOut(void *ref, AudioUnitRenderActionFlags *fl, const AudioTimeStamp *t, UInt32 bus, UInt32 frames, AudioBufferList *io) {
    for (UInt32 f = 0; f < frames; f++) {
        float v = nextSample();
        for (UInt32 b = 0; b < io->mNumberBuffers; b++) ((float *)io->mBuffers[b].mData)[f] = v;
    }
    return noErr;
}
static AudioUnit gUnit;
static double gHeard;                    // 消过回音以后，麦克风里还剩多少声音
static unsigned gHeardCount;
static OSStatus voiceIn(void *ref, AudioUnitRenderActionFlags *fl, const AudioTimeStamp *t, UInt32 bus, UInt32 frames, AudioBufferList *io) {
    static float buf[8192];
    AudioBufferList l = { 1, { { 1, frames * 4, buf } } };
    OSStatus e = AudioUnitRender(gUnit, fl, t, 1, frames, &l);
    if (e == noErr) for (UInt32 f = 0; f < frames; f++) gHeard += buf[f] * buf[f];
    gHeardCount += frames;
    return e;
}

static void loadSpeech(const char *path) {
    AVAudioFile *file = [[AVAudioFile alloc] initForReading:[NSURL fileURLWithPath:@(path)] error:NULL];
    if (!file) { printf("  读不到人声文件\n"); return; }
    AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:(AVAudioFrameCount)file.length];
    [file readIntoBuffer:buf error:NULL];
    gSpeechLength = buf.frameLength;
    float *copy = malloc(gSpeechLength * sizeof *copy);
    memcpy(copy, buf.floatChannelData[0], gSpeechLength * sizeof *copy);
    gSpeech = copy;
}

static int play(AudioDeviceID dev, double freq, NSString *mode) {
    gFreq = freq; gRate = nominalRate(dev);
    if (getenv("SPEECH")) loadSpeech(getenv("SPEECH"));
    if ([mode isEqualToString:@"voice"]) {
        AudioComponentDescription d = { kAudioUnitType_Output, kAudioUnitSubType_VoiceProcessingIO, kAudioUnitManufacturer_Apple, 0, 0 };
        OSStatus e = AudioComponentInstanceNew(AudioComponentFindNext(NULL, &d), &gUnit);
        UInt32 one = 1;
        AudioStreamBasicDescription f = { gRate, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved, 4, 1, 4, 1, 32, 0 };
        AURenderCallbackStruct o = { voiceOut, NULL }, i = { voiceIn, NULL };
        e |= AudioUnitSetProperty(gUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, 4);
        e |= AudioUnitSetProperty(gUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, 4);
        e |= AudioUnitSetProperty(gUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 1, &dev, 4);
        e |= AudioUnitSetProperty(gUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof f);
        e |= AudioUnitSetProperty(gUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &f, sizeof f);
        e |= AudioUnitSetProperty(gUnit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &o, sizeof o);
        e |= AudioUnitSetProperty(gUnit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &i, sizeof i);
        e |= AudioUnitInitialize(gUnit);
        e |= AudioOutputUnitStart(gUnit);
        if (e) { printf("  通话模式启动失败 %d\n", (int)e); return 1; }
    } else if ([mode isEqualToString:@"tap"]) {
        OSStatus e = 0;                 // 另一个同样会接管声音的软件，比如均衡器
        atomic_store(&gGain, 1);
        int step = tapStart(dev, &e);
        if (step) { printf("  另一个软件接管失败：步骤 %d，错误 %d\n", step, (int)e); return 1; }
    } else {
        AudioDeviceIOProcID p, m;
        AudioDeviceCreateIOProcID(dev, playIO, NULL, &p);
        // 虚拟声卡同时带输入，说明白不用它，和只放声音的软件一样
        AudioHardwareIOProcStreamUsage use = { (void *)p, 1, { 0 } };
        AudioObjectPropertyAddress a = { kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput, 0 };
        OSStatus e = AudioObjectSetPropertyData(dev, &a, 0, NULL, sizeof use, &use);
        if (e) printf("  关不掉输入 %d\n", (int)e);
        AudioDeviceStart(dev, p);
        if (mode) { AudioDeviceCreateIOProcID(dev, micIO, NULL, &m); AudioDeviceStart(dev, m); }
    }
    for (;;) {
        usleep(1000000);
        if (gHeardCount) { printf("H %.6f\n", sqrt(gHeard / gHeardCount)); fflush(stdout); gHeard = gHeardCount = 0; }
    }
}

// ---- 录下声卡送回来的声音，看某个频率有多响
enum { KEEP = 48000 * 12 };
static float gTape[KEEP];
static _Atomic unsigned gHead;
static OSStatus tapeIO(AudioObjectID d, const AudioTimeStamp *n, const AudioBufferList *in, const AudioTimeStamp *it,
                       AudioBufferList *out, const AudioTimeStamp *ot, void *info) {
    UInt32 is, inf;
    const float *l = channel_at(in, 0, &is, &inf);
    unsigned h = atomic_load(&gHead);
    for (UInt32 f = 0; l && f < inf; f++) gTape[(h + f) % KEEP] = l[f * is];
    if (l) atomic_store(&gHead, h + inf);
    return noErr;
}
static double loudness(unsigned from, unsigned count, double freq) {
    double re = 0, im = 0;
    for (unsigned i = 0; i < count; i++) {
        double w = 0.5 - 0.5 * cos(2 * M_PI * i / count), a = 2 * M_PI * freq * i / gRate, v = gTape[(from + i) % KEEP] * w;
        re += v * cos(a); im += v * sin(a);
    }
    return hypot(re, im) * 4 / count / 0.25;            // 1 表示和原来一样响
}
// 连续看两秒，取中间值。云端的机器偶尔会卡一下，所以把最小和最大也打印出来，好和没装软件时比较
static double gLow, gHigh;
static int byValue(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y; }
static BOOL tick(AudioDeviceID dev) {
    usleep(1000000);
    NSArray *playing;
    scanProcesses(dev, &playing);
    return tapWatch(dev, playing, NO);
}
// macOS 26 偶尔会突然送来一片空白，软件里有自动救回；测别的项目时碰上了，也先救回来再量
static BOOL cutOff(void) {
    audio_engine *e = &gEngines[gUsing];
    uint64_t heard = atomic_load(&e->heard) ?: e->started;
    return needsWatching() && e->proc && uptime() - heard > 500000000;
}
static double now(double freq) {
    enum { N = 20, SPAN = 4800 };
    usleep(2100000);
    for (int i = 0; i < 3 && cutOff(); i++) {
        for (int k = 0; k < 6 && cutOff(); k++) tick(gEngines[gUsing].device);
        usleep(2100000);
    }
    unsigned head = atomic_load(&gHead);
    double v[N];
    for (int i = 0; i < N; i++) v[i] = loudness(head - (N - i) * SPAN, SPAN, freq);
    qsort(v, N, sizeof *v, byValue);
    gLow = v[0]; gHigh = v[N - 1];
    return v[N / 2];
}

static int gFailed;
static void check(BOOL ok, NSString *what, double value) {
    if (value == (int)value && value != 1) gLow = gHigh = 0;
    printf("  %s %s（%.3f", ok ? "✓" : "✗", what.UTF8String, value);
    if (gHigh > 0) printf("，最小 %.3f，最大 %.3f", gLow, gHigh);
    printf("）\n");
    gLow = gHigh = 0;
    if (!ok) gFailed++;
}
static BOOL near(double v, double want) { return fabs(v - want) < 0.03 + want * 0.08; }

static posix_spawn_file_actions_t *gChildOut;
static pid_t start(const char *self, const char *freq, const char *mode) {
    // 让它自立门户，不算在测试程序名下，和用户自己打开的软件一样
    int (*disclaim)(posix_spawnattr_t *, int) = (int (*)(posix_spawnattr_t *, int))dlsym(RTLD_DEFAULT, "responsibility_spawnattrs_setdisclaim");
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    if (disclaim) disclaim(&attr, 1);
    char *args[] = { (char *)self, "play", (char *)freq, (char *)mode, NULL };
    extern char **environ;
    pid_t pid = 0;
    posix_spawn(&pid, self, gChildOut, &attr, args, environ);
    usleep(3000000);
    return pid;
}

// 看看系统怎么描述一个进程在用的设备，用来区分通话软件和均衡器之类
static void describe(const char *title, pid_t pid) {
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyTranslatePIDToProcessObject, kAudioObjectPropertyScopeGlobal, 0 };
    AudioObjectID p = 0;
    UInt32 size = sizeof p;
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, sizeof pid, &pid, &size, &p);
    printf("  （参考）%s：麦克风 %u，放音 %u\n", title, processValue(p, kAudioProcessPropertyIsRunningInput), processValue(p, kAudioProcessPropertyIsRunningOutput));
    for (int in = 0; in < 2; in++) {
        AudioObjectPropertyAddress b = { kAudioProcessPropertyDevices, in ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput, 0 };
        AudioDeviceID d[16];
        size = sizeof d;
        OSStatus e = AudioObjectGetPropertyData(p, &b, 0, NULL, &size, d);
        printf("  （参考）    %s设备 %d 个，错误 %d：", in ? "输入" : "输出", e ? 0 : (int)(size / 4), (int)e);
        for (UInt32 i = 0; !e && i < size / 4; i++) {
            UInt32 t = 0, n = 4;
            AudioObjectPropertyAddress c = { kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, 0 };
            OSStatus f = AudioObjectGetPropertyData(d[i], &c, 0, NULL, &n, &t);
            printf("%u(%c%c%c%c，错误 %d，输入声道 %u) ", d[i], t >> 24, t >> 16, t >> 8, t, (int)f, inputChannels(d[i]));
        }
        printf("\n");
    }
}

static AudioDeviceID outputOnly(void) {
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, 0 };
    AudioDeviceID list[64], hit = 0;
    UInt32 size = sizeof list;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &size, list) != noErr) return 0;
    for (UInt32 i = 0; i < size / sizeof *list; i++)
        if (streamBytes(list[i], kAudioObjectPropertyScopeOutput) && !inputChannels(list[i])) hit = list[i];
    return hit;
}

static void setDefaults(AudioDeviceID dev) {
    for (int i = 0; i < 2; i++) {
        AudioObjectPropertyAddress a = { i ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, 0 };
        AudioObjectSetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, sizeof dev, &dev);
    }
}

// 对方说的话从喇叭放出来，又进了麦克风：看系统的通话模式消掉以后还剩多少。
// 虚拟声卡把放出的声音原样送回来，相当于麦克风紧贴着喇叭
static double tapeLevel(unsigned count) {
    double v = 0;
    unsigned h = atomic_load(&gHead);
    for (unsigned i = 0; i < count; i++) { double x = gTape[(h - count + i) % KEEP]; v += x * x; }
    return sqrt(v / count);
}
static double echoLeft(int fd, const char *title) {
    char buf[4096];
    fcntl(fd, F_SETFL, O_NONBLOCK);
    usleep(6000000);                                        // 给它时间适应
    while (read(fd, buf, sizeof buf) > 0) { }
    usleep(8000000);
    double spoken = tapeLevel(48000 * 8), sum = 0;
    int n = 0;
    ssize_t got = read(fd, buf, sizeof buf - 1);
    if (got > 0) { buf[got] = 0; for (char *p = strtok(buf, "\n"); p; p = strtok(NULL, "\n")) if (*p == 'H') { double h = atof(p + 2); sum += h * h; n++; } }
    double left = n ? sqrt(sum / n) : -1;
    printf("  %s：喇叭放出 %.4f，消完还剩 %.6f，压低了 %.1f 分贝（%d 次）\n", title, spoken, left, left > 0 ? 20 * log10(spoken / left) : 0, n);
    return left;
}
static int echoTest(AudioDeviceID dev, const char *self) {
    int fds[2];
    pipe(fds);
    posix_spawn_file_actions_t out;
    posix_spawn_file_actions_init(&out);
    posix_spawn_file_actions_adddup2(&out, fds[1], 1);
    gChildOut = &out;
    pid_t call = start(self, "0", "voice");
    echoLeft(fds[0], "没装软件");
    OSStatus err = 0;
    atomic_store(&gGain, 0.3f);
    int step = tapStart(dev, &err);
    printf("  启动：步骤 %d，错误 %d；认出 %d 个通话进程\n", step, (int)err, (int)callProcesses(dev).count);
    echoLeft(fds[0], "改之前，通话也被接管");
    tapLeaveAlone(callProcesses(dev));
    echoLeft(fds[0], "改之后，放过通话");
    tapStop();
    kill(call, SIGKILL);
    return 0;
}

// ---- 自动救回：macOS 26 偶尔会突然送来一片空白
static double gOutage, gPeak;
// 把最近 seconds 秒按 0.1 秒一段看一遍，记下最长断了多久、最响有多响
static void inspect(double seconds) {
    enum { STEP = 4800 };
    int n = (int)(seconds * gRate / STEP);
    unsigned head = atomic_load(&gHead);
    static double silent;
    if (seconds < 0) { silent = gOutage = gPeak = 0; return; }
    for (int i = n; i > 0; i--) {
        double v = loudness(head - i * STEP, STEP, 440);
        silent = v < 0.03 ? silent + 0.1 : 0;
        gOutage = fmax(gOutage, silent);
        gPeak = fmax(gPeak, v);
    }
}
static int watchTest(AudioDeviceID dev, const char *self) {
    AudioDeviceIOProcID tape;
    AudioDeviceCreateIOProcID(dev, tapeIO, NULL, &tape);
    AudioDeviceStart(dev, tape);
    OSStatus err = 0;
    atomic_store(&gGain, 0.1f);
    int rounds = atoi(getenv("WATCH")), seconds = atoi(getenv("LONG")), broken = 0, saves = 0;
    pid_t music = start(self, "440", NULL);
    printf("  需要看着：%d\n", needsWatching());

    double worst = 0, loudest = 0;
    for (int n = 0; n < rounds; n++) {
        if (tapStart(dev, &err)) { check(NO, @"启动", err); break; }
        usleep(500000);
        inspect(-1);
        int saved = 0;
        for (int i = 0; i < 7; i++) { saved += tick(dev); inspect(1); }
        if (saved || gOutage > 0.3) { broken++; saves += saved; printf("  第 %d 次：断了 %.1f 秒，重接 %d 次，最响 %.3f\n", n + 1, gOutage, saved, gPeak); }
        worst = fmax(worst, gOutage); loudest = fmax(loudest, gPeak);
        tapStop();
        usleep(400000);
    }
    printf("→ 接管 %d 次，断过 %d 次，共重接 %d 次\n", rounds, broken, saves);
    check(worst < 6.5, @"断了都能自己救回来，最久几秒", worst);
    check(loudest < 0.25, @"重接的时候没有漏出原来的大音量", loudest);

    if (needsWatching()) {
        // 故意弄断：让正在用的这套收不到音乐
        tapStart(dev, &err);
        tick(dev); tick(dev);
        AudioObjectPropertyAddress a = { kAudioHardwarePropertyTranslatePIDToProcessObject, kAudioObjectPropertyScopeGlobal, 0 };
        AudioObjectID p = 0;
        UInt32 size = sizeof p;
        AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, sizeof music, &music, &size, &p);
        tapLeaveAlone(@[ @(p) ]);
        gLeftAlone = nil;
        int tries = 0;
        while (tries < 8 && !tick(dev)) tries++;
        { double v = now(440); check(near(v, 0.1), @"故意弄断以后，自动接了回来", v); }
        tapStop();
    }
    kill(music, SIGKILL); waitpid(music, NULL, 0);

    // 一直在放“没有声音的声音”：不能没完没了地重接；等它真的出声，要马上听得到
    pid_t quiet = start(self, "0", NULL);
    tapStart(dev, &err);
    int again = 0;
    for (int i = 0; i < 40; i++) again += tick(dev);
    check(again <= 9, @"一直安静时，40 秒里只重接了几次", again);
    music = start(self, "440", NULL);
    for (int i = 0; i < 4; i++) tick(dev);
    { double v = now(440); check(near(v, 0.1), @"安静之后再放音乐，听得到", v); }

    inspect(-1);
    saves = 0;
    unsigned none = 0, torn = 0, all = 0;
    for (int i = 0; i < seconds; i++) {
        audio_engine *e = &gEngines[gUsing];
        unsigned a = e->none, b = e->torn, c = e->callbacks;
        BOOL swapped = tick(dev);
        saves += swapped; inspect(1);
        if (!swapped) { none += e->none - a; torn += e->torn - b; all += e->callbacks - c; }
        if (i % 30 == 29) { printf("    → 到 %d 秒：重接 %d 次，全空 %u，缺一截 %u，共 %u 段\n", i + 1, saves, none, torn, all); }
    }
    printf("→ 连续播放 %d 秒，重接 %d 次，最久断了 %.1f 秒，最响 %.3f\n", seconds, saves, gOutage, gPeak);
    check(gOutage < 10, @"连续播放时，断了也能救回来", gOutage);
    check(gPeak < 0.25, @"连续播放时，没有突然变响", gPeak);
    tapStop();
    kill(music, SIGKILL); kill(quiet, SIGKILL);
    printf(gFailed ? "有 %d 项没通过\n" : "全部通过\n", gFailed);
    return gFailed ? 1 : 0;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        setbuf(stdout, NULL);
        loadTCC();
        AudioDeviceID dev = findDevice(@"BlackHole");
        if (!dev) { printf("没有找到虚拟声卡\n"); return 2; }
        if (argc > 2) return play(getenv("ON") ? (AudioDeviceID)atoi(getenv("ON")) : dev, atof(argv[2]), argc > 3 ? @(argv[3]) : nil);

        setDefaults(dev);
        gRate = nominalRate(dev);
        printf("系统：%s，授权：%d，采样率：%.0f\n", NSProcessInfo.processInfo.operatingSystemVersionString.UTF8String, audioPermission(), gRate);
        AudioDeviceIOProcID tape;
        AudioDeviceCreateIOProcID(dev, tapeIO, NULL, &tape);
        AudioDeviceStart(dev, tape);
        if (getenv("WATCH")) return watchTest(dev, argv[0]);
        if (getenv("SPEECH")) return echoTest(dev, argv[0]);
        const char *self = argv[0], *voice = getenv("VOICE") ? "voice" : "mic";

        pid_t music = start(self, "440", NULL);
        describe("只放音乐的软件", music);
        double alone = 1;
        if (getenv("VOICE")) {
            pid_t c = start(self, "1000", voice);
            describe("用系统通话模式的软件", c);
            alone = now(1000);
            printf("  （参考）没有接管时，通话 %.3f，音乐 %.3f\n", alone, now(440));
            kill(c, SIGKILL); waitpid(c, NULL, 0);
            usleep(2000000);
        }
        { double v = now(440); check(near(v, 1), @"没有接管时，音乐是原来的响度", v); }

        OSStatus err = 0;
        atomic_store(&gGain, 0.1f);
        int step = tapStart(dev, &err);
        printf("  启动：步骤 %d，错误 %d，跳过 %u 个声道\n", step, (int)err, gEngines[gUsing].skip);
        if (step) { kill(music, SIGKILL); return 1; }
        usleep(800000);
        { double v = now(440); check(near(v, 0.1), @"接管后，音乐变成一成，没有混进原声", v); }
        check(callProcesses(dev).count == 0, @"只放音乐，不算通话", callProcesses(dev).count);

        pid_t call = start(self, "1000", voice);
        NSArray *who = callProcesses(dev);
        check(who.count >= 1, @"认出了通话软件", who.count);
        printf("  （参考）被接管时，通话 %.3f，音乐 %.3f\n", now(1000), now(440));

        unsigned before = atomic_load(&gHead);
        BOOL live = tapLeaveAlone(who);
        check(live, @"不用重新启动就能放过它", live);
        usleep(1200000);
        double music1 = now(440), low = gLow, high = gHigh, call1 = now(1000), low1 = gLow, high1 = gHigh;
        gLow = low; gHigh = high;
        if (getenv("VOICE")) check(music1 < 0.11, @"通话时，音乐没有变响（系统会自己压低它）", music1);
        else check(near(music1, 0.1), @"通话时，音乐仍然是一成", music1);
        gLow = low1; gHigh = high1;
        if (getenv("VOICE")) check(call1 > alone * 0.4, @"通话声音恢复到没装软件时的水平（系统会自己调）", call1);
        else check(near(call1, 1), @"通话声音和没装软件时一样响", call1);
        double peak = 0;
        for (unsigned at = before; at + 1200 < atomic_load(&gHead); at += 600) peak = fmax(peak, loudness(at, 1200, 440));
        check(peak < 0.2, @"切换的瞬间，音乐没有突然变响", peak);

        if (!getenv("VOICE")) {
            // 通话还在继续，用户调小音量或按了静音：通话声音要跟着变
            check(tapLeaveAlone(@[]), @"通话中途接回来", 1);
            { double v = now(1000); check(near(v, 0.1), @"通话中途调小，通话声音跟着变小", v); }
            atomic_store(&gGain, 0);
            { double v = now(1000); check(v < 0.001, @"通话中途静音，通话声音真的没有了", v); }
            { double v = now(440); check(v < 0.001, @"静音时，音乐也没有了", v); }
            atomic_store(&gGain, 0.1f);
            check(tapLeaveAlone(who), @"取消静音，再次放过", 1);
            { double v = now(1000); check(near(v, 1), @"取消静音后，通话声音恢复", v); }
        }

        kill(call, SIGKILL); waitpid(call, NULL, 0);
        usleep(1200000);
        check(callProcesses(dev).count == 0, @"挂断后，不再算通话", callProcesses(dev).count);
        check(tapLeaveAlone(@[]), @"恢复接管", 1);
        call = start(self, "1000", NULL);
        { double v = now(1000); check(near(v, 0.1), @"恢复后，新的声音也会被调小", v); }
        { double v = now(440); check(near(v, 0.1), @"恢复后，音乐仍然是一成", v); }
        unsigned c = tapCallbacks(); usleep(300000);
        check(tapCallbacks() > c, @"声音处理一直在工作", tapCallbacks() - c);

        describe("普通通话软件或刚才的第二个软件", call);
        pid_t other = start(self, "0", "tap");
        describe("另一个接管声音的软件", other);
        usleep(1000000);
        printf("  （参考）同时开着另一个接管声音的软件：音乐 %.3f，算作通话的有 %d 个\n", now(440), (int)callProcesses(dev).count);
        kill(other, SIGKILL); waitpid(other, NULL, 0);

        // 换到一台只有输出的声卡上，和真的显示器一样：均衡器之类不能被当成通话
        AudioDeviceID screen = outputOnly();
        if (screen) {
            char id[16];
            snprintf(id, sizeof id, "%u", screen);
            setenv("ON", id, 1);
            other = start(self, "0", "tap");
            describe("在只有输出的声卡上接管声音的软件", other);
            unsetenv("ON");
            AudioObjectPropertyAddress a = { kAudioHardwarePropertyTranslatePIDToProcessObject, kAudioObjectPropertyScopeGlobal, 0 };
            AudioObjectID p = 0;
            UInt32 size = sizeof p;
            AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, sizeof other, &other, &size, &p);
            if (!processValue(p, kAudioProcessPropertyIsRunningInput)) printf("  （参考）它没能启动，下面两项不算数\n");
            check(callProcesses(screen).count == 0, @"均衡器之类的软件，不算通话", callProcesses(screen).count);
            check(callProcesses(dev).count == 0, @"在别的设备上放声音，不算通话", callProcesses(dev).count);
            kill(other, SIGKILL); waitpid(other, NULL, 0);
        } else printf("  （参考）这台机器没有只带输出的声卡，跳过一项\n");

        tapStop();
        double after = 0;
        for (int i = 0; i < 3 && !near(after, 1); i++) after = now(440);
        check(near(after, 1), @"退出后，恢复原来的响度", after);
        kill(call, SIGKILL); kill(music, SIGKILL);
        printf(gFailed ? "有 %d 项没通过\n" : "全部通过\n", gFailed);
        return gFailed ? 1 : 0;
    }
}
