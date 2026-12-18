// 베타: Perch 가 알림을 직접 그림. 진짜 알림 창은 화면 밖으로 치우고, 같은 내용(앱 아이콘·제목·내용)을
// Perch 창으로 띄움 → 크기를 키울 수 있고, 나타날 때·사라질 때 Fade 로 함.
// 누르면 숨겨 둔 진짜 알림을 손쉬운 사용으로 대신 눌러 줌 (열기, 닫기)
#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>

@interface PerchAlert : NSObject
@property (copy) NSString *ident, *app, *title, *body, *desc;
@property AXUIElementRef el;    // 진짜 알림 (손쉬운 사용). 들고 있는 동안 CFRetain
@end

@interface PerchOverlay : NSObject
+ (instancetype)shared;
@property double scale;          // 알림 크기 (1 = macOS 와 같은 크기)
// 지금 떠 있는 진짜 알림들. first: 첫 알림이 갈 자리 (화면 왼쪽 위 기준, 크기는 무시하고 x·y 만 씀. 오른쪽 기준이면 rightAligned)
- (void)sync:(NSArray<PerchAlert *> *)alerts at:(CGPoint)origin rightAligned:(BOOL)right bottomUp:(BOOL)up;
- (void)hideAll:(BOOL)animated;
- (NSSize)sizeForOne;             // 알림 하나 크기 (자리 계산용)
- (BOOL)hovering;                 // 마우스가 올라가 있음 (그동안은 안 없앰)
@end

// 진짜 알림 창에서 알림들을 읽음 (AXNotificationCenterAlert / AXNotificationCenterBanner)
NSArray<PerchAlert *> *perch_read_alerts(AXUIElementRef win);
