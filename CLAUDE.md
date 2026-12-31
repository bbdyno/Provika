# Provika iOS — 작업 지침

이 문서는 이 저장소에서 작업할 때의 지침서입니다. 작업 시작 전에 먼저 읽으십시오.

> 이 문서는 2026-08-29 에 실제 저장소 상태(2.0)에 맞춰 다시 썼습니다. 이전 판은 v1.0 계획서로,
> 교통 위반 영상 전용 앱을 전제하고 있어 현재 코드와 어긋나 있었습니다.

---

## 0. 이 저장소가 지키려는 것

Provika는 카메라 앱이 아니라 **서명된 증거 포맷을 정의하는 앱**입니다. UI 가 어떻게 생겼는지보다, 만들어진 패키지가 나중에 독립적으로 검증되는지가 중요합니다.

따라서 다음 세 가지는 다른 어떤 편의보다 우선합니다.

1. **Android 판과의 교차 검증이 깨지지 않을 것.** 증거 포맷을 건드렸다면 Android 저장소의 `tools/verify-with-ios.sh` 를 반드시 돌립니다.
2. **관측값을 지어내지 않을 것.** 위치를 못 받았으면 좌표를 비워 두고, 플랫폼이 다르면 다른 값을 정직하게 적고 계약을 넓힙니다.
3. **부분 패키지를 노출하지 않을 것.** 모든 아티팩트를 스테이징에 만든 뒤 단 한 번의 이동으로 공개합니다. 이미 있는 목적지는 절대 덮어쓰지 않습니다.

## 1. 작업 원칙

1. **빌드·테스트 검증**: 변경 후 `tuist generate --no-open` 과 아래 테스트 명령을 통과시킵니다.
2. **추측 금지**: 명세가 모호하면 코드를 쓰기 전에 사용자에게 질문합니다.
3. **Apple 프레임워크 위주**: 빌드 도구로 Tuist 를 쓰고, 조건부 Firebase 외에는 외부 의존성을 늘리지 않습니다.
4. **언어 정책**
   - 코드 식별자(변수·함수·타입·파일명): **영문**
   - 주석·커밋 메시지·문서: **한글**
   - 사용자 노출 문자열: **반드시 문자열 카탈로그** (하드코딩 금지)
5. **문자열 카탈로그 정책**: 카탈로그 테스트가 다음을 강제합니다.
   - 모든 키가 5개 로케일(en, ko, zh-Hans, zh-Hant, ja)을 갖출 것
   - 모든 항목의 주석이 잠정 번역 고지일 것
   - `InfoPlist.xcstrings` 는 권한 설명 4개만 있을 것
   Xcode 가 자동 추출한 항목(예: `Text(" ")` 의 공백)이 들어오면 테스트가 깨집니다. 카탈로그에서 지우고 소스를 `Text(verbatim:)` 로 고치십시오.
6. **커밋 단위**: 기능 단위로 의미 있는 한글 커밋 메시지.

## 2. 기술 스택

| 항목 | 값 |
| --- | --- |
| 언어 | Swift 5.9+ |
| 최소 OS | iOS 18.0 |
| UI | SwiftUI + UIKit 브리지 |
| 카메라·미디어 | AVFoundation, Core Image |
| 저장 | SwiftData, FileManager |
| 위치 | CoreLocation |
| 무결성 | CryptoKit, Security, 가능한 경우 Secure Enclave |
| 빠른 촬영 | App Intents, WidgetKit, LockedCameraCapture, ExtensionKit |
| 결제 | StoreKit 2 (소모성 후원 3종) |
| 빌드 | Tuist 4.x |

## 3. 타깃 구성

| 타깃 | 번들 ID | 역할 |
| --- | --- | --- |
| Provika | `com.bbdyno.app.provika` | 앱 |
| ProvikaWidgets | `…provika.widgets` | Control Widget |
| ProvikaLockedCapture | `…provika.locked-capture` | 잠금 상태 카메라(ExtensionKit) |
| ProvikaWatch | `…provika.watchkitapp` | Apple Watch 리모컨(watchOS 11+) |
| ProvikaTests | `…provika.tests` | 단위 테스트 |

