// 界面用到的零件：颜色、声音点阵、按钮、开关、卡片。
#ifndef MONITOR_VOLUME_UI_H
#define MONITOR_VOLUME_UI_H

#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#include "core.h"

// ---------------------------------------------------------------- 颜色（浅色 / 深色）

static NSColor *hexColor(unsigned rgb, CGFloat alpha) {
    return [NSColor colorWithSRGBRed:((rgb >> 16) & 0xFF) / 255.0 green:((rgb >> 8) & 0xFF) / 255.0
                                blue:(rgb & 0xFF) / 255.0 alpha:alpha];
}

static NSColor *tone(unsigned light, unsigned dark) {
    return [NSColor colorWithName:nil dynamicProvider:^NSColor *(NSAppearance *appearance) {
        NSString *match = [appearance bestMatchFromAppearancesWithNames:
                           @[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]];
        return hexColor([match isEqualToString:NSAppearanceNameDarkAqua] ? dark : light, 1);
    }];
}

static NSColor *paper(void)       { return tone(0xF4F8F5, 0x141D1B); }      // 面板和窗口的底色
static NSColor *inkColor(void)    { return tone(0x0B1413, 0xEEF6F2); }
static NSColor *quietInk(void)    { return tone(0x43524E, 0xA9BAB5); }
static NSColor *softFill(void)    { return tone(0xDFE9E3, 0x26332F); }
static NSColor *accentColor(void) { return tone(0x007F74, 0x1FA295); }      // 开关、选中的选项
static NSColor *noticeFill(void)  { return tone(0xFFDF9E, 0x4A3A17); }
static NSColor *noticeInk(void)   { return tone(0x3D2A00, 0xFFE2A1); }

static NSColor *rampColor(const color_stop *stops, int n, double level, CGFloat alpha) {
    double c[3];
    color_at(stops, n, level, c);
    return [NSColor colorWithSRGBRed:c[0] green:c[1] blue:c[2] alpha:alpha];
}

// ---------------------------------------------------------------- 基础

// 坐标从左上角算起，排版更直观
@interface MVCanvas : NSView
@property (nonatomic, strong) NSColor *fill;
@property (nonatomic) CGFloat radius;
@end

@implementation MVCanvas
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)dirty {
    if (!self.fill) return;
    [self.fill setFill];
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:self.radius yRadius:self.radius] fill];
}
@end

static NSTextField *addLabel(NSView *parent, NSString *text, NSRect frame, CGFloat size, NSFontWeight weight,
                             NSColor *color) {
    NSTextField *label = [NSTextField wrappingLabelWithString:text];
    label.selectable = NO;
    label.font = [NSFont systemFontOfSize:size weight:weight];
    label.textColor = color;
    label.frame = frame;
    [parent addSubview:label];
    return label;
}

// ---------------------------------------------------------------- 声音点阵

typedef struct { double x, y, r, a; } MVRing;

// 整片会呼吸的像素：数字由点组成，波纹从显示器喇叭的位置荡开，越响颜色越烫、浪越大。
// 有 onChange 时它同时是滑块：点、拖、滚轮、方向键都能调。
@interface MVDots : NSView
@property (nonatomic) int level;                       // 决定颜色和波浪
@property (nonatomic, copy) NSString *text;            // 用点拼出来的字
@property (nonatomic) CGFloat cell;                    // 点与点的间距
@property (nonatomic) NSPoint textCenter;              // 文字中心，占画面的比例
@property (nonatomic) CGFloat textHeight;              // 字高，占画面高度的比例
@property (nonatomic) NSPoint source;                  // 波纹中心，占画面的比例
@property (nonatomic, copy) NSArray<NSValue *> *hush;  // 有字的地方，背景的点自己安静下来
@property (nonatomic) CGFloat trackY;                  // 滑轨的高度位置，占画面的比例；0 表示不画
@property (nonatomic) BOOL hinting;                    // 圆钮自己左右晃一晃，提示可以拖
@property (nonatomic) BOOL active;
@property (nonatomic) BOOL dragging;
@property (nonatomic, copy) void (^onChange)(int value);
- (void)pulseAt:(NSPoint)where strength:(double)strength;
- (void)settle;                                        // 直接跳到最终样子，不播放过渡
- (void)endDrag;
@end

