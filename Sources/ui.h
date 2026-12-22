// 界面用到的零件：颜色、音量阶梯、按钮、开关、卡片、步骤标记。
#ifndef MONITOR_VOLUME_UI_H
#define MONITOR_VOLUME_UI_H

#import <Cocoa/Cocoa.h>
#include "core.h"

// ---------------------------------------------------------------- 颜色（浅色 / 深色）

static NSColor *hexColor(unsigned rgb, CGFloat alpha) {
    return [NSColor colorWithSRGBRed:((rgb >> 16) & 0xFF) / 255.0 green:((rgb >> 8) & 0xFF) / 255.0
                                blue:(rgb & 0xFF) / 255.0 alpha:alpha];
}

static NSColor *tone(unsigned light, CGFloat lightAlpha, unsigned dark, CGFloat darkAlpha) {
    return [NSColor colorWithName:nil dynamicProvider:^NSColor *(NSAppearance *appearance) {
        NSString *match = [appearance bestMatchFromAppearancesWithNames:
                           @[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]];
        return [match isEqualToString:NSAppearanceNameDarkAqua] ? hexColor(dark, darkAlpha)
                                                                : hexColor(light, lightAlpha);
    }];
}

static NSColor *accentColor(void)    { return tone(0x0F9C95, 1, 0x4FDCCF, 1); }     // 阶梯、开关
static NSColor *primaryFill(void)    { return tone(0x0B7F7A, 1, 0x4FDCCF, 1); }     // 主按钮
static NSColor *primaryInk(void)     { return tone(0xFFFFFF, 1, 0x06302D, 1); }
static NSColor *emptyColor(void)     { return tone(0x15303A, 0.15, 0xFFFFFF, 0.18); }
static NSColor *softFill(void)       { return tone(0x15303A, 0.07, 0xFFFFFF, 0.12); }
static NSColor *lineColor(void)      { return tone(0x15303A, 0.10, 0xFFFFFF, 0.12); }
static NSColor *windowFill(void)     { return tone(0xF4F7F7, 1, 0x1A2325, 1); }
static NSColor *cardFill(void)       { return tone(0xFFFFFF, 1, 0x253032, 1); }
static NSColor *noticeFill(void)     { return tone(0xFFE9B8, 1, 0x4A3A17, 1); }
static NSColor *noticeInk(void)      { return tone(0x4A3300, 1, 0xFFE2A1, 1); }
static NSColor *noticeButton(void)   { return tone(0xF3BE4B, 1, 0xFFD479, 1); }

// ---------------------------------------------------------------- 基础

// 坐标从左上角算起，排版更直观
@interface MVCanvas : NSView
@property (nonatomic, strong) NSColor *fill;
@end

@implementation MVCanvas
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)dirty {
    if (!self.fill) return;
    [self.fill setFill];
    NSRectFill(self.bounds);
}
@end

@interface MVCard : MVCanvas
@property (nonatomic) CGFloat radius;
@property (nonatomic) BOOL outlined;
@property (nonatomic, copy) NSArray<NSValue *> *lines;       // 分隔线：x、y、宽度
@end

@implementation MVCard
- (void)drawRect:(NSRect)dirty {
    NSRect box = self.outlined ? NSInsetRect(self.bounds, 0.5, 0.5) : self.bounds;
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:box xRadius:self.radius yRadius:self.radius];
    [self.fill setFill];
    [path fill];
    [lineColor() set];
    if (self.outlined) [path stroke];
    for (NSValue *line in self.lines) NSRectFillUsingOperation(line.rectValue, NSCompositingOperationSourceOver);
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

// ---------------------------------------------------------------- 音量阶梯

// 一排由低到高的小条，既是显示也是滑块：点、拖、滚轮、左右方向键都能调
@interface MVBars : NSView
@property (nonatomic) int value;
@property (nonatomic) int count;
@property (nonatomic) CGFloat barWidth;
@property (nonatomic) CGFloat lowest;
@property (nonatomic) BOOL active;                 // 连上显示器后才能调
@property (nonatomic) BOOL dragging;
@property (nonatomic, copy) void (^onChange)(int value);
@property (nonatomic, copy) void (^onRelease)(void);
@end

@implementation MVBars {
    double _scroll;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _count = 25;
        _barWidth = 6;
        _lowest = 8;
        self.focusRingType = NSFocusRingTypeNone;
    }
    return self;
}

- (void)setValue:(int)value {
    if (value == _value) return;
    _value = value;
    self.needsDisplay = YES;
}

- (void)setActive:(BOOL)active {
    if (active == _active) return;
    _active = active;
    self.needsDisplay = YES;
}

- (void)drawRect:(NSRect)dirty {
    NSColor *on = accentColor(), *off = emptyColor();
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    for (int i = 0; i < _count; i++) {
        NSRect bar = NSMakeRect(bar_left(i, _count, w, _barWidth), 0, _barWidth, bar_height(i, _count, _lowest, h));
        [(_active && bar_lit(i, _count, _value)) ? on : off setFill];
        [[NSBezierPath bezierPathWithRoundedRect:bar xRadius:_barWidth / 2 yRadius:_barWidth / 2] fill];
    }
}

