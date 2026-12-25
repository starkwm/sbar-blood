// AppKit panels, text and clicks for sbar. Every call runs on the main thread.
// Structured values cross the boundary as UTF-8 JSON; see bar.blood for their shapes.
#import <AppKit/AppKit.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <unistd.h>

enum { EVENT_CLICK = 1, EVENT_SCREENS = 2, EVENT_MISS = 3, EVENT_SLEEP = 4, EVENT_WAKE = 5, EVENT_SPACES = 6,
    EVENT_MENU = 7, EVENT_MENU_OPEN = 8, EVENT_MENU_CLOSED = 9 };

/// Matches `Packet` in bar.blood.
typedef struct { uint32_t kind, display, depth, index, generation, entry; } Packet;

static int ends[2] = {-1, -1};
static NSMutableDictionary<NSNumber *, NSPanel *> *panels;
static CFRunLoopObserverRef observer;
static id menuBeganToken, menuEndedToken, screenToken, sleepToken, wakeToken, spaceToken, outsideMonitor, mouseMonitor;
/// The open popovers; the one at position 0 has depth 1.
static NSMutableArray<NSPopover *> *popovers;

/// What `sbar_serve_menus` was given.
static struct {
    int32_t (*turn)(uint64_t app, uint64_t socket, int32_t newSecond);
    uint64_t app, socket;
    int32_t signals;
} menus = {.signals = -1};

static NSTimer *menuTimer;
/// The window of the item whose menu is opening.
static NSWindow *menuWindow;

static void post(Packet packet) {
    while (write(ends[1], &packet, sizeof packet) < 0 && errno == EINTR) {}
}

static BOOL isReadable(int fd) {
    struct pollfd waiting = {.fd = fd, .events = POLLIN};
    return fd >= 0 && poll(&waiting, 1, 0) > 0;
}

/// Starts taking the main loop's turns. A menu, whether an item's or that of selected text, has a loop of its
/// own that keeps the main one from running.
static void menuBegan(NSMenu *menu) {
    NSWindow *window = menuWindow ?: NSApp.currentEvent.window;
    // A turn may close the popover that the menu is in, whose views the menu still needs.
    NSArray *kept = popovers.copy;
    __block time_t second = time(NULL);
    [menuTimer invalidate];
    menuTimer = [NSTimer timerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *timer) {
        time_t now = time(NULL);
        BOOL stays = !menus.turn || menus.turn(menus.app, menus.socket, now != second);
        second = now;
        BOOL closed = window && !window.visible;
        if (!stays || closed || isReadable(menus.signals)) [menu cancelTracking];
        (void)kept;
    }];
    [NSRunLoop.mainRunLoop addTimer:menuTimer forMode:NSEventTrackingRunLoopMode];
}

static void menuEnded(void) {
    NSTimer *timer = menuTimer;
    [timer invalidate];
    menuTimer = nil;
    menuWindow = nil;
    post((Packet){.kind = EVENT_MENU_CLOSED});
}

