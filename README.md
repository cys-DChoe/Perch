# Perch
macOS 알림 배너를 원하는 자리(왼쪽 위·왼쪽 아래·가운데 위 등)로 옮기는 메뉴 막대 앱입니다.

- 메뉴 막대 종 아이콘 → **알림 위치** 에서 고르기 (기본 왼쪽 위)
- 가운데 위는 노치가 있는 화면이면 노치 아래로 내려옴
- 알림 센터를 열었을 땐 안 옮김
- 테스트 알림 보내기, 잠시 끄기, 로그인 시 자동 실행
- 자동 업데이트 (패치 내용을 보여 주고 허락받은 뒤 설치, 메뉴에서 끌 수 있음)
- 디버그: 연속 알림 2개·3개, 사라질 때쯤 또 보내기, 자세한 기록, 기록 열기
- macOS 27 에서 확인함

## 설치
애플 공증을 받지 않은 앱이라 처음 한 번은 macOS 가 막습니다.

### 방법 1. 터미널 (개발자용)
```bash
curl -L -o /tmp/Perch.dmg https://github.com/cys-DChoe/Perch/releases/latest/download/Perch.dmg
hdiutil attach -quiet -nobrowse -mountpoint /tmp/perch-dmg /tmp/Perch.dmg
rm -rf "/Applications/Perch.app" && ditto "/tmp/perch-dmg/Perch.app" "/Applications/Perch.app"
hdiutil detach -quiet /tmp/perch-dmg
xattr -dr com.apple.quarantine "/Applications/Perch.app" 2>/dev/null
open "/Applications/Perch.app"
```
- `xattr` 줄은 "인터넷에서 받은 파일" 표시를 지워서 macOS 확인 창을 건너뜁니다. 코드를 직접 확인하고 믿을 때만 쓰세요.
- 0.1.2 부터는 앱 안에서 업데이트됩니다.

### 방법 2. 직접 받아서 설치
1. [Releases](../../releases/latest) 에서 **Perch.dmg** 를 받아 더블클릭합니다.
2. `Perch` 를 옆의 **Applications** 폴더로 끌어다 놓습니다.
3. 응용 프로그램 폴더에서 `Perch` 를 더블클릭 → "열지 않음" 창에서 **완료**.
4. 시스템 설정 → **개인정보 보호 및 보안** → 맨 아래 **그래도 열기** → 암호나 Touch ID.
5. 앱을 다시 열고 **열기**. 이후로는 안 묻습니다.

### 처음 실행 후
**손쉬운 사용** 권한 창이 뜨면 시스템 설정에서 `Perch` 를 켭니다. 켜면 바로 동작합니다.
알림 센터 창 위치만 바꾸고 알림 내용은 저장하거나 보내지 않습니다.
단, 베타 직접 그린 알림에서 iPhone 앱 알림의 아이콘이 맥에 없으면 App Store 에서 찾으려고 앱 이름과 국가 코드를 Apple 에 보냅니다.

## 원리 (macOS 27)
알림 배너는 따로 된 창이 아니라, 알림 센터가 화면 전체 크기로 띄워 둔 창 안에 그려집니다. 배너 하나하나는 위치를 못 바꾸지만 그 큰 창은 옮길 수 있어서, 배너가 떠 있는 동안 창을 통째로 밀어 배너를 원하는 자리로 보내고, 배너가 사라지면 원래 자리로 되돌립니다.
배너 크기·투명도는 다른 앱이 바꿀 수 없어서(SIP 를 꺼야 함) 위치만 바꿉니다.

## 빌드
```bash
./build.sh          # → dist/Perch.dmg
./install-local.sh  # 빌드해서 /Applications 에 설치하고 다시 켬
./release.sh        # GitHub 릴리스 v<VERSION> (notes/<VERSION>.md)
git config core.hooksPath githooks
```
기록: `~/Library/Logs/Perch.log` (메뉴 → 디버그 → 자세한 기록 남기기 를 켜면 더 자세히)
