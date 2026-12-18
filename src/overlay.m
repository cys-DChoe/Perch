#import "overlay.h"

@implementation PerchAlert
- (void)dealloc { if (_el) CFRelease(_el); }
@end

// ───────────── 진짜 알림 읽기 ─────────────
static NSString *ax_string(AXUIElementRef e, CFStringRef a) {
    CFTypeRef v = NULL;
    if (AXUIElementCopyAttributeValue(e, a, &v) != kAXErrorSuccess || !v) return nil;
    NSString *s = CFGetTypeID(v) == CFStringGetTypeID() ? [(__bridge NSString *)v copy] : nil;
    CFRelease(v);
    return s;
}
static void read_texts(AXUIElementRef e, int depth, NSMutableDictionary *out) {
    if (depth > 4) return;
    NSString *idn = ax_string(e, CFSTR("AXIdentifier"));
    if ((idn.length) && !out[idn]) { NSString *v = ax_string(e, kAXValueAttribute); if (v) out[idn] = v; }
    CFArrayRef kids = NULL;
    if (AXUIElementCopyAttributeValue(e, kAXChildrenAttribute, (CFTypeRef *)&kids) != kAXErrorSuccess || !kids) return;
    for (CFIndex i = 0; i < CFArrayGetCount(kids); i++) read_texts(CFArrayGetValueAtIndex(kids, i), depth + 1, out);
    CFRelease(kids);
}
static void walk(AXUIElementRef e, int depth, NSMutableArray *out) {
    if (depth > 8) return;
    NSString *sub = ax_string(e, kAXSubroleAttribute);
    if ([sub isEqualToString:@"AXNotificationCenterAlert"] || [sub isEqualToString:@"AXNotificationCenterBanner"]) {
        PerchAlert *a = [PerchAlert new];
        a.el = (AXUIElementRef)CFRetain(e);
        a.ident = ax_string(e, CFSTR("AXIdentifier")) ?: @"";
        NSMutableDictionary *t = [NSMutableDictionary new]; read_texts(e, 0, t);
        a.title = t[@"title"] ?: @""; a.body = t[@"body"] ?: @"";
        // 설명은 "앱이름 제목, 내용" 꼴 (예: "Claude 잡무, …") → 앱 이름만 떼어 냄
        NSString *desc = ax_string(e, kAXDescriptionAttribute) ?: @"";
        NSString *app = @"";
        NSRange r = a.title.length ? [desc rangeOfString:[@" " stringByAppendingString:a.title]] : [desc rangeOfString:@", "];
        if (r.location != NSNotFound) app = [desc substringToIndex:r.location];
        // iPhone 에서 온 알림은 "카카오톡, 가은이, …" 처럼 쉼표로 나뉨 → 뒤 쉼표·공백 떼고, 그래도 쉼표가 있으면 첫 칸만
        app = [app stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@", "]];
        NSRange c = [app rangeOfString:@", "];
        if (c.location != NSNotFound) app = [app substringToIndex:c.location];
        a.app = app; a.desc = desc;
        if (!a.ident.length) a.ident = [NSString stringWithFormat:@"%@|%@|%@", app, a.title, a.body];
        [out addObject:a];
        return;
    }
    CFArrayRef kids = NULL;
    if (AXUIElementCopyAttributeValue(e, kAXChildrenAttribute, (CFTypeRef *)&kids) != kAXErrorSuccess || !kids) return;
    for (CFIndex i = 0; i < CFArrayGetCount(kids); i++) walk(CFArrayGetValueAtIndex(kids, i), depth + 1, out);
    CFRelease(kids);
}
NSArray<PerchAlert *> *perch_read_alerts(AXUIElementRef win) {
    NSMutableArray *out = [NSMutableArray new];
    if (win) walk(win, 0, out);
    return out;
}

// 알림 버튼(손쉬운 사용 동작) 누르기. 이름은 "Name:닫기\nTarget:…" 꼴이라 이름에 든 낱말로 찾음
static BOOL perform_named(AXUIElementRef el, NSArray<NSString *> *words) {
    if (!el) return NO;
    CFArrayRef names = NULL;
    if (AXUIElementCopyActionNames(el, &names) != kAXErrorSuccess || !names) return NO;
    BOOL ok = NO;
    for (NSString *n in (__bridge NSArray *)names) {
        for (NSString *w in words) if ([n rangeOfString:w].location != NSNotFound) {
            ok = AXUIElementPerformAction(el, (__bridge CFStringRef)n) == kAXErrorSuccess; break;
        }
        if (ok) break;
    }
    CFRelease(names);
    return ok;
}

