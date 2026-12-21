# Echo Mic(echo.mic.live.speaker) APK 구조 조사

2026년 12월 21일에 FighttechVN의 [Echo Mic](https://play.google.com/store/apps/details?id=echo.mic.live.speaker) 공개 배포본을 내려받아 구조를 확인했습니다. 코드나 자원을 가져오지 않고 구조와 기법만 참고하기 위한 조사입니다. 스토어 설명은 `competitor_echo_mic.md`에 있습니다.

결론부터 적습니다. 이 앱은 Flutter나 네이티브 오디오 엔진을 쓰지 않습니다. Kotlin과 Android View로 만든 앱이며, 오디오는 Java `AudioRecord`와 `AudioTrack`을 44.1 kHz 16비트로 열고 전용 스레드 하나에서 모든 DSP를 Java `double` 연산으로 처리합니다. 앱이 직접 넣은 `.so`는 없습니다. 하울링 방지는 FFT 피크 검출, 고정 Q 노치, 단계적 게인 감소의 조합입니다. 적응형 피드백 캔슬러나 주파수 시프트는 쓰지 않습니다.

## 조사 대상

| 항목 | 값 |
| --- | --- |
| 배포본 | [APKPure XAPK](https://d.apkpure.com/b/XAPK/echo.mic.live.speaker?version=latest), 파일명 `Echo Mic: Live Voice Speaker_1.8.8_APKPure.xapk` |
| 버전 | 1.8.8 (22), minSdk 24, targetSdk 36 |
| 분할 APK | base, `config.arm64_v8a`, `config.en` |
| SHA-256 앞 16자리 | base `86a60fd6c5ce26bd`, arm64 `de5b5ee32d799801`, XAPK `478f853996b2ec88` |
| 서명 인증서 SHA-256 앞 16자리 | `dc8cb002fd5f3fe9` (base와 arm64 일치, Play 앱 서명) |
| 내부 패키지 | `vn.fighttech.micspeaker`(앱), `vn.fighttech.audiokit`(UI·유료 화면 공용 모듈), `vn.fighttech.payment`, `j6`(결제 관리자, 베트남어 로그) |

내부 이름이 `micspeaker`이고 상품 ID도 `micspeaker_premium_*`입니다. 같은 회사의 마이크 스피커 앱 코드를 바탕으로 에코 기능을 덧붙인 것으로 보입니다. 이 버전의 문자열에는 안내 방송, 운전 카운트다운, 청력 확인 같은 다른 기능도 들어 있습니다.

스토어 설명과 다른 점이 있습니다. 보상형 광고는 설명처럼 "모든 Premium 15분"이 아니라 기능 하나를 10분 열어 줍니다. 조사한 1.8.8이 스토어 최신본보다 오래되었을 수 있습니다.

## 1. 프레임워크와 오디오 엔진

- **프레임워크**: Kotlin, Android View(AppCompat, Material). `flutter_assets`, `libapp.so`, `androidx.compose`가 없습니다. 화면은 `MainActivity` 하나(디컴파일 약 9,000줄)에 카드를 쌓는 구조이며, 커스텀 View는 `LevelMeterView`, `GainTickView`, `MicButtonView`, `EqGraphView`, `BoostDialView`입니다.
- **네이티브 라이브러리**: arm64 `.so` 10개가 모두 광고 SDK용입니다(Pangle `libpglarmor`, `libtt_ugen_layout`, AppLovin crash reporter, Unity `libunitycoherencenative` 등). `llvm-readelf`로 확인한 결과 AAudio, Oboe, OpenSL 심볼과 의존성이 없습니다.
- **오디오 엔진**: `C6176r1.h()`에서 엔진을 시작합니다.
  - 입력은 `AudioRecord(source, 44100, CHANNEL_IN_MONO, PCM_16BIT, minBuf×2)`입니다. Stable 모드에서는 버퍼를 `minBuf×4`로 잡습니다.
  - 출력은 `AudioTrack.Builder`, `USAGE_MEDIA`, `CONTENT_TYPE_SPEECH`, 44.1 kHz 스테레오 16비트, `MODE_STREAM`입니다. 버퍼는 `minBuf`이고 Stable 모드에서는 `minBuf×3`입니다. Low delay 모드에서만 `setPerformanceMode(PERFORMANCE_MODE_LOW_LATENCY)`를 켭니다.
  - 지연 모드는 `EnumC6153l1`의 `LOW`와 `STABLE` 두 가지입니다.
  - 처리 스레드 이름은 `"mic-speaker"`이고 `Process.setThreadPriority(-19)`(URGENT_AUDIO)로 돌립니다. 한 번에 `max(256, min(minBuf/2, 1024))` 샘플씩 블로킹 read와 write를 반복합니다. 처리 시간이 블록 길이의 60%를 넘으면 과부하 카운터를 올립니다.
  - 입력 소스(`EnumC6157m1`)는 STANDARD=MIC(1), VOICE=VOICE_RECOGNITION(6), CAMCORDER(5), UNPROCESSED(9) 중에서 고릅니다. 실패하면 MIC로 돌아갑니다.
  - 출력 장치(`EnumC6133g1`: AUTO, SPEAKER, WIRED, BLUETOOTH)와 입력 장치(`EnumC6199x0`: AUTO, PHONE, HEADSET, USB)는 `setPreferredDevice`로 지정합니다.
- **플랫폼 효과**: `NoiseSuppressor`만 씁니다. 입력 소스가 UNPROCESSED가 아니고 기기에서 지원하면 켭니다. `AcousticEchoCanceler`와 `AutomaticGainControl` 참조는 없습니다. 노이즈 감소는 따로 앱 안에서 처리합니다(`R2`: 512점 FFT, 257개 빈, 480 샘플 프레임 스펙트럼 차감, 강도 `Q2.LIGHT` 등).
- **처리 순서**: 오디오 스레드가 시작될 때 만드는 객체를 보면 순서는 대략 다음과 같습니다. 일부는 디컴파일이 깨져서 추정입니다.
  1. 고역 통과 필터 90 Hz와 160 Hz(RBJ HPF, Q 0.707)를 거칩니다.
  2. 하울 검출기에 넣습니다.
  3. 노치 뱅크(최대 6개)를 통과시킵니다.
  4. 노이즈 게이트와 노이즈 감소(`z3`, `R2`)를 적용합니다.
  5. 2.8 kHz 프레즌스 피크 +4 dB를 넣습니다.
  6. 보이스 체인저(`C6173q1`, 27종: ROBOT, HARMONY, TUNED 등)를 거칩니다.
  7. 에코와 리버브(`C6165o1`)를 입힙니다.
  8. 리미터(`H1`)와 출력 덕킹(`Y2`)을 거칩니다.
  - 바이쿼드 계수 계산은 `d6.a`의 RBJ Audio EQ Cookbook 공식(HPF, LPF, shelf, peaking)으로 합니다.
- **에코와 리버브**: `C6165o1`의 콤 필터 지연 1116, 1188, 1277, 1356 샘플과 올패스 556, 441 샘플은 Freeverb 계열 상수와 같습니다. 에코 스타일(`EnumC6156m0`)은 다음과 같습니다.

  | 스타일 | 방 | 믹스 | 지연(ms) | 피드백 |
  | --- | --- | ---: | ---: | ---: |
  | SLAPBACK | ECHO | 0.35 | 110 | 0.1 |
  | STUDIO | KARAOKE | 0.3 | 150 | 0.2 |
  | KARAOKE_ROOM | KARAOKE | 0.5 | 240 | 0.4 |
  | CHURCH | HALL | 0.55 | 없음 | 없음 |
  | CANYON | ECHO | 0.5 | 700 | 0.55 |
  | DREAMY | STADIUM | 0.6 | 520 | 0.6 |

  에코 컬러(`EnumC6117d0`)는 CLEAN, TAPE 등입니다.

## 2. 하울링 방지(Gentle, Balanced, Aggressive)

UI 이름은 "Feedback guard"입니다. `guard_desc`는 "Listens for the steady squeal of feedback, notches that tone out and lowers gain by 3 dB"입니다. 모두 오디오 스레드 안에서 Java로 처리합니다.

**검출(`C6191v0.d(double)`)**

- HPF를 거친 입력을 1024 샘플마다 겹침 없이 Hann 창을 씌우고, 직접 짠 radix-2 FFT(1024점)에 넣습니다. 프레임 하나는 약 23 ms입니다.
- 프레임 RMS가 10^-2.25(약 -45 dBFS)보다 작으면 건너뜁니다.
- 150 Hz~8 kHz(빈 3~185)에서 최대 빈을 찾습니다.
- **PAPR**: 피크 ±2 빈을 뺀 나머지 대역의 평균 파워와 피크 파워의 비가 20 dB 이상이어야 합니다.
- **고조파 배제**: 피크 주파수의 0.5배, 1.5배, 2배 위치(±1 빈 최대)가 모두 피크보다 12 dB 이상 낮아야 합니다. 목소리처럼 배음이 있는 음은 하울로 보지 않습니다.
- **지속성**: 같은 빈(±1)이 `ceil(0.3 s × 44100 / 1024)` = 13 프레임(약 300 ms) 연속으로 조건을 만족해야 합니다.
- 확정되면 로그 크기에 포물선 보간을 해서 주파수를 정밀하게 구하고 돌려줍니다.
- 같은 FFT로 150 Hz~8 kHz 로그 32밴드 스펙트럼도 만듭니다. "Tap to see the spectrum" 화면에 쓰고, 노치 주파수는 빨간 선으로 표시합니다.

**대응(`C6176r1`의 오디오 루프)**

- 검출 주파수에 **피킹 바이쿼드**를 둡니다(`d6.a.d(44100, f, Q=12, -24 dB)`). 노치 슬롯은 링 버퍼로 돌려 가며 덮어씁니다.
- 매 검출마다 게인을 낮춥니다. 하한은 -6 dB이고 기본 게인은 +6 dB입니다.
- 레벨별 값(`EnumC6149k1`, smali로 확인)은 다음과 같습니다.

  | UI 이름 | 내부 이름 | 노치 슬롯 | 검출 1회당 게인 감소 |
  | --- | --- | ---: | ---: |
  | Gentle | LOW | 2 | 2 dB |
  | Balanced | MEDIUM | 4 | 3 dB |
  | Aggressive | HIGH | 6 | 5 dB |

- 가드를 끄면 노치를 걸지 않습니다. 하울 알림과 `howl_unguarded` 안내만 보여 줍니다. 출력 덕킹 단계 `Y2`는 검출 1회에 -3 dB씩, 최대 -9 dB까지 낮추는 것으로 보이는데 디컴파일이 깨져 확실하지 않습니다.
- `X2`는 `howl_detected` 분석 이벤트를 남깁니다. 대역 구간은 1k_3k, 3k_up 등이고 게인 구간도 함께 기록합니다. 하울이 되풀이되면 "Howling keeps coming back" 카드를 띄웁니다. 카드에는 "Lower N dB"와 "Anti-howl" 버튼이 있습니다.
- **Feedback margin 표시(`C6137h1`)**: PAPR 피크 빈이 150 ms 넘게 유지되면 `20 dB - PAPR`(0~30으로 제한)을 시정수 1초로 평활해 "~N dB before feedback"으로 보여 줍니다.

오디오 스레드가 시작될 때 `cos`/`sin(2π·30/fs)`와 `cos`/`sin(2π·150/fs)`를 계산하지만 결과를 쓰지 않습니다. 예전 주파수 시프터의 흔적일 수 있으나, 이 버전에서 주파수 시프트가 동작하는 경로는 찾지 못했습니다.

## 3. 안전 게인 체크(스피커별)

테스트 톤이나 스윕을 내지 않습니다. **실제 마이크와 스피커 루프에서 게인을 올려 가며 위 하울 검출기가 반응하는 지점을 찾는** 링아웃 방식입니다(`C6197w2`, `C6185t2`, `C6181s2`, `DialogInterfaceOnClickListenerC6172q0`).

1. 마이크가 켜져 있어야 시작합니다. 출력 장치 종류를 `AudioDeviceInfo.getType()`으로 분류합니다. 헤드폰 계열이면 거부합니다(`ms1_sg_headphones`).
2. 사용자가 확인하면("The room will ring briefly at a capped level") 다음을 준비합니다.
   - 현재 출력 레벨과 가드 상태를 저장합니다.
   - 출력 레벨을 -12~0 dB 범위로 제한하고 가드를 강제로 켭니다.
   - 검출기를 초기화합니다.
   - 목표 노치 수를 `min(4, 레벨별 노치 슬롯)`으로 정합니다.
3. 250 ms마다 폴링하는 상태 머신이 돌아갑니다. 시작 게인은 현재 게인이고 상한은 +24 dB입니다.
   - 1.5초 동안 하울이 검출되지 않으면 게인을 +1 dB 올리고, 그 값을 "안정 최대치"로 기억합니다.
   - 하울이 검출되면 가드가 노치를 걸고 게인을 깎습니다. 깎인 값이 새 기준이 됩니다.
   - 노치 수가 목표에 이르거나 +24 dB에 닿으면 끝납니다.
4. 결과는 `안정 최대치 - 3 dB`이고 -6~+24 dB로 제한합니다.
   - 시작 게인에서 바로 울리면 `MOVE_AWAY`로 판정하고 "스피커를 멀리" 안내를 띄웁니다.
   - 휴대폰 내장 스피커면 `PHONE_LOW` 안내를 따로 띄웁니다.
5. 저장 키는 출력 종류와 `getProductName()`을 합친 문자열입니다. SharedPreferences `safe_gain`에 `key=값;key=값` 형식으로 저장합니다.
   - 이후 게인이 저장값보다 크면 "above safe gain"을 표시합니다.
   - Quick start에서는 저장값으로 게인 상한을 둡니다(`ms1_qs_cap_safe`).
6. 옵션 "Keep the ringing tones found blocked for this session"을 켜면 링아웃에서 찾은 노치를 세션 동안 유지합니다. Premium 혜택 `pw_ring_out_desc`에 해당합니다. 설정 공유 코드와 QR(`r9_code_*`)에도 노치 주파수 목록을 담습니다.

## 4. 지연 테스트와 헤드폰 지연 측정

`C6110b3`가 담당하고 메인 오디오 루프 안에서 동작합니다. "Test delay", 출력별 지연 칩(`r13_delay_*`), DAF 화면의 "Count the delay of my headphones"가 모두 같은 측정기를 씁니다.

- 요청하면 먼저 200 ms(8,820 샘플) 동안 2 kHz 대역 통과 필터(Q 약 4)를 지난 입력의 피크 엔벨로프로 바닥 잡음을 잽니다. 엔벨로프는 샘플당 0.995배로 감쇠합니다.
- 이어서 **2 kHz 사인 220 샘플(5 ms)에 반 사인 창을 씌우고 진폭 0.7로** 출력에 섞습니다.
- 클릭을 낸 뒤 엔벨로프가 `max(0.01, 바닥 잡음×4)`를 처음 넘는 시점까지의 샘플 수를 ms로 바꿔 왕복 지연으로 기록합니다. 앱 내부 버퍼도 포함한 값입니다.
- 1초 안에 들리지 않으면 실패로 처리합니다(`latency_not_heard`). UI 쪽 시간 제한은 3초입니다.
- 결과는 `r13_lat_<출력키>`로 출력별로 저장합니다. DAF(25~300 ms 지연 청각 피드백)에서는 이 값을 보정하지 않고 "출력이 N ms를 더한다"는 안내만 띄웁니다.

## 5. 파일 에코 렌더링

`C6152l0`(UI)에서 `"echo-file"` 스레드를 띄우고 `D`의 정적 함수들을 호출합니다.

- **디코더**: `D.I()`에서 `MediaExtractor`와 `MediaCodec.createDecoderByType`을 씁니다. FFmpeg는 없습니다. `D.n()`은 결과를 메모리 `float[]`에 모으며, 처음 버퍼 크기는 10초 분량인 441,000 샘플입니다. 메모리가 모자라면 `"audio too large for memory"`로 실패합니다. 원본 샘플레이트가 44.1 kHz가 아니면 `D.G()`로 박스카 평균 저역 통과를 한 뒤 선형 보간 리샘플을 합니다.
- **길이 제한**: 무료는 60초, Premium은 300초(5분)입니다. `44100 × 초 + 1` 샘플까지 읽고 넘는 부분은 자릅니다.
- **오프라인 DSP**(`D.E()`): 실시간에 쓰는 `C6165o1`(에코와 리버브)을 그대로 만들어 샘플 하나씩 돌립니다.
  - 꼬리 4초(176,400 샘플)를 덧붙여 처리합니다.
  - 마지막으로 진폭이 0.001(-60 dB)을 넘은 지점에서 50 ms 뒤를 잘라냅니다.
  - 피크가 0.89를 넘으면 0.89에 맞춰 정규화합니다.
  - 50단계로 진행률을 UI에 올립니다.
- **WAV 작성**(`D.P()`): 44.1 kHz 모노 16비트 PCM으로 씁니다. RIFF 헤더를 쓰고 8 KB 단위로 기록합니다. 처음에는 `.part` 파일로 쓰고 끝나면 이름을 바꿉니다.
- **저장 위치와 공유**: `getExternalFilesDir(MUSIC)/Echo/Echo_<이름>_<style>.wav`에 저장하고 `FileProvider`와 `ACTION_SEND`(`audio/wav`)로 공유합니다.
- 녹음을 M4A로 내보낼 때는 `B1`에서 `MediaCodec` AAC 인코더와 `MediaMuxer`를 씁니다(Premium).

## 6. Wi-Fi로 듣기

라이브러리 없이 직접 구현했습니다(`E3` UI, `N0` 서버). NanoHTTPD, Ktor, WebSocket, WebRTC는 없습니다.

- **서버**: `java.net.ServerSocket`을 `setReuseAddress(true)`로 열고 **포트 8765부터 8774까지** 차례로 바인드를 시도합니다. HTTP/1.1 요청줄을 직접 파싱합니다.
- **페이지**: `/`에서 HTML과 JS를 한 장으로 만들어 보냅니다. 문자열은 현지화해 넣습니다.
- **스트림**: `GET /live`는 `Content-Type: application/octet-stream`, `X-Sample-Rate: 16000`, `Connection: close`로 응답합니다. 본문은 **16 kHz 모노 16비트 LE PCM 원본**입니다. 압축 코덱은 없습니다. 내용은 다음과 같습니다.
  - 44.1 kHz를 16 kHz로 리샘플한 링 버퍼(64,000 샘플, 4초)에서 100 ms(1,600 샘플) 단위로 보냅니다.
  - 데이터가 없으면 500 ms마다 keepalive 바이트를 보냅니다.
  - 뒤처지면 가장 최근 지점으로 건너뜁니다.
- **브라우저 쪽**: `fetch('/live?t=...')`의 `ReadableStream.getReader()`로 바이트를 읽습니다. 받은 PCM을 `AudioContext.createBuffer`에 채워 `createBufferSource`로 재생합니다. 상태는 connecting, live, reconnecting, full, stop으로 표시합니다.
- **청취자 수**: 무료 1명, Premium 30명입니다(`f37593q`). 넘으면 `503 Service Unavailable`, 본문 `full`로 응답합니다.
- **QR**: ZXing이 없습니다. `D.r(String)`이 `boolean[][]`을 돌려주는 자체 QR 인코더이며 마스크 함수 `D.c`, `D.o`, `D.u`, `D.J` 등을 포함합니다. 링크는 `ACTION_SEND` 텍스트로도 공유합니다.

## 7. 수익화 구조

**결제**

- Play Billing 8.3.0을 씁니다. 자체 래퍼는 `j6.m`(`BillingManager`)과 `vn.fighttech.audiokit.premium.AudioPremium$Spec`입니다. 결제 화면은 `PremiumActivity`와 `fpay_activity_paywall` 레이아웃입니다.
- 상품 ID(`App.a()`)는 다음 세 가지입니다. 문자열 `fpay_premium_start_trial`과 `fpay_terms_short_trial`, 결제 화면의 `getPricingPhases()` 파싱을 보면 체험 기간은 구독 offer 쪽에서 설정합니다.
  - `micspeaker_premium_monthly` (구독)
  - `micspeaker_premium_yearly` (구독, 무료 체험 offer)
  - `micspeaker_premium_lifetime` (인앱 1회 결제)
- 구매 검증은 앱 안의 RSA 공개키와 `SHA1withRSA`로 서명을 확인하는 클라이언트 방식입니다. 서버 검증 흔적은 없습니다. 확인 후 `acknowledgePurchase`를 호출합니다.
- 권한 상태는 SharedPreferences `premium_entitled` 불리언으로 저장합니다. 광고 쪽 코드(`com.applovin.impl.mediation.ads.f`)도 이 값을 직접 읽어 광고를 끕니다.
- `ProxyBillingGuard`(`j6.E`, `j6.F`)는 `ActivityThread`의 `mInstrumentation`을 바꿔 ProxyBillingActivity의 Intent 오류를 막습니다. `BillingFlowFallbackActivity`도 있습니다.
- `com.pairip.licensecheck`가 들어 있습니다. Play 자동 보호(라이선스 확인)가 적용된 빌드입니다.

**광고**

- Google Mobile Ads 25.5.0이 중심입니다. AdMob 미디에이션 어댑터로 AppLovin, Meta Audience Network, Mintegral, Pangle이 들어 있습니다. Unity Ads 4.21.0은 직접 호출합니다(게임 ID `6211947`, placement `Rewarded_Android`). TikTok Business SDK 클래스도 있지만 앱에서 초기화하는 호출은 찾지 못했습니다.
- AdMob 단위는 배너(`AdBanner`), 전면, 보상형 각 1개입니다. 앱 오픈 광고는 원격 플래그 `app_open_enabled`로 켜고 끕니다.
- 전면 광고 간격은 최소 180초이고, 두 번째 값으로 300초를 둡니다(`AbstractC0726b.f6482b`, `f6483c`).
- 원격 플래그 `ads_enabled`, `admob_enabled`, `banner_enabled`로 광고를 끌 수 있습니다. `admob_enabled`를 끄면 미디에이션 우선순위가 바뀌는 것으로 보입니다(`b6.k.f6507e`).

**보상형 잠금 해제**

- 보상을 받으면 SharedPreferences `ad_pass`에 `until_ms:<기능키>` = `현재시각 + 600,000 ms`를 저장합니다. 600,000 ms는 SDK 상수 `TTAdConstant.AD_MAX_EVENT_TIME`을 재사용한 값입니다.
- 토스트는 "This feature is unlocked for 10 minutes"입니다. 분석 이벤트는 `rewarded_pass`입니다.
- 남은 시간이 0 이하이거나 10분을 넘으면(시계 조작 방지) 무효로 봅니다. 앱을 시작할 때 만료된 키를 정리합니다(`MainActivity` 792행 부근).
- 즉 **기능 하나를 10분** 열어 주는 방식입니다. 스토어 설명의 "모든 Premium 15분"과 다릅니다.

**세션 제한**

- 무료 세션은 `600,000 ms`(10분)입니다(`MainActivity` 680행 `x22.f37851f = premium ? 0 : 600000`).
- 끝나면 `session_limit` 이벤트를 남기고 `limit_body` 대화상자를 띄웁니다. 대화상자에는 Premium과 "unlimited" 기능 보상형 버튼이 있습니다.
- 보상형으로 `until_ms:unlimited`를 받으면 10분 동안 세션 제한을 건너뜁니다.

그 밖의 무료 제한은 녹음 60초, 파일 에코 1분, Wi-Fi 청취자 1명입니다.

## 8. 음정 미터와 점수, .lrc

**음정 검출(`U1.c(double)`)은 YIN입니다.**

1. 2극 저역 통과 필터(차단 주파수 약 2.5 kHz, `exp(-2π·2500/fs)`)를 거친 뒤 4:1로 데시메이션해 11,025 Hz로 낮춥니다.
2. 4,096 샘플 링 버퍼에 쌓고, 데시메이션된 256 샘플(약 23 ms)마다 분석합니다.
3. 차분 함수와 CMNDF(누적 평균 정규화)를 계산합니다. 탐색 범위는 80~900 Hz입니다.
4. CMNDF가 **0.12** 아래로 처음 내려간 지점에서 시작해 극소점을 찾고 포물선 보간을 합니다.
5. 신뢰도 `1 - d'`가 0.8 이상이고 레벨이 -45 dB 이상일 때만 유효로 봅니다.
6. 음 이름(C~B)과 MIDI 번호는 `69 + 12·log2(f/440)`로 표시합니다.

**점수(`S1`, `G0` 363행 부근)**는 원곡 멜로디와 비교하지 않습니다.

- 유효 프레임은 MIDI 값 3개의 중앙값으로 평활합니다.
- **음정**: 가장 가까운 반음에서 ±35센트 안에 든 프레임 비율(%)입니다.
- **안정감**: 0.75반음 넘게 뛰면 음이 바뀐 것으로 보고 구간을 자릅니다. 0.15초 이상인 구간마다 표준편차(센트)를 구하고, 구간 길이로 가중 평균합니다. 점수는 `100 - 2 × 평균`이고 평균은 0~50으로 제한합니다.
- **음역**: 0.2초 이상 유지한 음의 최저와 최고 MIDI 값입니다.
- 결과 효과는 APPLAUSE, CONFETTI, NONE 중에서 고릅니다.

**.lrc 파싱(`S0`)**은 정규식 두 개로 합니다.

- 시간 태그: `\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?]`
- 오프셋: `\[offset:\s*([+-]?\d+)\s*]` (대소문자 무시)

한 줄에 시간 태그가 여러 개 있어도 처리하는 형태입니다. 시간 태그가 없으면 `kara_lyrics_failed`를 띄웁니다.

**노래 재생**

- 노래도 `D.I()`로 디코딩합니다(`F1`, `C1`, `RunnableC6126f`). 디코딩한 PCM은 2초 링 버퍼(`C6105a3`, 88,201 샘플)를 거쳐 **마이크와 같은 AudioTrack에 섞습니다.**
- 효과음과 TTS 미리듣기는 `MediaPlayer`와 별도 `AudioTrack`(48 kHz)으로 재생합니다.

## 9. 분석과 원격 설정

- **Firebase Analytics 24.0.0과 Crashlytics**를 씁니다. 래퍼 `g6.a`는 리플렉션으로 `getInstance`, `logEvent`, `setAnalyticsCollectionEnabled`, `setCrashlyticsCollectionEnabled`를 호출합니다. 설정 `telemetry_prefs/analytics_enabled`로 끌 수 있습니다.
- 주요 이벤트는 `feature_use`, `settings_change`, `safe_gain`(start, ok, phone_low, move_away, cancel), `howl_detected`, `rewarded_pass`, `session_limit`, `echo_file`, `daf_delay`, `wifi_listen`, `save_no_space`, `premium_gate_shown`입니다.
- Firebase Test Lab(`firebase.test.lab`)과 로봇 테스트(`RobotCrashGuard`)를 감지하면 광고와 Crashlytics를 끕니다. VirtualApp(`com.lody.virtual`) 복제 앱에서 나는 크래시는 삼킵니다.
- **원격 설정**은 Firebase Remote Config가 아니라 자체 서버입니다.
  - `https://fighttech.vn/api/v1/flags?package=...`를 5분에 한 번만 받아 SharedPreferences `remote_flags`에 저장합니다. 키는 `ads_enabled`, `admob_enabled`, `banner_enabled`, `fetched_at`입니다.
  - 같은 서버에 `&v=22`를 붙여 `app_open_enabled`와 `ad_flags_extra`를 받습니다(`RunnableC6147k`).
- 광고 SDK 자체 수집도 있습니다. AppMetrica 계열은 없고, Pangle의 APM insight(`libapminsight*`)가 들어 있습니다.

## EchoMic에 참고할 점

- 하울 검출 조건(PAPR 20 dB, 0.5·1.5·2배 고조파 -12 dB, 300 ms 지속, 포물선 보간)은 간단하고 설명하기 쉬운 기준입니다. 우리 `tools/dsp_sim`의 검출기와 같은 조건으로 비교 실험할 수 있습니다.
- 레벨을 "노치 수 + 검출당 게인 감소"의 두 값으로 정의하면 UI 세 단계와 바로 연결됩니다.
- 안전 게인 체크를 별도 신호 없이 실제 루프에서 +1 dB/1.5 s로 올리고 검출기에 맡기는 방식은 구현량이 적습니다. 대신 방이 잠깐 실제로 울립니다. 경고 대화상자와 출력 레벨 상한으로 이를 보완했습니다.
- Wi-Fi 듣기는 16 kHz PCM 원본을 fetch 스트림으로 보내는 최소 구현입니다. 대역폭은 청취자당 256 kbps입니다. 30명이면 약 7.7 Mbps가 됩니다.
- 보상형 잠금은 기능별 만료 시각을 SharedPreferences에 두는 단순 구조입니다. 시계를 뒤로 돌리는 조작은 최대 10분 제한으로만 막습니다.
- 이 앱은 Java DSP로 블로킹 I/O를 하므로 지연이 우리 Oboe 경로보다 클 가능성이 높습니다. 같은 기기에서 측정해 보지는 않았습니다.

## 확인 방법과 한계

- APKPure의 XAPK 다운로드 주소를 curl과 브라우저 UA로 받았습니다. `apksigner verify --print-certs`(build-tools 36.0.0)로 base와 arm64 분할 APK의 서명을 검증했고 두 인증서가 일치했습니다. Play가 직접 배포한 파일과 같은지는 확인하지 못했습니다.
- 이 PC에 있던 JADX 1.5.5와 Apktool로 클래스와 매니페스트, 문자열 자원을 확인했습니다. 일부 메서드는 디컴파일되지 않아 `--show-bad-code`와 fallback 모드(smali에 가까운 출력)로 다시 확인했습니다. 메인 오디오 루프는 디컴파일 결과가 깨져 있어 처리 순서와 Y2의 역할은 추정입니다. SDK 버전은 APK의 `*.properties`에서 읽었고, 네이티브 라이브러리는 NDK 28의 `llvm-readelf`로 확인했습니다.
- 클래스 이름은 R8로 난독화된 이름입니다(`C6191v0` 등). 다음 버전에서는 이름이 바뀝니다. R8이 클래스를 병합해서 앱 코드 일부가 `com.tiktok.appevents.a` 같은 SDK 패키지 안에 들어가 있습니다.
- 앱을 설치하거나 실행하지 않았습니다. 수치는 코드 상수에서 읽은 값이며 실제 동작과 음질은 측정하지 않았습니다. 원격 플래그나 서버 설정으로 바뀌는 동작은 알 수 없습니다.
- 조사한 1.8.8이 스토어 최신본과 다를 수 있습니다. 보상형 15분과 10분처럼 스토어 설명과 다른 부분이 있습니다.
- 내려받은 파일과 추출물은 조사 후 삭제했습니다.