static NSDictionary *parse(const uint8_t *bytes, size_t length) {
    NSData *data = [NSData dataWithBytes:bytes length:length];
    id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

static NSString *string(const uint8_t *bytes, size_t length) {
    return [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
}

/// Copies `data` into `out`, or returns -1 when it does not fit.
static int64_t emit(NSData *data, uint8_t *out, size_t capacity) {
    if (!data || data.length > capacity) return -1;
    memcpy(out, data.bytes, data.length);
    return (int64_t)data.length;
}

static NSColor *color(NSString *hex, NSColor *fallback) {
    if (hex.length != 7 && hex.length != 9) return fallback;
    unsigned value = 0;
    [[NSScanner scannerWithString:[hex substringFromIndex:1]] scanHexInt:&value];
    if (hex.length == 7) value = value << 8 | 255;
    return [NSColor colorWithSRGBRed:(value >> 24 & 255) / 255.0
                               green:(value >> 16 & 255) / 255.0
                                blue:(value >> 8 & 255) / 255.0
                               alpha:(value & 255) / 255.0];
}

static NSFontWeight weight(NSString *name) {
    if ([name isEqual:@"medium"]) return NSFontWeightMedium;
    if ([name isEqual:@"semibold"]) return NSFontWeightSemibold;
    if ([name isEqual:@"bold"]) return NSFontWeightBold;
    return NSFontWeightRegular;
}

static NSFont *font(NSString *family, double size, NSString *weightName) {
    if (family.length) {
        // NSFontManager weights run from 0 to 15, where 5 is regular and 9 is bold.
        NSInteger units = 5;
        if ([weightName isEqual:@"medium"]) units = 6;
        if ([weightName isEqual:@"semibold"]) units = 8;
        if ([weightName isEqual:@"bold"]) units = 9;
        NSFont *found = [NSFontManager.sharedFontManager fontWithFamily:family traits:0 weight:units size:size]
            ?: [NSFont fontWithName:family size:size];
        if (found) return found;
    }
    return [NSFont monospacedDigitSystemFontOfSize:size weight:weight(weightName)];
}

static NSParagraphStyle *truncating(void) {
    NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
    style.lineBreakMode = NSLineBreakByTruncatingTail;
    return style;
}

static NSAttributedString *styled(NSString *text, NSFont *face, NSColor *tint) {
    return [[NSAttributedString alloc] initWithString:text attributes:@{
        NSFontAttributeName : face,
        NSForegroundColorAttributeName : tint,
        NSParagraphStyleAttributeName : truncating(),
    }];
}

static NSImage *systemSymbol(NSString *name, double size, NSString *weightName) {
    NSImage *image = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    return [image imageWithSymbolConfiguration:[NSImageSymbolConfiguration
        configurationWithPointSize:size weight:weight(weightName)]];
}

static NSImage *tinted(NSImage *image, NSSize size, NSColor *tint) {
    return [NSImage imageWithSize:size flipped:NO drawingHandler:^BOOL(NSRect bounds) {
        [image drawInRect:bounds];
        [tint set];
        NSRectFillUsingOperation(bounds, NSCompositingOperationSourceIn);
        return YES;
    }];
}

/// The item's text, or its spans joined up. `plain` ignores their own colors, for hovering.
static NSAttributedString *label(NSDictionary *content, NSColor *tint, BOOL plain) {
    double size = [content[@"font_size"] doubleValue];
    NSFont *face = font(content[@"font_family"], size, content[@"font_weight"]);
    NSArray *spans = content[@"spans"];
    if (!spans.count) return [content[@"text"] length] ? styled(content[@"text"], face, tint) : nil;

    BOOL stacked = [content[@"stacked"] boolValue];
    NSMutableArray<NSNumber *> *gaps = [NSMutableArray array];
    NSMutableAttributedString *joined = [NSMutableAttributedString new];
    for (NSDictionary *span in spans) {
        BOOL bold = [span[@"bold"] boolValue];
        NSColor *own = plain ? tint : color(span[@"tint"], tint);
        double points = [span[@"symbol_size"] doubleValue] ?: size;
        double gap = [span[@"gap"] doubleValue];
        if (stacked && ![span[@"joined"] boolValue]) {
            if (gaps.count) [joined appendAttributedString:styled(@"\n", face, tint)];
            [gaps addObject:@(gap)];
        } else if (gap > 0) {
            NSTextAttachment *space = [NSTextAttachment new];
            space.image = [NSImage imageWithSize:NSMakeSize(gap, 1) flipped:NO
                drawingHandler:^BOOL(NSRect bounds) { return YES; }];
            [joined appendAttributedString:[NSAttributedString attributedStringWithAttachment:space]];
        }
        if (![span[@"symbol"] length]) {
            NSFont *used = bold ? font(content[@"font_family"], size, @"bold") : face;
            [joined appendAttributedString:styled(span[@"text"], used, own)];
        } else if ([span[@"symbol_font"] length]) {
            NSFont *used = font(span[@"symbol_font"], points, bold ? @"bold" : @"regular");
            [joined appendAttributedString:styled(span[@"symbol"], used, own)];
        } else {
            NSImage *image = systemSymbol(span[@"symbol"], points, bold ? @"bold" : content[@"symbol_weight"]);
            if (!image) continue;
            NSTextAttachment *icon = [NSTextAttachment new];
            icon.image = tinted(image, image.size, own);
            icon.bounds = NSMakeRect(0, (face.capHeight - image.size.height) / 2, image.size.width, image.size.height);
            [joined appendAttributedString:[NSAttributedString attributedStringWithAttachment:icon]];
        }
    }
    [joined addAttribute:NSParagraphStyleAttributeName value:truncating() range:NSMakeRange(0, joined.length)];
    NSUInteger start = 0;
    for (NSNumber *gap in gaps) {
        if (start >= joined.length) break;
        NSRange line = [joined.string paragraphRangeForRange:NSMakeRange(start, 0)];
        NSMutableParagraphStyle *style = [truncating() mutableCopy];
        style.alignment = NSTextAlignmentCenter;
        style.paragraphSpacingBefore = start ? gap.doubleValue : 0;
        [joined addAttribute:NSParagraphStyleAttributeName value:style range:line];
        start = NSMaxRange(line);
    }
    return joined.length ? joined : nil;
}

static NSAttributedString *glyph(NSDictionary *content, NSColor *tint) {
    if (![content[@"symbol_font"] length]) return nil;
    double size = [content[@"symbol_size"] doubleValue];
    return styled(content[@"symbol"], font(content[@"symbol_font"], size, @"regular"), tint);
}

static NSImage *symbolImage(NSDictionary *content) {
    if (![content[@"symbol"] length] || [content[@"symbol_font"] length]) return nil;
    return systemSymbol(content[@"symbol"], [content[@"symbol_size"] doubleValue], content[@"symbol_weight"]);
}

@interface SbarIcon : NSObject
@property NSRunningApplication *app;
@property NSImage *image;
@end
@implementation SbarIcon
@end

/// The icon of the application `content` names by process, or nil. It is kept after the application
/// quits, since an item can hold on to its value.
static NSImage *applicationIcon(NSDictionary *content) {
    static NSMutableDictionary<NSNumber *, SbarIcon *> *icons;
    NSNumber *pid = content[@"icon"];
    if (pid.intValue <= 0) return nil;
    SbarIcon *known = icons[pid];
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid.intValue];
    // macOS reuses process identifiers.
    if (known && (!app || [known.app isEqual:app])) return known.image;
    if (!app.icon) return nil;
    if (!icons) icons = [NSMutableDictionary dictionary];
    if (icons.count >= 32) {
        for (NSNumber *old in icons.allKeys) {
            if (icons[old].app.terminated) [icons removeObjectForKey:old];
        }
    }
    known = [SbarIcon new];
    known.app = app;
    known.image = app.icon;
    icons[pid] = known;
    return known.image;
}

static NSSize ceiled(NSSize size) { return NSMakeSize(ceil(size.width), ceil(size.height)); }

static NSSize symbolSize(NSDictionary *content) {
    if (applicationIcon(content)) {
        double side = ceil([content[@"font_size"] doubleValue]);
        return NSMakeSize(side, side);
    }
    NSAttributedString *text = glyph(content, NSColor.labelColor);
    return text ? ceiled(text.size) : ceiled(symbolImage(content).size);
}

static NSRect rectOf(NSDictionary *value) {
    return NSMakeRect([value[@"x"] doubleValue], [value[@"y"] doubleValue],
        [value[@"width"] doubleValue], [value[@"height"] doubleValue]);
}

static NSBezierPath *rounded(NSRect rect, double radius) {
    radius = MAX(0, MIN(radius, MIN(rect.size.width, rect.size.height) / 2));
    return [NSBezierPath bezierPathWithRoundedRect:rect xRadius:radius yRadius:radius];
}

/// The soft shadow of a bar as long as its screen edge, where the system's would draw an outline.
@interface SbarFade : NSView
/// The edge of the screen the bar is at.
@property(nonatomic) NSString *position;
@end

@implementation SbarFade
- (void)drawRect:(NSRect)dirty {
    NSColor *black = NSColor.blackColor;
    NSGradient *gradient = [[NSGradient alloc] initWithColorsAndLocations:
        [black colorWithAlphaComponent:0.24], 0.0, [black colorWithAlphaComponent:0.10], 0.35,
        [black colorWithAlphaComponent:0.025], 0.7, [black colorWithAlphaComponent:0], 1.0, nil];
    double angle = [self.position isEqual:@"top"] ? 270 : [self.position isEqual:@"bottom"] ? 90
        : [self.position isEqual:@"right"] ? 180 : 0;
    [gradient drawInRect:self.bounds angle:angle];
}
@end

@interface SbarPanel : NSPanel
@end

@implementation SbarPanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
- (NSRect)constrainFrameRect:(NSRect)frame toScreen:(NSScreen *)screen { return frame; }
@end

/// Text that can be selected.
@interface SbarText : NSTextField
@end

@implementation SbarText
// Dragging selects at once, even though another application is active.
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
@end

@class SbarView;

@interface SbarElement : NSAccessibilityElement
@property(weak) SbarView *view;
@property NSDictionary *item;
@end

@interface SbarView : NSView
/// A panel, or the popup this view lists the items of.
@property(nonatomic) NSDictionary *panel;
@property NSVisualEffectView *blur;
/// The fields of selectable items. Those no longer in use are hidden, since a menu may still need them.
@property NSMutableDictionary<NSString *, SbarText *> *texts;
/// The `index` of an item, or -1.
@property NSInteger hovered, pressed;
- (void)click:(NSInteger)index;
- (void)showMenu:(NSDictionary *)item at:(NSPoint)point;
/// Lets the mouse reach what is behind the window wherever the bar has no use for it.
- (void)updatePassThrough;
- (BOOL)passesThrough;
@end

@implementation SbarElement
- (BOOL)accessibilityPerformPress {
    if (![self.item[@"interactive"] boolValue]) return NO;
    [self.view click:[self.item[@"index"] integerValue]];
    return YES;
}

- (BOOL)accessibilityPerformShowMenu {
    if (![self.item[@"menu"] count]) return NO;
    NSRect frame = rectOf(self.item[@"frame"]);
    // An open menu blocks, and the caller waits for an answer.
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.view showMenu:self.item at:NSMakePoint(NSMinX(frame), NSMaxY(frame))];
    });
    return YES;
}