// ───────────── 앱 아이콘 ─────────────
// 알림에는 앱 이름만 있음 → 켜져 있는 앱에서 찾고, 없으면 Spotlight 로 앱을 찾음 (뒤에서, 한 번만)
static NSMutableDictionary<NSString *, NSURL *> *gAppURL;
static NSURL *app_url(NSString *name, void (^later)(void)) {
    if (!name.length) return nil;
    if (!gAppURL) gAppURL = [NSMutableDictionary new];
    NSURL *u = gAppURL[name];
    if (u) return [u isEqual:NSNull.null] ? nil : u;
    for (NSRunningApplication *a in NSWorkspace.sharedWorkspace.runningApplications)
        if ([a.localizedName isEqualToString:name] && a.bundleURL) { gAppURL[name] = a.bundleURL; return a.bundleURL; }
    gAppURL[name] = (NSURL *)NSNull.null;   // 찾는 중 (두 번 찾지 않게)
    NSString *q = [name stringByReplacingOccurrencesOfString:@"\"" withString:@""];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSTask *t = [NSTask new]; t.launchPath = @"/usr/bin/mdfind";
        t.arguments = @[ [NSString stringWithFormat:@"kMDItemContentType == 'com.apple.application-bundle' && (kMDItemDisplayName == \"%@\" || kMDItemDisplayName == \"%@.app\")", q, q] ];
        NSPipe *p = [NSPipe pipe]; t.standardOutput = p; t.standardError = NSFileHandle.fileHandleWithNullDevice;
        @try { [t launch]; } @catch (NSException *e) { return; }
        NSData *d = [p.fileHandleForReading readDataToEndOfFile];
        NSString *first = [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] componentsSeparatedByString:@"\n"].firstObject;
        if (!first.length) return;
        dispatch_async(dispatch_get_main_queue(), ^{ gAppURL[name] = [NSURL fileURLWithPath:first]; if (later) later(); });
    });
    return nil;
}

// 알림의 앱 아이콘 주소. 설명에서 뗀 앱 이름이 틀릴 때가 있음 (제목이 앱 이름과 같거나, 앱 실행 파일 이름이 다른 경우
// 예: Claude Duet 의 실행 이름은 Aibo) → 설명 앞부분·제목으로도 찾아 봄
static NSURL *alert_app_url(PerchAlert *a, void (^later)(void)) {
    NSMutableArray<NSString *> *names = [NSMutableArray new];
    if (a.app.length) [names addObject:a.app];
    NSString *d = a.desc ?: @"";
    for (NSRunningApplication *r in NSWorkspace.sharedWorkspace.runningApplications) {   // 설명이 켜져 있는 앱 이름으로 시작
        NSString *n = r.localizedName;
        if (n.length >= 2 && r.bundleURL && ([d hasPrefix:[n stringByAppendingString:@" "]] || [d hasPrefix:[n stringByAppendingString:@","]])) return r.bundleURL;
    }
    if (a.title.length && ![names containsObject:a.title]) [names addObject:a.title];
    NSURL *u = nil;
    for (NSString *n in names) if ((u = app_url(n, later))) return u;
    return nil;
}

// ───────────── 알림 창 ─────────────
static const CGFloat kW = 344, kPad = 14, kIcon = 38, kGap = 10, kFont = 13, kBody = 12.5, kRadius = 22;
static const NSInteger kLines = 3;

@class AlertWin;
@interface AlertView : NSView
@property (weak) AlertWin *owner;
@end

@interface AlertWin : NSObject
@property (strong) NSPanel *panel;
@property (strong) PerchAlert *alert;
@property (strong) NSImageView *icon;
@property (strong) NSTextField *titleL, *bodyL;
@property (strong) NSButton *closeB;
@property BOOL hover, gone, closing;   // gone: 진짜 알림이 없어짐 (마우스가 올라가 있어서 남겨 둔 것)
@property double scale;
@property (strong) NSURL *iconURL;   // 한 번 찾은 앱 아이콘
@property BOOL loggedMiss, hasIcon;
- (CGFloat)heightFor:(double)s;
@end

