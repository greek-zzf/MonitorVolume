// 菜单栏音量工具：用滑块和键盘音量键控制外接显示器的音量。
//
// 工作方式
//   1. 通过 DDC/CI 给显示器发音量指令（只写音量这一项，不动其他设置）。
//   2. “低音量细调”用 Core Audio 的 process tap 接过送往显示器的声音，在内存里调小后再播放，
//      解决有些显示器 1%–5% 就已经很响的问题。声音不录制、不保存、不上传，程序不联网。
//
#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <IOKit/IOKitLib.h>
#import <QuartzCore/QuartzCore.h>
#import <ServiceManagement/ServiceManagement.h>
#include <dlfcn.h>
#include <signal.h>
#include <stdatomic.h>
#include <sys/sysctl.h>
#include "core.h"
#include "ui.h"

// ---------------------------------------------------------------- 找显示器

// macOS 没有公开的 DDC 接口，这几个函数是系统自带但未写进文档的，所以运行时再查找。
typedef CFTypeRef (*AVCreateFn)(CFAllocatorRef, io_service_t);
typedef IOReturn (*AVI2CFn)(CFTypeRef, uint32_t, uint32_t, void *, uint32_t);
static AVCreateFn avCreate;
static AVI2CFn avRead, avWrite;

static int busRead(void *s, uint32_t chip, uint32_t off, void *buf, uint32_t len) {
    return (int)avRead((CFTypeRef)s, chip, off, buf, len);
}
static int busWrite(void *s, uint32_t chip, uint32_t off, void *buf, uint32_t len) {
    return (int)avWrite((CFTypeRef)s, chip, off, buf, len);
}

static BOOL loadPrivateAPI(void) {
    dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY | RTLD_GLOBAL);
    dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY | RTLD_GLOBAL);
    avCreate = (AVCreateFn)dlsym(RTLD_DEFAULT, "IOAVServiceCreateWithService");
    avRead   = (AVI2CFn)dlsym(RTLD_DEFAULT, "IOAVServiceReadI2C");
    avWrite  = (AVI2CFn)dlsym(RTLD_DEFAULT, "IOAVServiceWriteI2C");
    return avCreate && avRead && avWrite;
}

// 下面这些变量只在 gQueue 上读写
static dispatch_queue_t gQueue;
static CFTypeRef gService;
static ddc_bus gBus;
static int gMax = 100;
static NSString *gName;
static NSString *gWanted;             // 正在播放声音的显示器叫什么，有多台时靠它挑选

static BOOL propertyEquals(io_registry_entry_t entry, CFStringRef key, NSString *want) {
    id value = CFBridgingRelease(IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0));
    return [value isKindOfClass:[NSString class]] && [value isEqualToString:want];
}

static BOOL findMonitor(void) {
    if (gService) { CFRelease(gService); gService = NULL; }
    gName = nil;

    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(0, IOServiceMatching("DCPAVServiceProxy"), &it) != KERN_SUCCESS) return NO;

    int bestScore = 0, candidates = 0;
    io_service_t proxy;
    while ((proxy = IOIteratorNext(it))) {
        CFTypeRef service = propertyEquals(proxy, CFSTR("Location"), @"External")
                          ? avCreate(kCFAllocatorDefault, proxy) : NULL;
        if (service) {
            candidates++;
            // M1 和基础版 M2 的 HDMI 口经过一颗转换芯片，要换一个地址
            uint32_t chip = 0x37;
            io_registry_entry_t parent = 0;
            if (IORegistryEntryGetParentEntry(proxy, kIOServicePlane, &parent) == KERN_SUCCESS) {
                if (propertyEquals(parent, CFSTR("EPICProviderClass"), @"AppleDCPMCDP29XX")) chip = 0xB7;
                IOObjectRelease(parent);
            }

            uint8_t edid[128] = { 0 };
            NSString *name = @"外接显示器";
            int score = 1;
            if (avRead(service, 0x50, 0, edid, sizeof edid) == kIOReturnSuccess && edid_valid(edid)) {
                char text[14];
                edid_name(edid, text);
                if (text[0]) name = [NSString stringWithUTF8String:text];
                if (gWanted.length && text[0]) {
                    if ([name isEqualToString:gWanted]) score = 3;
                    else if ([name containsString:gWanted] || [gWanted containsString:name]) score = 2;
                }
            }
            if (score > bestScore) {
                bestScore = score;
                if (gService) CFRelease(gService);
                gService = service;
                service = NULL;
                gBus = (ddc_bus){ busRead, busWrite, (void *)gService, chip };
                gName = name;
            }
            if (service) CFRelease(service);
        }
        IOObjectRelease(proxy);
    }
    IOObjectRelease(it);
    // 有好几台显示器、却没有一台对得上正在播放声音的那台，宁可算没找到，也不能去调别的显示器
    if (gService && gWanted.length && bestScore < 2 && candidates > 1) {
        CFRelease(gService);
        gService = NULL;
        gName = nil;
    }
    return gService != NULL;
}

static int readVolume(int *percent) {
    int cur = 0, max = 0;
    int r = ddc_get(&gBus, VCP_VOLUME, &cur, &max);
    if (r == DDC_OK) {
        gMax = max > 0 ? max : 100;
        *percent = raw_to_percent(cur, gMax);
    }
    return r;
}

static BOOL writeVolume(int percent) {
    for (int attempt = 0; attempt < 2; attempt++) {
        if ((!gService || attempt) && !findMonitor()) return NO;
        if (ddc_set(&gBus, VCP_VOLUME, percent_to_raw(percent, gMax)) == DDC_OK) return YES;
    }
    return NO;
}

// ---------------------------------------------------------------- 当前声音输出

static AudioDeviceID defaultOutput(void) {
    AudioDeviceID dev = kAudioObjectUnknown;
    UInt32 size = sizeof dev;
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyDefaultOutputDevice,
                                     kAudioObjectPropertyScopeGlobal, 0 };
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &size, &dev);
    return dev;
}

static BOOL outputIsMonitor(void) {
    AudioDeviceID dev = defaultOutput();
    UInt32 transport = 0, size = sizeof transport;
    AudioObjectPropertyAddress a = { kAudioDevicePropertyTransportType,
                                     kAudioObjectPropertyScopeGlobal, 0 };
    if (dev == kAudioObjectUnknown ||
        AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, &transport) != noErr) return NO;
    return transport == kAudioDeviceTransportTypeHDMI || transport == kAudioDeviceTransportTypeDisplayPort;
}

static NSString *outputName(void) {
    CFStringRef name = NULL;
    UInt32 size = sizeof name;
    AudioObjectPropertyAddress a = { kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, 0 };
    if (AudioObjectGetPropertyData(defaultOutput(), &a, 0, NULL, &size, &name) != noErr || !name) return @"未知";
    return CFBridgingRelease(name);
}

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
static float gCurrentGain;               // 只在音频线程上用
static _Atomic unsigned gCallbacks;

