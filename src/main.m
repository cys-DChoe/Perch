// Perch — macOS 알림 배너를 원하는 구석(왼쪽 위·아래 등)으로 옮기는 메뉴 막대 앱
//
// 원리 (macOS 27 에서 확인함):
//   알림 배너는 따로 된 창이 아니라, 알림 센터(com.apple.notificationcenterui)가 화면 전체 크기로 띄워 둔
//   "Notification Center" 창(손쉬운 사용 역할 AXSystemDialog) 안에 그려짐. 배너 하나하나는 그 안의
//   AXGroup(하위 역할 AXNotificationCenterBanner) 이고 위치는 못 바꿈. 대신 그 큰 창의 위치는 바꿀 수 있음.
//   → 배너가 떠 있는 동안 큰 창을 통째로 밀어서, 배너가 원하는 구석에 오게 함. 배너가 다 사라지면 원래 자리로 되돌림.
// 알림 센터 프로세스의 손쉬운 사용 정보를 읽고 창 위치만 바꿈. 알림 내용은 읽지 않음.
#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <ServiceManagement/ServiceManagement.h>
#import "update.h"
#import "overlay.h"

typedef NS_ENUM(NSInteger, Corner) { CornerTopRight = 0, CornerTopLeft, CornerBottomLeft, CornerBottomRight, CornerTopCenter };
static NSString *const kCorner = @"corner", *const kMargin = @"margin", *const kPaused = @"paused", *const kDebug = @"debug";

static double now_s(void) { return (double)clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9; }
static void LOG(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void LOG(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt); NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap]; va_end(ap);
    NSDateFormatter *df = [NSDateFormatter new]; df.dateFormat = @"MM-dd HH:mm:ss.SSS";
    fprintf(stderr, "%s %s\n", [df stringFromDate:NSDate.date].UTF8String, s.UTF8String);
}
static BOOL autoUpdateOn(void) { return [NSUserDefaults.standardUserDefaults boolForKey:@"autoUpdate"]; }   // 기본 켜짐
static BOOL overlayOn(void) { return [NSUserDefaults.standardUserDefaults boolForKey:@"overlayBeta"]; }   // 베타: Perch 가 직접 그린 알림
static BOOL debugOn(void) { return [NSUserDefaults.standardUserDefaults boolForKey:kDebug]; }

// ───────────── 알림 센터 손쉬운 사용 정보 ─────────────
static CFTypeRef ax_get(AXUIElementRef e, CFStringRef attr) {
    CFTypeRef v = NULL;
    return AXUIElementCopyAttributeValue(e, attr, &v) == kAXErrorSuccess ? v : NULL;
}
static BOOL ax_str_is(AXUIElementRef e, CFStringRef attr, NSString *want) {
    CFTypeRef v = ax_get(e, attr);
    BOOL ok = v && CFGetTypeID(v) == CFStringGetTypeID() && [(__bridge NSString *)v isEqualToString:want];
    if (v) CFRelease(v);
    return ok;
}
static BOOL ax_frame(AXUIElementRef e, CGRect *r) {
    CFTypeRef p = ax_get(e, kAXPositionAttribute), s = ax_get(e, kAXSizeAttribute);
    BOOL ok = p && s && AXValueGetValue(p, kAXValueCGPointType, &r->origin) && AXValueGetValue(s, kAXValueCGSizeType, &r->size);
    if (p) CFRelease(p); if (s) CFRelease(s);
    return ok;
}
// 배너 찾기. 두 가지 모양이 있음 (macOS 27 에서 확인):
//   ① 하위 역할이 AXNotificationCenterBanner 인 묶음 (osascript 테스트 알림 등)
//   ② 그런 표시 없이 id=title·id=body 글자만 있는 것 (Claude 앱 알림 등) → title 글자의 부모 쪽에서 배너 크기(폭 280~440)인 묶음을 배너로 봄
// 배너 안쪽은 안 봄. 배너 바깥의 버튼·글자는 others 로 따로 모았다가, 배너 근처(마우스를 올리면 생기는 닫기 버튼 등)가 아닌 것만 셈.
// 알림 센터를 열면(시계 누름) "알림 센터" 제목, 앱 이름, 간략히 보기 버튼 등이 배너와 떨어진 곳에 생김 → 그땐 옮기면 안 됨
static NSMutableArray<NSString *> *gOtherDesc;           // debug: 배너 바깥에서 센 것들
typedef struct { CGRect uni; int count; CGRect ban[16]; AXUIElementRef el; CGRect oth[32]; int nOth; BOOL panelMark, looseTitle; } Scan;   // el: 첫 배너 (retain 됨)
static void add_banner(Scan *sc, CGRect r, AXUIElementRef el) {
    if (r.size.width <= 0 || r.size.height <= 0) return;
    CGPoint c = CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r));
    for (int i = 0; i < sc->count && i < 16; i++) if (CGRectContainsPoint(sc->ban[i], c)) return;   // 같은 배너를 두 번 셈 방지
    if (sc->count < 16) sc->ban[sc->count] = r;
    if (!sc->count && el) sc->el = (AXUIElementRef)CFRetain(el);
    sc->uni = sc->count ? CGRectUnion(sc->uni, r) : r; sc->count++;
}
static BOOL banner_of_title(AXUIElementRef title, CGRect *out, AXUIElementRef *outEl) {
    AXUIElementRef cur = (AXUIElementRef)CFRetain(title);
    BOOL ok = NO;
    for (int up = 0; up < 4 && !ok; up++) {
        AXUIElementRef par = (AXUIElementRef)ax_get(cur, kAXParentAttribute);
        CFRelease(cur); cur = par;
        if (!cur) break;
        CGRect r;
        if (ax_frame(cur, &r) && r.size.width >= 280 && r.size.width <= 440 && r.size.height >= 40 && r.size.height <= 260) { *out = r; ok = YES; }
    }
    if (ok) *outEl = cur; else if (cur) CFRelease(cur);
    return ok;
}
static void scan(AXUIElementRef e, int depth, Scan *sc) {
    if (depth > 8) return;
    // 디스크 추출 경고처럼 안 사라지는 알림은 하위 역할이 Alert (사라지는 건 Banner)
    if (ax_str_is(e, kAXSubroleAttribute, @"AXNotificationCenterBanner") || ax_str_is(e, kAXSubroleAttribute, @"AXNotificationCenterAlert")) {
        CGRect r; if (ax_frame(e, &r)) add_banner(sc, r, e);
        return;
    }
    if (depth > 0 && (ax_str_is(e, kAXRoleAttribute, @"AXButton") || ax_str_is(e, kAXRoleAttribute, @"AXStaticText") ||
                      ax_str_is(e, kAXRoleAttribute, @"AXHeading"))) {
        CGRect fr = CGRectZero; ax_frame(e, &fr);
        if (ax_str_is(e, CFSTR("AXIdentifier"), @"title")) {  // ② 모양 배너
            CGRect r;
            AXUIElementRef bel = NULL;
            if (banner_of_title(e, &r, &bel)) { add_banner(sc, r, bel); CFRelease(bel); return; }
            sc->looseTitle = YES;                             // 알림 제목은 있는데 배너 크기 묶음을 못 찾음 (다시 그려지는 중)
        }
        if (sc->nOth < 32) sc->oth[sc->nOth++] = fr;
        // 패널에만 있는 것: '알림 센터' 제목, '위젯 편집' 버튼, '모두 지우기' 버튼
        if (ax_str_is(e, kAXRoleAttribute, @"AXHeading") || ax_str_is(e, CFSTR("AXIdentifier"), @"widget-editor-button") ||
            ax_str_is(e, kAXDescriptionAttribute, @"모두 지우기") || ax_str_is(e, kAXDescriptionAttribute, @"Clear All")) sc->panelMark = YES;
        if (gOtherDesc && gOtherDesc.count < 8) {
            CFTypeRef r = ax_get(e, kAXRoleAttribute), idn = ax_get(e, CFSTR("AXIdentifier")), d = ax_get(e, kAXDescriptionAttribute);
            [gOtherDesc addObject:[NSString stringWithFormat:@"%@ id=%@ desc=%@ (%.0f,%.0f %.0fx%.0f)", r, idn, d, fr.origin.x, fr.origin.y, fr.size.width, fr.size.height]];
            if (r) CFRelease(r); if (idn) CFRelease(idn); if (d) CFRelease(d);
        }
    }
    CFArrayRef kids = (CFArrayRef)ax_get(e, kAXChildrenAttribute);
    if (!kids) return;
    for (CFIndex i = 0; i < CFArrayGetCount(kids); i++) scan(CFArrayGetValueAtIndex(kids, i), depth + 1, sc);
    CFRelease(kids);
}
// 배너 근처(40px 안)가 아닌 다른 것 수 = 알림 센터가 열려 있다는 표시
static int far_others(Scan *sc) {
    int n = 0;
    CGRect near = CGRectInset(sc->uni, -40, -40);
    for (int i = 0; i < sc->nOth; i++) if (!sc->count || !CGRectIntersectsRect(near, sc->oth[i])) n++;
    return n;
}
// first: 첫 배너 (부르는 쪽이 CFRelease). 같은 배너인지 보는 데 씀
static BOOL gLooseTitle;  // 배너로는 못 셌지만 알림 제목 글자가 남아 있었음 = 알림이 아직 있음
static BOOL gPanelMark;   // 마지막으로 훑은 창에 패널 표시(제목·위젯 편집·모두 지우기)가 있었음
static void find_banners(AXUIElementRef e, int depth, CGRect *uni, int *count, int *others, AXUIElementRef *first) {
    Scan sc; memset(&sc, 0, sizeof sc);
    scan(e, depth, &sc);
    *uni = sc.uni; *count = sc.count; *others = far_others(&sc); gPanelMark = sc.panelMark; gLooseTitle = sc.looseTitle;
    if (first) *first = sc.el; else if (sc.el) CFRelease(sc.el);
}

