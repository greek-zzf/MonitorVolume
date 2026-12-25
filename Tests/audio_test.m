// 真的放声音来测：需要一块虚拟声卡（BlackHole，它会把放出去的声音原样送回来），只在自动测试里用。
//
//   audio_test                          跑全部检查
//   audio_test play <频率> [mic|voice]  扮演一个软件：放一个音；mic 同时用麦克风，voice 用系统的通话模式
#include "../Sources/audio.h"
#import <AudioToolbox/AudioToolbox.h>
#include <signal.h>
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
        if (getenv("LIST")) printf("  设备 %u：%s\n", list[i], s.UTF8String);
        if ([s containsString:want]) hit = list[i];
    }
    free(list);
    return hit;
}

// ---- 扮演一个软件
static double gFreq, gPhase, gRate;
static float nextSample(void) {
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
static OSStatus voiceIn(void *ref, AudioUnitRenderActionFlags *fl, const AudioTimeStamp *t, UInt32 bus, UInt32 frames, AudioBufferList *io) {
    static float buf[8192];
    AudioBufferList l = { 1, { { 1, frames * 4, buf } } };
    return AudioUnitRender(gUnit, fl, t, 1, frames, &l);
}

static int play(AudioDeviceID dev, double freq, NSString *mode) {
    gFreq = freq; gRate = nominalRate(dev);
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
    } else {
        AudioDeviceIOProcID p, m;
        AudioDeviceCreateIOProcID(dev, playIO, NULL, &p);
        AudioDeviceStart(dev, p);
        if (mode) { AudioDeviceCreateIOProcID(dev, micIO, NULL, &m); AudioDeviceStart(dev, m); }
    }
    for (;;) pause();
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
static double now(double freq) { unsigned n = 9600; return loudness(atomic_load(&gHead) - n, n, freq); }

static int gFailed;
static void check(BOOL ok, NSString *what, double value) {
    printf("  %s %s（%.3f）\n", ok ? "✓" : "✗", what.UTF8String, value);
    if (!ok) gFailed++;
}
static BOOL near(double v, double want) { return fabs(v - want) < 0.03 + want * 0.08; }

static pid_t start(const char *self, const char *freq, const char *mode) {
    pid_t pid = fork();
    if (!pid) { execl(self, self, "play", freq, mode, NULL); _exit(9); }
    usleep(1500000);
    return pid;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        setbuf(stdout, NULL);
        loadTCC();
        AudioDeviceID dev = findDevice(@"BlackHole");
        if (!dev) { printf("没有找到虚拟声卡\n"); return 2; }
        if (argc > 2) return play(dev, atof(argv[2]), argc > 3 ? @(argv[3]) : nil);

        gRate = nominalRate(dev);
        printf("系统：%s，授权：%d，采样率：%.0f\n", NSProcessInfo.processInfo.operatingSystemVersionString.UTF8String, audioPermission(), gRate);
        AudioDeviceIOProcID tape;
        AudioDeviceCreateIOProcID(dev, tapeIO, NULL, &tape);
        AudioDeviceStart(dev, tape);
        const char *self = argv[0], *voice = getenv("VOICE") ? "voice" : "mic";

        pid_t music = start(self, "440", NULL);
        check(near(now(440), 1), @"没有接管时，音乐是原来的响度", now(440));

        OSStatus err = 0;
        atomic_store(&gGain, 0.1f);
        int step = tapStart(dev, &err);
        printf("  启动：步骤 %d，错误 %d，跳过 %u 个声道\n", step, (int)err, gSkip);
        if (step) { kill(music, SIGKILL); return 1; }
        usleep(800000);
        check(near(now(440), 0.1), @"接管后，音乐变成一成，没有混进原声", now(440));
        check(callProcesses(NULL).count == 0, @"只放音乐，不算通话", callProcesses(NULL).count);

        pid_t call = start(self, "1000", voice), app = 0;
        NSArray *who = callProcesses(&app);
        check(who.count >= 1, @"认出了通话软件", who.count);
        printf("  归属 %d，扮演通话的进程 %d；现在通话 %.3f，音乐 %.3f\n", app, call, now(1000), now(440));

        unsigned before = atomic_load(&gHead);
        BOOL live = tapLeaveAlone(who);
        check(live, @"不用重新启动就能放过它", live);
        usleep(1200000);
        double music1 = now(440), call1 = now(1000);
        check(near(music1, 0.1), @"通话时，音乐仍然是一成", music1);
        check(getenv("VOICE") ? call1 > 0.3 : near(call1, 1), @"通话声音不再经过我们", call1);
        double peak = 0;
        for (unsigned at = before; at + 1200 < atomic_load(&gHead); at += 600) peak = fmax(peak, loudness(at, 1200, 440));
        check(peak < 0.2, @"切换的瞬间，音乐没有突然变响", peak);

        kill(call, SIGKILL); waitpid(call, NULL, 0);
        usleep(1200000);
        check(callProcesses(NULL).count == 0, @"挂断后，不再算通话", callProcesses(NULL).count);
        check(tapLeaveAlone(@[]), @"恢复接管", 1);
        call = start(self, "1000", NULL);
        check(near(now(1000), 0.1), @"恢复后，新的声音也会被调小", now(1000));
        check(near(now(440), 0.1), @"恢复后，音乐仍然是一成", now(440));
        unsigned c = atomic_load(&gCallbacks); usleep(300000);
        check(atomic_load(&gCallbacks) > c, @"声音处理一直在工作", atomic_load(&gCallbacks) - c);

        tapStop();
        usleep(800000);
        check(near(now(440), 1), @"退出后，恢复原来的响度", now(440));
        kill(call, SIGKILL); kill(music, SIGKILL);
        printf(gFailed ? "有 %d 项没通过\n" : "全部通过\n", gFailed);
        return gFailed ? 1 : 0;
    }
}