static OSStatus gainIO(AudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *in,
                       const AudioTimeStamp *inTime, AudioBufferList *out, const AudioTimeStamp *outTime,
                       void *info) {
    float target = atomic_load_explicit(&gGain, memory_order_relaxed);
    render_gain(in, out, gCurrentGain, target);
    gCurrentGain = target;
    atomic_fetch_add_explicit(&gCallbacks, 1, memory_order_relaxed);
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
static AudioObjectID gTapID, gAggregate;
static AudioDeviceIOProcID gProc;

static UInt32 streamBytes(AudioObjectID dev, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress a = { kAudioDevicePropertyStreams, scope, 0 };
    UInt32 size = 0;
    return AudioObjectGetPropertyDataSize(dev, &a, 0, NULL, &size) == noErr ? size : 0;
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

static void tapStop(void) {
    if (gProc) {
        AudioDeviceStop(gAggregate, gProc);
        AudioDeviceDestroyIOProcID(gAggregate, gProc);
        gProc = NULL;
    }
    if (gAggregate) { AudioHardwareDestroyAggregateDevice(gAggregate); gAggregate = 0; }
    if (gTapID) { AudioHardwareDestroyProcessTap(gTapID); gTapID = 0; }
}

// 成功返回 0；失败返回出错的步骤编号，并把系统错误码放进 *err
static int tapStart(AudioDeviceID dev, OSStatus *err) {
    *err = noErr;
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

    // 只接管送往显示器的声音，耳机、音箱等其他设备不受影响
    CATapDescription *desc = [[CATapDescription alloc] initExcludingProcesses:@[ @(me) ]
                                                                 andDeviceUID:uid withStream:0];
    desc.name = @"MonitorVolume";
    [desc setPrivate:YES];
    desc.muteBehavior = CATapMutedWhenTapped;
    *err = AudioHardwareCreateProcessTap(desc, &gTapID);
    if (*err != noErr || !gTapID) return 3;

    AudioStreamBasicDescription fmt = { 0 };
    size = sizeof fmt;
    a.mSelector = kAudioTapPropertyFormat;
    *err = AudioObjectGetPropertyData(gTapID, &a, 0, NULL, &size, &fmt);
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
                                                  @(kAudioSubTapDriftCompensationKey): @YES } ],
    };
    *err = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)device, &gAggregate);
    if (*err != noErr || !gAggregate) return 5;
    for (int i = 0; i < 20; i++) {
        if (streamBytes(gAggregate, kAudioObjectPropertyScopeInput) &&
            streamBytes(gAggregate, kAudioObjectPropertyScopeOutput)) break;
        usleep(50000);
    }

    gCurrentGain = 0.0f;
    atomic_store(&gCallbacks, 0);
    *err = AudioDeviceCreateIOProcID(gAggregate, gainIO, NULL, &gProc);
    if (*err != noErr || !gProc) return 6;
    *err = AudioDeviceStart(gAggregate, gProc);
    if (*err != noErr) return 7;
    for (int i = 0; i < 40; i++) {
        if (atomic_load(&gCallbacks) > 2) return 0;
        usleep(50000);
    }
    return 8;           // 启动了却没有动静：宁可退回原来的方式，也不能让你听不到声音
}

static double nominalRate(AudioDeviceID dev) {
    Float64 rate = 0;
    UInt32 size = sizeof rate;
    AudioObjectPropertyAddress a = { kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, 0 };
    AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, &rate);
    return rate;
}

// ---------------------------------------------------------------- 自检

static int diagnose(void) {
    char chip[128] = "未知";
    size_t len = sizeof chip;
    sysctlbyname("machdep.cpu.brand_string", chip, &len, NULL, 0);
    printf("  芯片：%s\n", chip);
    printf("  系统：%s\n", NSProcessInfo.processInfo.operatingSystemVersionString.UTF8String);
    printf("  声音输出：%s%s\n", outputName().UTF8String, outputIsMonitor() ? "（显示器）" : "（不是显示器）");
    if (outputIsMonitor()) gWanted = outputName();
    if (!findMonitor()) {
        printf("  显示器：没有找到\n");
        return 2;
    }
    printf("  显示器：%s（地址 0x%02X）\n", gName.UTF8String, gBus.chip);

    int percent = 0;
    int r = readVolume(&percent);
    if (r == DDC_OK) {
        BOOL ok = writeVolume(percent);     // 把读到的值原样写回，不改变音量
        printf("  读取音量：成功，当前 %d%%\n  发送音量：%s\n", percent, ok ? "成功" : "失败");
        return ok ? 0 : 3;
    }
    printf("  读取音量：%s\n", r == DDC_UNSUPPORTED ? "显示器说不支持音量指令" :
                              r == DDC_IO_ERROR   ? "指令发不出去" : "显示器没有回应");
    return r == DDC_UNSUPPORTED ? 4 : 5;
}

// ---------------------------------------------------------------- 菜单栏程序

static NSString *const kSavedVolume = @"volume";          // 普通模式
static NSString *const kSoftVolume = @"softVolume";       // 低音量细调模式
static NSString *const kFineOff = @"fineControlOff";
static NSString *const kFloor = @"hardwareFloor";
static NSString *const kSetupDone = @"setupDone";
static NSString *const kAskedKeys = @"askedAccessibility";
static NSString *const kDragLearned = @"dragLearned";
static NSString *const kMacVolume = @"macOnlyVolume";      // “只在 Mac 里调”模式
// 下面三个是显示器名单，按声音输出的名字记
static NSString *const kListeners = @"monitorsThatListen";  // 确认听指令的，偶尔没回应也不换模式
static NSString *const kDeaf = @"monitorsThatDoNot";        // 确认不听指令的，开机后直接用 Mac 调
static NSString *const kMacOnly = @"monitorsMacOnly";       // 用户自己选了“只在 Mac 里调”的
static NSString *const kSkipKeys = @"skipKeys";           // 用户选了“先跳过”，不再提醒启用音量键

enum { STEP_MONITOR = 0, STEP_AUDIO, STEP_KEYS, STEP_DONE };

static NSString *appName(void) {
    return [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleName"] ?: @"MonitorVolume";
}
static _Atomic int gTarget = -1;

static CGEventRef onSystemKey(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *info);

@interface MVApp : NSObject <NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate>
- (void)writeSnapshotsTo:(NSString *)folder;
@end

@implementation MVApp {
    NSStatusItem *_item;
    NSMenu *_moreMenu;

    // 点图标弹出的面板
    NSPopover *_panel;
    NSTimeInterval _panelClosedAt;
    MVCanvas *_panelView, *_panelFoot;
    MVDots *_dots;
    NSTextField *_nameLabel, *_moodLabel, *_dragHint, *_noticeText, *_fineTitle, *_fineNote;
    NSMenuItem *_macOnlyItem;
    BOOL _noticeOpensSound;
    BOOL _dragLearned;          // 拖过一次以后，就不再提示
    MVCanvas *_notice;
    MVButton *_noticeButton, *_muteButton;
    MVSwitch *_fineSwitch;

    // 设置窗口：左边用点阵显示还剩几步，右边只讲现在要做的一件事
    NSWindow *_window;
    MVDots *_stepDots;
    NSTextField *_stepLeft, *_headline, *_detail, *_conflict;
    MVButton *_primary, *_secondary;
    MVCanvas *_options;
    MVSwitch *_loginSwitch;
    NSMutableArray<MVButton *> *_loudness;
    NSTextField *_loudnessTitle, *_macNote;
    int _step;                  // 现在要做的是哪一步，见 STEP_…

    // 按音量键时的提示
    NSPanel *_hud;
    MVDots *_hudDots;

    NSTimer *_permissionTimer;
    CFMachPortRef _tap;
    int _volume;                // 滑块上的数字
    int _hw;                    // 最近一次发给显示器或从显示器读到的音量，-1 表示不知道
    int _beforeMute;
    BOOL _connected, _outputIsMonitor, _screensAsleep;
    BOOL _soft;                 // Mac 正在减弱声音
    BOOL _modeChanged;          // 刚换过方式，声音处理要重新启动
    BOOL _macOnly;              // 显示器不听指令，音量完全由 Mac 来调
    int _failures;              // 连续多少次没能和显示器说上话
    NSString *_outputLabel;     // 当前声音输出的名字
    unsigned _lastCallbacks;
    BOOL _tapWanted;
    AudioDeviceID _output;
    double _tapRate;
    int _perm;                  // “系统音频录制”授权的最近状态
    NSString *_tapError;
    BOOL _found;
    int _reply;                 // 显示器对“读取音量”的回应，见 DDC_OK 等
    NSString *_name;
    NSUInteger _edits, _hudToken, _tapGeneration;
    BOOL _sampling;             // 正在生成界面截图，状态是假的
}

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    if ([self mustMoveToApplications]) return;

    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSNumber *saved = [defaults objectForKey:kSavedVolume];
    _volume = saved ? MAX(0, MIN(100, saved.intValue)) : 20;   // 读不到真实音量时，从较小的值起步
    _beforeMute = 20;
    _hw = -1;
    _reply = DDC_IO_ERROR;
    _perm = audioPermission();
    [self migrateOldLoginItem];

    [self buildStatusItem];
    [self buildPanel];
    [self buildHUD];
    [self watchAudioOutput];
    [self chooseMode];
    [self reconcile:NO];       // 见过的电视不用等，马上接上

    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(displaysChanged:)
               name:NSApplicationDidChangeScreenParametersNotification object:nil];
    NSNotificationCenter *ws = NSWorkspace.sharedWorkspace.notificationCenter;
    [ws addObserver:self selector:@selector(displaysChanged:) name:NSWorkspaceDidWakeNotification object:nil];
    [ws addObserver:self selector:@selector(screensSlept:) name:NSWorkspaceScreensDidSleepNotification object:nil];
    [ws addObserver:self selector:@selector(screensWoke:) name:NSWorkspaceScreensDidWakeNotification object:nil];
    [self syncFindingMonitor:YES restart:NO];

    [self installKeyTap];
    [self startPolling];
    if (![defaults boolForKey:kSetupDone]) [self showSettings:nil];
}