- (BOOL)isAccessibilitySelectorAllowed:(SEL)selector {
    if (selector == @selector(accessibilityPerformPress)) return [self.item[@"interactive"] boolValue];
    if (selector == @selector(accessibilityPerformShowMenu)) return [self.item[@"menu"] count] > 0;
    return [super isAccessibilitySelectorAllowed:selector];
}
@end

@implementation SbarView
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }

/// Shows the item's text in a field, leaving one that already shows it alone to keep what is selected.
- (SbarText *)showText:(NSDictionary *)item key:(NSString *)key {
    if (!self.texts) self.texts = [NSMutableDictionary dictionary];
    SbarText *field = self.texts[key];
    if (!field) {
        field = [SbarText labelWithString:@""];
        field.selectable = YES;
        // Otherwise selecting text drops its font.
        field.allowsEditingTextAttributes = YES;
        self.texts[key] = field;
        [self addSubview:field];
    }
    NSAttributedString *text = label(item[@"content"], color(item[@"tint"], NSColor.labelColor), NO);
    if (![field.attributedStringValue.string isEqual:text.string]) field.attributedStringValue = text;
    // A field insets its text by 2 on both sides.
    NSRect frame = NSInsetRect(rectOf(item[@"frame"]), -2, 0);
    if (!NSEqualRects(field.frame, frame)) field.frame = frame;
    field.hidden = NO;
    return field;
}

- (void)setPanel:(NSDictionary *)panel {
    _panel = panel;
    NSMutableDictionary<NSNumber *, NSNumber *> *lines = [NSMutableDictionary dictionary];
    NSMutableSet *unused = [NSMutableSet setWithArray:self.texts.allKeys ?: @[]];
    [self updateHover:[self convertPoint:self.window.mouseLocationOutsideOfEventStream fromView:nil]];
    NSMutableArray *elements = [NSMutableArray array];
    for (NSDictionary *item in panel[@"items"]) {
        if ([item[@"divider"] boolValue] || [item[@"group"] boolValue]) continue;
        if ([item[@"selectable"] boolValue]) {
            NSNumber *index = item[@"index"], *line = @(lines[index].intValue + 1);
            lines[index] = line;
            NSString *key = [NSString stringWithFormat:@"%@/%@", index, line];
            [unused removeObject:key];
            [elements addObject:[self showText:item key:key]];
            continue;
        }
        SbarElement *element = [SbarElement new];
        element.view = self;
        element.item = item;
        element.accessibilityParent = self;
        element.accessibilityRole =
            [item[@"interactive"] boolValue] ? NSAccessibilityButtonRole : NSAccessibilityStaticTextRole;
        element.accessibilityLabel = item[@"label"];
        NSRect frame = rectOf(item[@"frame"]);
        frame.origin.y = self.bounds.size.height - NSMaxY(frame);
        element.accessibilityFrameInParentSpace = frame;
        [elements addObject:element];
    }
    for (NSString *key in unused) {
        if (self.texts[key].currentEditor) [self.window makeFirstResponder:nil];
        self.texts[key].hidden = YES;
    }
    self.accessibilityChildren = elements;
    self.needsDisplay = YES;
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *area in self.trackingAreas.copy) [self removeTrackingArea:area];
    NSTrackingAreaOptions options = NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited
        | NSTrackingActiveAlways | NSTrackingInVisibleRect;
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect options:options owner:self userInfo:nil]];
}

/// The innermost item at `point` that takes clicks, or has a menu, or either. Children follow their group.
- (NSDictionary *)itemAt:(NSPoint)point clicks:(BOOL)clicks menu:(BOOL)menu {
    for (NSDictionary *item in [self.panel[@"items"] reverseObjectEnumerator]) {
        BOOL wanted = (clicks && [item[@"interactive"] boolValue]) || (menu && [item[@"menu"] count]);
        if (wanted && NSPointInRect(point, rectOf(item[@"frame"]))) return item;
    }
    return nil;
}

- (NSInteger)buttonAt:(NSPoint)point {
    NSDictionary *item = [self itemAt:point clicks:YES menu:NO];
    return item ? [item[@"index"] integerValue] : -1;
}

- (void)updateHover:(NSPoint)point {
    NSDictionary *item = NSPointInRect(point, self.bounds) ? [self itemAt:point clicks:YES menu:YES] : nil;
    NSInteger next = item ? [item[@"index"] integerValue] : -1;
    if (next == self.hovered) return;
    self.hovered = next;
    self.needsDisplay = YES;
}

- (BOOL)passesThrough {
    return [self.panel[@"pass_through"] boolValue] || [self.panel[@"fade"] doubleValue] > 0;
}

- (void)updatePassThrough {
    BOOL ignored = NO;
    if (self.passesThrough) {
        NSPoint point = [self convertPoint:[self.window convertPointFromScreen:NSEvent.mouseLocation] fromView:nil];
        ignored = !NSPointInRect(point, self.bounds);
        if (!ignored && [self.panel[@"pass_through"] boolValue]) {
            ignored = YES;
            for (NSDictionary *item in self.panel[@"items"]) {
                if (NSPointInRect(point, rectOf(item[@"frame"]))) ignored = NO;
            }
        }
    }
    // Set even when it is NO: otherwise a window takes clicks only where it has drawn something.
    self.window.ignoresMouseEvents = ignored;
    if (ignored) [self updateHover:NSMakePoint(-1, -1)];
}

- (void)moved:(NSPoint)point {
    [self updateHover:point];
    if (self.passesThrough) [self updatePassThrough];
}

- (NSPoint)pointOf:(NSEvent *)event { return [self convertPoint:event.locationInWindow fromView:nil]; }
- (void)mouseMoved:(NSEvent *)event { [self moved:[self pointOf:event]]; }
- (void)mouseEntered:(NSEvent *)event { [self moved:[self pointOf:event]]; }
- (void)mouseExited:(NSEvent *)event { [self moved:NSMakePoint(-1, -1)]; }

- (void)miss { post((Packet){.kind = EVENT_MISS, .depth = [self.panel[@"depth"] unsignedIntValue]}); }

- (void)rightMouseDown:(NSEvent *)event {
    NSPoint point = [self pointOf:event];
    NSDictionary *item = [self itemAt:point clicks:NO menu:YES];
    if (item) [self showMenu:item at:point];
    else [self miss];
}