// 알림 센터가 창을 새로 만들었음 (배너가 처음 뜰 때 화면 전체 창이 생김)
static void ax_cb(AXObserverRef obs, AXUIElementRef el, CFStringRef note, void *ctx);

// Perch: 화면 + 메뉴 막대 줄 + 고른 구석에 앉은 알림 알약
// 아이콘에서 알림 배너가 지금 고른 구석에 있음 (메뉴에서 바꾸면 아이콘도 바뀜). 잠시 끄기면 배너가 흐림
static NSImage *perch_icon(int corner, BOOL paused) {   // Corner 값: 0 오른쪽 위, 1 왼쪽 위, 2 왼쪽 아래, 3 오른쪽 아래, 4 가운데 위
    const CGFloat W = 22, H = 18;
    NSImage *img = [NSImage imageWithSize:NSMakeSize(W, H) flipped:NO drawingHandler:^BOOL(NSRect r) {
        [NSColor.blackColor set];
        NSRect s = NSMakeRect(1, 1.5, W - 2, H - 3);
        NSBezierPath *frame = [NSBezierPath bezierPathWithRoundedRect:s xRadius:3.5 yRadius:3.5];
        frame.lineWidth = 1.5; [frame stroke];
        [[NSColor.blackColor colorWithAlphaComponent:0.45] set];   // 메뉴 막대
        [[NSBezierPath bezierPathWithRect:NSMakeRect(s.origin.x + 2.5, NSMaxY(s) - 3.0, s.size.width - 5, 1.1)] fill];
        [[NSColor.blackColor colorWithAlphaComponent:paused ? 0.35 : 1] set];
        CGFloat pw = 10.5, ph = 4.8, m = 2.4;
        CGFloat x = corner == 1 || corner == 2 ? NSMinX(s) + m : corner == 4 ? NSMidX(s) - pw / 2 : NSMaxX(s) - m - pw;
        CGFloat y = corner == 2 || corner == 3 ? NSMinY(s) + m : NSMaxY(s) - 4.2 - ph;
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x, y, pw, ph) xRadius:1.8 yRadius:1.8] fill];
        // 알림 모양: 왼쪽에 앱 아이콘 네모, 오른쪽에 글자 줄 두 개 (뚫음)
        [NSGraphicsContext.currentContext setCompositingOperation:NSCompositingOperationClear];
        CGFloat q = ph - 2.2;
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x + 1.1, y + 1.1, q, q) xRadius:0.7 yRadius:0.7] fill];
        [[NSBezierPath bezierPathWithRect:NSMakeRect(x + 1.1 + q + 1.0, y + ph - 2.0, pw - q - 3.4, 0.8)] fill];
        [[NSBezierPath bezierPathWithRect:NSMakeRect(x + 1.1 + q + 1.0, y + 1.2, (pw - q - 3.4) * 0.7, 0.8)] fill];
        [NSGraphicsContext.currentContext setCompositingOperation:NSCompositingOperationSourceOver];
        return YES;
    }];
    img.template = YES; img.accessibilityDescription = @"Perch";
    return img;
}

// ───────────── 앱 ─────────────
@interface App : NSObject <NSApplicationDelegate, NSMenuDelegate>
@property (strong) NSStatusItem *item;
@property (strong) NSMenu *menu;
@property (strong) NSMutableArray<NSMenuItem *> *cornerItems;
@property (strong) NSMenuItem *mPause, *mLogin, *mStatus, *mDebug, *mAutoUpdate;
@property (strong) NSTimer *timer;
@property pid_t ncPid;
@property AXUIElementRef ncApp;          // 알림 센터 앱 (손쉬운 사용)
@property AXUIElementRef ncWin;          // 화면 전체 크기 "Notification Center" 창
@property CGPoint home;                  // 그 창의 원래 자리
@property BOOL moved;                    // 우리가 옮겨 둔 상태
@property double lastFind;
@property AXObserverRef observer;        // 알림 센터가 창을 만들면 바로 알려 줌
@property double fastUntil;              // 이때까지는 촘촘히(8ms) 봄
@property double createdAt;              // 알림 센터 창이 새로 생긴 때
@property double lastRelX;                               // 배너가 다 들어와 멈춘 자리 배우기 (배너 가운데 x, 창 기준)
@property double stableSince;             // 배너 x 가 안 바뀐 지 (멈춘 자리 배우기)
@property BOOL settledOnce; @property BOOL learnedThis; @property CGRect dbgLast;
@property AXUIElementRef bannerEl;       // 지금 보고 있는 배너 (새 배너가 오면 바뀜)
@property BOOL hiddenOff;                // 시계를 눌러서 배너를 화면 밖으로 치워 둔 상태
@property BOOL clockOpen;                // 시계를 눌러 패널을 연 상태 (알림이 다 없어지거나 창이 없어질 때까지 안 옮김)
@property double clockAt;                // 그때
@property BOOL slidHold;                 // 미끄러뜨려 옮긴 배너는 사라질 때까지 더 안 옮김 (배운 자리와 실제 자리가 달라 또 튀지 않게)
@property (strong) NSMenuItem *mBeta; @property (strong) NSMutableArray<NSMenuItem *> *scaleItems;
@property double emptySince;             // 베타: 배너가 없어진 때 (진짜 알림이 빠지는 동안은 화면 밖에 둠)
@property NSInteger animGen;             // 미끄러뜨리기 순번 (되돌리면 남은 걸음은 버림)
@property BOOL stayHome;                 // 시계로 패널을 열었던 동안 떠 있던 알림은 다 사라질 때까지 원래 자리(오른쪽)에 둠
@property BOOL reshow;                   // 패널을 닫으면 macOS 가 남은 알림을 오른쪽에서 다시 들여보냄 → 그 첫 배너를 기다림
@property double closeUntil;             // 시계로 패널을 닫은 뒤 이때까지는 안 옮김 (닫히는 동안 패널 조각이 배너처럼 보임)
@property BOOL panelOpen;                // 알림 센터 패널이 열려 있음 (알림이 다 사라질 때까지 유지)
@property double bannerH;                // 그 배너 높이 (같은 묶음에 내용만 바뀌어도 새 배너로 보려고)              // 이번 배너가 제자리에 멈춘 적 있음
@property double minW;                                    // 이번에 본 배너 폭 중 가장 작은 것 (마우스를 올리면 조금 커짐)
@end