// 已经在运行时再次双击图标，就打开设置窗口：很多人一时找不到菜单栏图标
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)visible {
    [self showSettings:nil];
    return NO;
}

// 直接在安装包里双击时，系统会从一个临时位置运行程序，授权和自动启动都会失效
- (BOOL)mustMoveToApplications {
    NSString *path = NSBundle.mainBundle.bundlePath;
    if (![path hasPrefix:@"/Volumes/"] && ![path containsString:@"/AppTranslocation/"]) return NO;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = [NSString stringWithFormat:@"请先把 %@ 拖到“应用程序”文件夹", appName()];
    alert.informativeText = @"拖过去以后，再从“应用程序”里打开它。";
    [alert addButtonWithTitle:@"好"];
    [NSApp activate];
    [alert runModal];
    [NSApp terminate:nil];
    return YES;
}

- (void)applicationWillTerminate:(NSNotification *)note {
    dispatch_sync(gAudioQueue, ^{ tapStop(); });
}

- (void)startPolling {
    if (_permissionTimer) return;
    _permissionTimer = [NSTimer scheduledTimerWithTimeInterval:2 target:self
                            selector:@selector(pollPermissions) userInfo:nil repeats:YES];
}

// 在系统设置里打开授权后，这里会自动发现，不需要重新启动
- (void)pollPermissions {
    [self installKeyTap];
    _perm = audioPermission();
    BOOL audioSettled = (![self fineEnabled] && !_macOnly) || _perm == PERM_GRANTED || _perm == PERM_UNAVAILABLE;
    [self reconcile:NO];
    if (_window.visible) {
        [self updateUI];
    } else if (_tap && audioSettled) {
        [_permissionTimer invalidate];
        _permissionTimer = nil;
    }
}

// ---- 菜单栏图标和面板

- (void)buildStatusItem {
    _item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    _item.button.target = self;
    _item.button.action = @selector(statusClicked:);
    [_item.button sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];
}

- (void)addTo:(NSMenu *)menu title:(NSString *)title target:(id)target action:(SEL)action {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:@""];
    item.target = target;
    [menu addItem:item];
}

- (void)buildPanel {
    _moreMenu = [[NSMenu alloc] init];
    [self addTo:_moreMenu title:@"设置…" target:self action:@selector(showSettings:)];
    [self addTo:_moreMenu title:@"重新检测显示器" target:self action:@selector(rescan:)];
    _moreMenu.autoenablesItems = NO;
    [self addTo:_moreMenu title:@"只在 Mac 里调" target:self action:@selector(toggleMacOnly:)];
    _macOnlyItem = _moreMenu.itemArray.lastObject;
    _macOnlyItem.toolTip = @"显示器不听指令、或者调了没反应时用";
    [self addTo:_moreMenu title:[@"关于 " stringByAppendingString:appName()] target:self action:@selector(showAbout:)];
    [_moreMenu addItem:[NSMenuItem separatorItem]];
    [self addTo:_moreMenu title:@"退出" target:self action:@selector(quit:)];

    // 上面整片是点阵：既显示音量，也是滑块
    _panelView = [[MVCanvas alloc] initWithFrame:NSMakeRect(0, 0, 360, 392)];
    _panelView.fill = paper();
    _dots = [[MVDots alloc] initWithFrame:NSMakeRect(0, 0, 360, 304)];
    _dots.textCenter = NSMakePoint(0.5, 0.45);
    _dots.trackY = 0.89;
    _dots.hush = @[ [NSValue valueWithRect:NSMakeRect(0, 0.72, 0.32, 0.09)], [NSValue valueWithRect:NSMakeRect(0.66, 0.72, 0.34, 0.09)],
                    [NSValue valueWithRect:NSMakeRect(0, 0.87, 1, 0.04)], [NSValue valueWithRect:NSMakeRect(0, 0, 0.55, 0.14)] ];
    _dragLearned = [NSUserDefaults.standardUserDefaults boolForKey:kDragLearned];
    __weak MVApp *app = self;
    _dots.onChange = ^(int value) {
        [app learnedDragging];
        [app setVolume:value showHUD:NO];
    };
    [_panelView addSubview:_dots];
    _nameLabel = addLabel(_panelView, @"", NSMakeRect(18, 20, 270, 20), 14, NSFontWeightMedium, NSColor.whiteColor);
    _moodLabel = addLabel(_panelView, @"", NSMakeRect(18, 216, 180, 24), 17, NSFontWeightHeavy, NSColor.whiteColor);
    _dragHint = addLabel(_panelView, @"左右拖动", NSMakeRect(222, 218, 120, 20), 14, NSFontWeightMedium, NSColor.whiteColor);
    _dragHint.alignment = NSTextAlignmentRight;
    MVButton *more = [MVButton buttonIn:_panelView frame:NSMakeRect(308, 8, 44, 44) target:self action:@selector(showMore:)];
    more.fill = NSColor.clearColor;
    more.ink = NSColor.whiteColor;
    [more setSymbol:@"ellipsis" size:17 label:@"更多"];

    _notice = [[MVCanvas alloc] initWithFrame:NSMakeRect(0, 304, 360, 52)];
    _notice.fill = noticeFill();
    [_panelView addSubview:_notice];
    _noticeText = addLabel(_notice, @"", NSMakeRect(18, 17, 210, 20), 14, NSFontWeightMedium, noticeInk());
    _noticeButton = [MVButton buttonIn:_notice frame:NSMakeRect(246, 9, 98, 34) target:self action:@selector(noticeClicked:)];
    _noticeButton.fill = noticeInk();
    _noticeButton.ink = noticeFill();

    _panelFoot = [[MVCanvas alloc] initWithFrame:NSMakeRect(0, 304, 360, 88)];
    [_panelView addSubview:_panelFoot];
    _muteButton = [MVButton buttonIn:_panelFoot frame:NSMakeRect(18, 18, 52, 52) target:self action:@selector(toggleMute:)];
    _muteButton.radius = 16;
    _fineTitle = addLabel(_panelFoot, @"低音量细调", NSMakeRect(82, 23, 180, 20), 15, NSFontWeightHeavy, inkColor());
    _fineNote = addLabel(_panelFoot, @"", NSMakeRect(82, 44, 196, 18), 13, NSFontWeightRegular, quietInk());
    _fineSwitch = [MVSwitch switchIn:_panelFoot at:NSMakePoint(282, 27) label:@"低音量细调"
                              target:self action:@selector(toggleFine:)];

    NSViewController *content = [[NSViewController alloc] init];
    content.view = _panelView;
    _panel = [[NSPopover alloc] init];
    _panel.contentViewController = content;
    _panel.behavior = NSPopoverBehaviorTransient;
    _panel.delegate = self;
    [self updateUI];
}

- (void)statusClicked:(NSStatusBarButton *)button {
    if (NSApp.currentEvent.type == NSEventTypeRightMouseUp) {
        [_moreMenu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, button.bounds.size.height + 5) inView:button];
        return;
    }
    // 面板开着时点图标，系统会先把它关掉；这一下就不要再打开了
    if (_panel.shown) { [_panel performClose:nil]; return; }
    if (NSProcessInfo.processInfo.systemUptime - _panelClosedAt < 0.3) return;

    _perm = audioPermission();
    [self syncFindingMonitor:NO restart:NO];      // 你可能刚用显示器摇杆调过音量，打开时同步一次
    [self updateUI];
    [NSApp activate];
    [_panel showRelativeToRect:button.bounds ofView:button preferredEdge:NSRectEdgeMinY];
    [_panelView.window makeKeyWindow];
    [_panelView.window makeFirstResponder:_dots];
    [_dots pulseAt:NSMakePoint(0.5, 1) strength:0.8];
}

- (void)popoverDidClose:(NSNotification *)note {
    [_dots endDrag];
    _panelClosedAt = NSProcessInfo.processInfo.systemUptime;
}

- (void)showMore:(NSButton *)button {
    [_moreMenu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, button.bounds.size.height + 4) inView:button];
}

- (BOOL)keysEnabled {
    return _tap != NULL || _sampling;
}

