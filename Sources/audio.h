// 接过送往显示器的声音，在内存里调小后再播放。
//
// 有人用外放通话时，通话软件要拿“自己放出的声音”去抵消麦克风里的回音。我们接过去再放，声音就晚了一点、
// 也变小了，它可能抵消不干净；用系统通话模式的软件，还会让系统把我们放的声音压到几乎听不见。
// 所以可以把正在通话的软件排除在外，见下面的“通话”。
#pragma once
#import <AppKit/AppKit.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#include <dlfcn.h>
#include <stdatomic.h>
#include <time.h>
#include <unistd.h>
#include "core.h"

// ---------------------------------------------------------------- 先减弱、再送给显示器

// 查询和请求“系统音频录制”授权。没有授权时系统只会给出一片寂静，所以必须先确认再启动。
enum { PERM_GRANTED = 0, PERM_DENIED = 1, PERM_UNKNOWN = 2, PERM_UNAVAILABLE = 3 };
typedef int (*TCCPreflightFn)(CFStringRef, CFDictionaryRef);
typedef void (*TCCRequestFn)(CFStringRef, CFDictionaryRef, void (^)(BOOL));
static TCCPreflightFn tccPreflight;
static TCCRequestFn tccRequest;
#define AUDIO_SERVICE CFSTR("kTCCServiceAudioCapture")

static void loadTCC(void) {
    void *h = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_LAZY);
    if (!h) return;
    tccPreflight = (TCCPreflightFn)dlsym(h, "TCCAccessPreflight");
    tccRequest = (TCCRequestFn)dlsym(h, "TCCAccessRequest");
}

static int audioPermission(void) {
    if (!tccPreflight || !tccRequest) return PERM_UNAVAILABLE;
    int r = tccPreflight(AUDIO_SERVICE, NULL);
    return r == 0 ? PERM_GRANTED : r == 1 ? PERM_DENIED : PERM_UNKNOWN;
}

static _Atomic float gGain = 1.0f;       // 目标音量，界面线程写，音频线程读

// 一套正在工作的“接过来、调小、放出去”。平时只有一套；重新接管时会短暂地有两套，先接新的、再拆旧的
typedef struct {
    AudioObjectID device, tap, aggregate;
    AudioDeviceIOProcID proc;
    UInt32 skip;                         // 设备自己的输入声道数，接过来的声音排在它们后面
    float gain;                          // 只在音频线程上用
    _Atomic unsigned callbacks, none, torn;
    uint64_t started;
    _Atomic uint64_t heard;              // 最近一次收到完整声音的时间，0 是还没收到过
} audio_engine;

static uint64_t uptime(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static OSStatus gainIO(AudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *in,
                       const AudioTimeStamp *inTime, AudioBufferList *out, const AudioTimeStamp *outTime,
                       void *info) {
    audio_engine *e = info;
    float target = atomic_load_explicit(&gGain, memory_order_relaxed);
    render_gain(in, e->skip, out, e->gain, target);
    e->gain = target;
    int st = sound_state(in, e->skip);
    if (st == SOUND_NONE) e->none++;
    if (st == SOUND_TORN) e->torn++;
    if (st == SOUND_WHOLE) atomic_store_explicit(&e->heard, uptime(), memory_order_relaxed);
    atomic_fetch_add_explicit(&e->callbacks, 1, memory_order_relaxed);
    return noErr;
}

static OSStatus silentIO(AudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *in,
                         const AudioTimeStamp *inTime, AudioBufferList *out, const AudioTimeStamp *outTime,
                         void *info) {
    for (UInt32 b = 0; b < out->mNumberBuffers; b++)
        if (out->mBuffers[b].mData) memset(out->mBuffers[b].mData, 0, out->mBuffers[b].mDataByteSize);
    return noErr;
}

// 下面这些只在 gAudioQueue 上使用
static dispatch_queue_t gAudioQueue;
static audio_engine gEngines[2];
static int gUsing;                       // 正在用的是哪一套

static UInt32 streamBytes(AudioObjectID dev, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress a = { kAudioDevicePropertyStreams, scope, 0 };
    UInt32 size = 0;
    return AudioObjectGetPropertyDataSize(dev, &a, 0, NULL, &size) == noErr ? size : 0;
}

static UInt32 inputChannels(AudioObjectID dev) {
    AudioObjectPropertyAddress a = { kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput, 0 };
    UInt32 size = 0, n = 0;
    if (AudioObjectGetPropertyDataSize(dev, &a, 0, NULL, &size) != noErr || !size) return 0;
    AudioBufferList *list = calloc(1, size);
    if (AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, list) == noErr) n = channel_count(list);
    free(list);
    return n;
}