/// Returns once the menu closes.
- (void)showMenu:(NSDictionary *)item at:(NSPoint)point {
    NSMenu *menu = [NSMenu new];
    menu.autoenablesItems = NO;
    for (NSDictionary *entry in item[@"menu"]) {
        NSMenuItem *line = [menu addItemWithTitle:entry[@"title"] action:@selector(choose:) keyEquivalent:@""];
        line.target = self;
        line.tag = menu.numberOfItems - 1;
        line.enabled = [entry[@"enabled"] boolValue];
        line.representedObject = @[ item[@"index"], self.panel[@"generation"] ];
    }
    menuWindow = self.window;
    post((Packet){.kind = EVENT_MENU_OPEN, .index = [item[@"index"] unsignedIntValue],
                  .generation = [self.panel[@"generation"] unsignedIntValue]});
    [menu popUpMenuPositioningItem:nil atLocation:point inView:self];
    // The menu took any mouse movement.
    [self updateHover:[self convertPoint:self.window.mouseLocationOutsideOfEventStream fromView:nil]];
}

- (void)choose:(NSMenuItem *)line {
    NSArray<NSNumber *> *from = line.representedObject;
    post((Packet){.kind = EVENT_MENU, .index = from[0].unsignedIntValue, .entry = (uint32_t)line.tag,
                  .generation = from[1].unsignedIntValue});
}

- (void)mouseDown:(NSEvent *)event {
    if (event.modifierFlags & NSEventModifierFlagControl) {
        [self rightMouseDown:event];
        return;
    }
    self.pressed = [self buttonAt:[self pointOf:event]];
    if (self.pressed < 0) [self miss];
    self.needsDisplay = YES;
}

- (void)mouseUp:(NSEvent *)event {
    NSInteger released = [self buttonAt:[self pointOf:event]];
    if (released >= 0 && released == self.pressed) [self click:released];
    self.pressed = -1;
    self.needsDisplay = YES;
}

- (void)click:(NSInteger)index {
    post((Packet){
        .kind = EVENT_CLICK, .display = [self.panel[@"display"] unsignedIntValue],
        .depth = [self.panel[@"depth"] unsignedIntValue], .index = (uint32_t)index,
        .generation = [self.panel[@"generation"] unsignedIntValue],
    });
}

- (void)drawSymbol:(NSDictionary *)content at:(NSPoint)origin size:(NSSize)size tint:(NSColor *)tint {
    NSRect frame = {origin, size};
    NSImage *icon = applicationIcon(content);
    if (icon) {
        [icon drawInRect:frame fromRect:NSZeroRect operation:NSCompositingOperationSourceOver
                fraction:1 respectFlipped:YES hints:nil];
        return;
    }
    NSAttributedString *text = glyph(content, tint);
    if (text) {
        [text drawInRect:frame];
        return;
    }
    NSImage *image = symbolImage(content);
    if (!image) return;
    [tinted(image, size, tint) drawInRect:frame fromRect:NSZeroRect operation:NSCompositingOperationSourceOver
                                 fraction:1 respectFlipped:YES hints:nil];
}

- (void)drawItem:(NSDictionary *)item hovering:(BOOL)hovering {
    if ([item[@"selectable"] boolValue]) return;
    NSRect frame = rectOf(item[@"frame"]);
    NSColor *tint = color(item[@"tint"], NSColor.labelColor);
    if ([item[@"divider"] boolValue]) {
        [[tint colorWithAlphaComponent:tint.alphaComponent * 0.3] set];
        NSRectFillUsingOperation(rectOf(item[@"inner"]), NSCompositingOperationSourceOver);
        return;
    }
    BOOL recolored = hovering && [item[@"hover_tint"] length];
    if (recolored) tint = color(item[@"hover_tint"], tint);

    double radius = [item[@"radius"] doubleValue];
    NSBezierPath *shape = rounded(frame, radius);
    NSColor *fill = color(item[@"background"], nil);
    if (hovering) {
        NSColor *hover = color(item[@"hover_background"], nil);
        [(hover ?: fill) setFill];
        if (hover || fill) [shape fill];
        if (!hover) {
            [[NSColor.labelColor colorWithAlphaComponent:0.08] setFill];
            [shape fill];
        }
    } else if (fill) {
        [fill setFill];
        [shape fill];
    }

    NSDictionary *content = item[@"content"];
    NSRect inner = rectOf(item[@"inner"]);
    [NSGraphicsContext saveGraphicsState];
    NSRectClip(inner);
    NSSize icon = symbolSize(content);
    NSAttributedString *text = label(content, tint, recolored);
    double gap = icon.width > 0 && text ? 4 : 0;
    double textWidth = MIN(ceil(text.size.width), MAX(0, inner.size.width - icon.width - gap));
    double x = inner.origin.x;
    double spare = MAX(0, inner.size.width - icon.width - gap - textWidth);
    if ([item[@"alignment"] isEqual:@"center"]) x += spare / 2;
    if ([item[@"alignment"] isEqual:@"trailing"]) x += spare;
    BOOL right = [content[@"symbol_right"] boolValue];
    double height = ceil(text.size.height);
    [text drawInRect:NSMakeRect(right ? x : x + icon.width + gap, NSMidY(inner) - height / 2, textWidth, height)];
    if (icon.width > 0) {
        [self drawSymbol:content
                      at:NSMakePoint(right ? x + textWidth + gap : x, NSMidY(inner) - icon.height / 2)
                    size:icon tint:tint];
    }
    [NSGraphicsContext restoreGraphicsState];
}

- (void)drawRect:(NSRect)dirty {
    NSArray *items = self.panel[@"items"], *regions = self.panel[@"regions"];
    if (!regions) {
        // A popup draws its own background.
        [self drawItems:items];
        return;
    }
    NSColor *background = color(self.panel[@"background"], nil);
    NSBezierPath *outline = rounded(self.bounds, [self.panel[@"radius"] doubleValue]);
    [background setFill];
    if (background) [outline fill];
    [outline addClip];
    NSUInteger start = 0;
    for (NSDictionary *region in regions) {
        NSRect frame = rectOf(region[@"frame"]);
        double radius = [region[@"radius"] doubleValue], width = [region[@"border_width"] doubleValue];
        NSUInteger end = [region[@"end"] unsignedIntegerValue];
        NSColor *fill = color(region[@"background"], nil), *border = color(region[@"border_color"], nil);
        NSBezierPath *shape = rounded(frame, radius);
        [NSGraphicsContext saveGraphicsState];
        [shape addClip];
        [fill setFill];
        if (fill) [shape fill];
        [self drawItems:[items subarrayWithRange:NSMakeRange(start, end - start)]];
        if (border && width > 0) {
            // The clip keeps the inner half of a line twice as wide.
            shape.lineWidth = width * 2;
            [border setStroke];
            [shape stroke];
        }
        [NSGraphicsContext restoreGraphicsState];
        start = end;
    }
}

- (void)drawItems:(NSArray<NSDictionary *> *)items {
    for (NSDictionary *item in items) {
        NSInteger index = [item[@"index"] integerValue];
        BOOL dimmed = self.pressed == index;
        if (dimmed) {
            CGContextSaveGState(NSGraphicsContext.currentContext.CGContext);
            CGContextSetAlpha(NSGraphicsContext.currentContext.CGContext, 0.8);
        }
        [self drawItem:item hovering:self.hovered == index];
        if (dimmed) CGContextRestoreGState(NSGraphicsContext.currentContext.CGContext);
    }
}
@end

