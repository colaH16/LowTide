<a href="https://dev.cola16.app/#lowtide"><img src="Resources/AppIcon-source.png" width="96" height="96" alt="LowTide"></a>

# LowTide

데이터나 배터리를 많이 쓰는 앱을 필요할 때 종료하고, 상황이 풀리면 다시 켜는 macOS 메뉴 막대 앱입니다.

*A macOS menu bar app that quits data- or battery-hungry apps on limited networks (Low Data Mode, metered, iPhone hotspot) or on battery, and relaunches them afterwards. It also stops Time Machine backups in Low Data Mode and has its own backup scheduler.*

[LowTide 소개 · cola16](https://dev.cola16.app/#lowtide)

## 왜 만들었나

macOS의 저데이터 모드를 켜도 데이터를 계속 쓰는 앱이 있고, Time Machine도 VPN으로 NAS에 닿으면 핫스팟에서 백업을 시도합니다. 앱마다 일시정지를 누르는 대신, 네트워크와 전원을 보고 알아서 끄고 켜도록 만들었습니다.

## 기능

| 기능 | 동작 | 기본값 |
|---|---|---|
| 제한 네트워크에서 앱 종료 | 저데이터 모드, 종량제 네트워크, 아이폰 핫스팟에서 고른 앱을 종료 | 켜짐 (Google Drive, OneDrive) |
| 배터리일 때 앱 종료 | 충전기를 빼면 고른 앱을 종료 | 켜짐 (Silicon Scope) |
| 저데이터 모드에서 백업 막기 | 누가 시작했든 실행 중인 Time Machine 백업을 중지하고 예약도 보류 | 켜짐 |
| Time Machine 백업 예약 | 정한 간격마다 백업. 제외 시간대, 배터리, 유선, 종량제·핫스팟 조건 선택 | 꺼짐 |

종료할 앱은 메뉴에서 바꿀 수 있습니다. 관리자 비밀번호는 필요 없습니다.

## 알아둘 점

**앱 종료**

- 상황이 풀리면 **LowTide가 종료한 앱만** 다시 켭니다.
- 먼저 일반 종료를 요청합니다. 10초 안에 종료되지 않으면 **강제로 종료할지 묻고**, 고른 앱만 강제로 종료합니다. 강제로 종료하면 저장하지 않은 내용이 사라질 수 있습니다.
- 종료가 끝나기 전에 상황이 풀리면, 앱이 완전히 종료된 뒤 다시 켭니다.
- 실제로 인터넷이 나가는 연결을 기준으로 합니다. 유선으로 연결돼 있으면 Wi-Fi가 저데이터 모드여도 종료하지 않습니다.

**Time Machine**

- 백업이 시작되고 실제로 멈출 때까지는 데이터가 나갈 수 있습니다.
- 예약은 macOS 백업 빈도가 **수동**이고 TimeMachineEditor의 Backups가 꺼져 있을 때만 동작합니다. LowTide가 이 설정을 바꾸지는 않습니다.
- TimeMachineEditor를 지웠는데도 `TimeMachineEditor 상태 확인 불가`가 나오면 `/Library/TimeMachineEditor` 폴더가 남아 있는 것입니다. 이 폴더까지 지워야 예약이 시작됩니다. Homebrew로 설치했다면 `brew uninstall --zap timemachineeditor`로 함께 지울 수 있습니다.
- 간격은 목록에서 고르거나 30분에서 2일까지 직접 입력합니다.
- 예약 백업이 완료되지 않으면 15분 뒤 한 번만 다시 시도합니다.
- 네트워크가 바뀌거나 잠자기에서 깨면 10분 뒤부터 예약 백업을 시작합니다.

## 설치

macOS 13 이상, Apple Silicon이 필요합니다.

```bash
brew install --cask colah16/tap/lowtide
```

[Releases](https://github.com/colaH16/LowTide/releases)에서 ZIP을 직접 받을 수도 있습니다. Developer ID로 서명하고 Apple 공증을 받은 빌드입니다. 로그인할 때 자동으로 켜려면 메뉴에서 **로그인 시 실행**을 체크하세요.

## 개발

Swift와 AppKit으로 만들었고 외부 라이브러리가 없습니다. Xcode 없이 Command Line Tools만으로 빌드합니다.

```bash
./build.sh            # build/LowTide.app
./build.sh test       # 앱 종료와 백업 판단 로직 테스트 (실제 앱과 백업은 건드리지 않음)
./build.sh install    # /Applications에 설치하고 실행
./build.sh release    # 서명 + 공증 → dist/LowTide-<버전>-arm64.zip
```

- 앱 종료와 백업 판단 로직은 시스템 호출과 나눠서, 가짜 구현으로 네트워크 전환과 잠자기 같은 상황을 테스트합니다.
- `release`에는 `SIGN_IDENTITY`(Developer ID Application 인증서)와 `NOTARY_PROFILE`(`xcrun notarytool store-credentials`로 저장한 프로필) 환경변수를 씁니다.
- 앱 아이콘은 `tools/make-icon.swift`가 그립니다. 고친 뒤 `tools/make-icns.sh`를 실행하세요.

## 라이선스

MIT