@implementation MVDots {
    float *_mask, *_goal;
    int _cols, _rows;
    double _shown, _handle, _time, _scroll;       // _handle 是圆钮的位置，比颜色跟得更紧
    BOOL _dirty, _started;
    MVRing _rings[6];
    CADisplayLink *_link;
    CFTimeInterval _last;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _cell = 11;
        _textCenter = NSMakePoint(0.5, 0.5);
        _textHeight = 0.52;
        _source = NSMakePoint(0.5, 1.04);
        _text = @"";
        self.focusRingType = NSFocusRingTypeNone;
    }
    return self;
}

- (void)dealloc {
    [_link invalidate];
    free(_mask);
    free(_goal);
}

- (BOOL)isFlipped { return YES; }

- (void)setLevel:(int)level { if (level != _level) { _level = level; [self wake]; } }
- (void)setText:(NSString *)text { if (![text isEqualToString:_text]) { _text = [text copy]; _dirty = YES; [self wake]; } }
- (void)setActive:(BOOL)active { if (active != _active) { _active = active; [self wake]; } }
- (void)setHinting:(BOOL)hinting { if (hinting != _hinting) { _hinting = hinting; [self wake]; } }
- (void)setFrameSize:(NSSize)size { [super setFrameSize:size]; _dirty = YES; [self wake]; }
- (BOOL)still { return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion; }

// ---- 动画：看得见时才跑

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    [self wake];
}

- (void)wake {
    self.needsDisplay = YES;
    if (!self.window || [self still]) { [self sleep]; return; }
    if (_link) return;
    _last = 0;
    _link = [self displayLinkWithTarget:self selector:@selector(frame:)];
    _link.preferredFrameRateRange = CAFrameRateRangeMake(30, 60, 60);
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)sleep {
    [_link invalidate];
    _link = nil;
}

- (void)frame:(CADisplayLink *)link {
    if (!self.window.visible || [self still]) { [self sleep]; return; }
    double dt = _last > 0 ? clampd(link.timestamp - _last, 0.001, 0.05) : 1.0 / 60;
    _last = link.timestamp;
    [self advance:dt];
    self.needsDisplay = YES;
}

- (void)prepare {
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    int cols = MAX(4, (int)lround(w / _cell)), rows = MAX(3, (int)lround(h / _cell));
    if (cols != _cols || rows != _rows || !_mask) {
        free(_mask);
        free(_goal);
        _cols = cols;
        _rows = rows;
        _mask = calloc((size_t)(cols * rows), sizeof(float));
        _goal = calloc((size_t)(cols * rows), sizeof(float));
        _dirty = YES;
    }
    if (_dirty) {
        dots_spell(_text.UTF8String, _goal, cols, rows, w / cols, h / rows,
                   w * _textCenter.x, h * _textCenter.y, h * _textHeight);
        _dirty = NO;
    }
    if (!_started) {
        _started = YES;
        _shown = _handle = _level;
        memcpy(_mask, _goal, sizeof(float) * (size_t)(cols * rows));
    }
}

- (void)advance:(double)dt {
    [self prepare];
    _time += dt;
    _shown += (_level - _shown) * (1 - exp(-dt * 7));
    _handle += (_level - _handle) * (_dragging ? 1 : 1 - exp(-dt * 16));
    double span = hypot(self.bounds.size.width, self.bounds.size.height), ease = 1 - exp(-dt * 11);
    for (int i = 0; i < 6; i++) { _rings[i].r += dt * span * 0.75; _rings[i].a *= exp(-dt * 1.7); }
    for (int k = 0; k < _cols * _rows; k++) {
        double lag = sin(k * 12.9898);                     // 每个点快慢不同，数字变化时像水一样流过去
        _mask[k] += (float)((_goal[k] - _mask[k]) * ease * (0.55 + 0.45 * lag * lag));
    }
}

- (void)settle {
    _started = NO;
    memset(_rings, 0, sizeof _rings);
    [self prepare];
    self.needsDisplay = YES;
}