static AudioObjectID ownProcess(void) {
    pid_t pid = getpid();
    AudioObjectID obj = kAudioObjectUnknown;
    UInt32 size = sizeof obj;
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyTranslatePIDToProcessObject,
                                     kAudioObjectPropertyScopeGlobal, 0 };
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, sizeof pid, &pid, &size, &obj);
    return obj;
}

// ---- 通话
// 判断方法：同一个软件既在用麦克风、又在往这台显示器放声音。只听写（只用麦克风）、只放歌、
// 或者戴着耳机通话（声音不走显示器）的都不算。

static UInt32 processValue(AudioObjectID p, AudioObjectPropertySelector what) {
    UInt32 v = 0, size = sizeof v;
    AudioObjectPropertyAddress a = { what, kAudioObjectPropertyScopeGlobal, 0 };
    return AudioObjectGetPropertyData(p, &a, 0, NULL, &size, &v) == noErr ? v : 0;
}

// 这个进程正在用的设备里，有没有真的能录音的（want 为 0 时），或者有没有 want 这一台。
// 均衡器之类的软件也会“录音”，但录的是别的软件的声音，它名下没有带输入的设备，靠这一点和通话软件区分
static BOOL usesDevice(AudioObjectID p, AudioObjectPropertyScope scope, AudioDeviceID want) {
    AudioObjectPropertyAddress a = { kAudioProcessPropertyDevices, scope, 0 };
    AudioDeviceID list[32];
    UInt32 size = sizeof list;
    if (AudioObjectGetPropertyData(p, &a, 0, NULL, &size, list) != noErr) return YES;     // 问不到，就按在用算；名单是空的，就是真的没有
    for (UInt32 i = 0; i < size / sizeof *list; i++)
        if (want ? list[i] == want : inputChannels(list[i]) > 0) return YES;
    return NO;
}

// 浏览器这类软件由好几个进程组成，找到它们共同归属的那个软件
static pid_t ownerOf(pid_t pid) {
    static pid_t (*responsible)(pid_t);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        responsible = (pid_t (*)(pid_t))dlsym(RTLD_DEFAULT, "responsibility_get_pid_responsible_for_pid");
    });
    pid_t owner = responsible ? responsible(pid) : pid;
    return owner > 0 ? owner : pid;
}

// 返回正在用 dev 外放通话的那些进程，按编号从小到大；*playing 是正在往 dev 放声音的所有进程（不算我们自己）
static NSArray<NSNumber *> *scanProcesses(AudioDeviceID dev, NSArray<NSNumber *> **playing) {
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal, 0 };
    UInt32 size = 0;
    if (playing) *playing = @[];
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &a, 0, NULL, &size) != noErr || !size) return @[];
    AudioObjectID *list = calloc(1, size);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &size, list) != noErr) size = 0;
    int n = (int)(size / sizeof *list);
    audio_process *all = calloc((size_t)n + 1, sizeof *all);
    for (int i = 0; i < n; i++) {
        pid_t pid = (pid_t)processValue(list[i], kAudioProcessPropertyPID);
        BOOL mic = processValue(list[i], kAudioProcessPropertyIsRunningInput) && usesDevice(list[i], kAudioObjectPropertyScopeInput, 0);
        BOOL sounding = processValue(list[i], kAudioProcessPropertyIsRunningOutput) && usesDevice(list[i], kAudioObjectPropertyScopeOutput, dev);
        all[i] = (audio_process){ pid ? ownerOf(pid) : 0, mic, sounding, 0 };
    }
    mark_calls(all, n, ownerOf(getpid()));
    NSMutableArray *found = [NSMutableArray array], *others = [NSMutableArray array];
    for (int i = 0; i < n; i++) {
        if (all[i].in_call) [found addObject:@(list[i])];
        if (all[i].playing && all[i].owner != ownerOf(getpid())) [others addObject:@(list[i])];
    }
    free(all);
    free(list);
    if (playing) *playing = [others sortedArrayUsingSelector:@selector(compare:)];
    return [found sortedArrayUsingSelector:@selector(compare:)];
}

static NSArray<NSNumber *> *callProcesses(AudioDeviceID dev) { return scanProcesses(dev, NULL); }

static AudioObjectID gMe;                       // 我们自己，永远排除
static NSArray<NSNumber *> *gLeftAlone;         // 正在通话、不去动它声音的进程

static NSArray<NSNumber *> *excluded(void) {
    NSMutableArray *list = [@[ @(gMe) ] mutableCopy];
    for (NSNumber *p in gLeftAlone)             // 已经退出的软件不能再写进去，否则系统会拒绝
        if (processValue(p.unsignedIntValue, kAudioProcessPropertyPID)) [list addObject:p];
    return list;
}