@interface PerchOverlay ()
@property (strong) NSMutableArray<AlertWin *> *wins;
@property CGPoint origin; @property BOOL right, up;
- (void)layout:(BOOL)animated;
- (void)remove:(AlertWin *)w animated:(BOOL)animated;
@end

@implementation AlertView
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)updateTrackingAreas {
    for (NSTrackingArea *t in self.trackingAreas) [self removeTrackingArea:t];
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:self.bounds options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect owner:self userInfo:nil]];
}
- (void)mouseEntered:(NSEvent *)e { AlertWin *w = self.owner; w.hover = YES; w.closeB.animator.alphaValue = 1; }
- (void)mouseExited:(NSEvent *)e {
    AlertWin *w = self.owner; w.hover = NO; w.closeB.animator.alphaValue = 0;
    if (w.gone) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (!w.hover && w.gone) [PerchOverlay.shared remove:w animated:YES];
    });
}
- (void)mouseUp:(NSEvent *)e {
    AlertWin *w = self.owner;
    // 진짜 알림 누르기 (앱이 열림). 진짜 알림이 이미 사라졌으면 앱만 엶
    BOOL ok = w.alert.el && AXUIElementPerformAction(w.alert.el, kAXPressAction) == kAXErrorSuccess;
    if (!ok) {
        NSURL *u = alert_app_url(w.alert, nil) ?: w.iconURL;
        if (u) [NSWorkspace.sharedWorkspace openApplicationAtURL:u configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:nil];
    }
    [PerchOverlay.shared remove:w animated:YES];
}
- (void)rightMouseUp:(NSEvent *)e {   // 오른쪽 클릭: 세부사항 보기 (macOS 알림의 펼치기)
    AlertWin *w = self.owner;
    perform_named(w.alert.el, @[ @"세부사항", @"Show Details", @"Details" ]);
}
@end