- (void)updateUI {
    [self updateStatusIcon];
    if (_panelView) [self updatePanel];
    if (_window && (_window.visible || _sampling)) [self updateSettings];
}

- (NSString *)speakerSymbol {
    return _volume == 0 ? @"speaker.slash.fill" : _volume < 50 ? @"speaker.wave.1.fill" : @"speaker.wave.3.fill";
}

- (void)updateStatusIcon {
    NSImage *image = [NSImage imageWithSystemSymbolName:[self speakerSymbol] accessibilityDescription:appName()];
    image.template = YES;
    _item.button.image = image;
    _item.button.appearsDisabled = ![self ready];
}

// 用一句大白话说明现在有多响
- (NSString *)mood {
    if (![self ready]) return @"";
    if (_volume == 0) return @"静音";
    return _volume <= 12 ? @"夜深人静" : _volume <= 34 ? @"轻轻的" : _volume <= 55 ? @"刚刚好"
         : _volume <= 80 ? @"有点响" : @"太响了";
}

- (void)updatePanel {
    BOOL ready = [self ready], searching = !_macOnly && !_connected && _failures < 2;
    _nameLabel.stringValue = _macOnly ? _outputLabel : searching ? @"正在找显示器…" : !_found ? @"没有找到外接显示器"
        : _reply == DDC_UNSUPPORTED ? [_name stringByAppendingString:@" 不支持调音量"]
        : !_connected ? [_name stringByAppendingString:@" 没有回应"] : _name;
    _moodLabel.stringValue = [self mood];

    _dots.active = ready;
    _dots.level = ready ? _volume : 0;
    _dots.text = ready ? [NSString stringWithFormat:@"%d", _volume] : @"";
    _dots.textHeight = _volume == 100 ? 0.39 : 0.46;
    _dots.hinting = ready && !_dragLearned;
    _dragHint.hidden = !_dots.hinting;

    // 只有需要你处理的时候才出现提醒，一次只说最要紧的一件
    NSString *notice = nil, *button = nil;
    _noticeOpensSound = NO;
    if (_macOnly && _perm != PERM_GRANTED) { notice = @"需要你允许一次才能调"; button = @"去允许"; }
    else if (_macOnly && _tapError) { notice = @"声音没有接上"; button = @"看看原因"; }
    else if (_found && !_outputIsMonitor && !_connected) { notice = @"声音没从显示器播放"; button = @"去切换"; _noticeOpensSound = YES; }
    else if (!_macOnly && !_connected && !searching) { notice = @"现在还调不了音量"; button = @"看看原因"; }
    else if (!ready) { }                 // 正在找，或者正在接上声音，等一两秒就好
    else if (![self keysEnabled] && ![self skippedKeys]) { notice = @"键盘音量键还没启用"; button = @"去启用"; }
    else if (!_outputIsMonitor) { notice = @"声音没从显示器播放"; button = @"去切换"; _noticeOpensSound = YES; }
    _notice.hidden = notice == nil;
    _noticeText.stringValue = notice ?: @"";
    [_noticeButton setText:button ?: @""];
    CGFloat top = notice ? 356 : 304;
    [_panelFoot setFrameOrigin:NSMakePoint(0, top)];
    NSSize size = NSMakeSize(360, top + 88);
    if (!NSEqualSizes(_panel.contentSize, size)) {
        [_panelView setFrameSize:size];
        _panel.contentSize = size;
    }

    BOOL muted = _volume == 0;
    _muteButton.fill = muted ? inkColor() : softFill();
    _muteButton.ink = muted ? paper() : inkColor();
    [_muteButton setSymbol:@"speaker.slash.fill" size:20 label:muted ? @"取消静音" : @"静音"];
    _muteButton.enabled = ready;

    BOOL chosen = [self list:kMacOnly has:_outputLabel];
    _macOnlyItem.state = _macOnly ? NSControlStateValueOn : NSControlStateValueOff;
    _macOnlyItem.enabled = _outputIsMonitor && _perm != PERM_UNAVAILABLE && (!_macOnly || chosen || _reply == DDC_NO_REPLY);
    _fineSwitch.hidden = _macOnly;
    _fineTitle.stringValue = _macOnly ? @"只在 Mac 里调" : @"低音量细调";
    if (_macOnly) {
        _fineNote.stringValue = _tapError ?: _connected ? @"显示器自己的音量不变" : @"这台显示器不听指令";
        return;
    }

    BOOL needsPermission = _perm == PERM_DENIED || _perm == PERM_UNKNOWN;
    BOOL fineOn = [self fineEnabled] && !needsPermission && _perm != PERM_UNAVAILABLE && !_tapError;
    _fineNote.stringValue = _perm == PERM_UNAVAILABLE ? @"这个系统不支持"
        : [self fineEnabled] && needsPermission ? @"需要你允许一次"
        : [self fineEnabled] && _tapError ? _tapError : @"小声时更细腻";
    [_fineSwitch show:fineOn enabled:_perm != PERM_UNAVAILABLE];
}

// 只有真的用鼠标拖过才算学会；滚轮和方向键不算
- (void)learnedDragging {
    if (_dragLearned || !_dots.dragging) return;
    _dragLearned = YES;
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:kDragLearned];
}

- (BOOL)skippedKeys {
    return [NSUserDefaults.standardUserDefaults boolForKey:kSkipKeys];
}

- (void)noticeClicked:(id)sender {
    [_panel performClose:nil];
    if (_noticeOpensSound) [self openSoundSettings];
    else [self showSettings:nil];
}

// ---- 读写音量

- (void)displaysChanged:(NSNotification *)note {
    // 刚唤醒或刚插上时显示器还没准备好，稍等再找
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [self syncFindingMonitor:YES restart:NO];
    });
}

// 显示器睡眠后就停掉音频处理，不妨碍 Mac 自动进入睡眠
- (void)screensSlept:(NSNotification *)note {
    _screensAsleep = YES;
    [self reconcile:NO];
}

- (void)screensWoke:(NSNotification *)note {
    _screensAsleep = NO;
    [self reconcile:NO];
    [self displaysChanged:note];
}

- (void)rescan:(id)sender {
    [self syncFindingMonitor:YES restart:YES];
}

// find 表示重新找一遍显示器；restart 表示顺便把声音处理也重启一次（会有一瞬间恢复原来的音量，所以不常用）
- (void)syncFindingMonitor:(BOOL)find restart:(BOOL)restart {
    NSUInteger edits = _edits;
    NSString *wanted = _outputIsMonitor ? outputName() : nil;
    dispatch_async(gQueue, ^{
        if (wanted) gWanted = wanted;
        BOOL found = (gService && !find) || findMonitor();
        int percent = -1;
        int r = found ? readVolume(&percent) : DDC_IO_ERROR;
        NSString *name = gName;
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_found = found;
            self->_reply = r;
            if (name && ![name isEqualToString:self->_name]) {
                self->_name = name;
                self->_hw = -1;
                hw_floor = [self floorForMonitor:name];
            }
            self->_connected = [self monitorListens];
            if (r == DDC_OK && edits == self->_edits) [self adoptHardware:percent];
            [self learnFromReply:r];
            [self chooseMode];
            [self reconcile:restart || self->_tapError != nil];
            [self updateUI];
        });
    });
}

// ---- 用哪种方式调：优先给显示器发指令；它不听，就只在 Mac 里调

- (BOOL)list:(NSString *)key has:(NSString *)name {
    return name && [[NSUserDefaults.standardUserDefaults stringArrayForKey:key] containsObject:name];
}

- (void)list:(NSString *)key set:(BOOL)member name:(NSString *)name {
    if (!name || [self list:key has:name] == member) return;
    NSMutableArray *names = [([NSUserDefaults.standardUserDefaults stringArrayForKey:key] ?: @[]) mutableCopy];
    if (member) [names addObject:name];
    else [names removeObject:name];
    [NSUserDefaults.standardUserDefaults setObject:names forKey:key];
}

- (BOOL)monitorListens {
    BOOL trusted = [self list:kListeners has:_outputLabel] || [_name containsString:@"S2725QS"];
    return monitor_listens(_found, _reply, trusted, _perm != PERM_UNAVAILABLE);
}