- (BOOL)usable { return _active && self.onChange != nil; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)acceptsFirstResponder { return [self usable]; }
- (BOOL)mouseDownCanMoveWindow { return NO; }

- (void)change:(int)value {
    value = MAX(0, MIN(100, value));
    if (value == _value) return;
    self.value = value;
    if (self.onChange) self.onChange(value);
}

- (void)follow:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    [self change:slider_value(p.x, self.bounds.size.width, _barWidth / 2)];
}

- (void)mouseDown:(NSEvent *)event {
    if (![self usable]) return;
    self.dragging = YES;
    [self follow:event];               // 点任意位置，直接跳过去
}

- (void)mouseDragged:(NSEvent *)event {
    if ([self usable] && self.dragging) [self follow:event];
}

- (void)mouseUp:(NSEvent *)event {
    [self endDrag];
}

- (void)endDrag {
    if (!self.dragging) return;
    self.dragging = NO;
    if (self.onRelease) self.onRelease();
}

- (void)scrollWheel:(NSEvent *)event {
    if (![self usable]) return;
    double d = fabs(event.scrollingDeltaY) >= fabs(event.scrollingDeltaX) ? event.scrollingDeltaY
                                                                          : -event.scrollingDeltaX;
    if (event.directionInvertedFromDevice) d = -d;
    _scroll += event.hasPreciseScrollingDeltas ? d * 0.25 : d * 2;
    int step = (int)_scroll;
    if (!step) return;
    _scroll -= step;
    [self change:_value + step];
}

- (void)keyDown:(NSEvent *)event {
    unichar key = event.charactersIgnoringModifiers.length ? [event.charactersIgnoringModifiers characterAtIndex:0] : 0;
    int step = event.modifierFlags & NSEventModifierFlagShift ? 1 : 5;
    if (key == NSRightArrowFunctionKey || key == NSUpArrowFunctionKey) [self change:_value + step];
    else if (key == NSLeftArrowFunctionKey || key == NSDownArrowFunctionKey) [self change:_value - step];
    else [super keyDown:event];
}

- (BOOL)isAccessibilityElement { return YES; }
- (NSString *)accessibilityRole { return NSAccessibilitySliderRole; }
- (NSString *)accessibilityLabel { return @"显示器音量"; }
- (id)accessibilityValue { return @(_value); }
- (id)accessibilityMinValue { return @0; }
- (id)accessibilityMaxValue { return @100; }
- (BOOL)accessibilityPerformIncrement { [self change:_value + 5]; return YES; }
- (BOOL)accessibilityPerformDecrement { [self change:_value - 5]; return YES; }

@end

// ---------------------------------------------------------------- 按钮和开关

@interface MVButton : NSButton
@property (nonatomic, strong) NSColor *fill;
@property (nonatomic, strong) NSColor *ink;
@end

@implementation MVButton

+ (instancetype)buttonIn:(NSView *)parent frame:(NSRect)frame target:(id)target action:(SEL)action {
    MVButton *b = [[self alloc] initWithFrame:frame];
    b.bordered = NO;
    b.title = @"";
    b.target = target;
    b.action = action;
    b.fill = softFill();
    b.ink = NSColor.labelColor;
    [b setButtonType:NSButtonTypeMomentaryPushIn];
    ((NSButtonCell *)b.cell).highlightsBy = NSNoCellMask;
    [parent addSubview:b];
    return b;
}

- (void)setText:(NSString *)text {
    NSMutableParagraphStyle *center = [[NSMutableParagraphStyle alloc] init];
    center.alignment = NSTextAlignmentCenter;
    self.attributedTitle = [[NSAttributedString alloc] initWithString:text attributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: self.ink, NSParagraphStyleAttributeName: center }];
}

- (void)setSymbol:(NSString *)name size:(CGFloat)size label:(NSString *)label {
    NSImage *image = [NSImage imageWithSystemSymbolName:name accessibilityDescription:label];
    self.image = [image imageWithSymbolConfiguration:
                  [NSImageSymbolConfiguration configurationWithPointSize:size weight:NSFontWeightMedium]];
    self.imagePosition = NSImageOnly;
    self.contentTintColor = self.ink;
    self.toolTip = label;
}

- (void)drawRect:(NSRect)dirty {
    CGFloat r = self.bounds.size.height / 2;
    [self.fill setFill];
    NSBezierPath *pill = [NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:r yRadius:r];
    [pill fill];
    if (self.highlighted) {
        [[NSColor.blackColor colorWithAlphaComponent:0.12] setFill];
        [pill fill];
    }
    [super drawRect:dirty];
}

@end

@interface MVSwitch : NSButton
@end

@implementation MVSwitch

+ (instancetype)switchIn:(NSView *)parent at:(NSPoint)origin label:(NSString *)label target:(id)target action:(SEL)action {
    MVSwitch *s = [[self alloc] initWithFrame:NSMakeRect(origin.x, origin.y, 44, 26)];
    [s setButtonType:NSButtonTypeToggle];
    s.bordered = NO;
    s.title = @"";
    s.target = target;
    s.action = action;
    s.accessibilityLabel = label;
    [parent addSubview:s];
    return s;
}