@implementation AlertWin
- (CGFloat)heightFor:(double)s {
    // 실제 라벨과 같은 셀로 재야 폭 차이로 줄이 잘리지 않음
    CGFloat textW = (kW - kPad * 2 - kIcon - kGap) * s;
    static NSTextField *mt, *mb;
    if (!mt) { mt = [NSTextField labelWithString:@""]; mb = [NSTextField wrappingLabelWithString:@""]; }
    NSFont *bf = [NSFont systemFontOfSize:kBody * s];
    mt.font = [NSFont systemFontOfSize:kFont * s weight:NSFontWeightSemibold];
    mb.font = bf;
    mt.stringValue = self.alert.title ?: @"";
    mb.stringValue = self.alert.body ?: @"";
    CGFloat th = self.alert.title.length ? ceil([mt.cell cellSizeForBounds:NSMakeRect(0, 0, textW, 1000)].height) : 0;
    CGFloat full = ceil([mb.cell cellSizeForBounds:NSMakeRect(0, 0, textW, 10000)].height);
    CGFloat lh = ceil([[NSLayoutManager new] defaultLineHeightForFont:bf]);
    CGFloat bh = self.alert.body.length ? MIN(full, lh * kLines + 2) : 0;
    CGFloat h = th + (th && bh ? 2 * s : 0) + bh;
    return MAX(kIcon * s, h) + kPad * 2 * s;
}
- (void)build:(double)s {
    self.scale = s;
    CGFloat W = kW * s, H = [self heightFor:s];
    if (!self.panel) {
        NSPanel *p = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, W, H) styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:NO];
        p.opaque = NO; p.backgroundColor = NSColor.clearColor; p.hasShadow = YES;
        p.level = NSPopUpMenuWindowLevel; p.hidesOnDeactivate = NO; p.becomesKeyOnlyIfNeeded = YES;
        p.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorIgnoresCycle;
        p.alphaValue = 0;
        AlertView *root = [[AlertView alloc] initWithFrame:NSMakeRect(0, 0, W, H)];
        root.owner = self; root.wantsLayer = YES;
        NSView *bg;
        if (@available(macOS 26.0, *)) {
            NSGlassEffectView *g = [[NSGlassEffectView alloc] initWithFrame:root.bounds];
            g.cornerRadius = kRadius * s; bg = g;
        } else {
            NSVisualEffectView *v = [[NSVisualEffectView alloc] initWithFrame:root.bounds];
            v.material = NSVisualEffectMaterialPopover; v.state = NSVisualEffectStateActive;
            v.wantsLayer = YES; v.layer.cornerRadius = kRadius * s; v.layer.masksToBounds = YES; bg = v;
        }
        bg.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [root addSubview:bg];
        self.icon = [NSImageView new]; self.icon.imageScaling = NSImageScaleProportionallyUpOrDown;
        self.titleL = [NSTextField labelWithString:@""]; self.bodyL = [NSTextField wrappingLabelWithString:@""];
        self.titleL.lineBreakMode = NSLineBreakByTruncatingTail;
        self.bodyL.maximumNumberOfLines = kLines; self.bodyL.lineBreakMode = NSLineBreakByTruncatingTail;
        self.titleL.textColor = NSColor.labelColor; self.bodyL.textColor = NSColor.labelColor;
        for (NSView *v in @[ self.icon, self.titleL, self.bodyL ]) [root addSubview:v];
        // 닫기 (마우스를 올리면 보임) — 진짜 알림의 '닫기' 를 누름
        NSButton *c = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"xmark.circle.fill" accessibilityDescription:@"닫기"] target:self action:@selector(closeTapped)];
        c.bordered = NO; c.imageScaling = NSImageScaleProportionallyUpOrDown; c.contentTintColor = NSColor.secondaryLabelColor;
        c.alphaValue = 0; self.closeB = c; [root addSubview:c];
        p.contentView = root; self.panel = p;
    }
    // 글자·아이콘·크기 맞춤
    // 아이콘: 앱마다 한 번 찾아 저장해 두고(gIconFor), 이미 같은 아이콘이면 다시 안 그림.
    // 같은 앱 알림이 와도 매번 다시 찾다가 못 찾으면 기본 아이콘으로 덮어씌워졌음
    static NSMutableDictionary<NSString *, NSImage *> *gIconFor;   // 앱 이름 → 아이콘
    if (!gIconFor) gIconFor = [NSMutableDictionary new];
    NSString *key = self.alert.app.length ? self.alert.app : self.alert.title;
    NSImage *img = self.iconURL ? nil : (key.length ? gIconFor[key] : nil);
    if (!self.iconURL && !img) {
        NSURL *u = alert_app_url(self.alert, ^{ [self build:self.scale]; });
        if (u) {
            self.iconURL = u;
            img = [NSWorkspace.sharedWorkspace iconForFile:u.path];
            if (key.length) gIconFor[key] = img;
        } else if (!self.loggedMiss) {
            self.loggedMiss = YES;
            fprintf(stderr, "[overlay] 앱 아이콘 못 찾음: app=%s title=%s desc=%s\n", self.alert.app.UTF8String, self.alert.title.UTF8String, self.alert.desc.UTF8String);
        }
    }
    if (img) { if (self.icon.image != img) self.icon.image = img; self.hasIcon = YES; }
    else if (!self.hasIcon && !self.icon.image) self.icon.image = [NSImage imageWithSystemSymbolName:@"app.badge" accessibilityDescription:nil];
    self.titleL.stringValue = self.alert.title ?: @"";
    self.bodyL.stringValue = self.alert.body ?: @"";
    self.titleL.font = [NSFont systemFontOfSize:kFont * s weight:NSFontWeightSemibold];
    self.bodyL.font = [NSFont systemFontOfSize:kBody * s];
    CGFloat textX = (kPad + kIcon + kGap) * s, textW = W - textX - kPad * s;
    NSRect fr = self.panel.frame; fr.size = NSMakeSize(W, H); [self.panel setFrame:fr display:NO];
    self.icon.frame = NSMakeRect(kPad * s, (H - kIcon * s) / 2, kIcon * s, kIcon * s);
    CGFloat th = self.alert.title.length ? ceil(self.titleL.intrinsicContentSize.height) : 0;
    CGFloat bh = H - kPad * 2 * s - th - (th ? 2 * s : 0);
    CGFloat top = H - kPad * s;
    self.titleL.frame = NSMakeRect(textX, top - th, textW, th);
    self.bodyL.frame = NSMakeRect(textX, kPad * s, textW, MAX(bh, 0));
    self.closeB.frame = NSMakeRect(4 * s, H - 22 * s, 18 * s, 18 * s);
}
- (void)closeTapped {
    perform_named(self.alert.el, @[ @"닫기", @"Close", @"Dismiss" ]);
    [PerchOverlay.shared remove:self animated:YES];
}
@end