- (void)learnFromReply:(int)reply {
    if (_connected) {
        _failures = 0;
        if (reply == DDC_OK && _outputIsMonitor) {
            [self list:kListeners set:YES name:_outputLabel];
            [self list:kDeaf set:NO name:_outputLabel];
        }
        return;
    }
    // 刚插上或刚唤醒时可能只是还没准备好，再给它一次机会
    if (++_failures < 2) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (!self->_connected) [self syncFindingMonitor:YES restart:NO];
        });
    }
}

- (void)chooseMode {
    BOOL listens = [self list:kListeners has:_outputLabel], deaf = [self list:kDeaf has:_outputLabel];
    BOOL mac = should_use_mac_only(_outputIsMonitor, _perm != PERM_UNAVAILABLE, [self list:kMacOnly has:_outputLabel],
                                   _connected, listens, deaf, _failures);
    if (mac && !_connected && !deaf && _failures >= 2) [self list:kDeaf set:YES name:_outputLabel];
    if (mac == _macOnly) return;
    if (_soft) [self leaveSoft];           // 按旧方式收尾，再换成新方式
    _macOnly = mac;
    _modeChanged = YES;
    _tapError = nil;
    if (!mac && _outputIsMonitor && _connected) {
        BOOL fine = [self fineEnabled] && _perm == PERM_GRANTED;
        _volume = volume_after_mac(_volume, _hw, fine);
        [NSUserDefaults.standardUserDefaults setInteger:_volume forKey:fine ? kSoftVolume : kSavedVolume];
        [self sendHardware:fine ? soft_hardware(_volume) : _volume];
    } else if (!mac && _hw >= 0) {
        _volume = _hw;
    }
    [self startPolling];
}

- (void)toggleMacOnly:(id)sender {
    BOOL on = !_macOnly;
    // 显示器自己静着音的话，Mac 再怎么调也没声音，先让它出声
    if (on && _connected && _volume == 0) [self toggleMuteShowingHUD:NO];
    if (on) {       // 从偏轻的地方起步
        NSNumber *last = [NSUserDefaults.standardUserDefaults objectForKey:kMacVolume];
        [NSUserDefaults.standardUserDefaults setInteger:last ? MIN(30, last.intValue) : 30 forKey:kMacVolume];
    }
    [self list:kMacOnly set:on name:_outputLabel];
    if (!on && _reply == DDC_NO_REPLY) {
        // 它不回答，但你想让它试试：以后就给它发指令
        [self list:kListeners set:YES name:_outputLabel];
        [self list:kDeaf set:NO name:_outputLabel];
    }
    _connected = [self monitorListens];
    [self chooseMode];
    [self reconcile:NO];
    [self updateUI];
}

// 现在能不能调音量
- (BOOL)ready {
    return _macOnly ? _soft : _connected;
}

- (void)quit:(id)sender {
    if (_macOnly && _soft && _volume < 100) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"退出后声音可能会突然变响";
        alert.informativeText = @"现在是 Mac 在帮忙调小声音，退出后会恢复到显示器自己的音量。";
        [alert addButtonWithTitle:@"取消"];
        [alert addButtonWithTitle:@"退出"];
        [NSApp activate];
        if ([alert runModal] == NSAlertFirstButtonReturn) return;
    }
    [NSApp terminate:nil];
}

// 显示器报告的音量和我们以为的不一样，说明你用摇杆调过，以显示器为准
- (void)adoptHardware:(int)hw {
    _hw = hw;
    if (_macOnly) return;
    if (!_soft) { _volume = hw; return; }
    if (hw == soft_hardware(_volume)) return;
    _volume = soft_from_hardware(hw);
    atomic_store(&gGain, 1.0f);
}

- (void)setVolume:(int)percent showHUD:(BOOL)hud {
    _volume = MAX(0, MIN(100, percent));
    _edits++;
    [NSUserDefaults.standardUserDefaults setInteger:_volume
        forKey:_macOnly ? kMacVolume : _soft ? kSoftVolume : kSavedVolume];
    [self updateUI];
    if (hud) [self flashHUD];
    if (_soft) atomic_store(&gGain, [self gainFor:_volume]);
    if (!_macOnly) [self sendHardware:_soft ? soft_hardware(_volume) : _volume];
}

- (float)gainFor:(int)x {
    return _macOnly ? mac_gain(x) : soft_gain(x);
}

- (void)sendHardware:(int)hw {
    if (hw == _hw) return;
    _hw = hw;
    // 快速拖动时只发送最新的值，不让指令排队
    atomic_store(&gTarget, hw);
    dispatch_async(gQueue, ^{
        int target = atomic_exchange(&gTarget, -1);
        if (target < 0 || writeVolume(target)) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_connected = NO;
            self->_hw = -1;
            self->_reply = DDC_IO_ERROR;
            [self updateUI];
            [self syncFindingMonitor:YES restart:NO];
        });
    });
}

- (void)toggleMute:(id)sender {
    [self toggleMuteShowingHUD:NO];
}

- (void)toggleMuteShowingHUD:(BOOL)hud {
    if (_volume > 0) {
        _beforeMute = _volume;
        [self setVolume:0 showHUD:hud];
    } else {
        [self setVolume:_beforeMute showHUD:hud];
    }
}

// ---- 低音量细调

- (BOOL)fineEnabled {
    return ![NSUserDefaults.standardUserDefaults boolForKey:kFineOff];
}

- (void)requestAudioPermission {
    tccRequest(AUDIO_SERVICE, NULL, ^(BOOL granted) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_perm = audioPermission();
            [self reconcile:NO];
            [self updateUI];
        });
    });
}

- (void)toggleFine:(id)sender {
    _perm = audioPermission();
    if (_perm == PERM_UNKNOWN || _perm == PERM_DENIED) {
        [NSUserDefaults.standardUserDefaults setBool:NO forKey:kFineOff];
        [_panel performClose:nil];
        [self showSettings:nil];
        return;
    }
    [NSUserDefaults.standardUserDefaults setBool:[self fineEnabled] forKey:kFineOff];
    _tapError = nil;
    [self reconcile:NO];
    [self updateUI];
}

// 滑块在 50% 时显示器停在多少。喇叭偏响的显示器要小一些，可以在设置里改
- (int)floorForMonitor:(NSString *)name {
    NSNumber *chosen = [NSUserDefaults.standardUserDefaults objectForKey:kFloor];
    if (chosen) return MAX(1, MIN(50, chosen.intValue));
    return [name containsString:@"S2725QS"] ? 4 : 10;
}

static const int kLoudness[] = { 2, 4, 10, 18, 30 };

- (void)loudnessChosen:(MVButton *)button {
    hw_floor = kLoudness[MAX(0, MIN(4, button.tag))];
    [NSUserDefaults.standardUserDefaults setInteger:hw_floor forKey:kFloor];
    if (_soft) [self setVolume:_volume showHUD:NO];
    [_stepDots pulseAt:NSMakePoint(1, 0.7) strength:0.4 + button.tag * 0.15];
    [self updateUI];
}

- (NSInteger)loudnessIndex {
    NSInteger best = 0;
    for (NSInteger i = 1; i < 5; i++) if (abs(kLoudness[i] - hw_floor) < abs(kLoudness[best] - hw_floor)) best = i;
    return best;
}

// 根据当前状况决定要不要接管声音；force 表示即使状况没变也重新启动一次
- (void)reconcile:(BOOL)force {
    BOOL want = _outputIsMonitor && !_screensAsleep && _perm == PERM_GRANTED &&
                (_macOnly || ([self fineEnabled] && _connected));
    if (want == _tapWanted && !((force || _modeChanged) && want)) { _modeChanged = NO; return; }
    _modeChanged = NO;
    _tapWanted = want;
    _tapError = nil;
    NSUInteger generation = ++_tapGeneration;
    if (_soft && !want) [self leaveSoft];        // 只是重启的话，滑块保持不动
    if (want) atomic_store(&gGain, [self gainFor:_soft ? _volume : [self softPlan]]);

    AudioDeviceID dev = _output;
    dispatch_async(gAudioQueue, ^{
        tapStop();
        if (!want) return;
        OSStatus err = noErr;
        int step = tapStart(dev, &err);
        if (step) tapStop();
        double rate = nominalRate(dev);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self->_tapGeneration) return;
            if (step) {
                if (self->_soft) [self leaveSoft];
                self->_tapError = [NSString stringWithFormat:@"启动失败（步骤 %d，错误 %d）", step, (int)err];
            } else {
                self->_tapRate = rate;
                if (!self->_soft) [self enterSoft];
            }
            [self updateUI];
        });
    });
}