`Project.swift` 가 단일 진실 원본입니다. `GoogleService-Info.plist` 는 저장소에 포함하지 않으며, 파일이 있는 환경에서만 리소스로 추가됩니다.

### 빠른 촬영 진입점

| 진입점 | 인텐트 | 동작 |
| --- | --- | --- |
| "Provika 녹화" 컨트롤, 앱 단축어 | `StartRecordingIntent` | 앱을 열고 영상 녹화 시작 |
| 앱 단축어 | `CapturePhotoIntent` | 앱을 열고 사진 증거 한 장 |
| "Provika 카메라" 컨트롤 | `ProvikaCameraCaptureIntent` | 잠금 상태면 잠금 카메라 확장, 아니면 앱을 열고 설정의 "빠른 실행 동작" 수행 |
| 앱 단축어(Siri) | `StopRecordingIntent` | 앱을 열지 않고, 카메라 화면에서 진행 중인 녹화를 정지. 결과를 말로 돌려줌 |
| Apple Watch 리모컨 | — (`PhoneWatchBridge`) | 카메라 화면이 열려 있을 때 녹화 시작·정지 |

- 카메라 컨트롤 버튼으로 실행했을 때도 "빠른 실행 동작"이 적용되는지는 확인되지 않았습니다.
- 앱은 동작 버튼·잠금 화면 버튼을 대신 지정할 수 없습니다. 설정 탭의 안내 화면이 그 역할을 합니다.
- **잠금 카메라 확장은 서명하지 않습니다.** 촬영분을 세션 콘텐츠에 서명 전 인계분(`pending-*`)으로 남기고,
  잠금 해제 후 부모 앱의 `LockedCaptureEvidenceSealer` 가 기존 경로로 봉인합니다
  (사진 → 사진 증거 패키지 V2, 영상 → 앱 안 녹화와 같은 사이드카).
- 잠금 촬영분의 촬영 시각은 확장이 기록한 값을 그대로 옮기고, 위치는 비워 둡니다. 시각이 없는 인계분은
  가져온 시각으로 채우지 않고 격리합니다.
- 확장의 문자열은 `Resources/LockedCapture/Localizable.xcstrings`, 앱 단축어 문구는 `Resources/AppShortcuts.xcstrings` 에 있습니다.

### 화면 밖 리모컨 (Siri 정지·Apple Watch)

- 두 경로 모두 `RemoteCaptureControl` 을 거쳐 화면 버튼과 같은 명령 경로(`ActiveAppPhysicalCaptureControl`)를 탑니다.
  명령 출처(`active-app-intent`, `paired-watch`)는 진단용이며 **클레임에 들어가지 않습니다.** 증거 포맷은 바뀌지 않습니다.
- 녹화가 멈춘 것과 저장이 끝난 것은 다릅니다. 스냅샷의 `saveState`(saving/saved/failed)가 봉인 결과를 따로 알리고,
  워치는 `saved` 를 받은 뒤에만 "저장 완료"를 보여 줍니다.
- 명령은 토글이 아니라 **원하는 상태**(start/stop)입니다. 이미 그 상태면 아무것도 하지 않습니다.
- `started`·`stopped` 는 녹화 상태가 실제로 바뀐 것을 확인한 뒤에만 돌려줍니다(기본 3초 대기, 넘기면 `failed`).
  워치는 이 확인을 받은 뒤에만 표시를 바꾸고 햅틱을 울립니다. 누른 순간 낙관적으로 바꾸지 마십시오.
- 워치는 서명·저장을 하지 않습니다. 메시지 형식은 `Sources/RemoteControl/RemoteCaptureProtocol.swift` 에 있고 앱·워치가 함께 컴파일합니다.
- 워치가 꺼져 있을 때 남길 상태(`applicationContext`)는 쓰지 않습니다. 낡은 "녹화 중"을 보여 주지 않도록 워치가 켜질 때마다 새로 묻습니다.
- 녹화 시작·정지에 스피커로 소리를 내지 않습니다. 마이크로 증거 영상과 선녹화 버퍼에 들어갑니다.
  예외는 에어팟 기둥을 눌렀을 때(iOS 26 이상)뿐이며, 시스템이 그 에어팟으로만 재생하고 상태가 바뀐 것을 확인한 뒤에 울립니다.