@implementation App
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    [NSUserDefaults.standardUserDefaults registerDefaults:@{ kCorner: @(CornerTopLeft), kMargin: @16, kPaused: @NO, kDebug: @NO, @"autoUpdate": @YES, @"overlayBeta": @NO, @"overlayScale": @1.25 }];
    PerchOverlay.shared.scale = [NSUserDefaults.standardUserDefaults doubleForKey:@"overlayScale"];
    self.item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    [self updateIcon];
    [self buildMenu];
    LOG(@"Perch %@ 시작", [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"]);
    updater_start(autoUpdateOn);   // 새 버전이 있으면 패치 내용 창으로 물어봄 (허락받고 받아서 설치)
    if (!AXIsProcessTrusted()) {
        NSDictionary *opt = @{ (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES };
        AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opt);
        LOG(@"손쉬운 사용 권한 없음 → 권한 창 띄움 (켜면 바로 동작)");
    }
    // 배너는 몇 초 떠 있다 사라짐 → 0.1초마다 봄 (알림 센터 창 정보만 읽어서 가벼움)
    self.timer = [NSTimer scheduledTimerWithTimeInterval:0.1 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    self.timer.tolerance = 0.02;
    [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
    // 배너를 옮겨 둔 채 메뉴 막대 시계를 눌러 알림 센터 패널을 열면, 패널이 옮겨 둔 창 안에서 그려져서 가운데로 잠깐 보였음
    // (알아차리는 건 패널 글자·버튼이 손쉬운 사용에 잡힌 뒤라 늦음) → 시계를 누르는 순간 미리 원래 자리로 돌림
    [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown handler:^(NSEvent *e) { [self menuBarClicked:e]; }];
    [self findClock];
    [self screensChanged:nil];
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(appsChanged:) name:NSWorkspaceDidLaunchApplicationNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(screensChanged:) name:NSApplicationDidChangeScreenParametersNotification object:nil];
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(appsChanged:) name:NSWorkspaceDidTerminateApplicationNotification object:nil];
}
// 해상도·모니터가 바뀌면 알림 센터 창 크기도 바뀜 → 옮겨 둔 걸 되돌리고 새로 찾음 (자리 계산은 매번 지금 화면 크기로 함)
- (void)screensChanged:(NSNotification *)n {
    // USB 를 꽂고 뺄 때 등은 크기·배치가 그대로인데도 이 알림이 옴 → 되돌리면 떠 있던 진짜 알림이 오른쪽에 잠깐 보였음
    static NSString *lastLayout;
    NSMutableString *layout = [NSMutableString new];
    for (NSScreen *s in NSScreen.screens) [layout appendFormat:@"%@ ", NSStringFromRect(s.frame)];
    BOOL same = lastLayout && [layout isEqualToString:lastLayout];
    lastLayout = layout;
    if (same && n) { if (debugOn()) LOG(@"화면 바뀜 알림이 왔지만 크기·배치는 그대로 → 그대로 둠"); [self findClock]; return; }
    if (!n) return;                                           // 켤 때: 지금 배치만 기억
    NSRect f = NSScreen.screens.firstObject.frame;
    LOG(@"화면 바뀜 → %.0fx%.0f, 알림 센터 창 다시 찾음", f.size.width, f.size.height);
    [self restore:@"화면 바뀜"];
    [self forget];
    [self findClock];
    self.lastFind = 0; self.learnedThis = NO; self.stableSince = 0;
}
// 메뉴 막대 시계 자리 (화면 왼쪽 위 기준). 누를 때마다 손쉬운 사용으로 물어보면 늦어서(0.4초 늦게 알아챈 적 있음 — 그새 배너가
// 가운데에서 오른쪽으로 빠지는 게 보였음) 자리를 미리 알아 두고, 누르면 바로 비교함
static CGRect gClock;
static AXUIElementRef sys_el(void) { static AXUIElementRef sys; if (!sys) { sys = AXUIElementCreateSystemWide(); AXUIElementSetMessagingTimeout(sys, 0.2); } return sys; }
// 그 점에 있는 게 시계면 자리를 돌려줌
static BOOL clock_at(CGPoint p, CGRect *out) {
    AXUIElementRef el = NULL;
    if (AXUIElementCopyElementAtPosition(sys_el(), p.x, p.y, &el) != kAXErrorSuccess || !el) return NO;
    CFTypeRef ident = NULL;
    AXUIElementCopyAttributeValue(el, kAXIdentifierAttribute, &ident);
    BOOL clock = ident && CFGetTypeID(ident) == CFStringGetTypeID() && [(__bridge NSString *)ident isEqualToString:@"com.apple.menuextra.clock"];
    if (ident) CFRelease(ident);
    CGRect r = CGRectZero;
    if (clock && !ax_frame(el, &r)) clock = NO;
    CFRelease(el);
    if (clock && out) *out = r;
    return clock;
}
// 시계는 메뉴 막대 맨 오른쪽 → 오른쪽 끝부터 훑어서 찾음 (뒤에서)
- (void)findClock {
    NSScreen *main = NSScreen.screens.firstObject; if (!main) return;
    double W = NSWidth(main.frame), y = 10;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        CGRect r;
        for (double x = W - 20; x > W - 500; x -= 20) if (clock_at(CGPointMake(x, y), &r)) {
            dispatch_async(dispatch_get_main_queue(), ^{ gClock = r; if (debugOn()) LOG(@"메뉴 막대 시계 자리 (%.0f,%.0f %.0fx%.0f)", r.origin.x, r.origin.y, r.size.width, r.size.height); });
            return;
        }
    });
}
- (void)clockClicked:(NSString *)how {
    [PerchOverlay.shared hideAll:NO];
    if (self.clockOpen || self.panelOpen) {                   // 패널이 열려 있으면 이 클릭은 닫는 것
        self.clockOpen = NO; self.closeUntil = now_s() + 0.8; self.clockAt = now_s(); self.reshow = YES;
        if (debugOn()) LOG(@"메뉴 막대 시계 누름 (%@) → 패널 닫음, 0.8초 안 옮김", how);
        return;
    }
    self.clockOpen = YES; self.clockAt = now_s(); self.stayHome = YES;
    if (debugOn()) LOG(@"메뉴 막대 시계 누름 (%@) → 패널 열림으로 봄", how);
    // 원래 자리로 바로 돌리면 가운데 배너가 오른쪽 위로 순간이동한 뒤 빠져서 왔다 갔다 하는 것처럼 보였음
    // → 배너를 화면 오른쪽 밖으로 치워 두고, 잠깐 뒤(tick) 원래 자리로 돌림. 그새 배너는 빠지고 패널이 그려짐
    if (self.moved && self.ncWin) {
        CGRect cur;
        double W = NSWidth(NSScreen.screens.firstObject.frame);
        [self setWindowOrigin:CGPointMake(self.home.x + W + 100, self.home.y)];
        if (self.ncWin) { self.hiddenOff = YES; if (debugOn() && ax_frame(self.ncWin, &cur)) LOG(@"배너를 화면 밖으로 치움 → 창 (%.0f,%.0f)", cur.origin.x, cur.origin.y); }
    }
}
- (void)menuBarClicked:(NSEvent *)e {
    NSPoint loc = NSEvent.mouseLocation;
    NSScreen *main = NSScreen.screens.firstObject, *scr = nil;
    for (NSScreen *s in NSScreen.screens) if (NSPointInRect(loc, s.frame)) scr = s;
    if (!main || !scr) return;
    double bar = MAX(NSMaxY(scr.frame) - NSMaxY(scr.visibleFrame), 24) + 4;   // 메뉴 막대 높이 (노치 화면은 더 큼)
    if (loc.y < NSMaxY(scr.frame) - bar) return;                              // 메뉴 막대 클릭만
    CGPoint p = CGPointMake(loc.x, NSHeight(main.frame) - loc.y);
    double late = NSProcessInfo.processInfo.systemUptime - e.timestamp;
    if (CGRectContainsPoint(CGRectInset(gClock, -2, -4), p)) { [self clockClicked:[NSString stringWithFormat:@"%.0fms 늦게 받음", late * 1000]]; return; }
    // 아는 자리가 아니면 뒤에서 물어봄 (시계 글자 폭이 바뀌었거나 아직 못 찾았을 때)
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        CGRect r;
        if (!clock_at(p, &r)) return;
        dispatch_async(dispatch_get_main_queue(), ^{ gClock = r; [self clockClicked:@"물어봐서 앎"]; });
    });
}
- (void)applicationWillTerminate:(NSNotification *)n { [self restore:@"앱 종료"]; }
- (void)appsChanged:(NSNotification *)n {
    NSRunningApplication *a = n.userInfo[NSWorkspaceApplicationKey];
    if ([a.bundleIdentifier isEqualToString:@"com.apple.notificationcenterui"]) { [self forget]; LOG(@"알림 센터가 다시 켜짐 → 새로 찾음"); }
}
- (void)forget {
    self.panelOpen = NO;                                      // 창이 없어지면(패널을 닫으면) 패널 표시도 풀림
    if (now_s() - self.clockAt > 1.0) { self.clockOpen = NO; self.stayHome = NO; }   // 시계를 막 눌렀으면 패널이 새 창으로 열리는 중이라 유지
    if (self.ncWin) { CFRelease(self.ncWin); self.ncWin = NULL; }
    if (self.observer) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(self.observer), kCFRunLoopDefaultMode);
        CFRelease(self.observer); self.observer = NULL;
    }
    if (self.ncApp) { CFRelease(self.ncApp); self.ncApp = NULL; }
    self.ncPid = 0; self.moved = NO;
}
// 알림 센터의 화면 전체 크기 창을 찾음 (없으면 NO). 자주 찾지 않게 1초에 한 번까지만
- (BOOL)findWindow {
    if (self.ncWin) return YES;
    if (now_s() - self.lastFind < 0.3 && now_s() > self.fastUntil) return NO;
    self.lastFind = now_s();
    pid_t pid = 0;
    for (NSRunningApplication *a in NSWorkspace.sharedWorkspace.runningApplications)
        if ([a.bundleIdentifier isEqualToString:@"com.apple.notificationcenterui"]) pid = a.processIdentifier;
    if (!pid) return NO;
    if (pid != self.ncPid || !self.ncApp) {
        [self forget];
        self.ncPid = pid; self.ncApp = AXUIElementCreateApplication(pid);
        AXUIElementSetMessagingTimeout(self.ncApp, 0.2f);
        // 창이 생기는 순간 알림을 받음 → 배너가 오른쪽에 보이기 전에 옮기려고 (0.1초마다 보면 처음 몇 프레임은 오른쪽에 보였음)
        AXObserverRef obs = NULL;
        if (AXObserverCreate(pid, ax_cb, &obs) == kAXErrorSuccess) {
            AXObserverAddNotification(obs, self.ncApp, kAXWindowCreatedNotification, (__bridge void *)self);
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), kCFRunLoopDefaultMode);
            self.observer = obs;
        }
    }
    CFArrayRef wins = (CFArrayRef)ax_get(self.ncApp, kAXWindowsAttribute);
    if (!wins) return NO;
    for (CFIndex i = 0; i < CFArrayGetCount(wins) && !self.ncWin; i++) {
        AXUIElementRef w = (AXUIElementRef)CFArrayGetValueAtIndex(wins, i);
        if (ax_str_is(w, kAXSubroleAttribute, @"AXSystemDialog") || ax_str_is(w, kAXTitleAttribute, @"Notification Center")) {
            CGRect r;
            if (ax_frame(w, &r) && r.size.width > 400) {
                self.ncWin = (AXUIElementRef)CFRetain(w);
                // 옮겨 둔 채 '창 생김' 알림이 늦게 와서 다시 찾은 거면 지금 자리는 옮긴 자리 → 원래 자리를 덮어쓰지 않음
                // (덮어썼더니 원래 자리가 가운데로 기억돼서, 시계로 연 패널이 가운데로 열렸음)
                // 창을 놓쳤다가 다시 찾았는데 우리가 치워 둔 자리면 아직 옮겨 둔 상태 (그 자리를 원래 자리로 기억하지 않음)
                if (!self.moved && overlayOn() && fabs(r.origin.x - (self.home.x + NSWidth(NSScreen.screens.firstObject.frame) + 100)) < 2) self.moved = YES;
                if (!self.moved) self.home = r.origin;
                self.createdAt = now_s();                 // 창이 생겼다는 알림보다 먼저 찾을 때도 있음 → 여기서도 첫 이동을 늦춤
                LOG(@"알림 센터 창 찾음: (%.0f,%.0f %.0fx%.0f)", r.origin.x, r.origin.y, r.size.width, r.size.height);
            }
        }
    }
    CFRelease(wins);
    return self.ncWin != NULL;
}
- (void)setWindowOrigin:(CGPoint)p {
    AXValueRef v = AXValueCreate(kAXValueCGPointType, &p);
    AXError err = AXUIElementSetAttributeValue(self.ncWin, kAXPositionAttribute, v);
    CFRelease(v);
    if (err != kAXErrorSuccess) { LOG(@"창 옮기기 실패 (%d) → 다시 찾음", err); [self forget]; }
}
// 베타: 진짜 알림 창은 화면 오른쪽 밖으로 치우고, Perch 가 같은 내용을 고른 자리에 직접 그림 (Fade, 크기 조절)
- (void)betaShow:(CGRect)cur uni:(CGRect)uni {
    if (!self.moved) self.home = cur.origin;
    double W = NSWidth(NSScreen.screens.firstObject.frame);
    CGPoint off = CGPointMake(self.home.x + W + 100, self.home.y);
    if (fabs(cur.origin.x - off.x) > 1 || fabs(cur.origin.y - off.y) > 1) {
        [self setWindowOrigin:off];
        if (!self.ncWin) return;
        self.moved = YES;
    }
    static double last; if (now_s() - last < 0.04) return; last = now_s();
    NSArray<PerchAlert *> *alerts = perch_read_alerts(self.ncWin);
    if (!alerts.count) return;
    // 진짜 알림이 원래 자리에 있었다면 어디였는지 (y 는 배운 자리, 없으면 지금 y)
    CGRect nat = CGRectOffset(uni, self.home.x - cur.origin.x, self.home.y - cur.origin.y);
    double finalRelY = [NSUserDefaults.standardUserDefaults doubleForKey:@"finalRelY"];
    if (finalRelY > 0) nat.origin.y = self.home.y + finalRelY;
    NSSize one = PerchOverlay.shared.sizeForOne;
    CGRect t = [self targetFor:CGRectMake(CGRectGetMaxX(nat) - one.width, nat.origin.y, one.width, one.height)];
    Corner c = (Corner)[NSUserDefaults.standardUserDefaults integerForKey:kCorner];
    BOOL right = c == CornerBottomRight, up = c == CornerBottomLeft || c == CornerBottomRight;
    CGPoint o = CGPointMake(right ? CGRectGetMaxX(t) : t.origin.x, up ? CGRectGetMaxY(t) : t.origin.y);
    [PerchOverlay.shared sync:alerts at:o rightAligned:right bottomUp:up];
}
// 창을 0.25초 동안 부드럽게 옮김 (처음 빠르고 끝에 느려지게)
- (void)slideBy:(CGPoint)d from:(CGPoint)p0 {
    if (fabs(d.x) < 1 && fabs(d.y) < 1) return;
    if (!self.moved) self.home = p0;
    self.moved = YES; self.slidHold = YES;
    NSInteger gen = ++self.animGen;
    const int steps = 15;
    for (int i = 1; i <= steps; i++) {
        double k = (double)i / steps, e = 1 - pow(1 - k, 3);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 16.7 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            if (gen != self.animGen || !self.ncWin) return;
            [self setWindowOrigin:CGPointMake(p0.x + d.x * e, p0.y + d.y * e)];
        });
    }
    if (debugOn()) LOG(@"패널 닫은 뒤 남은 배너 → 가운데로 미끄러뜨림 (%.0f,%.0f)", d.x, d.y);
}
- (void)restore:(NSString *)why {
    self.animGen++; self.slidHold = NO;
    [PerchOverlay.shared hideAll:YES];
    if (!self.moved || !self.ncWin) return;
    [self setWindowOrigin:self.home];
    self.moved = NO; self.hiddenOff = NO;
    if (debugOn()) LOG(@"원래 자리로 (%@)", why);
}
// 배너가 갈 자리 (화면 왼쪽 위 기준 좌표). 메뉴 막대·Dock 은 피함
- (CGRect)targetFor:(CGRect)banners {
    NSScreen *main = NSScreen.screens.firstObject;
    // 배너가 있는 화면 (보통 주 화면)
    NSScreen *scr = main;
    double H = main.frame.size.height;
    for (NSScreen *s in NSScreen.screens) {
        NSRect f = s.frame; CGRect cg = CGRectMake(f.origin.x, H - f.origin.y - f.size.height, f.size.width, f.size.height);
        if (CGRectContainsPoint(cg, CGPointMake(CGRectGetMidX(banners), CGRectGetMidY(banners)))) scr = s;
    }
    NSRect v = scr.visibleFrame;
    CGRect vis = CGRectMake(v.origin.x, H - v.origin.y - v.size.height, v.size.width, v.size.height);
    double m = [NSUserDefaults.standardUserDefaults doubleForKey:kMargin];
    CGRect t = banners;
    switch ((Corner)[NSUserDefaults.standardUserDefaults integerForKey:kCorner]) {
        case CornerTopLeft:     t.origin.x = CGRectGetMinX(vis) + m; break;   // 위아래는 macOS 자리 그대로
        case CornerTopCenter: {                                // 노치가 있는 화면이면 노치 아래로 (메뉴 막대·노치 높이 + 여백)
            // 가운데는 화면 전체 기준 (사용할 수 있는 영역 기준이면 옆에 있는 Dock 만큼 치우침 — 로그: 화면 가운데 1280 인데 1240)
            t.origin.x = scr.frame.origin.x + scr.frame.size.width / 2 - t.size.width / 2;
            double top = CGRectGetMinY(vis) + m;
            if (@available(macOS 12.0, *)) top = MAX(top, (H - scr.frame.origin.y - scr.frame.size.height) + scr.safeAreaInsets.top + m);
            if (t.origin.y < top) t.origin.y = top;
            break;
        }
        case CornerBottomLeft:  t.origin.x = CGRectGetMinX(vis) + m; t.origin.y = CGRectGetMaxY(vis) - m - t.size.height; break;
        case CornerBottomRight: t.origin.x = banners.origin.x;       t.origin.y = CGRectGetMaxY(vis) - m - t.size.height; break;
        case CornerTopRight:    break;
    }
    return t;
}
- (void)windowCreated {
    if (self.ncWin) { CFRelease(self.ncWin); self.ncWin = NULL; }   // 새 창 → 다시 찾음
    self.panelOpen = NO;
    if (now_s() - self.clockAt > 1.0) { self.clockOpen = NO; self.stayHome = NO; }   // 패널을 닫고 한참 뒤 새 알림 → 평소대로 옮김
    self.fastUntil = now_s() + 0.6;
    self.createdAt = now_s();
    if (debugOn()) LOG(@"알림 센터 창 생김 → 0.6초 동안 촘촘히 봄");
    [self tick];
    [self fastTick];
}
- (void)fastTick {
    if (self.moved) self.fastUntil = MAX(self.fastUntil, now_s() + 0.05);   // 옮겨 둔 동안은 계속 촘촘히
    if (now_s() > self.fastUntil) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [self tick]; [self fastTick]; });
}
- (void)tick {
    BOOL paused = [NSUserDefaults.standardUserDefaults boolForKey:kPaused];
    Corner c = (Corner)[NSUserDefaults.standardUserDefaults integerForKey:kCorner];
    if (paused || c == CornerTopRight || !AXIsProcessTrusted()) { [self restore:@"꺼짐"]; return; }
    if (![self findWindow]) return;
    CGRect cur;
    if (!ax_frame(self.ncWin, &cur)) { LOG(@"알림 센터 창을 못 읽음 → 다시 찾음"); [PerchOverlay.shared hideAll:YES]; [self forget]; return; }
    CGRect uni = CGRectZero; int count = 0, others = 0; AXUIElementRef first = NULL;
    gOtherDesc = debugOn() ? [NSMutableArray new] : nil;
    find_banners(self.ncWin, 0, &uni, &count, &others, &first);
    // 새 배너인지: 떠 있는 동안 새 알림이 오면 새 배너가 오른쪽에서 들어오는데, 이걸 '지금 배너가 빠지는 중'으로 착각해서
    // 빼기를 하고 원래 자리로 돌렸다가 다시 옮기며 팍 튀었음 (로그: 빠지기 시작 → 빼기 끝 → 바로 다시 옮김, 배너 높이가 106→74 로 바뀜)
    BOOL newBanner = first && !(self.bannerEl && CFEqual(first, self.bannerEl));
    if (!newBanner && count == 1 && self.bannerH > 0 && fabs(uni.size.height - self.bannerH) > 8) newBanner = YES;   // 마우스 올림은 4px 정도라 빼고
    if (count) self.bannerH = uni.size.height;
    if (newBanner) {
        self.slidHold = NO;
        if (self.bannerEl) CFRelease(self.bannerEl);
        self.bannerEl = (AXUIElementRef)CFRetain(first);
        self.settledOnce = NO; self.learnedThis = NO; self.stableSince = 0;
        if (debugOn()) LOG(@"새 배너");
    }
    if (first) CFRelease(first);
    static int lastC = -1, lastO = -1;
    if (debugOn() && (count != lastC || others != lastO)) {
        LOG(@"창 (%.0f,%.0f %.0fx%.0f): 배너 %d개, 다른 것 %d개%@%@", cur.origin.x, cur.origin.y, cur.size.width, cur.size.height, count, others,
            others ? @" — " : @"", others ? [gOtherDesc componentsJoinedByString:@" | "] : @"");
        lastC = count; lastO = others;
    }
    // 시계로 패널을 열었으면: 패널이 같은 창에 그려질 때 손쉬운 사용으로는 배너 하나처럼만 보일 때가 있어서(화면 밖에 치워 두면 더 그럼)
    // 그걸 다시 가운데로 옮겼음 → 시계를 눌렀다는 것만으로 패널로 보고, 알림이 다 없어질 때까지 안 옮김
    // 시계로 패널을 닫는 동안엔 패널 조각(344x256 같은 큰 묶음)이 배너 하나처럼 보여서 가운데로 옮겼음 → 닫힐 때까지 원래 자리
    // 다시 들어오는 배너가 보이면(패널 조각 없이 보통 크기 배너 하나) 새 알림처럼 바로 가운데로 옮김.
    // 0.8초 기다렸다 미끄러뜨리면 그동안 오른쪽(Dock 옆)에 보여서 왼쪽으로 튀어나온 것처럼 보였음
    if (self.reshow && now_s() < self.closeUntil && newBanner && count == 1 && !others && uni.size.height <= 220) {
        self.reshow = NO; self.stayHome = NO; self.closeUntil = 0;
        if (debugOn()) LOG(@"패널 닫은 뒤 다시 들어오는 배너 → 바로 가운데로");
    }
    if (now_s() < self.closeUntil && (count || others)) { [self restore:@"시계로 닫는 중"]; return; }
    if (now_s() >= self.closeUntil) self.reshow = NO;
    if (self.clockOpen) {
        if (!count && !others) self.clockOpen = NO;
        else {
            if (self.hiddenOff && now_s() - self.clockAt < 0.35) return;   // 치워 둔 사이 배너가 빠지고 패널이 그려짐
            [self restore:@"시계로 연 패널"]; return;
        }
    }
    // 다른 알림이 사라지며 다시 그려지는 동안 남은 알림(안 사라지는 것)이 배너로 안 잡힐 때가 있음.
    // 그걸 '배너 없음' 으로 보고 원래 자리로 돌려서 진짜 알림이 오른쪽에 보였음 → 제목 글자가 남아 있으면 그대로 둠
    if (!count && gLooseTitle && !gPanelMark && overlayOn() && self.moved) { self.emptySince = 0; return; }
    if (!count) {
        // 알림 센터 패널이 열린 채로 새 알림이 오면 목록이 잠깐 비었다가(배너 0개, 패널 버튼만) 새로 그려짐.
        // 그때 패널 표시를 풀어 버려서 새 알림을 가운데로 옮겼음 → 패널 것(버튼·글자)이 남아 있으면 패널 표시 유지
        if (!others) { self.panelOpen = NO; self.stayHome = NO; }
        self.settledOnce = NO; self.learnedThis = NO; self.stableSince = 0;
        if (self.bannerEl) { CFRelease(self.bannerEl); self.bannerEl = NULL; }
        // 베타: 알림이 사라질 때 진짜 알림은 오른쪽으로 빠지는 중인데, 바로 원래 자리로 돌리면 그게 오른쪽에 보였음
        // → Perch 카드는 Fade 로 지우고, 진짜 알림 창은 0.8초 더 화면 밖에 둔 뒤 돌림 (그새 창이 없어지면 돌릴 것도 없음)
        if (overlayOn() && !others && self.moved && !self.clockOpen) {
            if (self.emptySince <= 0) self.emptySince = now_s();
            [PerchOverlay.shared hideAll:YES];
            if (now_s() - self.emptySince < 0.8) return;
        }
        self.emptySince = 0;
        [self restore:@"배너 없음"]; return;
    }
    self.emptySince = 0;
    // 알림 센터 패널(시계를 눌러 여는 전체 알림 목록)이 열려 있는지. 목록의 알림도 배너와 같은 모양이라,
    // 배너 바깥 글자·버튼(others)만 보면 목록이 다 그려지기 전 한순간 0 이 돼서 패널을 통째로 옮겨 버렸음 (오른쪽이 어색하게 잘려 보임).
    // → 배너가 4개 넘거나 세로로 400px 넘게 쌓였어도 패널로 보고, 한 번 패널로 보면 알림이 다 사라질 때까지 안 옮김
    // 메뉴바로 패널을 열 때 알림 3개 묶음 바로 아래 '위젯 편집' 버튼이 배너 근처(40px 안)라 others 로 안 잡혀서 배너 3개로 보고 옮겼음.
    // 진짜 배너는 많아야 2개(새 배너가 들어오며 옛 배너와 겹칠 때)라 3개부터 패널로 봄
    // 배너 하나는 높아도 170px 안팎. 그보다 훨씬 큰 한 덩어리(256px 등)는 패널 목록
    // 배너 바깥 글자(others)만으로 보면, 알림이 떠 있는 동안 새 알림이 들어올 때 새 알림 글자가 잠깐 배너로 안 잡혀서 패널로 잘못 봤음.
    // 디스크 추출 경고처럼 안 사라지는 알림이 있으면 그 뒤로 계속 안 옮겼음 → 패널에만 있는 것(제목·위젯 편집·모두 지우기)을 봄
    if (gPanelMark || count >= 3 || uni.size.height > 400 || (count == 1 && uni.size.height > 220)) self.panelOpen = YES;
    if (self.panelOpen) {                                     // 알림 센터 패널이 열려 있음 → 원래 자리에서 보이게
        if (self.moved || debugOn()) { static double last; if (now_s() - last > 2) { last = now_s(); LOG(@"알림 센터가 열려 있음 (배너 %d개, 다른 것 %d개) → 안 옮김", count, others); } }
        [self restore:@"알림 센터 열림"];
        return;
    }
    // 패널이 열린 채 새 알림이 오면 알림 센터 창이 새로 생기는데, 패널 버튼·글자는 60~110ms 뒤에야 그려짐.
    // 그 사이엔 배너 하나만 보여서 가운데로 옮겼다가, 패널이 보이면 되돌려서 갔다가 돌아오는 것처럼 보였음
    // → 창이 생기고 0.12초는 안 옮기고 패널이 그려지는지 먼저 봄 (새 배너는 그동안 아직 화면 오른쪽 밖에 있음)
    // 패널을 닫으면 macOS 가 떠 있던 알림을 오른쪽에서 다시 띄우는데, 그걸 새 알림으로 보고 가운데로 옮겨서 오른쪽→가운데로 튀었음
    // → 패널을 열었던 동안 떠 있던 알림은 다 사라질 때까지 원래 자리에 둠
    // 패널이 열려 있는 동안엔 그대로 두고, 닫히고(닫는 클릭 0.8초 뒤, 그새 배너가 다시 들어와 멈춤) 남아 있으면 가운데로 미끄러뜨림
    if (overlayOn()) { [self betaShow:cur uni:uni]; return; }
    if (self.stayHome) {
        if (self.clockOpen || now_s() < self.closeUntil) { [self restore:@"패널 열었던 알림"]; return; }
        self.stayHome = NO;
        CGRect t = [self targetFor:uni];                      // 실제 배너 자리 기준 (오른쪽 Dock 을 피해 평소와 조금 다를 수 있음)
        [self slideBy:CGPointMake(t.origin.x - uni.origin.x, t.origin.y - uni.origin.y) from:cur.origin];
        return;
    }
    if (self.slidHold) return;
    // (0.1.7 에선 창이 생기고 0.12초 기다렸는데, 그동안 배너가 오른쪽에 보였다가 순간이동했음.
    //  메뉴 막대 시계로 패널을 여는 건 이제 누르는 순간 알아채서(clockOpen) 안 기다림)
    // 배너는 오른쪽에서 미끄러져 들어와서, 지금 위치를 따라 옮기면 들어오는 동안 계속 따라가며 떨림(로그: 0.5초에 5번).
    // → 배너가 다 들어와 멈추는 자리(창 안에서의 x, 'relX')를 배워 두고, 처음부터 그 자리 기준으로 창을 한 번만 옮김
    // 마우스를 올리면 배너가 가운데 기준으로 조금 커져서(344→350) 왼쪽 끝 x 로 배우면 왔다 갔다 함 → 가운데 x 로 배우고, 폭은 가장 작은 것으로
    if (!self.moved || self.minW <= 0 || uni.size.width < self.minW) self.minW = uni.size.width;
    double relX = CGRectGetMidX(uni) - cur.origin.x, relY = uni.origin.y - cur.origin.y;
    if (fabs(relX - self.lastRelX) >= 0.5 || self.stableSince <= 0) self.stableSince = now_s();
    self.lastRelX = relX;
    BOOL stable = now_s() - self.stableSince > 0.15;          // 0.15초 넘게 그대로면 멈춘 것 (촘촘히 볼 땐 한 프레임 안에서 같은 값이 여러 번 나와서 횟수로는 못 셈)
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    double w0 = uni.size.width;
    // 배너가 멈추는 자리는 창 오른쪽 끝에서 배너 가운데까지 거리로 기억함 (해상도를 바꾸면 창 폭이 바뀌어서, 왼쪽 기준 값은 틀어짐)
    double fromRight = [d doubleForKey:@"finalFromRight"];
    double finalRel = fromRight > 0 ? cur.size.width - fromRight : 0;
    // 예전에 잘못 배운 값은 버림. 배너가 하나일 때만 봄 (여러 개면 uni 가 둘을 합친 크기라 폭이 커서 멀쩡한 값도 버렸음)
    if (count == 1 && finalRel > 0 && (finalRel + w0 / 2 > cur.size.width - 8 || finalRel - w0 / 2 < cur.size.width / 2)) {
        LOG(@"잘못 배운 자리(%.0f) 버림", finalRel); [d removeObjectForKey:@"finalFromRight"]; finalRel = 0;
    }
    if (stable) self.settledOnce = YES;
    double finalRelY = [d doubleForKey:@"finalRelY"];
    // 멈춘 자리는 배너마다 처음 멈췄을 때 한 번만 배움. 마우스를 올리면 배너가 살짝 들뜨면서(위·옆으로 3~4px) 그 자리로
    // 다시 배우고 창을 또 옮겨서 왔다 갔다 했음 (로그: 2289 ↔ 2292)
    // 배너가 창(화면) 안에 다 들어와 있을 때만 배움. 알림이 떠 있는 동안 새 알림이 오면 새 배너가 화면 오른쪽 밖(가운데 x=2668,
    // 오른쪽 끝 2840 > 창 폭 2560)에서 0.2초쯤 멈춰 있다가 들어오는데, 그걸 멈춘 자리로 잘못 배워서 그 뒤 배너가 다 왼쪽으로 치우쳤음
    BOOL inside = relX + w0 / 2 <= cur.size.width - 8 && relX - w0 / 2 >= cur.size.width / 2;
    if (stable && !self.learnedThis && inside && count == 1) {
        self.learnedThis = YES;
        if (fabs(relX - finalRel) >= 0.5) { [d setDouble:cur.size.width - relX forKey:@"finalFromRight"]; finalRel = relX; LOG(@"배너가 멈추는 자리 배움: 창 오른쪽 끝에서 %.0f", cur.size.width - relX); }
        if (fabs(relY - [d doubleForKey:@"finalRelY"]) >= 0.5) [d setDouble:relY forKey:@"finalRelY"];
    }
    if (debugOn() && self.moved && (fabs(uni.origin.x - self.dbgLast.origin.x) > 1 || fabs(uni.origin.y - self.dbgLast.origin.y) > 1)) {
        LOG(@"  배너 (%.0f,%.0f %.0fx%.0f) 창 안 가운데 x=%.0f", uni.origin.x, uni.origin.y, uni.size.width, uni.size.height, relX);
    }
    self.dbgLast = uni;
    if (finalRel <= 0) finalRel = cur.size.width - 268;      // 처음엔 잰 값(오른쪽 끝에서 268)으로 짐작
    double w = self.minW;
    // y 도 멈춘 자리 기준 (배너가 들어올 때 y 도 조금 움직여서 그걸 따라가면 떨림 — 로그: 42→43→45 를 따라 옮김)
    CGRect settled = CGRectMake(cur.origin.x + finalRel - w / 2, finalRelY > 0 ? cur.origin.y + finalRelY : uni.origin.y, w, uni.size.height);
    CGRect t = [self targetFor:settled];
    double dx = t.origin.x - settled.origin.x, dy = t.origin.y - settled.origin.y;
    (void)relY;
    if (fabs(dx) < 1 && fabs(dy) < 1) return;
    if (!self.moved) self.home = cur.origin;                 // 옮기기 전 자리를 기억
    [self setWindowOrigin:CGPointMake(cur.origin.x + dx, cur.origin.y + dy)];
    uni = settled;
    if (self.ncWin) {
        self.moved = YES;
        if (debugOn()) LOG(@"배너 %d개 (%.0f,%.0f %.0fx%.0f) → (%.0f,%.0f) 로 옮김", count, uni.origin.x, uni.origin.y, uni.size.width, uni.size.height, t.origin.x, t.origin.y);
    }
}

