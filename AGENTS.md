# AGENTS.md

LowTide에서 일하는 에이전트를 위한 짧은 안내다. 앱 소개와 사용법은 [README.md](README.md)에 있다.

## 시작하기 전에

명세와 결정 기록은 비공개 레포 `colaH16/sdd`의 `projects/LowTide`에 있고 `docs/sdd`로 연결해 쓴다. `docs/sdd`가 없으면 추측해서 개발하지 말고 사용자에게 연결을 요청한다.

1. `sdd`와 이 레포를 모두 pull한다.
2. `docs/sdd/`에서 `constitution.md` → `working-agreement.md` → `spec.md` 순서로 읽는다. `plan.md`, `verification.md`, `decisions.md`는 관련된 부분만 읽는다.

이 파일과 `docs/sdd`가 다르면 `docs/sdd`를 따르고 이 파일을 고친다.

## 바꾸기 전에 반드시 물을 것

- 관리자 비밀번호를 요구하지 않는다.
- macOS 자동 백업, TimeMachineEditor 같은 다른 프로그램의 설정은 읽기만 한다.
- 백업 제어와 앱 종료 규칙은 서로 영향을 주지 않는다.
- LowTide가 종료한 앱만 다시 켠다.
- 그 밖에 `docs/sdd`에서 hard로 표시된 결정

## 일하는 순서

1. 선택지가 있으면 비교표를 먼저 보여주고, 사용자가 정한다. 답이 없다고 승인으로 보지 않는다.
2. 동작을 바꾸려면 명세 요약, 완료 조건, 강도(hard/soft) 제안을 한 번에 보여주고 사용자가 확정한다. **확정 전에는 코딩하지 않는다.** 만드는 중에 명세에 없던 동작이 필요해지면 그 부분만 멈추고 다시 묻는다.
3. 확정된 내용으로 `docs/sdd`를 먼저 고쳐 `sdd`에 push한다.
4. 코드와 테스트를 고치고 `./build.sh test`를 돌린다. 큰 변경은 다른 모델이 검토한다.
5. 사용자가 시험 빌드를 직접 확인한 뒤에만 정식 배포한다.
6. 구현한 범위와 실기기에서 확인한 범위를 나눠 알린다.

커밋 메시지에는 관련 결정 번호(`D-번호`)를 적는다. 대화 내용, 개인 정보, 보안 구성은 커밋, 이슈, 릴리스 노트에 쓰지 않는다.

## 코드

| 파일 | 역할 |
|---|---|
| `Sources/main.swift` | 네트워크·전원 감지, 실제 앱 종료와 실행, 메뉴 |
| `Sources/NetworkAppRule.swift` | 네트워크 앱 종료 조건별 선택값과 조합 판단 |
| `Sources/BatteryAppRule.swift` | 배터리 전환 대기 시간, 취소, 잠자기 복귀 판단 |
| `Sources/AppGuard.swift` | 앱 종료와 다시 켜기 판단. 시스템을 직접 부르지 않는다 |
| `Sources/QuitWindow.swift` | 강제 종료할지 묻는 창 |
| `Sources/BackupGuard.swift` | 백업 판단. 시스템을 직접 부르지 않는다 |
| `Sources/BackupSystem.swift` | `tmutil` 등 명령 실행과 출력 해석 |
| `Sources/BackupFeature.swift` | 백업 설정 저장, 주기 확인, 메뉴 |
| `Sources/IntervalPrompt.swift` | 백업 간격을 직접 입력하는 창 |
| `Tests/main.swift` | 가짜 시스템으로 돌리는 테스트 |

```bash
./build.sh         # build/LowTide.app
./build.sh test    # 실제 앱과 백업은 건드리지 않는다
```

- Xcode 없이 Command Line Tools로 빌드한다. 외부 라이브러리를 쓰지 않는다.
- `./build.sh install`은 실행 중인 LowTide를 끝내고 `/Applications`에 설치한다. 다른 위치에 설치해 쓰고 있으면 앱이 두 개가 되므로 먼저 묻는다.
- 실제 핫스팟이나 저데이터 네트워크에서 시험용 백업을 시작하지 않는다.