- 워치 문자열은 `Resources/Watch/Localizable.xcstrings` 에 있습니다. 워치↔폰 통신과 이중 탭은 실기기 확인이 필요합니다.
- 잠금 상태 동작은 시뮬레이터로 검증할 수 없습니다. 실기기 확인이 필요합니다.

### 녹화 원본의 보존과 복구

- 녹화 중 원본은 `VideoEvidencePackages/.recording-<식별자>.mov` 이고, 옆에 촬영 시각·위치·권한을 적은 같은 이름의 `.json` 이 있습니다.
  봉인이 끝나야 지웁니다. **봉인에 실패하면 원본을 지우지 않습니다.**
- 5초마다 조각을 닫으므로 강제 종료돼도 직전 조각까지 재생됩니다. 다음 실행 때 `PendingVideoRecoveryStore` 가 같은 경로로 봉인합니다.
- 복구한 영상의 `finalization.completedAtUTC` 는 복구한 시각입니다. 촬영 시각 기록이 없는 원본은 봉인하지 않고 내보내기만 허용합니다.
- 지금 녹화·봉인 중인 파일은 `ActiveVideoRecordings` 에 등록돼 복구가 건드리지 않습니다.

### 실시간 현황 (잠금 화면·CarPlay)

- `RecordingActivityController` 가 실제 녹화·봉인 상태가 바뀐 뒤에만 갱신합니다. 위치·차량번호는 담지 않습니다.
- CarPlay 에는 iOS 26 이상에서 작은 크기로 나오며 **버튼이 동작하지 않습니다.** 조작 버튼을 넣지 마십시오.
- 60초 동안 갱신이 없으면 "녹화 중" 대신 "상태 확인 불가"로 바뀝니다.

실기기 점검 항목은 [docs-internal/DeviceChecklist.md](docs-internal/DeviceChecklist.md) 에 있습니다.

## 4. 증거 포맷을 건드릴 때

증거 포맷은 iOS 와 Android 두 저장소가 공유하는 계약입니다. 한쪽만 고치면 깨집니다.

### 검증기의 성질 두 가지

- **사진 검증기**는 `claim.json` 을 **디스크 바이트 그대로** 해시합니다. 재직렬화하지 않으므로 인코더 차이의 영향을 받지 않습니다.
- **영상 검증기**는 여기에 더해 `claim.canonicalData() == claimData` 로 **정규형 바이트 일치**까지 확인합니다. 그래서 다음이 따라옵니다.
  - 다른 플랫폼이 기록한 필드를 이 저장소의 모델도 알고 있어야 합니다. 모르는 필드가 있으면 재직렬화 결과가 달라져 **유효한 패키지가 거부됩니다.**
  - `location` 과 `attestation` 을 영상 클레임에 둔 이유가 이것입니다. iOS 파이프라인은 채우지 않지만 값을 잃지 않기 위해 스키마에 있습니다.

### 플랫폼 간 계약

| 계약 | iOS | Android | 이유 |
| --- | --- | --- | --- |
| 영상 컨테이너 | `original.mov` / `video/quicktime` | `original.mp4` / `video/mp4` | Android `MediaMuxer` 가 QuickTime 을 출력하지 못함 |
| 위치 출처 | `core-location-device` | `fused-location-device` | Android 좌표는 Fused Location Provider 에서 옴 |

다음 값은 두 판이 **같은 뜻**으로 적습니다.

| 영상 클레임 필드 | 뜻 |
| --- | --- |
| `capture.deviceTimeUTC` | 영상 **첫 프레임**의 기기 시각. 선녹화가 있으면 버튼을 누른 때보다 앞섭니다 |
| `microphoneAuthorization` | 마이크 **권한** 상태. 소리가 담겼는지는 `audioIncluded` 가 말합니다 |
| `silentRecordingDecision` | 권한이 있었는데 소리가 없으면 `allow-silent-when-microphone-unavailable` |