static void engineStop(audio_engine *e) {
    if (e->proc) {
        AudioDeviceStop(e->aggregate, e->proc);
        AudioDeviceDestroyIOProcID(e->aggregate, e->proc);
        e->proc = NULL;
    }
    if (e->aggregate) { AudioHardwareDestroyAggregateDevice(e->aggregate); e->aggregate = 0; }
    if (e->tap) { AudioHardwareDestroyProcessTap(e->tap); e->tap = 0; }
}

static void tapStop(void) {
    engineStop(&gEngines[0]);
    engineStop(&gEngines[1]);
}

static unsigned tapCallbacks(void) { return atomic_load(&gEngines[gUsing].callbacks); }

// 成功返回 0；失败返回出错的步骤编号，并把系统错误码放进 *err
static int engineStart(audio_engine *e, AudioDeviceID dev, OSStatus *err) {
    *err = noErr;
    e->device = dev;
    CFStringRef uidRef = NULL;
    UInt32 size = sizeof uidRef;
    AudioObjectPropertyAddress a = { kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal, 0 };
    *err = AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, &uidRef);
    if (*err != noErr || !uidRef) return 1;
    NSString *uid = CFBridgingRelease(uidRef);

    // 必须把自己排除在外，否则会把自己放出的声音再收回来
    AudioObjectID me = ownProcess();
    if (!me) {
        AudioDeviceIOProcID warm = NULL;
        if (AudioDeviceCreateIOProcID(dev, silentIO, NULL, &warm) == noErr) {
            AudioDeviceStart(dev, warm);
            for (int i = 0; i < 20 && !me; i++) { usleep(50000); me = ownProcess(); }
            AudioDeviceStop(dev, warm);
            AudioDeviceDestroyIOProcID(dev, warm);
        }
    }
    if (!me) return 2;
    gMe = me;

    // 只接管送往显示器的声音，耳机、音箱等其他设备不受影响
    CATapDescription *desc = [[CATapDescription alloc] initExcludingProcesses:excluded()
                                                                 andDeviceUID:uid withStream:0];
    desc.name = @"MonitorVolume";
    [desc setPrivate:YES];
    desc.muteBehavior = CATapMutedWhenTapped;
    *err = AudioHardwareCreateProcessTap(desc, &e->tap);
    if (*err != noErr || !e->tap) return 3;

    AudioStreamBasicDescription fmt = { 0 };
    size = sizeof fmt;
    a.mSelector = kAudioTapPropertyFormat;
    *err = AudioObjectGetPropertyData(e->tap, &a, 0, NULL, &size, &fmt);
    if (*err != noErr || fmt.mFormatID != kAudioFormatLinearPCM ||
        !(fmt.mFormatFlags & kAudioFormatFlagIsFloat) || fmt.mBitsPerChannel != 32) return 4;

    NSDictionary *device = @{
        @(kAudioAggregateDeviceNameKey): @"MonitorVolume",
        @(kAudioAggregateDeviceUIDKey): NSUUID.UUID.UUIDString,
        @(kAudioAggregateDeviceMainSubDeviceKey): uid,
        @(kAudioAggregateDeviceIsPrivateKey): @YES,
        @(kAudioAggregateDeviceIsStackedKey): @NO,
        @(kAudioAggregateDeviceTapAutoStartKey): @NO,      // 设为 YES 会卡住其他 App 打开麦克风
        @(kAudioAggregateDeviceSubDeviceListKey): @[ @{ @(kAudioSubDeviceUIDKey): uid } ],
        @(kAudioAggregateDeviceTapListKey): @[ @{ @(kAudioSubTapUIDKey): desc.UUID.UUIDString,
                                                  @(kAudioSubTapDriftCompensationKey): @YES,
                                                  @(kAudioSubTapExtraInputLatencyKey): @(getenv("LAT") ? atoi(getenv("LAT")) : 0) } ],
    };
    *err = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)device, &e->aggregate);
    if (*err != noErr || !e->aggregate) return 5;
    for (int i = 0; i < 20; i++) {
        if (streamBytes(e->aggregate, kAudioObjectPropertyScopeInput) &&
            streamBytes(e->aggregate, kAudioObjectPropertyScopeOutput)) break;
        usleep(50000);
    }

    UInt32 inputs = inputChannels(e->aggregate);
    e->skip = inputs > fmt.mChannelsPerFrame ? inputs - fmt.mChannelsPerFrame : 0;

    if (getenv("BUF")) {
        AudioObjectPropertyAddress q = { kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, 0 };
        UInt32 want = (UInt32)atoi(getenv("BUF"));
        OSStatus r = AudioObjectSetPropertyData(e->aggregate, &q, 0, NULL, sizeof want, &want);
        if (r) printf("  设不了缓冲 %d\n", (int)r);
    }
    e->none = e->torn = 0;
    e->gain = 0.0f;
    atomic_store(&e->callbacks, 0);
    atomic_store(&e->heard, 0);
    e->started = uptime();
    *err = AudioDeviceCreateIOProcID(e->aggregate, gainIO, e, &e->proc);
    if (*err != noErr || !e->proc) return 6;
    *err = AudioDeviceStart(e->aggregate, e->proc);
    if (*err != noErr) return 7;
    for (int i = 0; i < 40; i++) {
        if (atomic_load(&e->callbacks) > 2) return 0;
        usleep(50000);
    }
    return 8;           // 启动了却没有动静：宁可退回原来的方式，也不能让你听不到声音
}

