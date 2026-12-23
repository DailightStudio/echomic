# echomic 스토어 메모

등록정보 원본은 `store/listing.json` 이다(두 스토어 공용). 여기엔 콘솔에서 손으로 답한 항목만 적는다.

## 개인정보처리방침
URL: https://dailightstudio.github.io/echomic/privacy.html (docs/privacy.html)
에코마이크(Dailight Studio)는 마이크 소리를 휴대폰 안에서 실시간으로 처리해 바로 재생하며,
사용자가 녹음 버튼을 누른 경우에만 기기 안에 저장하고 외부로 전송하지 않습니다. 가져온 반주(MR)와
"파일에 에코 넣기"의 파일도 기기 안에서만 처리·저장합니다. 앱이 직접 수집하는 개인정보는 없고,
광고(배너·전면·보상형)를 위해 Google 모바일 광고 SDK(AdMob)가 기기 식별자·대략적 위치·광고 노출 기록을 처리합니다.
iOS 는 ATT 를 묻지 않고 비맞춤 광고만 요청합니다. 문의: wjs9280@gmail.com

## Play 데이터 보안 답변 (1.0.1 부터 AdMob 포함, 콘솔 10-01 수정·10-03 확인: 광고 예, 광고 ID 예 용도 광고·분석)
- 데이터 수집: 있음 (기기 또는 기타 ID, 대략적 위치, 앱 상호작용·진단 — Google 광고 SDK가 수집) / 공유: 있음 (Google)
- 용도: 광고 또는 마케팅, 분석. 암호화 전송, 삭제 요청은 광고 ID 재설정으로 안내
- 마이크 권한: 기기 내 실시간 처리 전용, 저장·전송 없음

## App Store 개인정보 라벨 (1.0.1 부터 AdMob 포함)
- 식별자(기기 ID), 사용 데이터(광고 데이터), 진단, 대략적 위치 → 제3자 광고, 사용자와 연결되지 않음, 추적에 사용 안 함(ATT 없음, 비맞춤 광고)
- ASC 콘솔 10-01 게시·10-03 확인: 대략적 위치·기기 ID·광고 데이터(타사 광고), 제품 상호작용(타사 광고·분석), 충돌·실적·기타 진단(분석), 전부 사용자와 연결 안 됨, 추적 없음

## 콘텐츠 등급
전체이용가 (사용자 생성 콘텐츠 공유 없음, 폭력·성적 내용 없음)

## 준비된 파일
- Play 아이콘 512: assets/icon/play_icon_512.png
- 원본 1024: assets/icon/icon_1024.png
- App Store 6.9형 스크린샷: assets/screenshots/iphone69_home.png (1320x2868, CI 시뮬레이터 캡처)

## 1.0.3 부터 Firebase Analytics (프로젝트 echomic-dailight, GA 속성 560635676)
- 이벤트: SDK 자동(first_open, session_start, user_engagement, app_remove) + echo_start, echo_stop, start_failed, preset_select (lib/analytics.dart)
- Play 데이터 보안: 기존 답변(기기 ID, 대략적 위치, 앱 상호작용, 진단 / 용도 분석 포함)으로 덮임 — 변경 없음
- ASC 라벨: 기기 ID 용도에 '분석' 추가 필요(1.0.3 제출 전), 사용자와 연결 안 됨, 추적 없음

## 1.0.4 녹음 + 오토튠
- 출시 노트: 효과가 들어간 내 목소리 녹음(목록에서 재생, 공유, 이름 바꾸기, 삭제), 누르는 동안만 켜지는 오토튠 패드
- 녹음 파일은 기기 안 앱 전용 폴더에만 저장되고 서버로 안 감 → Play 데이터 보안 / ASC 개인정보 라벨 변경 없음으로 판단(사장님이 콘솔에서 확인)
- 이벤트 추가: record_start, record_stop, autotune_hold

## 1.0.7 광고 제거 구매 + 음정 표시 (예정)
- 인앱 상품: `remove_ads` 비소모성 1회 구매, ₩3,300 / $2.99, 복원 버튼은 같은 시트
- 이벤트 추가: iap_shown, iap_start, iap_success, iap_cancel, iap_fail, iap_restore (lib/analytics.dart)
- Play 데이터 보안: '금융 정보 > 구매 기록' 수집(분석), 공유 없음 — 콘솔 반영 필요
- ASC 라벨: '구매 > 구매 기록' 분석, 사용자와 연결 안 됨, 추적 없음 — 콘솔 반영 필요
- 개인정보처리방침: 광고 제거 결제는 Google Play / Apple 이 처리, 앱은 결제 정보를 받지 않음 (docs/privacy.html)
- 음정 표시는 기기 안에서만 계산, 저장·전송 없음 → 라벨 변경 없음