static NSImage *roundedMask(double radius) {
    if (radius <= 0) return nil;
    double side = radius * 2 + 1;
    NSImage *mask = [NSImage imageWithSize:NSMakeSize(side, side) flipped:NO drawingHandler:^BOOL(NSRect bounds) {
        [NSColor.blackColor setFill];
        [rounded(bounds, radius) fill];
        return YES;
    }];
    mask.capInsets = NSEdgeInsetsMake(radius, radius, radius, radius);
    mask.resizingMode = NSImageResizingModeStretch;
    return mask;
}

// A Space of the bar's own, which stays put while desktops slide past. The functions are private to
// SkyLight, as in sbar and SketchyBar (https://github.com/FelixKratz/SketchyBar/blob/master/src/window.c);
// without them the panels fall back on their collection behavior. None of them reports a result.
static struct {
    int (*connection)(void);
    uint64_t (*create)(int, int, CFDictionaryRef);
    void (*set_level)(int, uint64_t, int);
    void (*show)(int, CFArrayRef);
    void (*add)(int, uint64_t, CFArrayRef, int);
    void (*hide)(int, CFArrayRef);
    void (*destroy)(int, uint64_t);
} skylight;
static uint64_t barSpace;

static void openSpace(void) {
    void *library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_LOCAL);
    if (!library) return;
    skylight.connection = dlsym(library, "SLSMainConnectionID");
    skylight.create = dlsym(library, "SLSSpaceCreate");
    skylight.set_level = dlsym(library, "SLSSpaceSetAbsoluteLevel");
    skylight.show = dlsym(library, "SLSShowSpaces");
    skylight.add = dlsym(library, "SLSSpaceAddWindowsAndRemoveFromSpaces");
    skylight.hide = dlsym(library, "SLSHideSpaces");
    skylight.destroy = dlsym(library, "SLSSpaceDestroy");
    if (!skylight.connection || !skylight.create || !skylight.set_level || !skylight.show || !skylight.add
        || !skylight.hide || !skylight.destroy) return;
    int connection = skylight.connection();
    if (connection) barSpace = skylight.create(connection, 1, NULL);
    if (!barSpace) return;
    skylight.set_level(connection, barSpace, 0);
    skylight.show(connection, (__bridge CFArrayRef)@[ @(barSpace) ]);
}

/// Moves the panel out of the ordinary Spaces and into the bar's.
static void joinSpace(NSPanel *panel) {
    if (!barSpace || panel.windowNumber <= 0) return;
    skylight.add(skylight.connection(), barSpace, (__bridge CFArrayRef)@[ @(panel.windowNumber) ], 0x7);
}

/// Call after closing every panel.
static void closeSpace(void) {
    if (!barSpace) return;
    skylight.hide(skylight.connection(), (__bridge CFArrayRef)@[ @(barSpace) ]);
    skylight.destroy(skylight.connection(), barSpace);
    barSpace = 0;
}

/// Mission Control can add, remove and reorder desktops without switching to another one.
@interface SbarSpaceObserver : NSObject
@property NSUserDefaults *defaults;
@end

@implementation SbarSpaceObserver
- (void)observeValueForKeyPath:(NSString *)path ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    // The change can arrive on another thread. A packet is small enough to be written whole.
    post((Packet){.kind = EVENT_SPACES});
}
@end

static SbarSpaceObserver *spaceObserver;
static NSString *const spaceLayoutKey = @"SpacesDisplayConfiguration";

static NSPanel *makePanel(void) {
    SbarPanel *panel = [[SbarPanel alloc] initWithContentRect:NSMakeRect(0, 0, 1, 1)
        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
          backing:NSBackingStoreBuffered defer:NO];
    panel.backgroundColor = NSColor.clearColor;
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary
        | NSWindowCollectionBehaviorFullScreenNone | NSWindowCollectionBehaviorIgnoresCycle;
    panel.floatingPanel = YES;
    panel.hasShadow = NO;
    panel.hidesOnDeactivate = NO;
    panel.excludedFromWindowsMenu = YES;
    panel.movable = NO;
    panel.opaque = NO;
    panel.releasedWhenClosed = NO;
    panel.restorable = NO;

    NSView *root = panel.contentView;
    SbarView *view = [[SbarView alloc] initWithFrame:root.bounds];
    view.hovered = view.pressed = -1;
    view.blur = [[NSVisualEffectView alloc] initWithFrame:root.bounds];
    view.blur.material = NSVisualEffectMaterialHUDWindow;
    view.blur.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    view.blur.state = NSVisualEffectStateActive;
    [root addSubview:[SbarFade new]];
    [root addSubview:view.blur];
    [root addSubview:view];
    return panel;
}

// The loop belongs to stark-blood, which runs CFRunLoop directly, so nothing else dispatches AppKit
// events. A private mode keeps the loop's own sources from firing inside this nested wait.
static void pump(CFRunLoopObserverRef ref, CFRunLoopActivity activity, void *context) {
    static BOOL pumping;
    if (pumping) return;
    pumping = YES;
    @autoreleasepool {
        NSEvent *event;
        while ((event = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:NSDate.distantPast
                                              inMode:@"dev.starkwm.sbar.pump" dequeue:YES])) {
            [NSApp sendEvent:event];
        }
    }
    pumping = NO;
}

/// Closes every popover deeper than `depth`.
void sbar_close_popups(uint32_t depth) {
    @autoreleasepool {
        while (popovers.count > depth) {
            [popovers.lastObject close];
            [popovers removeLastObject];
        }
        if (popovers.count || !outsideMonitor) return;
        [NSEvent removeMonitor:outsideMonitor];
        outsideMonitor = nil;
    }
}

/// Starts AppKit and returns a descriptor that is readable while events wait, or -1.
int32_t sbar_start(void) {
    @autoreleasepool {
        if (ends[0] >= 0 || !NSThread.isMainThread || pipe(ends)) return -1;
        for (int i = 0; i < 2; ++i) {
            fcntl(ends[i], F_SETFD, FD_CLOEXEC);
            fcntl(ends[i], F_SETFL, O_NONBLOCK);
        }
        panels = [NSMutableDictionary dictionary];
        popovers = [NSMutableArray array];
        [NSApplication.sharedApplication setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];
        // Taking one event in the default mode adds AppKit's event source to it.
        NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:NSDate.distantPast
                                               inMode:NSDefaultRunLoopMode dequeue:YES];
        if (event) [NSApp sendEvent:event];
        observer = CFRunLoopObserverCreate(NULL, kCFRunLoopBeforeWaiting, true, 0, pump, NULL);
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopDefaultMode);
        screenToken = [NSNotificationCenter.defaultCenter
            addObserverForName:NSApplicationDidChangeScreenParametersNotification object:nil queue:nil
                    usingBlock:^(NSNotification *note) { post((Packet){.kind = EVENT_SCREENS}); }];
        menuBeganToken = [NSNotificationCenter.defaultCenter
            addObserverForName:NSMenuDidBeginTrackingNotification object:nil queue:nil
                    usingBlock:^(NSNotification *note) { menuBegan(note.object); }];
        menuEndedToken = [NSNotificationCenter.defaultCenter
            addObserverForName:NSMenuDidEndTrackingNotification object:nil queue:nil
                    usingBlock:^(NSNotification *note) { menuEnded(); }];
        NSNotificationCenter *workspace = NSWorkspace.sharedWorkspace.notificationCenter;
        sleepToken = [workspace addObserverForName:NSWorkspaceWillSleepNotification object:nil queue:nil
                                        usingBlock:^(NSNotification *note) { post((Packet){.kind = EVENT_SLEEP}); }];
        wakeToken = [workspace addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:nil
                                       usingBlock:^(NSNotification *note) { post((Packet){.kind = EVENT_WAKE}); }];
        spaceToken = [workspace addObserverForName:NSWorkspaceActiveSpaceDidChangeNotification object:nil queue:nil
                                        usingBlock:^(NSNotification *note) {
            for (NSPanel *panel in panels.allValues) joinSpace(panel);
            post((Packet){.kind = EVENT_SPACES});
        }];
        spaceObserver = [SbarSpaceObserver new];
        spaceObserver.defaults = [[NSUserDefaults alloc] initWithSuiteName:@"com.apple.spaces"];
        [spaceObserver.defaults addObserver:spaceObserver forKeyPath:spaceLayoutKey options:0 context:NULL];
        openSpace();
        return ends[0];
    }
}

