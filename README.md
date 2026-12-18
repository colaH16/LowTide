# LowTide

데이터나 배터리가 부족할 때 macOS 앱을 자동으로 종료하고, 상황이 끝나면 다시 실행하는 메뉴바 앱입니다.

*A macOS menu bar app that quits chosen apps on limited networks (Low Data Mode, metered, iPhone hotspot) or on battery, and relaunches them when conditions return to normal. It also stops Time Machine backups in Low Data Mode and has its own backup scheduler.*

## 왜 만들었나

Wi-Fi가 저데이터 모드면 iCloud는 동기화를 멈춥니다. 그런데 Google Drive와 OneDrive는 그대로 동기화를 계속해요. 회사 공유 드라이브는 폴더 목록만 받아와도 몇 시간에 10~20GB를 쓰기 때문에, 핫스팟에 연결하면 하루 만에 데이터를 다 써버립니다. 두 클라이언트 모두 "저데이터일 때 일시정지" 같은 옵션이 없어서, 그 상황에서는 아예 꺼버리는 앱을 만들었습니다.

## 동작

| 규칙 | 조건 | 기본 대상 |
|---|---|---|
| 제한 네트워크 | 주 경로가 저데이터 모드, 종량제 네트워크, 아이폰 핫스팟(라우터 `172.20.10.1`) 중 하나 | Google Drive, OneDrive |
| 배터리 | 전원이 배터리 | Silicon Scope |

- 종량제 네트워크와 아이폰 핫스팟은 메뉴에서 각각 뺄 수 있습니다.
- 두 규칙의 대상 앱은 메뉴에서 추가하거나 뺄 수 있습니다.
- 조건이 풀리면 **LowTide가 직접 종료한 앱만** 다시 실행합니다.
- 차단 중에 대상 앱이 다시 켜지면 바로 종료합니다. 로그인 항목으로 켜지는 경우도 포함입니다.
- 네트워크 전환이나 충전기 접촉 불량으로 상태가 잠깐 흔들려도 반응하지 않도록, 3초간 지켜본 뒤에 판단합니다.
- 업로드 대기 확인창 등으로 10초 안에 안 꺼지는 앱은 강제로 종료합니다.
- OneDrive는 별도 동기화 엔진(`OneDrive Sync Service`)까지 같이 종료합니다.

판단 기준은 **실제로 트래픽이 나가는 주 경로**입니다. 유선랜이 꽂혀 있으면 Wi-Fi가 저데이터 모드여도 차단하지 않습니다. 메뉴의 `주 경로`와 `Wi-Fi` 줄에서 현재 판단 근거를 볼 수 있습니다.

## Time Machine

핫스팟에 연결해도 VPN으로 NAS에 닿으면 Time Machine은 백업을 시도합니다. 백업하면서 클라우드 드라이브의 파일까지 읽으면 그 다운로드도 데이터를 씁니다. 그래서 앱 종료 규칙과 별개로 두 가지 기능을 넣었습니다. 둘 다 관리자 권한이 필요 없습니다.

**저데이터 모드에서 백업 막기** (기본 켜짐)

- 주 경로가 저데이터 모드인 동안 5초마다 백업 상태를 확인하고, 실행 중이면 중지합니다. macOS 자동 백업, 다른 예약 앱, 직접 누른 "지금 백업"까지 모두 해당합니다.
- 아래의 LowTide 예약도 저데이터 모드에서는 시작하지 않습니다.
- 이 옵션을 끄면 저데이터 모드에서도 백업을 중지하지 않고 예약도 실행합니다. 핫스팟이나 종량제 네트워크라면 예약 설정의 `종량제 네트워크·핫스팟에서도 실행`도 켜야 합니다.
- 연결이 끊긴 것은 일반 네트워크로 돌아온 것으로 보지 않습니다.
- VPN이 주 경로면 그 아래 Wi-Fi의 저데이터 설정을 따릅니다. 유선과 저데이터 Wi-Fi가 같이 연결돼 있으면 어느 쪽을 쓰는지 알 수 없어 중지합니다.
- 백업이 시작되고 실제로 멈출 때까지의 짧은 시간에는 데이터가 나갈 수 있습니다. 중지하지 못하면 메뉴바 아이콘이 경고 표시로 바뀌고 메뉴에 이유가 나옵니다.

**LowTide로 백업 예약** (기본 꺼짐)

- macOS에 없는 간격(예: 2시간)으로 백업합니다. 제외 시간대, 배터리, 유선 연결 조건을 정할 수 있습니다.
- 연결이 끊긴 상태에서는 시작하지 않습니다. 네트워크가 바뀌거나 잠자기에서 깬 뒤에는 10분을 기다립니다.
- 종량제 네트워크와 아이폰 핫스팟에서도 기본으로는 시작하지 않습니다. `백업 예약 설정` → `종량제 네트워크·핫스팟에서도 실행`을 켜면 시작합니다. 앱 종료 규칙의 종량제·핫스팟 옵션과는 별개입니다.
- 중복 백업을 막기 위해 macOS 백업 빈도가 **수동**이고 TimeMachineEditor의 Backups가 꺼져 있을 때만 동작합니다. LowTide가 이 설정들을 바꾸지는 않습니다.
- TimeMachineEditor를 쓰고 있었다면 `백업 예약 설정` → `TimeMachineEditor 설정 가져오기`로 조건을 옮길 수 있습니다. 로컬 스냅샷은 LowTide가 관리하지 않습니다.

## 설치

Homebrew:

```bash
brew install --cask colah16/tap/lowtide
```

원하는 폴더에 설치하려면 `--appdir`를 쓰세요. 예: `--appdir="$HOME/Applications/launch at login"`

직접 받기: [Releases](https://github.com/colaH16/LowTide/releases)에서 `LowTide-<버전>-arm64.zip`을 받아 압축을 풀고, `LowTide.app`을 `/Applications`로 옮기면 됩니다. Developer ID로 서명하고 Apple 공증을 받은 빌드입니다.

- 요구 사항: macOS 13 이상, Apple Silicon
- 로그인할 때 자동으로 켜려면 메뉴에서 **로그인 시 실행**을 체크하세요.

## 빌드

Xcode 없이 Command Line Tools만 있으면 됩니다.

```bash
./build.sh            # build/LowTide.app (ad-hoc 서명)
./build.sh install    # /Applications 에 설치하고 실행
./build.sh test       # 백업 판단 로직 테스트 (실제 백업은 건드리지 않음)
./build.sh release    # Developer ID 서명 + 공증 → dist/LowTide-<버전>-arm64.zip
```

앱 아이콘은 `tools/make-icon.swift`가 코드로 그립니다. 수정한 뒤 `tools/make-icns.sh`를 실행하면 `Resources/AppIcon.icns`가 다시 만들어집니다.

`release`는 `SIGN_IDENTITY`(Developer ID Application 인증서)와 `NOTARY_PROFILE`(`xcrun notarytool store-credentials`로 저장한 프로필) 환경변수를 사용합니다.

## 라이선스

MIT