- (void)pulseAt:(NSPoint)where strength:(double)strength {
    if ([self still]) return;
    int weakest = 0;
    for (int i = 1; i < 6; i++) if (_rings[i].a < _rings[weakest].a) weakest = i;
    _rings[weakest] = (MVRing){ where.x * self.bounds.size.width, where.y * self.bounds.size.height, 0, strength };
    [self wake];
}

- (void)drawRect:(NSRect)dirty {
    if ([self still]) _started = NO;
    [self prepare];
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    double cw = w / _cols, ch = h / _rows, cell = fmin(cw, ch), span = hypot(w, h);
    double a = pow(_shown / 100, 0.8), shake = ![self still] && a > 0.78 ? (a - 0.78) * cell * 1.5 : 0;
    double sx = _source.x * w, sy = _source.y * h, soft = cell * 3;
    BOOL track = _trackY > 0 && [self usable];
    if (track) { sx = [self handleX]; sy = _trackY * h; }      // 声音从你手里的圆钮荡开

    [rampColor(kGround, 6, _shown, 1) setFill];
    NSRectFill(self.bounds);

    CGMutablePathRef back = CGPathCreateMutable(), front = CGPathCreateMutable();
    for (int j = 0; j < _rows; j++) for (int i = 0; i < _cols; i++) {
        double x0 = (i + 0.5) * cw, y0 = (j + 0.5) * ch, m = _mask[j * _cols + i];
        double wave = dots_wave(hypot(x0 - sx, y0 - sy), span, _shown, _time);
        for (int k = 0; k < 6; k++) {
            if (_rings[k].a < 0.02) continue;
            double q = (hypot(x0 - _rings[k].x, y0 - _rings[k].y) - _rings[k].r) / (span * 0.045);
            wave += _rings[k].a * exp(-q * q);
        }
        for (NSValue *zone in _hush) {
            NSRect z = zone.rectValue;
            double dx = fmax(fmax(z.origin.x * w - x0, x0 - NSMaxX(z) * w), 0);
            double dy = fmax(fmax(z.origin.y * h - y0, y0 - NSMaxY(z) * h), 0), off = hypot(dx, dy);
            if (off < soft) wave *= 0.06 + 0.94 * off / soft;
        }
        double r = cell * dots_radius(m, wave, 0.012 * sin(_time * 0.9 + i * 0.35 + j * 0.22));
        double x = x0, y = y0 - wave * cell * 0.45;
        if (shake > 0) { x += (drand48() - 0.5) * shake; y += (drand48() - 0.5) * shake; }
        CGPathAddEllipseInRect(m > 0.35 ? front : back, NULL, CGRectMake(x - r, y - r, 2 * r, 2 * r));
    }
    CGContextAddPath(ctx, back);
    [rampColor(kInk, 4, _shown, 0.34 + 0.2 * a) setFill];
    CGContextFillPath(ctx);
    CGContextAddPath(ctx, front);
    [rampColor(kInk, 4, _shown, 1) setFill];
    CGContextFillPath(ctx);
    CGPathRelease(back);
    CGPathRelease(front);
    if (track) [self drawTrackAt:_trackY * h];
}

static const CGFloat kInset = 24;

- (double)handleX {
    double x = slider_x(_handle, self.bounds.size.width, kInset);
    if (!_hinting || _dragging || [self still]) return x;
    double t = fmod(_time, 2.8);                           // 晃两下，停一会儿，再晃
    return t < 1.2 ? x + 13 * sin(t / 1.2 * 12.566) * (1 - t / 1.2) : x;
}