void sbar_stop(void) {
    @autoreleasepool {
        if (ends[0] < 0) return;
        [NSNotificationCenter.defaultCenter removeObserver:screenToken];
        [NSNotificationCenter.defaultCenter removeObserver:menuBeganToken];
        [NSNotificationCenter.defaultCenter removeObserver:menuEndedToken];
        [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:sleepToken];
        [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:wakeToken];
        [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:spaceToken];
        if (mouseMonitor) [NSEvent removeMonitor:mouseMonitor];
        mouseMonitor = nil;
        menuBeganToken = menuEndedToken = screenToken = sleepToken = wakeToken = spaceToken = nil;
        [spaceObserver.defaults removeObserver:spaceObserver forKeyPath:spaceLayoutKey];
        spaceObserver = nil;
        CFRunLoopObserverInvalidate(observer);
        CFRelease(observer);
        observer = NULL;
        sbar_close_popups(0);
        for (NSPanel *panel in panels.allValues) [panel close];
        panels = nil;
        closeSpace();
        close(ends[0]);
        close(ends[1]);
        ends[0] = ends[1] = -1;
    }
}

void sbar_serve_menus(int32_t (*turn)(uint64_t, uint64_t, int32_t), uint64_t app, uint64_t socket, int32_t signals) {
    menus.turn = turn;
    menus.app = app;
    menus.socket = socket;
    menus.signals = signals;
}

/// Reads one event. Its kind is 0 when none is waiting.
void sbar_read(Packet *packet) {
    ssize_t count;
    do { count = read(ends[0], packet, sizeof *packet); } while (count < 0 && errno == EINTR);
    if (count != sizeof *packet) *packet = (Packet){0};
}

static NSDictionary *encodeRect(NSRect rect) {
    return @{@"x" : @(rect.origin.x), @"y" : @(rect.origin.y),
             @"width" : @(rect.size.width), @"height" : @(rect.size.height)};
}

int64_t sbar_screens(uint8_t *out, size_t capacity) {
    @autoreleasepool {
        // Reading NSScreen connects to the window server, which `validate` never needs.
        [NSApplication sharedApplication];
        NSMutableArray *screens = [NSMutableArray array];
        for (NSScreen *screen in NSScreen.screens) {
            NSRect left = screen.auxiliaryTopLeftArea, right = screen.auxiliaryTopRightArea;
            BOOL notched = !NSIsEmptyRect(left) && NSMinX(right) > NSMaxX(left);
            double bottom = MIN(NSMinY(left), NSMinY(right));
            NSRect notch = notched ? NSMakeRect(NSMaxX(left), bottom, NSMinX(right) - NSMaxX(left),
                                         NSMaxY(screen.frame) - bottom) : NSZeroRect;
            NSNumber *number = screen.deviceDescription[@"NSScreenNumber"];
            CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(number.unsignedIntValue);
            NSString *name = uuid ? CFBridgingRelease(CFUUIDCreateString(NULL, uuid)) : @"";
            if (uuid) CFRelease(uuid);
            [screens addObject:@{
                @"id" : number, @"name" : screen.localizedName, @"uuid" : name.lowercaseString,
                @"frame" : encodeRect(screen.frame), @"visible" : encodeRect(screen.visibleFrame),
                @"notch" : encodeRect(notch),
            }];
        }
        return emit([NSJSONSerialization dataWithJSONObject:screens options:0 error:nil], out, capacity);
    }
}

void sbar_measure(const uint8_t *bytes, size_t length, double *width, double *height) {
    @autoreleasepool {
        NSDictionary *content = parse(bytes, length);
        NSSize text = ceiled(label(content, NSColor.labelColor, NO).size);
        NSSize icon = symbolSize(content);
        *width = text.width + icon.width + (text.width > 0 && icon.width > 0 ? 4 : 0);
        *height = MAX(text.height, icon.height);
    }
}

/// Follows the mouse outside the bar, but only while a panel passes some of it through.
static void watchMouse(void) {
    BOOL wanted = NO;
    for (NSPanel *panel in panels.allValues) {
        wanted |= ((SbarView *)panel.contentView.subviews.lastObject).passesThrough;
    }
    if (wanted == (mouseMonitor != nil)) return;
    if (!wanted) {
        [NSEvent removeMonitor:mouseMonitor];
        mouseMonitor = nil;
        return;
    }
    mouseMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:
        NSEventMaskMouseMoved | NSEventMaskLeftMouseDragged | NSEventMaskRightMouseDragged
        handler:^(NSEvent *event) {
            for (NSPanel *panel in panels.allValues) {
                SbarView *view = panel.contentView.subviews.lastObject;
                if (view.passesThrough) [view updatePassThrough];
            }
        }];
}