// ───────────── 메뉴 ─────────────
- (NSMenuItem *)add:(NSMenu *)m title:(NSString *)t action:(SEL)a tag:(NSInteger)tag {
    NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:t action:a keyEquivalent:@""];
    it.target = self; it.tag = tag; [m addItem:it]; return it;
}
- (void)buildMenu {
    NSMenu *m = [NSMenu new]; m.delegate = self; m.autoenablesItems = NO;
    self.mStatus = [self add:m title:@"Perch" action:nil tag:0]; self.mStatus.enabled = NO;
    [m addItem:NSMenuItem.separatorItem];
    NSMenuItem *h = [self add:m title:@"알림 위치" action:nil tag:0]; h.enabled = NO;
    self.cornerItems = [NSMutableArray new];
    NSArray *names = @[ @"오른쪽 위 (macOS 기본)", @"왼쪽 위", @"왼쪽 아래", @"오른쪽 아래", @"가운데 위" ];
    NSArray *order = @[ @(CornerTopLeft), @(CornerTopCenter), @(CornerTopRight), @(CornerBottomLeft), @(CornerBottomRight) ];
    for (NSNumber *c in order) [self.cornerItems addObject:[self add:m title:names[c.integerValue] action:@selector(setCorner:) tag:c.integerValue]];
    [m addItem:NSMenuItem.separatorItem];
    self.mPause = [self add:m title:@"잠시 끄기" action:@selector(togglePause:) tag:0];
    self.mLogin = [self add:m title:@"로그인 시 자동 실행" action:@selector(toggleLogin:) tag:0];
    [self add:m title:@"테스트 알림 보내기" action:@selector(testNotification:) tag:0];
    // 베타 하위 메뉴
    NSMenu *bm = [NSMenu new]; bm.autoenablesItems = NO;
    self.mBeta = [self add:bm title:@"Perch 가 직접 그린 알림 (Fade)" action:@selector(toggleBeta:) tag:0];
    [bm addItem:NSMenuItem.separatorItem];
    NSMenuItem *sh = [self add:bm title:@"알림 크기" action:nil tag:0]; sh.enabled = NO;
    self.scaleItems = [NSMutableArray new];
    for (NSNumber *pct in @[ @100, @125, @150, @175 ])
        [self.scaleItems addObject:[self add:bm title:[NSString stringWithFormat:@"%@%%", pct] action:@selector(setScale:) tag:pct.integerValue]];
    NSMenuItem *bItem = [[NSMenuItem alloc] initWithTitle:@"베타" action:nil keyEquivalent:@""];
    bItem.submenu = bm; [m addItem:bItem];
    // 디버그 (테스트용) 하위 메뉴
    NSMenu *dm = [NSMenu new]; dm.autoenablesItems = NO;
    [self add:dm title:@"연속 알림 2개 (0.25초 간격)" action:@selector(testBurst:) tag:2];
    [self add:dm title:@"연속 알림 3개 (0.25초 간격)" action:@selector(testBurst:) tag:3];
    [self add:dm title:@"알림 2번 (사라질 때쯤 또)" action:@selector(testNotification2:) tag:0];
    [dm addItem:NSMenuItem.separatorItem];
    self.mDebug = [self add:dm title:@"자세한 기록 남기기" action:@selector(toggleDebug:) tag:0];
    [self add:dm title:@"기록 열기" action:@selector(openLog:) tag:0];
    NSMenuItem *dItem = [[NSMenuItem alloc] initWithTitle:@"디버그" action:nil keyEquivalent:@""];
    dItem.submenu = dm; [m addItem:dItem];
    [m addItem:NSMenuItem.separatorItem];
    self.mAutoUpdate = [self add:m title:@"업데이트 자동 확인" action:@selector(toggleAutoUpdate:) tag:0];
    [self add:m title:@"업데이트 확인…" action:@selector(checkUpdate:) tag:0];
    [m addItem:NSMenuItem.separatorItem];
    [self add:m title:@"종료" action:@selector(quit:) tag:0];
    self.menu = m; self.item.menu = m;
}
- (void)menuWillOpen:(NSMenu *)menu {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSString *ver = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    self.mStatus.title = [NSString stringWithFormat:@"Perch %@ — %@", ver,
                          !AXIsProcessTrusted() ? @"손쉬운 사용 권한 필요" : [d boolForKey:kPaused] ? @"꺼짐" : @"켜짐"];
    for (NSMenuItem *it in self.cornerItems) it.state = it.tag == [d integerForKey:kCorner] ? NSControlStateValueOn : NSControlStateValueOff;
    self.mPause.state = [d boolForKey:kPaused] ? NSControlStateValueOn : NSControlStateValueOff;
    self.mDebug.state = [d boolForKey:kDebug] ? NSControlStateValueOn : NSControlStateValueOff;
    self.mBeta.state = overlayOn() ? NSControlStateValueOn : NSControlStateValueOff;
    for (NSMenuItem *it in self.scaleItems) { it.state = lround([d doubleForKey:@"overlayScale"] * 100) == it.tag ? NSControlStateValueOn : NSControlStateValueOff; it.enabled = overlayOn(); }
    self.mAutoUpdate.state = autoUpdateOn() ? NSControlStateValueOn : NSControlStateValueOff;
    self.mLogin.state = SMAppService.mainAppService.status == SMAppServiceStatusEnabled ? NSControlStateValueOn : NSControlStateValueOff;
}
- (void)updateIcon {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    self.item.button.image = perch_icon((int)[d integerForKey:kCorner], [d boolForKey:kPaused]);
}
- (void)setCorner:(NSMenuItem *)it { [NSUserDefaults.standardUserDefaults setInteger:it.tag forKey:kCorner]; [self restore:@"위치 바꿈"]; [self updateIcon]; }
- (void)togglePause:(NSMenuItem *)it { NSUserDefaults *d = NSUserDefaults.standardUserDefaults; [d setBool:![d boolForKey:kPaused] forKey:kPaused]; [self updateIcon]; }
- (void)toggleBeta:(NSMenuItem *)it {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults; [d setBool:!overlayOn() forKey:@"overlayBeta"];
    LOG(@"베타 직접 그린 알림 %@", overlayOn() ? @"켬" : @"끔");
    [self restore:@"베타 바꿈"];
}
- (void)setScale:(NSMenuItem *)it {
    double s = it.tag / 100.0;
    [NSUserDefaults.standardUserDefaults setDouble:s forKey:@"overlayScale"];
    PerchOverlay.shared.scale = s;
}
- (void)toggleDebug:(NSMenuItem *)it { NSUserDefaults *d = NSUserDefaults.standardUserDefaults; [d setBool:![d boolForKey:kDebug] forKey:kDebug]; }
- (void)toggleLogin:(NSMenuItem *)it {
    SMAppService *svc = SMAppService.mainAppService; NSError *err = nil;
    if (svc.status == SMAppServiceStatusEnabled) [svc unregisterAndReturnError:&err]; else [svc registerAndReturnError:&err];
    if (err) LOG(@"로그인 항목 바꾸기 실패: %@", err.localizedDescription);
    if (svc.status == SMAppServiceStatusRequiresApproval) [SMAppService openSystemSettingsLoginItems];
}
- (void)sendTest:(NSString *)body {
    NSTask *t = [NSTask new]; t.launchPath = @"/usr/bin/osascript";
    t.arguments = @[ @"-e", [NSString stringWithFormat:@"display notification \"%@\" with title \"Perch 테스트\"", body] ];
    [t launch];
}
// 연속 알림: tag 개수만큼 0.25초 간격 → 떠 있는 동안 새 알림이 줄줄이 오는 경우 확인용
- (void)testBurst:(NSMenuItem *)it {
    for (NSInteger i = 0; i < it.tag; i++)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self sendTest:[NSString stringWithFormat:@"연속 알림 %ld/%ld", (long)i + 1, (long)it.tag]];
        });
}
- (void)testNotification:(NSMenuItem *)it { [self sendTest:@"이 알림이 고른 자리에 뜨면 됨"]; }
// 첫 배너가 빠지기 시작할 때쯤(뜨고 약 3.5초) 두 번째를 보냄 → 빠지는 중에 새 알림이 오는 경우 확인용
- (void)testNotification2:(NSMenuItem *)it {
    [self sendTest:@"첫 번째 알림"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self sendTest:@"두 번째 알림 (사라질 때쯤)"]; });
}
- (void)openLog:(NSMenuItem *)it {
    [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/Perch.log"]]];
}
- (void)toggleAutoUpdate:(NSMenuItem *)it { NSUserDefaults *d = NSUserDefaults.standardUserDefaults; [d setBool:![d boolForKey:@"autoUpdate"] forKey:@"autoUpdate"]; }
- (void)checkUpdate:(NSMenuItem *)it { updater_check_now(); }
- (void)quit:(NSMenuItem *)it { [NSApp terminate:nil]; }
@end

static void ax_cb(AXObserverRef obs, AXUIElementRef el, CFStringRef note, void *ctx) {
    [(__bridge App *)ctx windowCreated];
}

int main(void) {
    @autoreleasepool {
        NSString *log = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/Perch.log"];
        freopen(log.fileSystemRepresentation, "a", stderr); setvbuf(stderr, NULL, _IOLBF, 0);
        NSApplication *app = NSApplication.sharedApplication;
        // 업데이트로 켜졌으면 예전 앱이 꺼지길 기다리고 작업 폴더를 지움. NSApplication 을 만든 뒤에 불러야
        // 예전 앱이 '새 앱이 떴다'를 알아채고 바로 꺼짐 (먼저 부르면 서로 기다리느라 8초 걸렸음)
        updater_after_update();
        app.activationPolicy = NSApplicationActivationPolicyAccessory;
        static App *delegate; delegate = [App new]; app.delegate = delegate;
        // kill 등으로 끝날 때도 알림 센터 창을 원래 자리로
        static dispatch_source_t sigs[3]; int nums[3] = { SIGTERM, SIGINT, SIGHUP };
        for (int i = 0; i < 3; i++) {
            signal(nums[i], SIG_IGN);
            sigs[i] = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)nums[i], 0, dispatch_get_main_queue());
            dispatch_source_set_event_handler(sigs[i], ^{ [delegate restore:@"종료 신호"]; exit(0); });
            dispatch_resume(sigs[i]);
        }
        [app run];
    }
    return 0;
}