## 1.0.9 프리미엄 + 보상형 광고 + MR + 파일에 에코 넣기 (예정)
- 텍스트 원본: docs/privacy.html, store/listing.json(설명·출시 노트·심사 메모), store/iap.json(프리미엄). 모두 이 커밋에서 갱신
- 프리미엄: 기존 `remove_ads`(비소모성 1회 구매, ₩3,300)를 스토어 표시명만 "프리미엄"으로 바꿔 재사용. 코드의 productId 는 그대로. 가격은 사장님이 콘솔에서 확정(iap.json krw 는 현재 값 유지)
- 포함: 광고 제거, 에코 스타일 3종(빈티지·터널·우주), 에코 음색 조절, 파일에 에코 넣기 10분까지(무료 60초), MR 이 들어간 녹음 60초 넘게 저장(무료는 처음 60초까지, MR 을 틀고 노래하는 것 자체는 무료·무제한). 구독 아님
- 보상형 광고: 광고 시청 시 프리미엄 기능(광고 제거 제외) 15분. 구매자에게는 제안하지 않음. AdMob 보상형 광고 단위 echomic_rewarded_trial(리워드 15 minutes)을 12-21 Android·iOS 둘 다 만들어 lib/ads.dart 에 넣음
- MR 가져오기: 파일 선택, 공유·열기, 기기 음악 목록. 가져온 파일은 앱 전용 폴더에만 복사, 전송 없음. 권한: Android READ_MEDIA_AUDIO(Android 12 이하는 READ_EXTERNAL_STORAGE, 음악 목록을 열 때만 요청), iOS NSAppleMusicUsageDescription("내 기기 음악 라이브러리에서 반주(MR)로 쓸 곡을 골라 가져오기 위해 접근합니다.", ios/Runner/Info.plist)
- iOS MR 은 기기 확인 전까지 릴리스 빌드에서 숨김. iOS 제출 시점에 MR 이 켜져 있지 않으면 ios 설명·출시 노트·심사 메모에서 MR 문장을 빼고 제출할 것(listing.json 은 두 스토어 공용이라 Android 기준으로 MR 을 적었음)
- 12-23: iOS 1.0.9 는 MR 문장을 뺀 글과 MR 없는 스크린샷(assets/screenshots/raw/ios)으로 등록. 앱스토어 상품 이름은 승인된 뒤라 API 로 못 바꿔 "광고 제거" 그대로(409 UNMODIFIABLE). iOS 글 원본은 store/listing_ios.json(MR 을 켜면 지우고 listing.json 으로 합칠 것). 12-23 21:57 빌드 287 심사 제출
- MR 녹음 무료 상한(12-21 사장님 결정): 프리미엄(체험 포함)이 없으면 MR 이 재생된 녹음은 60초에서 멈추고 그때까지 저장, 안내 + 프리미엄 버튼. 상한에 걸린 횟수는 record_stop reason mr_free_cap 으로 센다(premium_gate {feature: mr_rec} 은 안내의 프리미엄 버튼을 누를 때만 기록 = 게이트를 연 횟수). iOS MR 이 꺼진 채 제출하면 이 문장도 ios 설명·심사 메모에서 뺄 것(앱 안 프리미엄 시트도 MR 이 없는 기기에서는 이 항목을 숨김)
- 파일에 에코 넣기: 고른 파일은 기기 안에서만 처리, 결과는 녹음 목록에 echo_ 접두로 저장, 임시 파일은 완료·취소 시 삭제
- 저장 공간 부족: 녹음·파일 에코 모두 원인을 안내하고 `save_fail {source, reason}` 기록
- 이벤트 추가: save_fail, pitch_score, mr_import, mr_play, file_echo, rewarded_offer, rewarded_shown, rewarded_earned, rewarded_fail, premium_gate (기존 iap_* 는 그대로)
- Play 데이터 보안: 변경 없음으로 판단 — 수집 항목(기기 ID, 대략적 위치, 앱 상호작용, 진단, 구매 기록)이 이미 선언된 범위이고 보상형 광고도 같은 AdMob SDK. 파일·MR·점수는 기기 밖으로 나가지 않음. READ_MEDIA_AUDIO 는 오디오 권한이라 사진·동영상 권한 선언 대상이 아니지만 콘솔 권한 선언 화면에서 확인 필요
- ASC 라벨: 변경 없음으로 판단(제품 상호작용·구매는 이미 분석 용도로 선언, 사용자와 연결 안 됨, 추적 없음). Apple 심사 메모에 미디어 라이브러리 권한 사용처 기재
- 버전 표기: listing.json 의 version 은 pubspec 올릴 때(1.0.9) 함께 바꿀 것 — 지금은 1.0.7 그대로