void sbar_render(const uint8_t *bytes, size_t length) {
    @autoreleasepool {
        NSDictionary *value = parse(bytes, length);
        if (!value) return;
        NSPanel *panel = panels[value[@"display"]];
        if (!panel) panels[value[@"display"]] = panel = makePanel();
        NSString *level = value[@"level"];
        panel.level = [level isEqual:@"statusBar"] ? NSStatusWindowLevel
            : [level isEqual:@"screenSaver"] ? NSScreenSaverWindowLevel : NSFloatingWindowLevel;
        // The window holds the bar and, on its inner side, the fade.
        NSRect bar = rectOf(value[@"frame"]), frame = bar, shade;
        NSString *position = value[@"position"];
        double fade = [value[@"fade"] doubleValue];
        NSRectEdge outer = [position isEqual:@"top"] ? NSMinYEdge : [position isEqual:@"bottom"] ? NSMaxYEdge
            : [position isEqual:@"left"] ? NSMaxXEdge : NSMinXEdge;
        if (outer == NSMinYEdge) frame.origin.y -= fade;
        if (outer == NSMinXEdge) frame.origin.x -= fade;
        if (outer == NSMinYEdge || outer == NSMaxYEdge) frame.size.height += fade;
        else frame.size.width += fade;
        BOOL moved = !panel.visible || !NSEqualRects(panel.frame, frame);
        if (moved) [panel setFrame:frame display:NO];
        SbarView *view = panel.contentView.subviews.lastObject;
        SbarFade *fader = panel.contentView.subviews.firstObject;
        NSDivideRect((NSRect){NSZeroPoint, frame.size}, &shade, &bar, fade, outer);
        view.frame = view.blur.frame = bar;
        fader.frame = shade;
        fader.hidden = fade <= 0;
        if (![fader.position isEqual:position]) fader.needsDisplay = YES;
        fader.position = position;
        BOOL blurred = ![value[@"background"] length];
        double radius = [value[@"radius"] doubleValue];
        if (blurred && [view.panel[@"radius"] doubleValue] != radius) view.blur.maskImage = roundedMask(radius);
        if (!blurred) view.blur.maskImage = nil;
        view.blur.hidden = !blurred;
        BOOL shadow = [value[@"shadow"] boolValue], reshaped = shadow != panel.hasShadow || moved;
        for (NSString *key in @[ @"background", @"radius", @"regions" ]) {
            reshaped |= ![view.panel[key] isEqual:value[key]];
        }
        view.panel = value;
        panel.hasShadow = shadow;
        if (!panel.visible) [panel orderFrontRegardless];
        if (moved) joinSpace(panel);
        if (shadow && reshaped) {
            // The system works out the shadow from what the window has drawn.
            [panel displayIfNeeded];
            [panel invalidateShadow];
        }
        [view updatePassThrough];
        watchMouse();
    }
}

@interface SbarPopupView : NSView
@property NSDictionary *popup;
@property NSTextField *text, *error;
@property SbarView *list, *sessions;
/// Holds `sessions`, which can be taller.
@property NSScrollView *scroll;
@end

@implementation SbarPopupView
- (BOOL)isFlipped { return YES; }

/// Command-C usually comes from the main menu, which sbar does not have.
- (BOOL)performKeyEquivalent:(NSEvent *)event {
    NSEventModifierFlags flags = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    if ((flags & ~NSEventModifierFlagCapsLock) == NSEventModifierFlagCommand) {
        NSString *key = event.charactersIgnoringModifiers.lowercaseString;
        NSResponder *target = self.window.firstResponder;
        if ([key isEqual:@"c"]) return [target tryToPerform:@selector(copy:) with:self];
        if ([key isEqual:@"a"]) return [target tryToPerform:@selector(selectAll:) with:self];
    }
    return [super performKeyEquivalent:event];
}

- (NSTextField *)addText:(NSColor *)tint {
    NSTextField *field = [SbarText wrappingLabelWithString:@""];
    field.font = [NSFont systemFontOfSize:13];
    field.textColor = tint;
    [self addSubview:field];
    return field;
}

- (instancetype)init {
    self = [super initWithFrame:NSZeroRect];
    self.text = [self addText:NSColor.labelColor];
    self.error = [self addText:NSColor.systemRedColor];
    self.list = [[SbarView alloc] initWithFrame:NSZeroRect];
    self.sessions = [[SbarView alloc] initWithFrame:NSZeroRect];
    self.list.hovered = self.list.pressed = self.sessions.hovered = self.sessions.pressed = -1;
    [self addSubview:self.list];
    self.scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    self.scroll.drawsBackground = NO;
    self.scroll.hasVerticalScroller = YES;
    self.scroll.autohidesScrollers = YES;
    // One that takes no room, whatever System Settings says.
    self.scroll.scrollerStyle = NSScrollerStyleOverlay;
    self.scroll.verticalScrollElasticity = NSScrollElasticityNone;
    self.scroll.documentView = self.sessions;
    [self addSubview:self.scroll];
    return self;
}

/// Stacks the sessions, text, items and error, and returns the size that takes.
- (NSSize)show:(NSDictionary *)popup {
    // A field insets its text by 2 on both sides.
    const double padding = 16, spacing = 8, widest = 448, inset = 2;
    self.popup = popup;
    // Setting a field, even to what it shows, drops what is selected in it.
    if (![self.text.stringValue isEqual:popup[@"text"]]) self.text.stringValue = popup[@"text"];
    if (![self.error.stringValue isEqual:popup[@"error"]]) self.error.stringValue = popup[@"error"];
    double width = [popup[@"width"] doubleValue], y = padding;
    self.sessions.frame = NSMakeRect(0, 0, width, [popup[@"sessions_height"] doubleValue]);
    for (NSView *view in @[ self.scroll, self.text, self.list, self.error ]) {
        NSRect frame = NSMakeRect(padding, y, width, 0);
        if (view == self.scroll) {
            frame.size.height = [popup[@"visible_sessions_height"] doubleValue];
        } else if (view == self.list) {
            frame.size.height = [popup[@"height"] doubleValue];
        } else if (((NSTextField *)view).stringValue.length) {
            NSCell *cell = ((NSTextField *)view).cell;
            frame.size = ceiled([cell cellSizeForBounds:NSMakeRect(0, 0, widest + inset * 2, CGFLOAT_MAX)]);
            frame.origin.x -= inset;
        }
        view.hidden = frame.size.height <= 0;
        if (view.hidden) continue;
        if (y > padding) y += spacing;
        frame.origin.y = y;
        view.frame = frame;
        y += frame.size.height;
    }
    self.list.panel = popup;
    NSMutableDictionary *sessions = popup.mutableCopy;
    sessions[@"items"] = popup[@"sessions"];
    self.sessions.panel = sessions;
    return NSMakeSize(width + padding * 2, y + padding);
}
@end

void sbar_show_popup(const uint8_t *bytes, size_t length) {
    @autoreleasepool {
        NSDictionary *popup = parse(bytes, length);
        NSUInteger depth = [popup[@"depth"] unsignedIntegerValue];
        if (!depth || depth > popovers.count + 1) return;
        SbarView *owner = depth == 1 ? panels[popup[@"display"]].contentView.subviews.lastObject
            : ((SbarPopupView *)popovers[depth - 2].contentViewController.view).list;
        NSRect anchor = NSZeroRect;
        for (NSDictionary *item in owner.panel[@"items"]) {
            if ([item[@"index"] isEqual:popup[@"anchor"]]) anchor = rectOf(item[@"frame"]);
        }
        if (NSIsEmptyRect(anchor)) return;

        BOOL open = depth <= popovers.count;
        NSPopover *popover = open ? popovers[depth - 1] : [NSPopover new];
        if (!open) {
            popover.contentViewController = [NSViewController new];
            popover.contentViewController.view = [SbarPopupView new];
            // The app decides when to close, so that clicking an open popover's item closes it.
            popover.behavior = NSPopoverBehaviorApplicationDefined;
            [popovers addObject:popover];
        }
        SbarPopupView *view = (SbarPopupView *)popover.contentViewController.view;
        // Leaving an unchanged popover alone keeps any text selected in it.
        if (![view.popup isEqual:popup]) popover.contentSize = [view show:popup];
        if (open) {
            if (!NSEqualRects(popover.positioningRect, anchor)) popover.positioningRect = anchor;
            return;
        }
        NSString *side = popup[@"side"];
        // Items are in a flipped view, where the maximum y edge is the bottom.
        [popover showRelativeToRect:anchor ofView:owner
                      preferredEdge:[side isEqual:@"top"] ? NSRectEdgeMinY : [side isEqual:@"left"] ? NSRectEdgeMinX
                          : [side isEqual:@"right"] ? NSRectEdgeMaxX : NSRectEdgeMaxY];
        if (outsideMonitor) return;
        // This sees only clicks in other applications.
        outsideMonitor = [NSEvent
            addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown
                                          handler:^(NSEvent *event) { post((Packet){.kind = EVENT_MISS}); }];
    }
}