`allow-silent-when-microphone-unavailable` 은 2026-12-31 에 추가했습니다. 그 전에 나간 앱의 검증기는 이 값을 모르므로
**이 값이 든 패키지를 거부합니다.** 두 플랫폼을 함께 내보내십시오.

`VideoEvidenceMediaContract` 와 `EvidenceLocationSourceContract` 가 양쪽 값을 모두 인정합니다. 이 플랫폼은 계속 자기 네이티브 값을 기록합니다.

### 사진 패키지는 파일 3개 고정

검증기가 `Set(names) == {claim.json, signature.json, 미디어}` 를 요구합니다. 추가 정보는 파일이 아니라 **클레임 안의 선택 필드**로 넣으십시오. 썸네일 같은 파생물은 패키지 바깥에 둡니다.

### 검증 순서

```bash
xcodebuild -workspace Provika.xcworkspace -scheme Provika \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  CODE_SIGNING_ALLOWED=NO test

# 최종 판정: Android 저장소에서
~/Repository/Provika-Android/tools/verify-with-ios.sh "$PWD"
```

## 5. 빌드 명령

```bash
tuist install
tuist generate --no-open

xcodebuild -workspace Provika.xcworkspace -scheme Provika \
  -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO build
```

시뮬레이터 이름은 설치된 것으로 바꿔 쓰십시오. 하드웨어·Secure Enclave·잠금 상태 환경에 의존하는 주장은 실기기 검증이 필요합니다.

## 6. 릴리스

`Release/AppStoreConnect/2.0/` 에 5개 언어 등록정보가 있습니다. 과장 표현 금지 정책(`ChinaClaimsPolicy`)이 스토어 문구에도 적용됩니다. "법적 효력 보장", "위변조 불가", "공식 인증" 같은 표현은 쓰지 않습니다.

## 7. 사이트와 정책 문서

- `docs/` — Firebase Hosting(프로젝트 `provika-ios`). `firebase deploy` 로 배포합니다.
  공개 주소는 **`https://provika-ios.web.app`** 입니다.
- **`provika.app` 은 우리 도메인이 아닙니다.** 2026-08-31 확인 결과 "Provika Reviews"라는
  스페인어권 구글 리뷰 서비스가 쓰고 있고 `/privacy`, `/support` 는 404 입니다.
  등록정보에 그 주소를 넣으면 사용자가 남의 회사 사이트로 갑니다. 자체 도메인을 잡기 전까지
  스토어 주소는 `provika-ios.web.app` 을 씁니다.
- **App Store Connect 의 라이브 등록정보에도 같은 주소가 들어가 있을 수 있습니다.**
  저장소 파일만 고쳐서는 이미 게시된 링크가 바뀌지 않습니다. Connect 에서 직접 확인하십시오.
- `docs/terms.html`, `docs/privacy.html` — **iOS 와 Android 공통 문서**입니다. 한쪽 플랫폼만 고치지 마십시오. 스토어에 따라 달라지는 결제·환불만 조항 안에서 나눠 두었습니다.
- 문구는 `docs/app.js` 의 `translations` 에 ko/en 두 벌로 들어 있습니다. HTML 의 `data-i18n` 키와 사전이 어긋나면 번역이 빠집니다.
- 로컬 미리보기: `.claude/launch.json` 의 `docs` 설정으로 정적 서버를 띄울 수 있습니다.

스토어 배지는 현재 자리표시자입니다. 출시 전에 Apple 과 Google 이 제공하는 **공식 배지 이미지**로 교체해야 합니다. 양사 브랜드 지침이 배지 아트워크의 자체 제작을 금지합니다.

## 8. 관련 저장소

- Android 판: [bbdyno/Provika-Android](https://github.com/bbdyno/Provika-Android)
- 두 저장소는 같은 증거 포맷을 쓰고 서로의 패키지를 검증합니다. Android 저장소의 `CLAUDE.md` 에 그쪽 관점의 같은 계약이 정리돼 있습니다.