- (int)softPlan {
    if (_macOnly) {
        NSNumber *last = [NSUserDefaults.standardUserDefaults objectForKey:kMacVolume];
        return last ? MAX(0, MIN(100, last.intValue)) : 30;       // 第一次从偏轻的地方起步
    }
    NSNumber *saved = [NSUserDefaults.standardUserDefaults objectForKey:kSoftVolume];
    int x = saved ? MAX(0, MIN(100, saved.intValue)) : 20;
    if (_hw < 0) return x;
    return saved && soft_hardware(x) == _hw ? x : soft_from_hardware(_hw);
}

- (void)enterSoft {
    int x = [self softPlan];
    _soft = YES;
    _beforeMute = _macOnly ? (x > 0 ? x : 30) : soft_from_hardware(_beforeMute);
    [self setVolume:x showHUD:NO];
}

- (void)leaveSoft {
    _soft = NO;
    if (_macOnly) return;
    _beforeMute = soft_hardware(_beforeMute);
    if (_hw >= 0) _volume = _hw;
}

// ---- 键盘音量键

- (void)watchAudioOutput {
    _output = defaultOutput();
    _outputIsMonitor = outputIsMonitor();
    _outputLabel = outputName();
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyDefaultOutputDevice,
                                     kAudioObjectPropertyScopeGlobal, 0 };
    AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &a, dispatch_get_main_queue(),
        ^(UInt32 count, const AudioObjectPropertyAddress *changed) {
            BOOL moved = self->_output != defaultOutput();
            self->_output = defaultOutput();
            self->_outputIsMonitor = outputIsMonitor();
            self->_outputLabel = outputName();
            if (moved && self->_outputIsMonitor) {       // 换了一台，之前那台的情况不算数
                self->_failures = 0;
                self->_connected = NO;
                self->_hw = -1;
            }
            [self chooseMode];
            if (moved && self->_outputIsMonitor) [self rescan:nil];   // 可能换到了另一台显示器
            else [self reconcile:NO];
            [self updateUI];
        });
    // 显示器换了采样率（比如切换分辨率之后），音频处理要跟着重新启动
    [NSTimer scheduledTimerWithTimeInterval:5 target:self selector:@selector(checkRate) userInfo:nil repeats:YES];
}

- (void)checkRate {
    if (!_soft) return;
    double rate = nominalRate(_output);
    unsigned callbacks = atomic_load(&gCallbacks);
    BOOL stalled = callbacks == _lastCallbacks;       // 声音处理停住了，也重新启动
    _lastCallbacks = callbacks;
    if ((rate > 0 && rate != _tapRate) || (stalled && !_screensAsleep)) [self reconcile:YES];
}

- (void)installKeyTap {
    if (_tap || !AXIsProcessTrusted()) return;
    _tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                            CGEventMaskBit(NSEventTypeSystemDefined), onSystemKey, (__bridge void *)self);
    if (!_tap) return;
    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, _tap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
    CFRelease(source);
    [self updateUI];
}

- (void)reenableTap {
    if (_tap) CGEventTapEnable(_tap, true);
}

// 返回 YES 表示这个按键由我们处理，不再交给系统
- (BOOL)handleSystemKey:(NSEvent *)e {
    if (e.type != NSEventTypeSystemDefined || e.subtype != 8) return NO;
    int key = (int)((e.data1 & 0xFFFF0000) >> 16);
    BOOL down = ((e.data1 & 0xFF00) >> 8) == 0x0A;
    BOOL repeat = (e.data1 & 0x1) != 0;
    enum { KEY_UP = 0, KEY_DOWN = 1, KEY_MUTE = 7 };
    if (key != KEY_UP && key != KEY_DOWN && key != KEY_MUTE) return NO;
    // 声音走耳机、音箱等其他设备时，音量键照常归系统管
    if (!_outputIsMonitor || ![self ready]) return NO;
    if (!down) return YES;

    NSEventModifierFlags fine = NSEventModifierFlagShift | NSEventModifierFlagOption;
    int step = (e.modifierFlags & fine) == fine ? 1 : 5;      // Shift+Option 微调，每次 1%
    if (key == KEY_MUTE) {
        if (!repeat) [self toggleMuteShowingHUD:YES];
    } else {
        [self setVolume:_volume + (key == KEY_UP ? step : -step) showHUD:YES];
    }
    return YES;
}

// ---- 屏幕提示

- (void)buildHUD {
    NSRect frame = NSMakeRect(0, 0, 320, 112);
    _hud = [[NSPanel alloc] initWithContentRect:frame
                styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                  backing:NSBackingStoreBuffered defer:YES];
    _hud.level = NSStatusWindowLevel;
    _hud.opaque = NO;
    _hud.backgroundColor = NSColor.clearColor;
    _hud.hasShadow = YES;
    _hud.ignoresMouseEvents = YES;
    _hud.hidesOnDeactivate = NO;
    _hud.releasedWhenClosed = NO;
    _hud.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                              NSWindowCollectionBehaviorFullScreenAuxiliary;

    _hudDots = [[MVDots alloc] initWithFrame:frame];
    _hudDots.cell = 7;
    _hudDots.textHeight = 0.66;
    _hudDots.source = NSMakePoint(0.5, 0.5);
    _hudDots.hush = @[ [NSValue valueWithRect:NSMakeRect(0.32, 0.1, 0.36, 0.8)] ];
    _hudDots.wantsLayer = YES;
    _hudDots.layer.cornerRadius = 56;
    _hudDots.layer.masksToBounds = YES;
    _hud.contentView = _hudDots;
}

- (void)updateHUD {
    _hudDots.level = _volume;
    _hudDots.text = [NSString stringWithFormat:@"%d", _volume];
}

- (void)flashHUD {
    if (_panel.shown) {                // 面板开着时已经能看到变化
        [_dots pulseAt:NSMakePoint(0.5, 1) strength:0.6];
        return;
    }
    [self updateHUD];
    NSRect screen = NSScreen.mainScreen.visibleFrame;
    if (!_hud.visible) [_hud setFrameOrigin:NSMakePoint(NSMidX(screen) - 160, NSMinY(screen) + 90)];
    _hud.alphaValue = 1;
    [_hud orderFrontRegardless];
    [_hudDots pulseAt:NSMakePoint(0.5, 0.5) strength:0.5];

    NSUInteger token = ++_hudToken;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (token != self->_hudToken) return;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = 0.25;
            self->_hud.animator.alphaValue = 0;
        } completionHandler:^{
            if (token == self->_hudToken) [self->_hud orderOut:nil];
        }];
    });
}

// ---- 登录时启动

// 早期的脚本版用的是另一种自动启动方式，换成系统标准的“登录项”
- (void)migrateOldLoginItem {
    NSString *old = [NSHomeDirectory() stringByAppendingPathComponent:
                     @"Library/LaunchAgents/local.monitor-volume.plist"];
    if (![NSFileManager.defaultManager fileExistsAtPath:old]) return;
    [NSFileManager.defaultManager removeItemAtPath:old error:NULL];
    [SMAppService.mainAppService registerAndReturnError:NULL];
}

- (NSControlStateValue)loginState {
    return SMAppService.mainAppService.status == SMAppServiceStatusEnabled ? NSControlStateValueOn
                                                                           : NSControlStateValueOff;
}

- (void)toggleLogin:(id)sender {
    SMAppService *service = SMAppService.mainAppService;
    if (service.status == SMAppServiceStatusEnabled) {
        [service unregisterAndReturnError:NULL];
    } else if (![service registerAndReturnError:NULL] || service.status == SMAppServiceStatusRequiresApproval) {
        [SMAppService openSystemSettingsLoginItems];      // 被你在系统设置里关掉过，要在那里重新打开
    }
    [self updateUI];
}

// ---- 设置窗口