- (void)drawTrackAt:(CGFloat)y {
    CGFloat w = self.bounds.size.width, x = [self handleX], r = _dragging ? 17 : 15;
    int n = (int)lround((w - 2 * kInset) / 9);
    for (int i = 0; i <= n; i++) {
        double at = kInset + (w - 2 * kInset) * i / n, size = at <= x ? 3 : 2;
        [[NSColor.whiteColor colorWithAlphaComponent:at <= x ? 1 : 0.5] setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(at - size, y - size, 2 * size, 2 * size)] fill];
    }
    [NSGraphicsContext saveGraphicsState];
    NSShadow *shadow = [[NSShadow alloc] init];
    shadow.shadowColor = [NSColor.blackColor colorWithAlphaComponent:0.35];
    shadow.shadowBlurRadius = 6;
    shadow.shadowOffset = NSMakeSize(0, -2);
    [shadow set];
    [NSColor.whiteColor setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x - r, y - r, 2 * r, 2 * r)] fill];
    [NSGraphicsContext restoreGraphicsState];

    NSBezierPath *arrows = [NSBezierPath bezierPath];          // 圆钮上的左右箭头
    for (int side = -1; side <= 1; side += 2) {
        [arrows moveToPoint:NSMakePoint(x + side * 4, y - 4.5)];
        [arrows lineToPoint:NSMakePoint(x + side * 8, y)];
        [arrows lineToPoint:NSMakePoint(x + side * 4, y + 4.5)];
    }
    arrows.lineWidth = 2.4;
    arrows.lineCapStyle = NSLineCapStyleRound;
    arrows.lineJoinStyle = NSLineJoinStyleRound;
    [rampColor(kGround, 6, _shown, 1) setStroke];
    [arrows stroke];
}

// ---- 滑块

- (BOOL)usable { return _active && self.onChange != nil; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)acceptsFirstResponder { return [self usable]; }
- (BOOL)mouseDownCanMoveWindow { return self.onChange == nil; }

- (void)resetCursorRects {
    if ([self usable]) [self addCursorRect:self.bounds cursor:NSCursor.resizeLeftRightCursor];
}

- (void)change:(int)value {
    value = MAX(0, MIN(100, value));
    if (value != _level && self.onChange) self.onChange(value);
}

- (void)follow:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    [self change:slider_value(p.x, self.bounds.size.width, kInset)];
}

- (void)mouseDown:(NSEvent *)event {
    if (!self.onChange) { [super mouseDown:event]; return; }
    if (![self usable]) return;
    self.dragging = YES;
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    [self pulseAt:NSMakePoint(p.x / self.bounds.size.width, p.y / self.bounds.size.height) strength:0.6];
    [self follow:event];
}

- (void)mouseDragged:(NSEvent *)event { if ([self usable] && self.dragging) [self follow:event]; }
- (void)mouseUp:(NSEvent *)event { [self endDrag]; }
- (void)endDrag { self.dragging = NO; }

- (void)scrollWheel:(NSEvent *)event {
    if (![self usable]) return;
    double d = fabs(event.scrollingDeltaY) >= fabs(event.scrollingDeltaX) ? event.scrollingDeltaY
                                                                          : -event.scrollingDeltaX;
    if (event.directionInvertedFromDevice) d = -d;
    _scroll += event.hasPreciseScrollingDeltas ? d * 0.25 : d * 2;
    int step = (int)_scroll;
    if (!step) return;
    _scroll -= step;
    [self change:_level + step];
}

- (void)keyDown:(NSEvent *)event {
    unichar key = event.charactersIgnoringModifiers.length ? [event.charactersIgnoringModifiers characterAtIndex:0] : 0;
    int step = event.modifierFlags & NSEventModifierFlagShift ? 1 : 5;
    if (key == NSRightArrowFunctionKey || key == NSUpArrowFunctionKey) [self change:_level + step];
    else if (key == NSLeftArrowFunctionKey || key == NSDownArrowFunctionKey) [self change:_level - step];
    else [super keyDown:event];
}

- (BOOL)isAccessibilityElement { return YES; }
- (NSString *)accessibilityRole { return self.onChange ? NSAccessibilitySliderRole : NSAccessibilityImageRole; }
- (NSString *)accessibilityLabel { return self.onChange ? @"显示器音量" : _text; }
- (id)accessibilityValue { return self.onChange ? @(_level) : nil; }
- (id)accessibilityMinValue { return @0; }
- (id)accessibilityMaxValue { return @100; }
- (BOOL)accessibilityPerformIncrement { [self change:_level + 5]; return YES; }
- (BOOL)accessibilityPerformDecrement { [self change:_level - 5]; return YES; }

@end

// ---------------------------------------------------------------- 按钮和开关

@interface MVButton : NSButton
@property (nonatomic, strong) NSColor *fill;
@property (nonatomic, strong) NSColor *ink;
@property (nonatomic) CGFloat radius;               // 默认两头圆
@property (nonatomic) CGFloat fontSize;
@end

@implementation MVButton

