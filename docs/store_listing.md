# echomic 스토어 메모

등록정보 원본은 `store/listing.json` 이다(두 스토어 공용). 여기엔 콘솔에서 손으로 답한 항목만 적는다.

## 개인정보처리방침
URL: https://dailightstudio.github.io/echomic/privacy.html (docs/privacy.html)
에코마이크(Dailight Studio)는 마이크 소리를 휴대폰 안에서 실시간으로 처리해 바로 재생할 뿐,
녹음하거나 저장하거나 외부로 전송하지 않습니다. 앱이 직접 수집하는 개인정보는 없고,
하단 광고를 위해 Google 모바일 광고 SDK(AdMob)가 기기 식별자·대략적 위치·광고 노출 기록을 처리합니다.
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
