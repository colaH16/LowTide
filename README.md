# LowTide

데이터나 배터리를 많이 쓰는 앱을 필요할 때 종료하고, 상황이 풀리면 다시 켜는 macOS 메뉴 막대 앱입니다.

*A macOS menu bar app that quits data- or battery-hungry apps on selected networks (Low Data Mode, cellular or Personal Hotspot) or after a delay on battery power, and relaunches them afterwards. It also stops Time Machine backups in Low Data Mode and has its own backup scheduler.*

## 왜 만들었나

macOS의 저데이터 모드를 켜도 데이터를 계속 쓰는 앱이 있고, Time Machine도 VPN으로 NAS에 닿으면 개인용 핫스팟에서 백업을 시도합니다. 앱마다 일시정지를 누르는 대신, 네트워크와 전원을 보고 알아서 끄고 켜도록 만들었습니다.

## 기능

| 기능 | 동작 | 기본값 |
|---|---|---|
| 네트워크에 따른 앱 종료 켜기 | 선택한 조건 중 하나라도 맞으면 목록의 앱을 종료 | 켜짐 (Google Drive, OneDrive) |
| 배터리 사용 시 앱 종료 | 배터리 전원으로 전환한 뒤 선택한 시간이 지나면 목록의 앱을 종료 | 켜짐, 15초 (Silicon Scope) |
| 저데이터 모드에서 백업 막기 | 누가 시작했든 실행 중인 Time Machine 백업을 중지하고 예약도 보류 | 켜짐 |
| Time Machine 백업 예약 | 정한 간격마다 백업. 제외 시간대, 전원 및 네트워크 조건 선택 | 꺼짐 |

종료할 앱은 메뉴에서 바꿀 수 있습니다. 관리자 비밀번호는 필요 없습니다.

## 알아둘 점

**네트워크에 따른 앱 종료**

전체 스위치를 끄면 아래 세 항목의 선택은 유지되고 네트워크 때문에 앱이 종료되지 않습니다. 켜면 선택한 조건 중 하나라도 맞을 때 종료합니다.

- **저데이터 모드** — macOS에서 해당 연결에 저데이터 모드를 켰을 때 적용합니다. 처음 설치하거나 이전 버전에서 업데이트하면 이 항목은 기본으로 켜져 있습니다.
- **셀룰러 및 개인용 핫스팟 등** — macOS가 데이터 요금이 부과될 수 있는 연결로 분류한 경우입니다. 실제 요금제는 확인하지 않습니다.
- **iPhone 개인용 핫스팟 추가 감지** — 라우터 정보로 iPhone 개인용 핫스팟을 추정합니다. 이 항목을 꺼도 위 조건에 해당하면 앱이 종료될 수 있습니다.

예를 들어 무제한 요금제의 개인용 핫스팟에 연결해도 앱을 계속 쓰고 싶다면 **저데이터 모드**만 선택하고 해당 연결의 저데이터 모드를 꺼 두세요. 앱 종료 설정은 Time Machine 백업 설정과 별개입니다.

**배터리 사용 시 앱 종료**

전원 어댑터를 다른 포트로 옮기는 동안에는 앱을 그대로 쓸 수 있습니다. **앱 종료 지연**에서 7초, 10초, 15초(기본), 30초, 45초 중 하나를 선택하세요. 이 시간 안에 전원 어댑터를 다시 연결하면 배터리로 인한 종료가 취소됩니다. 네트워크에 따른 앱 종료와 백업 판단은 계속 작동합니다.

대기 중에 시간을 바꾸면 다음에 전원 어댑터를 분리할 때부터 적용됩니다. 대기 중에 Mac이 잠들면 깨어난 뒤 전원을 다시 확인합니다. 배터리 전원이면 처음 정한 시간만큼 다시 기다리고, 전원 어댑터가 연결돼 있으면 대기를 취소합니다.

**종료와 다시 열기**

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