@implementation PerchOverlay
+ (instancetype)shared { static PerchOverlay *o; static dispatch_once_t once; dispatch_once(&once, ^{ o = [PerchOverlay new]; o.wins = [NSMutableArray new]; o.scale = 1.25; }); return o; }
- (NSSize)sizeForOne { return NSMakeSize(kW * self.scale, 80 * self.scale); }
- (BOOL)hovering { for (AlertWin *w in self.wins) if (w.hover) return YES; return NO; }
- (void)sync:(NSArray<PerchAlert *> *)alerts at:(CGPoint)origin rightAligned:(BOOL)right bottomUp:(BOOL)up {
    self.origin = origin; self.right = right; self.up = up;
    NSMutableSet *seen = [NSMutableSet new];
    NSMutableArray *order = [NSMutableArray new];
    BOOL added = NO;
    for (PerchAlert *a in alerts) {
        [seen addObject:a.ident];
        AlertWin *w = nil;
        for (AlertWin *x in self.wins) if ([x.alert.ident isEqualToString:a.ident] && !x.closing) w = x;
        BOOL changed = !w || ![w.alert.title isEqualToString:a.title] || ![w.alert.body isEqualToString:a.body] || w.scale != self.scale;
        if (!w) { w = [AlertWin new]; [self.wins addObject:w]; added = YES; }
        w.alert = a; w.gone = NO;
        if (changed) [w build:self.scale];
        [order addObject:w];
    }
    for (AlertWin *w in [self.wins copy]) {
        if (w.closing || [seen containsObject:w.alert.ident]) continue;
        if (w.hover) { w.gone = YES; [order addObject:w]; }   // 마우스가 올라가 있으면 남겨 둠
        else [self remove:w animated:YES];
    }
    for (AlertWin *w in self.wins) if (w.closing) [order addObject:w];
    [self.wins setArray:order];
    [self layout:!added];
}
- (void)layout:(BOOL)animated {
    double H = NSScreen.screens.firstObject.frame.size.height;
    CGFloat y = self.origin.y;
    for (AlertWin *w in self.wins) {
        if (w.closing) continue;
        NSSize sz = w.panel.frame.size;
        CGFloat x = self.right ? self.origin.x - sz.width : self.origin.x;
        CGFloat top = self.up ? y - sz.height : y;
        NSRect fr = NSMakeRect(x, H - top - sz.height, sz.width, sz.height);
        BOOL fresh = w.panel.alphaValue == 0 && !w.panel.visible;
        if (fresh) {
            [w.panel setFrame:fr display:YES];
            [w.panel orderFrontRegardless];
            [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) { c.duration = 0.2; w.panel.animator.alphaValue = 1; }];
        } else if (!NSEqualRects(w.panel.frame, fr)) {
            if (animated) [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) { c.duration = 0.2; [w.panel.animator setFrame:fr display:YES]; }];
            else [w.panel setFrame:fr display:YES];
        }
        y = self.up ? top - 8 : top + sz.height + 8;
    }
}
- (void)remove:(AlertWin *)w animated:(BOOL)animated {
    if (w.closing) return;
    w.closing = YES;
    void (^done)(void) = ^{ [w.panel orderOut:nil]; [self.wins removeObject:w]; };
    if (!animated) { done(); return; }
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) { c.duration = 0.3; w.panel.animator.alphaValue = 0; } completionHandler:done];
    [self layout:YES];
}
- (void)hideAll:(BOOL)animated {
    // 천천히 없앨 땐 마우스가 올라가 있는 건 남겨 둠 (진짜 알림이 사라져도 읽는 중일 수 있음 → 마우스가 나가면 없앰)
    for (AlertWin *w in [self.wins copy]) { if (animated && w.hover) { w.gone = YES; continue; } [self remove:w animated:animated]; }
}
@end
