# 노래방 마이크 앱 5개 비교

2026년 12월 16일에 조사한 앱 5개 중 3개에서 오디오 파일 공유 버튼이나 메뉴를 확인했습니다. Live Mic Karaoke도 Play 설명에 녹음 공유를 안내하고 APK에 공유 플러그인을 포함합니다. Google Play 리뷰를 요청하는 호출은 2개 앱에서 확인했습니다. 다음 날 알림을 보낸다고 확인할 수 있는 앱은 없었습니다.

EchoMic에서는 녹음 목록과 저장 직후의 공유를 나눠 기록하는 편이 좋습니다. 두 위치에서 각각 공유를 시도한 사용자 수와 공유 창에서 돌려준 결과를 비교할 수 있습니다. 이번 조사로는 공유나 알림이 재방문율을 높였는지 알 수 없습니다.

## 조사 대상

[미국 Google Play에서 echo microphone karaoke로 검색](https://play.google.com/store/search?q=echo%20microphone%20karaoke&c=apps&hl=en&gl=US)해 나온 앱 30개에서 휴대폰을 마이크로 쓰거나 노래를 녹음하고 효과를 넣는 앱을 골랐습니다. 소셜 노래방과 즉시 재생 전용 녹음기는 제외했습니다. 다운로드 100만 회 이상인 앱 5개를 비교했습니다. 숫자는 Play가 표시한 누적 다운로드 하한입니다. 스토어 전체 순위나 활성 사용자 수는 알 수 없습니다.

| Google Play 앱 | 다운로드 | 조사한 APK와 버전 코드 | 확인한 CPU | 기본 APK / CPU APK의 SHA-256 앞 16자리 |
| --- | ---: | --- | --- | --- |
| [Mic To Speaker: Karaoke Mic](https://play.google.com/store/apps/details?id=com.anhhoa.speakerfrommic&hl=en&gl=US) | 500만 이상 | [4.9.1 (78)](https://apkpure.com/mic-to-speaker-karaoke-mic/com.anhhoa.speakerfrommic/download) | armeabi-v7a | `101b79cac69d1331` / `891f08d7aa1828e5` |
| [Live Mic to Bluetooth Speaker](https://play.google.com/store/apps/details?id=com.agbtechnologies.live.microphone.to.bluetooth.speaker&hl=en&gl=US) | 500만 이상 | [4.0.1 (37)](https://apkpure.com/live-mic-to-bluetooth-speaker/com.agbtechnologies.live.microphone.to.bluetooth.speaker/download) | arm64-v8a | `026fb4ddd4d133d8` / `9a921ac48996f0fd` |
| [Live Mic Karaoke](https://play.google.com/store/apps/details?id=com.esharp.livemickaraoke&hl=en&gl=US) | 100만 이상 | [2.1.10 (34)](https://apkpure.net/live-mic-karaoke/com.esharp.livemickaraoke/download) | armeabi-v7a | `167b2f7056652a78` / `72fbf86333d0f6b3` |
| [Mic to Speaker Bluetooth Mic](https://play.google.com/store/apps/details?id=com.gcl.mictospeaker.bluetoothspeaker.volumebooster&hl=en&gl=US) | 100만 이상 | [3.1.6 (36)](https://apkpure.com/mic-to-speaker-bluetooth-mic/com.gcl.mictospeaker.bluetoothspeaker.volumebooster/download) | arm64-v8a | `86724a936a8b0aca` / `6999144457f52631` |
| [Pro Microphone](https://play.google.com/store/apps/details?id=com.musictopia.ProMicrophone&hl=en&gl=US) | 100만 이상 | [2.2.9 (128)](https://apkpure.com/pro-microphone/com.musictopia.ProMicrophone/download) | arm64-v8a | `15aefdaa83584e87` / `41904d9702698f65` |

아래 표에서는 앱 이름 대신 Play 패키지의 개발사 식별자를 씁니다. 대소문자는 패키지 이름을 따릅니다.

## 오디오 처리

| 앱 | 네이티브 라이브러리 수 | 마이크와 효과를 처리하는 근거 |
| --- | ---: | --- |
| anhhoa | 5 | `LivePassthroughRecorder`가 Android의 `AudioRecord`, `AudioTrack`, `Equalizer`, `PresetReverb`를 참조합니다. 네이티브 파일은 Crashlytics와 DataStore용입니다. |
| agbtechnologies | 1 | `MicService`에서 `AudioRecord`, `AudioTrack`, 에코 제거, 자동 게인, 노이즈 억제, EQ를 참조합니다. 네이티브 파일은 AppLovin 오류 보고용입니다. |
| esharp | 12 | Flutter 앱입니다. `liblivemickaraoke.so`에서 Oboe의 `AudioStreamAAudio`와 Superpowered 심볼, `libOpenSLES.so` 의존성을 확인했습니다. `libaaudio.so`는 문자열로 확인했습니다. FFmpeg와 `libfftw3.so`도 포함합니다. |
| gcl | 15 | `LivMicActivity`와 `VoiceEffectService`가 `AudioRecord`, `AudioTrack`을 참조합니다. `EqualizerActivity`에서 저음과 음량을 조절합니다. Amplituda와 FFmpeg 계열 파일을 포함합니다. |
| musictopia | 14 | `libMADEngine.so`가 `libOpenSLES.so`에 연결되고 `slCreateEngine`을 가져옵니다. Superpowered의 녹음, EQ, 압축 심볼과 `MADEchoEffect`, `MADReverbEffect` 클래스를 확인했습니다. FFmpegKit과 LAME도 포함합니다. |

총 47개 파일에서 Oboe 또는 AAudio의 흔적을 찾은 앱은 1개, OpenSL ES에 직접 연결된 앱은 2개입니다. 기기에서 선택하는 경로와 지연 시간은 측정하지 않았습니다. 에코 제거 기능은 노래에 잔향을 더하는 기능과 구분했습니다.

## 광고, 분석과 권한

5개 모두 `RECORD_AUDIO`, `FOREGROUND_SERVICE`, `INTERNET`, `ACCESS_NETWORK_STATE`, `WAKE_LOCK`, `AD_ID`와 Play 결제 권한을 선언했습니다. 권한 수는 기본 APK의 `uses-permission` 이름을 중복 없이 셌습니다. SDK가 추가한 권한과 이전 Android 버전용 권한도 포함합니다.

| 앱 | 주요 광고 SDK | 분석과 오류 보고 | 권한 수 | 별도로 확인한 권한 |
| --- | --- | --- | ---: | --- |
| anhhoa | Google Mobile Ads 25.5.0 | Firebase Analytics 23.0.0, Crashlytics | 20 | 마이크 포그라운드 서비스, 알림, Bluetooth 연결, 오디오 설정, 다른 앱 위에 표시 |
| agbtechnologies | Google Mobile Ads 24.4.0, AppLovin, Meta, Yandex | Firebase Analytics 21.1.1, Crashlytics, AppMetrica | 20 | 마이크 포그라운드 서비스, 알림, Bluetooth, 진동 |
| esharp | Google Mobile Ads 25.2.0, AppLovin, Meta, InMobi, Unity Ads, ironSource | Firebase Analytics 22.5.0 | 24 | 마이크 포그라운드 서비스, 오디오 설정, 오디오와 사진 및 동영상 읽기, 정확한 위치, Wi-Fi 상태 변경. `POST_NOTIFICATIONS` 선언은 없습니다. |
| gcl | Google Mobile Ads 25.3.0, AppLovin, Meta, Pangle, MBridge | Firebase Analytics 23.2.0, Crashlytics | 27 | 미디어 재생 포그라운드 서비스, 알림, Bluetooth 연결 및 광고, 오디오 읽기, 카메라 |
| musictopia | Google Mobile Ads와 위 표의 광고 네트워크는 확인하지 못했습니다. 결제 화면이 있습니다. | Amplitude, Mixpanel | 14 | 알림, 부팅 완료 수신, 오디오 설정, 오디오 읽기 |

## 화면과 재방문 기능

| 앱 | 진입 화면과 주요 화면 | 공유 | 리뷰 요청 | 알림 |
| --- | --- | --- | --- | --- |
| anhhoa | 환영 화면에서 시작합니다. 사용 안내, 마이크, 녹음 목록, 재생, 설정, 유료 화면이 있습니다. | 파일 행과 재생 화면에 각각 공유 버튼이 있습니다. `FileUtils`에서 오디오 파일을 전달합니다. | `ReviewPolicy`와 `ReviewPrompter`가 있습니다. Play 리뷰 요청과 실행 호출을 확인했습니다. | `RecordingService`와 `NotificationHelper`에서 녹음 서비스 알림을 확인했습니다. |
| agbtechnologies | 시작 화면, 마이크, 음량과 EQ 조절, 유료 기능, 설정이 있습니다. | 설정에 앱 공유 항목이 있습니다. 녹음 파일 공유는 확인하지 못했습니다. | 별점 대화상자와 `RateUsPreference`, Play Review 2.0.1을 포함합니다. | `MicService` 알림과 Firebase Cloud Messaging을 받는 `PHMessagingService`가 있습니다. |
| esharp | Flutter의 `MainActivity`에서 시작합니다. Play 설명에는 마이크, 반주 선택, 녹음 목록, 설정이 있습니다. | `SharePlusPlugin`과 파일 제공자를 확인했습니다. Play 설명에 녹음한 MP3와 WAV 공유가 있습니다. | Play Review SDK와 전용 요청 화면은 확인하지 못했습니다. | `CoreService`에서 포그라운드 알림을 확인했습니다. |
| gcl | 시작 화면, 사용 안내, 라이브 마이크, 효과, EQ, 녹음 목록, 플레이어가 있습니다. | `audio_menu`에 공유, 이름 변경, 삭제가 있습니다. 실제 파일 전송은 확인하지 못했습니다. | `rate_us` 항목과 Play Review 2.0.2를 포함합니다. | `MyFirebaseMessagingService`와 음성 효과 서비스 알림이 있습니다. |
| musictopia | 메인 메뉴, 녹음, 목록, 편집, EQ, 루퍼, 메트로놈, 설정이 있습니다. | 목록과 편집 화면에 공유가 있습니다. `RecordsFragment`에서 오디오 파일을 전달합니다. | 설정에 별점 버튼이 있습니다. `RateUsManager`에서 Play 리뷰 요청과 실행 호출을 확인했습니다. | `AlarmScheduler`, `ShowReceiver`, `ReplanReceiver`와 하루 알림 횟수를 제한하는 클래스가 있습니다. |

리뷰 호출은 앱 쪽 클래스에서 `requestReviewFlow`와 `launchReviewFlow`를 모두 참조할 때만 확인한 것으로 셌습니다. 리뷰 창이 실제로 떴는지, 녹음 직후 공유를 제안하는지, 푸시를 언제 보내는지는 알 수 없습니다. 녹음 상태 알림은 재방문을 유도하는 알림으로 세지 않았습니다.

## 확인 방법과 한계

Play에서 앱 이름과 다운로드 수를 확인하고 APKPure에서 같은 패키지의 공개 배포본을 받았습니다. `apksigner verify`로 기본 APK와 CPU별 APK 10개의 서명을 검증했습니다. 앱마다 패키지 이름, 버전 코드, 서명 인증서가 두 파일에서 일치했습니다. Play가 직접 배포한 파일과 같은지는 확인하지 못했습니다.

[Apktool 3.0.3](https://github.com/iBotPeaches/Apktool/releases/tag/v3.0.3)으로 매니페스트를 읽고 `aapt2`로 화면과 메뉴의 리소스 ID를 확인했습니다. [JADX 1.5.7](https://github.com/skylot/jadx/releases/tag/v1.5.7)로 클래스와 API 참조를 확인했습니다. SDK 버전은 APK의 패키지 메타데이터에서 읽었습니다. CPU별 라이브러리는 `llvm-readelf`로 의존성과 심볼을 확인했습니다. 앱은 설치하거나 실행하지 않았습니다. 난독화 또는 동적 로딩으로 확인하지 못한 기능이 있을 수 있습니다.