- (void)buildSettings {
    CGFloat w = 840, h = 520, left = 380, x = left + 42, column = w - x - 44;
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, w, h)
                    styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskFullSizeContentView
                      backing:NSBackingStoreBuffered defer:NO];
    _window.title = [appName() stringByAppendingString:@" 设置"];
    _window.titleVisibility = NSWindowTitleHidden;
    _window.titlebarAppearsTransparent = YES;
    _window.movableByWindowBackground = YES;
    _window.releasedWhenClosed = NO;
    _window.delegate = self;

    MVCanvas *root = [[MVCanvas alloc] initWithFrame:NSMakeRect(0, 0, w, h)];
    root.fill = paper();
    _window.contentView = root;

    _stepDots = [[MVDots alloc] initWithFrame:NSMakeRect(0, 0, left, h)];
    _stepDots.cell = 15;
    _stepDots.textCenter = NSMakePoint(0.5, 0.47);
    _stepDots.textHeight = 0.54;
    _stepDots.hush = @[ [NSValue valueWithRect:NSMakeRect(0, 0.88, 0.5, 0.1)] ];
    [root addSubview:_stepDots];
    _stepLeft = addLabel(root, @"", NSMakeRect(30, 466, 280, 28), 20, NSFontWeightHeavy, NSColor.whiteColor);

    _headline = addLabel(root, @"", NSMakeRect(x, 54, column + 20, 100), 36, NSFontWeightHeavy, inkColor());
    _detail = addLabel(root, @"", NSMakeRect(x, 162, column, 108), 16, NSFontWeightRegular, inkColor());

    _options = [[MVCanvas alloc] initWithFrame:NSMakeRect(x, 176, column + 4, 170)];
    [root addSubview:_options];
    addLabel(_options, @"开机自动打开", NSMakeRect(0, 6, 240, 24), 16, NSFontWeightMedium, inkColor());
    _loginSwitch = [MVSwitch switchIn:_options at:NSMakePoint(column - 60, 0) label:@"开机自动打开"
                               target:self action:@selector(toggleLogin:)];
    _loudnessTitle = addLabel(_options, @"觉得整体太响还是太轻？", NSMakeRect(0, 66, 320, 24), 16, NSFontWeightMedium, inkColor());
    _macNote = addLabel(_options, @"现在由 Mac 来调小声音。退出软件后会恢复原来的响度，建议先用遥控器或显示器按键，把它自己的音量调低一些。",
                        NSMakeRect(0, 62, column, 84), 14, NSFontWeightRegular, quietInk());
    _loudness = [NSMutableArray array];
    NSArray<NSString *> *names = @[ @"很轻", @"轻", @"标准", @"响", @"很响" ];
    CGFloat each = (column - 4 * 6) / 5;
    for (NSInteger i = 0; i < 5; i++) {
        MVButton *b = [MVButton buttonIn:_options frame:NSMakeRect(i * (each + 6), 102, each, 44)
                                  target:self action:@selector(loudnessChosen:)];
        b.tag = i;
        b.radius = 14;
        b.fontSize = 14;
        b.accessibilityLabel = names[(NSUInteger)i];
        [b setText:names[(NSUInteger)i]];
        [_loudness addObject:b];
    }

    _conflict = addLabel(root, @"", NSMakeRect(x, 346, column, 36), 13, NSFontWeightMedium, tone(0xA33A00, 0xFFB38A));
    _primary = [MVButton buttonIn:root frame:NSMakeRect(x, 392, column, 62) target:self action:@selector(primaryClicked:)];
    _primary.fill = inkColor();
    _primary.ink = paper();
    _primary.fontSize = 19;
    _primary.keyEquivalent = @"\r";
    _secondary = [MVButton buttonIn:root frame:NSMakeRect(x, 462, column, 34) target:self action:@selector(secondaryClicked:)];
    _secondary.fill = NSColor.clearColor;
    _secondary.ink = quietInk();
    _secondary.fontSize = 14;
    [_window center];
}

- (void)showSettings:(id)sender {
    if (!_window) [self buildSettings];
    [_window makeKeyAndOrderFront:nil];
    [_window orderFrontRegardless];
    [NSApp activate];
    [self startPolling];
    [self updateUI];
}

- (void)windowWillClose:(NSNotification *)note {
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:kSetupDone];
}

- (void)updateSettings {
    NSString *app = appName();
    BOOL monitorReady = _outputIsMonitor && (_connected || _macOnly);
    BOOL audioReady = _macOnly ? _perm == PERM_GRANTED && !_tapError : _perm == PERM_UNAVAILABLE || ![self fineEnabled] || (_perm == PERM_GRANTED && !_tapError);
    BOOL keysReady = [self keysEnabled] || [self skippedKeys];
    int left = !monitorReady + !audioReady + !keysReady;
    int step = !monitorReady ? STEP_MONITOR : !audioReady ? STEP_AUDIO : !keysReady ? STEP_KEYS : STEP_DONE;

    NSString *title, *text = @"", *button = @"完成", *skip = nil;
    if (step == STEP_MONITOR) {
        button = @"再找一次";
        if (!_connected && _outputIsMonitor && _perm != PERM_UNAVAILABLE) skip = @"先只在 Mac 里调";
        if (!_connected && _failures < 2) {
            title = @"正在找\n显示器。";
            text = @"稍等几秒。";
            skip = nil;
        } else if (_found && !_outputIsMonitor) {
            title = @"声音还没走\n显示器。";
            text = [NSString stringWithFormat:@"现在从“%@”播放。请把声音输出改成 %@。", _outputLabel, _name];
            button = @"打开声音设置";
        } else if (!_found) {
            title = @"还没找到\n显示器。";
            text = @"请确认线已插好、屏幕已点亮。用了扩展坞的话，换成直连再试。";
        } else if (_reply == DDC_UNSUPPORTED) {
            title = @"这台显示器\n不听指令。";
            text = [NSString stringWithFormat:@"%@ 不支持用指令调音量，%@ 对它不起作用。", _name, app];
        } else {
            title = @"显示器\n没有回应。";
            text = [NSString stringWithFormat:@"请在 %@ 自带的菜单里打开 DDC/CI，再试一次。", _name];
        }
    } else if (step == STEP_AUDIO) {
        title = @"允许它\n把声音调小。";
        text = _perm == PERM_DENIED
            ? [NSString stringWithFormat:@"请在“录屏与系统录音”里打开 %@。声音只在内存里调小，不录、不存、不上传。", app]
            : @"系统会问能不能录制系统音频。声音只在内存里调小，不录、不存、不上传。";
        if (_macOnly) text = [@"这台显示器要靠 Mac 来调小声音。" stringByAppendingString:text];
        button = _perm == PERM_DENIED ? @"打开设置" : @"允许";
        skip = _macOnly ? nil : @"先跳过，低音量可能偏响";
        if (_perm == PERM_GRANTED) { title = _macOnly ? @"声音\n没有接上。" : @"低音量细调\n没有启动。"; text = _tapError ?: @""; button = @"再试一次"; }
    } else if (step == STEP_KEYS) {
        title = @"把音量键\n交给它。";
        text = [NSString stringWithFormat:@"在“辅助功能”里打开 %@。开着却没生效，就用“−”删掉再添加。", app];
        button = @"打开设置";
        skip = @"先跳过，只用菜单栏调";
    } else {
        title = [self keysEnabled] ? @"好了，按一下\n音量键试试。" : @"好了，点菜单栏\n的喇叭试试。";
    }

    _headline.stringValue = title;
    NSMutableParagraphStyle *airy = [[NSMutableParagraphStyle alloc] init];
    airy.lineSpacing = 6;
    _detail.attributedStringValue = [[NSAttributedString alloc] initWithString:text attributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:16], NSForegroundColorAttributeName: inkColor(),
        NSParagraphStyleAttributeName: airy }];
    _detail.hidden = step == STEP_DONE;
    _options.hidden = step != STEP_DONE;
    [_primary setText:button];
    _secondary.hidden = skip == nil;
    [_secondary setText:skip ?: @""];

    // 还剩几步，左边就显示几；越接近完成，画面越安静
    static const int kHeat[] = { 20, 36, 56, 74 };
    _stepDots.level = kHeat[left];
    _stepDots.text = left ? [NSString stringWithFormat:@"%d", left] : @"v";
    _stepLeft.stringValue = left ? [NSString stringWithFormat:@"还剩 %d 步", left] : @"都好了";
    if (step != _step) { _step = step; [_stepDots pulseAt:NSMakePoint(1, 0.85) strength:1.1]; }

    [_loginSwitch show:[self loginState] == NSControlStateValueOn enabled:YES];
    NSInteger chosen = [self loudnessIndex];
    _loudnessTitle.hidden = _macOnly;
    _macNote.hidden = !_macOnly;
    for (MVButton *b in _loudness) {
        b.hidden = _macOnly;
        BOOL on = b.tag == chosen;
        b.fill = on ? accentColor() : softFill();
        b.ink = on ? NSColor.whiteColor : inkColor();
        [b setText:b.accessibilityLabel];
        b.needsDisplay = YES;
    }

    NSString *other = nil;
    for (NSRunningApplication *a in NSWorkspace.sharedWorkspace.runningApplications) {
        if ([@[ @"BetterDisplay", @"MonitorControl", @"Lunar" ] containsObject:a.localizedName ?: @""]) other = a.localizedName;
    }
    _conflict.stringValue = other
        ? [NSString stringWithFormat:@"%@ 正在运行，会抢音量键，请只留一个。", other] : @"";
}