- (NSString *)accessibilitySubrole { return NSAccessibilitySwitchSubrole; }

- (void)drawRect:(NSRect)dirty {
    BOOL on = self.state == NSControlStateValueOn;
    CGFloat alpha = self.enabled ? 1 : 0.4, w = self.bounds.size.width, h = self.bounds.size.height;
    [[on ? accentColor() : tone(0x15303A, 0.24, 0xFFFFFF, 0.26) colorWithAlphaComponent:on ? alpha : 0.24 * alpha] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:h / 2 yRadius:h / 2] fill];
    NSRect knob = NSMakeRect(on ? w - h + 2 : 2, 2, h - 4, h - 4);
    [NSGraphicsContext saveGraphicsState];
    NSShadow *shadow = [[NSShadow alloc] init];
    shadow.shadowColor = [NSColor.blackColor colorWithAlphaComponent:0.25];
    shadow.shadowBlurRadius = 2;
    shadow.shadowOffset = NSMakeSize(0, -1);
    [shadow set];
    [[NSColor.whiteColor colorWithAlphaComponent:self.enabled ? 1 : 0.7] setFill];
    [[NSBezierPath bezierPathWithOvalInRect:knob] fill];
    [NSGraphicsContext restoreGraphicsState];
}

@end

// ---------------------------------------------------------------- 设置窗口里的一步

@interface MVBadge : NSView
@property (nonatomic) int number;
@property (nonatomic) int look;                    // 0 还没轮到，1 现在做，2 已完成
@end

@implementation MVBadge

- (void)setLook:(int)look { _look = look; self.needsDisplay = YES; }

- (void)drawRect:(NSRect)dirty {
    NSRect box = NSInsetRect(self.bounds, 1, 1);
    NSBezierPath *circle = [NSBezierPath bezierPathWithOvalInRect:box];
    if (_look == 2) {
        [accentColor() setFill];
        [circle fill];
        CGFloat s = self.bounds.size.width / 24;
        NSBezierPath *check = [NSBezierPath bezierPath];
        [check moveToPoint:NSMakePoint(7 * s, 11.6 * s)];
        [check lineToPoint:NSMakePoint(10.4 * s, 8.3 * s)];
        [check lineToPoint:NSMakePoint(17 * s, 15.2 * s)];
        check.lineWidth = 2.2 * s;
        check.lineCapStyle = NSLineCapStyleRound;
        check.lineJoinStyle = NSLineJoinStyleRound;
        [primaryInk() setStroke];
        [check stroke];
        return;
    }
    [_look == 1 ? accentColor() : emptyColor() setStroke];
    circle.lineWidth = 2;
    [circle stroke];
    NSString *text = [NSString stringWithFormat:@"%d", _number];
    NSDictionary *style = @{ NSFontAttributeName: [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: _look == 1 ? accentColor() : NSColor.secondaryLabelColor };
    NSSize size = [text sizeWithAttributes:style];
    [text drawAtPoint:NSMakePoint((self.bounds.size.width - size.width) / 2,
                                  (self.bounds.size.height - size.height) / 2) withAttributes:style];
}

@end

@interface MVStep : NSObject
@property (nonatomic, strong) MVBadge *badge;
@property (nonatomic, strong) NSTextField *detail;
@property (nonatomic, strong) MVButton *button;
@property (nonatomic) BOOL done;
@end

@implementation MVStep

// top 是这一行在卡片里的位置，行高 70
+ (instancetype)stepIn:(NSView *)card top:(CGFloat)top number:(int)number title:(NSString *)title
                target:(id)target action:(SEL)action {
    MVStep *step = [[MVStep alloc] init];
    step.badge = [[MVBadge alloc] initWithFrame:NSMakeRect(16, top + 23, 24, 24)];
    step.badge.number = number;
    [card addSubview:step.badge];
    addLabel(card, title, NSMakeRect(54, top + 9, 260, 18), 13.5, NSFontWeightSemibold, NSColor.labelColor);
    step.detail = addLabel(card, @"", NSMakeRect(54, top + 28, 268, 34), 12, NSFontWeightRegular,
                           NSColor.secondaryLabelColor);
    step.button = [MVButton buttonIn:card frame:NSMakeRect(336, top + 20, 92, 30) target:target action:action];
    return step;
}

- (void)setDone:(BOOL)done detail:(NSString *)detail button:(NSString *)button {
    self.done = done;
    self.detail.stringValue = detail;
    NSRect frame = self.detail.frame;
    frame.size.width = button ? 268 : 374;
    self.detail.frame = frame;
    self.button.hidden = button == nil;
    self.button.title = button ?: @"";
}

// 轮到这一步时按钮变成主按钮，一眼就知道下一步点哪里
- (void)setCurrent:(BOOL)current {
    self.badge.look = self.done ? 2 : current ? 1 : 0;
    self.button.fill = current ? primaryFill() : softFill();
    self.button.ink = current ? primaryInk() : NSColor.labelColor;
    if (!self.button.hidden) [self.button setText:self.button.title];
    self.button.needsDisplay = YES;
}

@end

#endif