+ (instancetype)buttonIn:(NSView *)parent frame:(NSRect)frame target:(id)target action:(SEL)action {
    MVButton *b = [[self alloc] initWithFrame:frame];
    b.bordered = NO;
    b.title = @"";
    b.target = target;
    b.action = action;
    b.fill = softFill();
    b.ink = inkColor();
    b.radius = frame.size.height / 2;
    b.fontSize = 13;
    [b setButtonType:NSButtonTypeMomentaryPushIn];
    ((NSButtonCell *)b.cell).highlightsBy = NSNoCellMask;
    [parent addSubview:b];
    return b;
}

// 通话提醒会在别的软件前面弹出来，这时一下就要点得动
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (void)setText:(NSString *)text {
    NSMutableParagraphStyle *center = [[NSMutableParagraphStyle alloc] init];
    center.alignment = NSTextAlignmentCenter;
    NSFontWeight weight = self.fontSize > 16 ? NSFontWeightHeavy : NSFontWeightSemibold;
    self.attributedTitle = [[NSAttributedString alloc] initWithString:text attributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:self.fontSize weight:weight],
        NSForegroundColorAttributeName: self.ink, NSParagraphStyleAttributeName: center }];
}

- (void)setSymbol:(NSString *)name size:(CGFloat)size label:(NSString *)label {
    NSImage *image = [NSImage imageWithSystemSymbolName:name accessibilityDescription:label];
    self.image = [image imageWithSymbolConfiguration:
                  [NSImageSymbolConfiguration configurationWithPointSize:size weight:NSFontWeightBold]];
    self.imagePosition = NSImageOnly;
    self.contentTintColor = self.ink;
    self.toolTip = label;
}

- (void)drawRect:(NSRect)dirty {
    // 按下去时整个按钮往里缩一点
    NSRect box = self.highlighted ? NSInsetRect(self.bounds, 2, 1.5) : self.bounds;
    [self.fill setFill];
    [[NSBezierPath bezierPathWithRoundedRect:box xRadius:self.radius yRadius:self.radius] fill];
    [super drawRect:dirty];
}

@end

@interface MVSwitch : NSButton
@end

@implementation MVSwitch {
    double _knob;                       // 圆钮的位置，0 在左，1 在右
    CADisplayLink *_link;
}

+ (instancetype)switchIn:(NSView *)parent at:(NSPoint)origin label:(NSString *)label target:(id)target action:(SEL)action {
    MVSwitch *s = [[self alloc] initWithFrame:NSMakeRect(origin.x, origin.y, 60, 34)];
    [s setButtonType:NSButtonTypeToggle];
    s.bordered = NO;
    s.title = @"";
    s.target = target;
    s.action = action;
    s.accessibilityLabel = label;
    [parent addSubview:s];
    return s;
}

- (void)dealloc { [_link invalidate]; }

- (NSString *)accessibilitySubrole { return NSAccessibilitySwitchSubrole; }

- (void)show:(BOOL)on enabled:(BOOL)enabled {
    self.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    self.enabled = enabled;
    self.needsDisplay = YES;
    if (!self.window.visible || NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion) { _knob = on; return; }
    if (_link || fabs(_knob - on) < 0.01) return;
    _link = [self displayLinkWithTarget:self selector:@selector(frame:)];
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)frame:(CADisplayLink *)link {
    double goal = self.state == NSControlStateValueOn;
    _knob += (goal - _knob) * 0.28;
    if (fabs(_knob - goal) < 0.01) { _knob = goal; [_link invalidate]; _link = nil; }
    self.needsDisplay = YES;
}

- (void)drawRect:(NSRect)dirty {
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height, alpha = self.enabled ? 1 : 0.4;
    NSBezierPath *track = [NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:h / 2 yRadius:h / 2];
    [[tone(0x9AAAA4, 0x4A5A55) colorWithAlphaComponent:alpha] setFill];
    [track fill];
    [[accentColor() colorWithAlphaComponent:alpha * _knob] setFill];
    [track fill];
    [[NSColor.whiteColor colorWithAlphaComponent:self.enabled ? 1 : 0.7] setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(4 + (w - h) * _knob, 4, h - 8, h - 8)] fill];
}

@end

#endif