static int tapStart(AudioDeviceID dev, OSStatus *err) {
    gUsing = 0;
    return engineStart(&gEngines[0], dev, err);
}

// ---- 自动救回
// macOS 26 有个毛病：接管一段时间后，系统送来的声音会突然全是空白，或者每一小段都缺一截，而原来的声音仍被静音，
// 于是什么都听不到，或者沙沙响。只有整个拆掉重建才会好。所以每秒看一次：有软件在放声音、我们却收不到完整的，就重新接一次。
// 先接新的再拆旧的，这样原来的声音一直是静音的，不会突然冒出一声大的

static BOOL needsWatching(void) {               // 旧系统没有这个毛病（用旧工具编译的软件看到的 26 是 16）
    static BOOL yes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ yes = [NSProcessInfo.processInfo isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion){ 16, 0, 0 }]; });
    return yes;
}

static int gTries;                              // 这段安静里已经重接过几次
static uint64_t gTriedAt;
static NSArray<NSNumber *> *gPlaying;

// playing 是正在往 dev 放声音的进程；touched 表示用户刚调过音量，马上再试。返回 YES 表示重新接了一次
static BOOL tapWatch(AudioDeviceID dev, NSArray<NSNumber *> *playing, BOOL touched) {
    audio_engine *old = &gEngines[gUsing], *fresh = &gEngines[1 - gUsing];
    if (!old->proc || old->device != dev || !needsWatching()) return NO;
    NSMutableArray *ours = [playing mutableCopy];
    [ours removeObjectsInArray:gLeftAlone ?: @[]];          // 放过的通话软件，本来就收不到
    uint64_t now = uptime(), heard = atomic_load(&old->heard), last = heard ?: old->started;
    double quiet = now > last ? (now - last) / 1e9 : 0;
    if (touched || ![ours isEqual:gPlaying ?: @[]]) {       // 情况变了，从头算起
        gPlaying = ours;
        gTries = 0;
        gTriedAt = now;
    }
    if (heard && quiet < QUIET_LIMIT) {                     // 刚刚还有声音，一切正常
        gTries = 0;
        gTriedAt = heard;
    }
    if (!should_reconnect(quiet, ours.count > 0, (now - gTriedAt) / 1e9, gTries)) return NO;
    OSStatus err = noErr;
    if (engineStart(fresh, dev, &err) == 0) {
        gUsing = 1 - gUsing;
        engineStop(old);
    } else {
        engineStop(fresh);                                  // 接不上就先用着旧的，过一会儿再试
    }
    gTries++;
    gTriedAt = uptime();
    return YES;
}

// 换一批不去动的进程。直接改正在工作的设置，其他声音不会中断；改不了就返回 NO，由调用的人重新启动
static BOOL tapLeaveAlone(NSArray<NSNumber *> *processes) {
    gLeftAlone = processes;
    AudioObjectID tap = gEngines[gUsing].tap;
    if (!tap) return YES;
    AudioObjectPropertyAddress a = { kAudioTapPropertyDescription, kAudioObjectPropertyScopeGlobal, 0 };
    CFTypeRef ref = NULL;
    UInt32 size = sizeof ref;
    if (AudioObjectGetPropertyData(tap, &a, 0, NULL, &size, &ref) != noErr || !ref) return NO;
    CATapDescription *desc = CFBridgingRelease(ref);
    desc.processes = excluded();
    ref = (__bridge CFTypeRef)desc;
    return AudioObjectSetPropertyData(tap, &a, 0, NULL, sizeof ref, &ref) == noErr;
}

static double nominalRate(AudioDeviceID dev) {
    Float64 rate = 0;
    UInt32 size = sizeof rate;
    AudioObjectPropertyAddress a = { kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, 0 };
    AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, &rate);
    return rate;
}