/// Closes the panels of displays that are not in `ids`.
void sbar_retain(const uint32_t *ids, size_t count) {
    @autoreleasepool {
        for (NSNumber *display in panels.allKeys) {
            BOOL kept = NO;
            for (size_t i = 0; i < count; ++i) kept |= ids[i] == display.unsignedIntValue;
            if (kept) continue;
            [panels[display] close];
            [panels removeObjectForKey:display];
        }
        watchMouse();
    }
}

int32_t sbar_is_time_zone(const uint8_t *bytes, size_t length) {
    @autoreleasepool { return [NSTimeZone timeZoneWithName:string(bytes, length)] != nil; }
}

static NSDateFormatterStyle dateStyle(NSString *name, NSDateFormatterStyle fallback) {
    if (!name.length) return fallback;
    NSUInteger index = [@[ @"none", @"short", @"medium", @"long", @"full" ] indexOfObject:name];
    return index == NSNotFound ? fallback : (NSDateFormatterStyle)index;
}

int64_t sbar_format_date(const uint8_t *bytes, size_t length, uint8_t *out, size_t capacity) {
    @autoreleasepool {
        static NSDateFormatter *formatter;
        if (!formatter) formatter = [NSDateFormatter new];
        NSDictionary *value = parse(bytes, length);
        NSString *zone = value[@"time_zone"];
        formatter.locale = NSLocale.autoupdatingCurrentLocale;
        formatter.timeZone = (zone.length ? [NSTimeZone timeZoneWithName:zone] : nil) ?: NSTimeZone.localTimeZone;
        formatter.dateStyle = dateStyle(value[@"date_style"], NSDateFormatterNoStyle);
        formatter.timeStyle = dateStyle(value[@"time_style"], NSDateFormatterShortStyle);
        if ([value[@"format"] length]) formatter.dateFormat = value[@"format"];
        NSNumber *at = value[@"at_ms"];
        NSDate *date = [at isKindOfClass:NSNumber.class]
            ? [NSDate dateWithTimeIntervalSince1970:at.doubleValue / 1000] : NSDate.date;
        NSString *text = [formatter stringFromDate:date];
        return emit([text dataUsingEncoding:NSUTF8StringEncoding], out, capacity);
    }
}

int64_t sbar_format_bytes(uint64_t count, int32_t memory, uint8_t *out, size_t capacity) {
    @autoreleasepool {
        NSString *text = [NSByteCountFormatter stringFromByteCount:(long long)MIN(count, INT64_MAX)
            countStyle:memory ? NSByteCountFormatterCountStyleMemory : NSByteCountFormatterCountStyleFile];
        return emit([text dataUsingEncoding:NSUTF8StringEncoding], out, capacity);
    }
}

int64_t sbar_expand_path(const uint8_t *bytes, size_t length, uint8_t *out, size_t capacity) {
    @autoreleasepool {
        NSString *path = string(bytes, length).stringByExpandingTildeInPath;
        return emit([path dataUsingEncoding:NSUTF8StringEncoding], out, capacity);
    }
}

static NSCalendar *calendarIn(NSTimeZone *zone) {
    NSCalendar *calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    calendar.timeZone = zone;
    return calendar;
}

static NSTimeZone *zoneNamed(const uint8_t *bytes, size_t length) {
    return (length ? [NSTimeZone timeZoneWithName:string(bytes, length)] : nil) ?: NSTimeZone.localTimeZone;
}

/// Turns seconds since 1970 on a clock in the zone into seconds since 1970 in UTC.
int64_t sbar_from_local(int64_t seconds, const uint8_t *bytes, size_t length) {
    @autoreleasepool {
        NSDateComponents *clock = [calendarIn([NSTimeZone timeZoneForSecondsFromGMT:0])
            components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay | NSCalendarUnitHour
                | NSCalendarUnitMinute | NSCalendarUnitSecond
              fromDate:[NSDate dateWithTimeIntervalSince1970:seconds]];
        NSDate *date = [calendarIn(zoneNamed(bytes, length)) dateFromComponents:clock];
        return date ? (int64_t)date.timeIntervalSince1970 : seconds;
    }
}

/// The reverse of `sbar_from_local`.
int64_t sbar_to_local(int64_t seconds, const uint8_t *bytes, size_t length) {
    @autoreleasepool {
        return seconds + [zoneNamed(bytes, length) secondsFromGMTForDate:[NSDate dateWithTimeIntervalSince1970:seconds]];
    }
}

/// Matches `TimeSplit` in bar.blood.
typedef struct { int64_t days, hours, minutes, seconds, rest; } TimeSplit;

void sbar_split_time(int64_t from, int64_t to, const uint8_t *bytes, size_t length, TimeSplit *split) {
    @autoreleasepool {
        NSDateComponents *parts = [calendarIn(zoneNamed(bytes, length))
            components:NSCalendarUnitDay | NSCalendarUnitHour | NSCalendarUnitMinute | NSCalendarUnitSecond
                | NSCalendarUnitNanosecond
              fromDate:[NSDate dateWithTimeIntervalSince1970:from / 1000.0]
                toDate:[NSDate dateWithTimeIntervalSince1970:to / 1000.0]
               options:0];
        *split = (TimeSplit){parts.day, parts.hour, parts.minute, parts.second, parts.nanosecond > 0};
    }
}

int32_t sbar_play_sound(void) {
    @autoreleasepool { return [[NSSound soundNamed:@"Glass"] play]; }
}

int32_t sbar_open_url(const uint8_t *bytes, size_t length) {
    @autoreleasepool {
        NSURL *url = [NSURL URLWithString:string(bytes, length)];
        return url && [NSWorkspace.sharedWorkspace openURL:url];
    }
}

/// Opens an application by absolute path or bundle identifier. Returns 0 when it is not found.
int32_t sbar_open_application(const uint8_t *bytes, size_t length) {
    @autoreleasepool {
        NSString *value = string(bytes, length);
        NSURL *url = [value hasPrefix:@"/"]
            ? ([NSFileManager.defaultManager fileExistsAtPath:value] ? [NSURL fileURLWithPath:value] : nil)
            : [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:value];
        if (!url) return 0;
        [NSWorkspace.sharedWorkspace openApplicationAtURL:url
            configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:nil];
        return 1;
    }
}