- (void)primaryClicked:(id)sender {
    if (_step == STEP_MONITOR) [self monitorButton:nil];
    else if (_step == STEP_AUDIO) [self audioButton:nil];
    else if (_step == STEP_KEYS) [self keysButton:nil];
    else [_window performClose:nil];
}

- (void)secondaryClicked:(id)sender {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (_step == STEP_MONITOR) { [self toggleMacOnly:nil]; return; }
    if (_step == STEP_AUDIO) [defaults setBool:YES forKey:kFineOff];
    if (_step == STEP_KEYS) [defaults setBool:YES forKey:kSkipKeys];
    [self updateUI];
}

- (void)openURL:(NSString *)url {
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:url]];
}

- (void)monitorButton:(id)sender {
    if (_found && !_outputIsMonitor) [self openSoundSettings];
    else [self rescan:nil];
}

- (void)openSoundSettings {
    [self openURL:@"x-apple.systempreferences:com.apple.Sound-Settings.extension"];
}

- (void)audioButton:(id)sender {
    if (_perm == PERM_UNKNOWN) [self requestAudioPermission];
    else if (_perm == PERM_DENIED) [self openURL:@"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"];
    else [self rescan:nil];
}

- (void)keysButton:(id)sender {
    // 第一次由系统弹窗引导，同时把本程序加进“辅助功能”的列表；以后直接打开设置
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (![defaults boolForKey:kAskedKeys]) {
        [defaults setBool:YES forKey:kAskedKeys];
        NSDictionary *ask = @{ (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES };
        AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)ask);
    } else {
        [self openURL:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"];
    }
}

- (void)showAbout:(id)sender {
    [NSApp activate];
    [NSApp orderFrontStandardAboutPanel:nil];
}

// ---- 界面截图：不需要显示器，用来在编译后检查界面，也用在说明文档里

- (void)save:(NSView *)view background:(NSColor *)background dark:(BOOL)dark to:(NSString *)path {
    NSSize size = view.bounds.size;
    NSAppearance *look = [NSAppearance appearanceNamed:dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
    NSWindow *stage = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, size.width, size.height)
                          styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    stage.releasedWhenClosed = NO;
    stage.appearance = look;
    MVCanvas *paper = [[MVCanvas alloc] initWithFrame:view.bounds];
    paper.fill = background;
    stage.contentView = paper;
    [paper addSubview:view];
    [view setFrameOrigin:NSZeroPoint];
    [paper layoutSubtreeIfNeeded];

    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
        pixelsWide:(NSInteger)size.width * 2 pixelsHigh:(NSInteger)size.height * 2 bitsPerSample:8 samplesPerPixel:4
        hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    rep.size = size;
    [paper cacheDisplayInRect:paper.bounds toBitmapImageRep:rep];
    [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:YES];
    [view removeFromSuperview];
}

- (void)writeSnapshotsTo:(NSString *)folder {
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:NULL];
    _sampling = _found = _connected = _outputIsMonitor = YES;
    _name = @"DELL S2725QS";
    _reply = DDC_OK;
    _outputLabel = _name;
    _failures = 2;
    _perm = PERM_GRANTED;
    hw_floor = 4;
    [self buildPanel];
    [self buildHUD];
    [self buildSettings];
    NSView *settings = _window.contentView, *hud = _hud.contentView;     // 截图时会离开原来的窗口，先记下来
    for (int dark = 0; dark < 2; dark++) {
        NSString *(^file)(NSString *) = ^(NSString *name) {
            return [folder stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-%@.png", name, dark ? @"dark" : @"light"]];
        };
        void (^panel)(int, BOOL, NSString *) = ^(int volume, BOOL output, NSString *name) {
            self->_volume = volume;
            self->_outputIsMonitor = output;
            self->_dragLearned = volume != 18;
            [self updateUI];
            [self->_dots settle];
            [self save:self->_panelView background:nil dark:dark to:file(name)];
        };
        void (^setup)(BOOL, int, NSString *) = ^(BOOL connected, int perm, NSString *name) {
            self->_connected = connected;
            self->_reply = connected ? DDC_OK : DDC_IO_ERROR;
            self->_perm = perm;
            [self updateUI];
            [self->_stepDots settle];
            [self save:settings background:nil dark:dark to:file(name)];
        };
        panel(18, YES, @"panel-18");
        panel(50, NO, @"panel-50-notice");
        panel(100, YES, @"panel-100");
        panel(0, YES, @"panel-0");
        setup(NO, PERM_UNKNOWN, @"setup-monitor");
        setup(YES, PERM_UNKNOWN, @"setup-audio");
        setup(YES, PERM_GRANTED, @"setup-done");
        // 电视之类不听指令的显示器
        _outputLabel = @"客厅电视";
        _macOnly = _soft = YES;
        setup(NO, PERM_UNKNOWN, @"setup-audio-tv");
        setup(NO, PERM_GRANTED, @"setup-done-tv");
        panel(30, YES, @"panel-tv");
        _macOnly = _soft = NO;
        _connected = YES;
        _outputLabel = _name;
        for (NSNumber *v in @[ @30, @72 ]) {
            _volume = v.intValue;
            [self updateHUD];
            [_hudDots settle];
            [self save:hud background:hexColor(0x9FB0A9, 1) dark:dark to:file([NSString stringWithFormat:@"hud-%@", v])];
        }
    }
}

@end

static CGEventRef onSystemKey(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *info) {
    MVApp *app = (__bridge MVApp *)info;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        [app reenableTap];
        return event;
    }
    if ((NSUInteger)type != NSEventTypeSystemDefined) return event;
    @autoreleasepool {
        NSEvent *e = [NSEvent eventWithCGEvent:event];
        return (e && [app handleSystemKey:e]) ? NULL : event;
    }
}

// 新打开的取代正在运行的旧版本，这样直接覆盖安装就能完成升级
static void replaceRunningCopies(NSString *bundleID) {
    for (NSRunningApplication *old in [NSRunningApplication runningApplicationsWithBundleIdentifier:bundleID]) {
        pid_t pid = old.processIdentifier;
        if (pid == getpid() || pid <= 0) continue;
        [old terminate];
        for (int i = 0; i < 30 && kill(pid, 0) == 0; i++) usleep(100000);
        if (kill(pid, 0) == 0) [old forceTerminate];
    }
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        gQueue = dispatch_queue_create("local.monitor-volume.ddc", DISPATCH_QUEUE_SERIAL);
        gAudioQueue = dispatch_queue_create("local.monitor-volume.audio", DISPATCH_QUEUE_SERIAL);
        loadTCC();
        if (argc > 2 && strcmp(argv[1], "--snapshot") == 0) {
            [NSApplication sharedApplication];
            [[[MVApp alloc] init] writeSnapshotsTo:[NSString stringWithUTF8String:argv[2]]];
            return 0;
        }
        if (!loadPrivateAPI()) {
            fprintf(stderr, "这台 Mac 上找不到所需的系统接口。\n");
            if (argc > 1) return 6;
            [NSApplication sharedApplication];
            NSAlert *alert = [[NSAlert alloc] init];
            alert.messageText = @"这台 Mac 暂时用不了";
            alert.informativeText = [NSString stringWithFormat:@"%@ 需要 Apple 芯片的 Mac。如果刚升级过 macOS，请看看有没有新版本。", appName()];
            [alert runModal];
            return 6;
        }
        if (argc > 1 && strcmp(argv[1], "--diagnose") == 0) return diagnose();

        NSString *bundleID = NSBundle.mainBundle.bundleIdentifier;
        if (bundleID) replaceRunningCopies(bundleID);

        NSApplication *app = NSApplication.sharedApplication;
        static MVApp *delegate;
        delegate = [[MVApp alloc] init];
        app.delegate = delegate;
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [app run];
    }
    return 0;
}
