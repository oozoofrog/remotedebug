# RemoteDebug

[English](README.md)

RemoteDebug는 Mac의 Debug(개발 서명) 빌드를 Tailscale을 거쳐 iPhone으로 보낸다. Mac 앱이 빌드를 검사해 게시하면, 페어링한 iPhone 앱이 목록을 받아 iOS 설치기로 설치한다. 두 앱 모두 [Swiftail](https://github.com/oozoofrog/Swiftail) 노드(Tailscale 노드의 Swift 구현)를 내장하고, 허용한 기기만 접근할 수 있으며, 개발 서명 Debug 빌드만 게시한다. Debug 구성은 빌드 폴더 이름(`Debug-iphoneos`)이나 앱 안의 `*.debug.dylib`로 확인하고, 둘 다 없으면 대화상자에서 직접 확인해야 게시한다.

`docs/`의 자세한 문서는 한국어로 쓰여 있다.

RemoteDebug는 무료다. 개발을 이어 가는 데 보탬을 주려면 [GitHub Sponsors](https://github.com/sponsors/oozoofrog)로 후원할 수 있다.

## 에이전트를 위한 안내

### 에이전트에서 RemoteDebug 쓰기

Mac 앱의 **에이전트에 설치…**는 Claude Code와 Codex에 MCP 서버 `remotedebug`와 스킬을 설치한다. MCP 서버는 같은 Mac 앱 실행 파일을 `--mcp`로 띄운 것이고, 명령은 실행 중인 앱에 넘긴다.

| 도구 | 하는 일 |
| --- | --- |
| `remotedebug_status` | 공유 중인지, 설치 페이지 주소, 연결한 프로젝트와 프로젝트마다 가장 최근에 게시한 버전·빌드 번호 |
| `remotedebug_schemes` | Xcode 프로젝트(`project_path`)를 연결하고 스킴 목록을 돌려준다 |
| `remotedebug_feedback_setup` | 앱에 크래시·피드백 보내기를 붙일 때 넣을 코드(이 Mac의 주소와 프로젝트 공개키 포함)와 할 일. `project_path`, 선택 `email` |
| `remotedebug_update_setup` | 앱의 Debug 빌드에서 자신의 업데이트 정보를 확인하고 RemoteDebug 앱으로 설치하는 라이브러리(`RemoteDebugUpdate`)를 붙일 때 넣을 코드와 할 일. `project_path` |
| `remotedebug_build` | `project_path`(선택 `scheme`)를 Debug 기기용으로 빌드해 게시한다. 선택 `release_notes`(이번 빌드에서 바뀐 것)는 iPhone 앱의 빌드 줄과 설치 페이지에 보인다. 빌드가 끝날 때까지 기다린다. 응답의 `report.notes`에 점검 사항이 온다: 실행 파일이 바뀌었는데 그대로인 버전, 낮아진 빌드 번호, 곧 만료되는 프로필, 꺼진 공유 |
| `remotedebug_pairing_code` | 앱이 아직 없는 iPhone·iPad용 5분짜리 페어링 코드를 연다. 코드와 설치 페이지 링크(`installPage`)를 돌려준다 |
| `remotedebug_pairing_offer` | RemoteDebug 앱이 이미 설치돼 있고 같은 tailnet에 연결된 iPhone·iPad용 5분짜리 키 없는 페어링 링크를 연다. Tailscale 인증 키를 만들지도 싣지도 않으며, Mac 앱이나 대리 승인이 허용된 기존 기기에서 6자리 확인 숫자를 대조해 사람이 직접 허용해야 한다 |
| `remotedebug_pair_requests` | 허용을 기다리는 페어링 요청(기기 이름, tailnet 노드 이름, 로그인, 만료 시각. 확인 숫자는 포함하지 않는다) |
| `remotedebug_pair_decide` | 요청을 거부한다(`request_id`). 허용은 할 수 없다: 허용은 Mac 앱 화면이나 대리 승인이 허용된 기존 기기에서만 한다 |
| `remotedebug_device_logs` | iPhone 앱이 보낸 진단 로그(앱 시작, VPN, 페어링, 빌드 목록, 설치, 업데이트) |
| `remotedebug_import_diagnostics` | 메일에서 받은 `.afdiag`를 Mac 앱에서 연다. `file_path`에 파일의 절대 경로를 준다. 반환된 `id`로 `remotedebug_crash_logs`에서 원문을 읽는다. |
| `remotedebug_crash_logs` | iPhone이 보낸 크래시 기록과 피드백의 목록과 원문. `id`와 `handled`를 주면 문의를 처리했다고 표시하고, 그날부터 90일 뒤에 기록과 첨부를 지운다 |
| `remotedebug_push_file`, `remotedebug_push_link` | 페어링한 iPhone에 파일(`file_path`)이나 링크(`url`, 선택 `title`)를 보낸다. 선택 `project`(연결한 프로젝트의 이름이나 `.xcodeproj`·`.xcworkspace` 경로)를 주면 그 프로젝트 구역에, 비우면 공통 구역에 넣는다 |
| `remotedebug_files` | 보낸 목록을 구역과 함께 본다. 선택 `project`로 한 구역만 본다 |
| `remotedebug_review_request` | 초안 묶음(동영상, 오디오, 이미지·썸네일, `.vtt` 자막, 문서·PDF·Markdown·JSON·코드, 로컬 HTML·정적 웹 번들, 일반 파일, `summary`, `metadata`, `checklist`, `option_groups`, 선택 `review_url`)을 Mac·iPhone **검토** 탭에 올리고 알림을 보낸다. 사용자가 Mac 또는 iPhone에서 체크리스트·후보 선택·주석과 함께 초안을 동기화하며 승인, 수정 요청, 보류로 답하면 `callback_url`(이 Mac의 루프백 주소만)과 `decision_file`로 온다. 답을 정하는 도구는 없다 |
| `remotedebug_reviews`, `remotedebug_review_withdraw`, `remotedebug_review_redeliver` | 검토 목록과 답(`id`, `state`, `source_bot`), 철회, 마지막 답을 웹훅으로 다시 보내기 |

MCP가 없으면 `~/Library/Application Support/RemoteDebug/agent/rd`로 같은 명령을 쓴다(`rd status`, `rd build <프로젝트> [스킴] [업데이트 내역|내역 파일]`, `rd pair`, `rd pair-app`, `rd requests`, `rd deny <id>`, `rd push <파일> [프로젝트]`, `rd link <주소> [이름] [프로젝트]`, `rd files [프로젝트]`).

에이전트가 지킬 것:

- Mac은 게시까지만 한다. 설치는 사람이 iPhone에서 **설치**를 누른다.
- 페어링 요청의 허용은 Mac 앱 화면이나 Mac의 **기기** 화면에서 **페어링 대리 승인**을 켠 기존 기기에서만 한다. 에이전트는 대기 중인 요청을 보고 거부할 수 있으며 확인 숫자는 받지 않는다. 사람이 방금 페어링을 요청했다고 말하면, 노드 이름(앱 제안은 6자리 확인 숫자까지)이 맞는지 확인한 뒤 Mac 앱이나 대리 승인 기기에서 허용하라고 안내한다(RemoteDebug 앱은 `rd-phone-<8자>`).
- 페어링 코드와 Tailscale 키는 비밀이다. 에이전트 응답에는 Tailscale 인증 키를 넣지 않는다: `remotedebug_pairing_offer`(`rd pair-app`)는 대상 기기가 이미 같은 tailnet에 있을 때 쓰는 키 없는 링크를 돌려주고, `remotedebug_pairing_code`(`rd pair`)로 받은 링크 역시 기기에서 Tailscale 로그인이 필요하다.
- iPhone에서 무언가 실패하면 먼저 `remotedebug_device_logs`를 본다.

### 이 저장소에서 작업하기

- `main` 병합부터 배포 확인까지는 [배포 절차](docs/release.md)를 따른다.

- 요구 사항: Apple silicon Mac, Xcode. 먼저 빌드할 것은 없다. `RemoteDebug.xcodeproj`가 저장소에 있고 대상과 빌드 설정은 Xcode에서 고친다. SwiftPM과 Xcode가 [Swiftail](https://github.com/oozoofrog/Swiftail)(BSD-3-Clause)을 공개 저장소의 고정한 리비전으로 받으므로 처음 빌드할 때는 인터넷이 필요하다. 리비전은 `RemoteDebug.xcodeproj/project.pbxproj`의 패키지 참조와 `Packages/SwiftailHost/Package.swift` 두 곳에 있고 함께 바꾼다.
- 로컬 Swiftail 체크아웃으로 빌드하려면 SwiftPM 명령에 `SWIFTAIL_PATH=<체크아웃 경로>`를 준다(폴더 이름은 `Swiftail`이어야 한다). Xcode에서는 이 저장소 옆의 `../Swiftail` 폴더를 프로젝트 탐색기에 끌어 놓는다. 같은 이름의 원격 패키지를 로컬 사본이 덮어쓴다. 그 변경은 커밋하지 않는다.
- 시험 링크 빌드(`remotedebug://test?…` 주소 같은 시험 전용 도구를 넣는다. 배포하지 않는다): `Config/Signing.local.xcconfig`에 `RD_EXTRA_SWIFT_CONDITIONS = RD_TEST_LINKS`를 넣는다. `RemoteDebugPhone`, `RemoteDebugTunnel`, `RemoteDebugVPNTunnel`에 컴파일 조건 `RD_TEST_LINKS`가 더해지고, 기본값(빈 값)에서는 빌드가 달라지지 않는다.
- 시험: `swift test --package-path Packages/PhoneClient`, `swift test --package-path Packages/RemoteDebugKit`, `swift test --package-path Packages/SwiftailHost`, `swift test --package-path Packages/WebPage`, `RD_TEST_TMPDIR=<쓰기 가능한 폴더> swift test --package-path Packages/MacHost`. 나머지는 [설정 문서](docs/setup.md#명령줄-빌드와-시험)에 있다.
- `README.md`, `README.ko.md`, `docs/`를 고친 뒤에는 `scripts/check-docs.sh`가 통과해야 한다.
- 화면 문구를 바꾸면 `scripts/sync-strings.sh`로 `Localization/Localizable.xcstrings`의 키를 맞추고 `python3 -I scripts/check_strings.py`로 번역을 확인한다([현지화](docs/architecture.md#현지화)).
- 문서가 서로 다르면 `docs/tunnel.md`, `docs/protocol-addenda.md`, `docs/protocol.md` 순서로 따른다(아래 자세히).
- iPhone 번들 ID는 `Config/Signing.xcconfig`의 `RD_BUNDLE_PREFIX`로 시작한다. 터널 확장 ID는 늘 앱 ID에 `.Tunnel`을 붙인 값이다.

## 하는 일

- **빌드와 게시**: 프로젝트 폴더나 `.xcodeproj`, `.xcworkspace`를 Mac 창이나 Dock 아이콘에 끌어 놓으면 스킴을 읽고 `xcodebuild`로 Debug 기기용 빌드를 만들어 게시한다. 연결한 프로젝트는 목록에 남고, Xcode에서 기기용 Debug로 빌드할 때마다 결과를 자동으로 가져온다. 창을 닫아도 메뉴 막대에 남는다.
- **빌드 삭제**: Mac의 **앱** 화면에서 최신 빌드는 **더 보기 → 빌드 삭제…**, 이전 빌드는 해당 행의 **빌드 삭제…**로 삭제한다. Mac의 배포용 IPA를 제거하고 해당 빌드의 설치 세션을 종료한다. 원본 파일, 프로젝트 연결, iPhone에 설치한 앱은 유지된다.
- **iPhone에 설치**: iPhone 앱이 게시된 빌드를 앱별로 묶어 아이콘과 함께 보여 주고 설치한다. 다른 앱의 무선 설치는 실제 iPhone에서 확인했다.
- **iPhone 앱 자체 설치**: Mac의 **iPhone 앱 설치…**가 이 저장소의 iPhone 앱을 사용자의 서명 팀으로 빌드해 케이블로 연결한 iPhone에 설치한다([설정 문서](docs/setup.md#mac-앱으로-iphone-앱-설치)).
- **iPhone 앱 업데이트**: RemoteDebug 앱은 자기 VPN으로는 스스로 업데이트하지 못한다. 설치 중에 iOS가 터널을 멈추기 때문이다. 대신 Mac이 공식 Tailscale 앱을 거치는 업데이트 페이지를 내준다([설정 문서](docs/setup.md#iphone-앱-업데이트)).
- **페어링과 iPad 지원**: Mac 앱의 QR을 찍거나 iOS·iPadOS 앱에서 페어링 링크를 붙여넣고, Mac 앱이나 대리 승인이 허용된 기존 기기(Mac **기기** 화면의 **페어링 대리 승인**, 기본 꺼짐)에서 허용한다. 대리 승인이 허용된 신뢰 기기(iPhone·iPad)는 **새 기기 초대**에서 키 없는 페어링 QR(`POST /v1/pair-offers`)을 열어 요청 도착을 실시간으로 볼 수 있고, 요청을 허용할 때는 Face ID·Touch ID·기기 암호로 본인 확인을 한다. 에이전트도 같은 tailnet에 있는 기기용 5분짜리 키 없는 앱 페어링 링크를 `remotedebug_pairing_offer`(`rd pair-app`)로 열 수 있다. 선택 기능으로 Tailscale OAuth 클라이언트를 넣으면 Mac QR에 1회용 Tailscale 키가 들어가 기기가 로그인 없이 연결된다([설정 문서](docs/setup.md#qr-한-번으로-연결tailscale-oauth-클라이언트)). 기기가 Mac과 다른 tailnet에 로그인했으면 앱이 알려 주고 **다른 계정으로 로그인**을 제안한다([설정 문서](docs/setup.md#mac과-다른-계정으로-로그인했을-때)). 자기 웹 도메인이 있으면 페어링 링크를 `remotedebug://pair` 대신 `https://` 연결 도메인(universal link)으로 내서 키가 든 링크도 복사할 수 있다([설정 문서](docs/setup.md#페어링-링크를-웹-주소로연결-도메인)). iOS 앱(`RemoteDebugPhone`, `RemoteDebugVPN`, `RemoteDebugWidgets`)은 iPhone·iPad 유니버설 빌드로, iPad에서는 네 방향 회전과 넓은 화면 2단 분할 배치를 지원한다([보충 규칙 V](docs/protocol-addenda.md#v-키-없는-에이전트-페어링-대리-승인-네이티브-ipad-지원)).
- **같은 Tailscale 계정이면 페어링 없이 연결**(기본 꺼짐): Mac 앱 설정 > **고급**에서 **같은 Tailscale 계정의 기기는 페어링 없이 연결**을 켜면, RemoteDebug 앱이 Mac과 같은 Tailscale 사용자 계정으로 로그인한 iPhone·iPad에 그 Mac이 목록으로 나오고 한 번 눌러 연결한다. QR, 코드, 승인이 없다. Mac **기기** 화면에서 제거한 기기는 다시 페어링해야 한다. 다른 계정과 태그 노드는 지금처럼 페어링한다([설정 문서](docs/setup.md#같은-tailscale-계정이면-페어링-없이-연결), [보충 규칙 W](docs/protocol-addenda.md#w-같은-tailscale-계정-기기의-페어링-없는-연결-2-3-5)).
- **파일과 링크**: Mac의 **보낸 파일** 화면에 파일을 끌어 놓거나 에이전트가 보내면, iPhone이 백그라운드에서 받아 파일 앱이나 공유 시트로 넘긴다. 연결한 프로젝트마다 구역을 나눠 보낼 수 있고(나머지는 공통 구역), 두 앱 모두 구역별로 보여 준다([설정 문서](docs/setup.md#mac에서-iphone으로-파일-보내기)).
- **진단 로그**: iPhone 앱이 로그를 쌓아 Mac에 보내고, Mac의 **iPhone 로그** 화면에서 본다.
- **크래시 기록**: iPhone 앱이 비정상 종료되면 다음 실행 때 기록을 Mac에 보낸다. 다른 앱의 기록은 iPhone 설정 > 개인정보 보호 및 보안 > 분석 및 향상 > 분석 데이터에서 열어 공유로 RemoteDebug에 넘긴다. iPhone 앱의 설정과 Mac의 **크래시** 화면에서 보고 공유한다.
- **설치된 버전**: iPhone 빌드 목록에 그 앱이 지금 어떤 버전으로 설치돼 있는지 보인다(iOS 비공개 API를 써서 읽지 못하는 기기에서는 보이지 않는다).
- **iPhone 앱 없이 설치**: Mac은 `https://<Mac의 FQDN>/`에서 설치 웹 페이지도 내준다. 공식 Tailscale 앱을 켠 iPhone이 Safari로 열어 페어링 코드를 넣고, Mac에서 허용받은 뒤 설치한다. 실제 iPhone에서는 아직 열어 보지 않았다([설정 문서](docs/setup.md#iphone에서-앱-없이-설치웹-페이지)).
- **시작하기**: Mac 앱 화면의 **시작하기** 목록이 순서를 보여 준다. Tailscale 연결, 설치 주소 열기, iPhone 연결, 첫 빌드 게시.

## 빠른 시작

```sh
cp Config/Signing.local.xcconfig.example Config/Signing.local.xcconfig   # DEVELOPMENT_TEAM을 넣는다
open RemoteDebug.xcodeproj
```

1. 스킴 `RemoteDebugMac`을 Mac에서 실행하고 **공유 시작**을 누른다. 열리는 브라우저 창에서 Tailscale에 로그인한다. tailnet의 MagicDNS와 HTTPS 인증서가 켜져 있어야 한다.
2. iPhone을 케이블로 연결하고 **기기** 화면의 **iPhone 앱 설치…**를 쓰거나, Xcode에서 스킴 `RemoteDebugPhone`을 실행한다. VPN 권한 때문에 유료 Apple Developer Program 팀이 필요하다.
3. iPhone 앱에서 VPN을 한 번 켜고 Mac과 같은 Tailscale 계정으로 로그인한다. 그 뒤로는 Mac이 필요할 때 앱이 VPN을 스스로 켠다. Mac의 페어링 QR을 찍고 Mac에서 허용한다.
4. Xcode 프로젝트를 Mac 창에 끌어 놓는다. iPhone에서 **설치**를 누른다.

IPA 묶기 검사 스크립트(`scripts/check-ipa-roundtrip.sh`, `scripts/check-real-builds.sh`)는 `eyebuild` 명령을 부르므로, 없으면 [대체 스크립트](docs/setup.md#eyebuild가-없는-mac)를 먼저 만든다. tailnet 정책, 서명, 문제 해결은 [설정 문서](docs/setup.md)에 있다.

이전 빌드에서 업데이트할 때: Mac은 Tailscale에 다시 로그인하고 iPhone은 모두 다시 로그인한 뒤 다시 페어링해야 한다. 이전 로그인과 페어링은 이어받지 않는다([자세히](docs/setup.md#이전-버전에서-업데이트한-뒤)).

## VPN: 자동 켜기·끄기와 직접·중계 경로

Mac과 iPhone 사이의 통신은 tailnet을 지나고, iPhone에서는 그것이 VPN이다. 두 기기가 같은 네트워크에 있고 아래의 [직접 연결](#같은-네트워크-직접-연결vpn-없이)이 되면 VPN 없이 주고받는다. tailnet에서도 두 기기가 같은 네트워크에 있으면 Tailscale이 중계 서버를 거치지 않고 직접 연결한다.

- **자동 켜기**: 앱이 Mac을 필요로 할 때(빌드 목록 새로고침, 설치, 파일 받기, 로그·크래시·피드백 보내기, 링크로 시작한 페어링) VPN이 꺼져 있으면 이 앱의 VPN을 켜고 최대 15초 기다리며 "VPN 켜는 중…"을 보여 준다. 이 앱의 VPN 구성이 이미 있고 선택돼 있을 때만 그렇게 한다. iOS의 "VPN 구성 추가" 동의를 띄우지 않고, 선택된 다른 VPN을 바꾸지 않으며, 켜져 있는 다른 앱의 VPN을 이 앱의 것으로 바꾸지 않는다. 이 셋은 버튼을 눌러야 한다.
- **자동 끄기**: 앱이 스스로 켠 VPN은 설치(iOS 설치기를 기다리는 것 포함), 파일 전송, 보내기가 없는 채로 30초가 지나면 끈다. 사용자가 켠 VPN과 다른 앱의 VPN은 건드리지 않는다.
- **경로**: VPN 칸에 "연결됨 · 직접 연결(같은 네트워크)", "연결됨 · 직접 연결", "연결됨 · 중계 서버 경유" 가운데 하나가 나온다.
- **주문형 연결(선택, 기본 꺼짐)**: 설정의 "Mac에 연결할 때 VPN 자동으로 켜기(주문형)"를 켜면 페어링한 Mac 주소에 대한 iOS 주문형 연결 규칙을 저장한다. 켜 두면 VPN을 직접 꺼도 iOS가 다시 켠다.

## 같은 네트워크 직접 연결(VPN 없이)

Mac과 iPhone이 같은 Wi-Fi에 있으면 iPhone 앱이 VPN 없이 Mac과 직접 주고받는다. 빌드 목록, 파일 목록과 파일 받기, 로그·크래시·피드백 보내기가 해당한다. 직접 연결이 되지 않으면 위의 VPN 경로로 넘어가고 VPN은 앱이 스스로 켠다. 자세한 규칙은 [docs/protocol-addenda.md의 O절](docs/protocol-addenda.md#o-같은-네트워크-직접-연결)에 있다.

- **연결 방식**: Mac이 사설·링크 로컬 주소만 받는 HTTPS 포트를 하나 더 열고, Bonjour(`_remotedebug._tcp`)로 무작위 식별자만 광고한다. 광고에 Mac 이름과 tailnet 주소는 없다. iPhone은 tailnet으로 한 번 등록해 기기 토큰과 리스너의 공개 키 고정 값을 받는다. 그 뒤에는 `https://<Mac의 LAN IP>:<포트>`에 연결해 그 공개 키일 때만 받아들이고, 토큰은 TLS 1.3 안에서만 보낸다.
- **설치는 계속 VPN**: iOS 설치기(`itms-services`)는 시스템이 신뢰하는 인증서의 HTTPS 주소에서만 받는데, 그런 주소는 tailnet 이름뿐이다. 설치를 누르면 직접 연결 중이어도 VPN을 자동으로 켠다.
- **넘어가기**: 연결 오류가 나면 Mac을 한 번 다시 찾고, 그래도 안 되면 그 요청을 VPN으로 보내고 60초 동안 다시 찾지 않는다. 네트워크가 바뀌거나 앱이 다시 앞으로 오면 다시 찾는다. iOS의 로컬 네트워크 권한을 거절했으면 다시 묻지 않고 VPN 경로를 쓴다.
- **화면**: VPN 칸에 "직접 연결(같은 Wi-Fi, VPN 없이)"이 나온다. Mac 앱 설정 창(⌘,) **고급** 탭에 "같은 네트워크에서 직접 연결" 스위치(기본 켜짐)와 포트가 있고, **기기** 화면은 등록한 기기를 표시한다.
- **보안에서 달라지는 점**: 이전에는 tailnet 안에 있어야 닿았지만, 이제 같은 LAN의 누구나 직접 연결 포트의 TLS까지는 닿는다. API를 쓰려면 페어링한 기기의 토큰이 필요하고, 그 밖의 요청은 모두 `403`이다. 직접 연결 포트에는 페어링, 등록, 설치, 웹 페이지가 없다. Tailscale ACL은 직접 경로에 적용되지 않는다. 받아들일 수 없으면 Mac에서 스위치를 끈다.
- **한계**: 직접 경로로 받는 파일은 앱이 떠 있는 동안만 받는다(끊기면 이어 받는다). VPN 경로는 이전처럼 시스템 백그라운드 세션을 쓴다.

새 빌드가 게시되거나 Mac에서 보낸 파일·링크가 추가되면 iPhone 앱에 알림이 온다(APNs 개발 환경). Mac 앱 설정 창(⌘,) **알림** 탭의 **iPhone 알림**에 APNs 인증 키를 저장하고 iPhone 설정에서 **새 빌드·파일 알림**을 켠다. 알림을 아래로 당기면 **설치**, **링크 열기**, **받기** 버튼이 나와 앱을 거치지 않고 바로 실행한다. 알림 내용은 Apple 서버를 거친다. [설정 절차](docs/setup.md#iphone-알림새-빌드파일), [P절](docs/protocol-addenda.md#p-새-빌드파일-알림apns).

실기기에서 확인하지 않은 것: 로컬 네트워크 권한 창, ATS 아래에서 공개 키를 고정한 자체 서명 인증서에 연결되는지, 두 iPhone 앱이 Keychain으로 토큰을 함께 쓰는지, macOS 방화벽의 허용 창. 단위 시험과 Mac의 루프백 TLS 시험은 통과했다.

모두 실기기에서 확인하지 않았다. 단위 시험과 시뮬레이터 빌드만 통과했다. 규칙과 상태 필드는 [프로토콜 보충 N](docs/protocol-addenda.md#n-vpn-자동-켜기와-경로-표시)에 있다.

## iPhone 앱 두 개: RemoteDebug와 RD 업데이트

iPhone에는 앱을 두 개 설치한다. 둘 다 같은 VPN을 켤 수 있고, 같은 tailnet 기기로 보인다(App Group에 Tailscale 상태와 페어링한 Mac을 함께 둔다).

- **RemoteDebug**(스킴 `RemoteDebugPhone`): 다른 앱의 빌드 설치, 파일, 크래시·피드백. Mac 페어링도 여기서 한다. RemoteDebug 자신의 빌드는 목록에 나오지 않는다.
- **RD 업데이트**(스킴 `RemoteDebugVPN`): Mac에 게시된 RemoteDebug의 빌드만 보여 주고 설치한다. VPN 켜기·끄기와 로그인도 한다.

iOS는 VPN을 한 번에 하나만 켠다. 한 앱이 켜면 다른 앱의 것은 꺼지고, 기기 정보가 같아서 Mac 페어링은 그대로다. iOS는 앱을 설치하는 동안 그 앱과 그 앱의 VPN을 끝내므로, 각 앱은 상대 앱이 설치한다.

- RemoteDebug를 업데이트할 때: RD 업데이트를 열고 RemoteDebug 빌드의 **업데이트**를 누른다. VPN이 RD 업데이트의 것이 아니면 먼저 RD 업데이트로 옮긴 뒤 설치하고, 그 단계를 화면에 보여 준다. 새 빌드가 있으면 RemoteDebug의 빌드 목록 위에 안내와 **RD 업데이트 열기**가 나온다.
- RD 업데이트를 업데이트할 때: RemoteDebug의 "RD 업데이트 빌드" 칸에서 설치한다. RD 업데이트가 VPN을 켜 두었으면 RemoteDebug가 먼저 VPN을 넘겨받은 뒤 설치한다.
- RemoteDebug의 상태 한 줄(Mac 이름과 연결 상태)을 눌러 나오는 연결 화면에서 VPN을 RD 업데이트로 옮기거나 가져올 수도 있다. 버튼을 누르면 상대 앱이 열려 VPN을 켜고 돌아온다.
- 처음 설치할 때: 먼저 RemoteDebug에서 페어링한 뒤 "RD 업데이트 빌드" 칸에서 RD 업데이트를 설치한다. 두 앱은 App Group으로 Tailscale 로그인과 페어링한 Mac을 함께 쓴다.
- RD 업데이트 없이 RemoteDebug를 업데이트하려면 공식 Tailscale을 켜고 Mac의 업데이트 페이지를 Safari로 연다([설정 문서](docs/setup.md#iphone-앱-업데이트)).

두 앱 사이의 VPN 전환, 페어링한 Mac 공유, RD 업데이트에서 하는 설치는 실기기에서 아직 확인하지 않았다. 시뮬레이터 빌드와 단위 시험만 통과했다.

## 앱의 크래시와 피드백 받기

RemoteDebug로 설치한 앱에서 생긴 문제를 Mac에서 바로 볼 수 있다. 받은 것은 Mac 앱의 **크래시·피드백** 화면과 에이전트 도구 `remotedebug_crash_logs`에 모인다.

- RemoteDebug iPhone 앱: 비정상 종료되면 다음 실행 때 기록을 보낸다. 설정 > 크래시·피드백에서 피드백을 적어 보낼 수 있다.
- 내 앱: 저장소 주소(`https://github.com/oozoofrog/remotedebug`)를 Swift 패키지로 추가해 `RemoteDebugFeedback`을 넣는다. Mac 앱 화면에서 그 앱 줄의 더 보기 메뉴 > **크래시·피드백 보내기 추가…**를 누르면 Mac 주소가 든 코드가 나온다.

```swift
import RemoteDebugFeedback

#if DEBUG
RemoteDebugFeedback.start(.init(
    macHost: "<Mac 주소>",              // Debug 빌드가 Mac으로 바로 보낸다. 배포판에 주소가 남지 않게 #if DEBUG 안에 둔다
    email: "<받을 메일 주소>",           // 선택. Mac에 닿지 않을 때의 경로
    publicKeyBase64: "<공개키>"         // 선택. 사용자가 붙이기로 한 로그를 메일에 암호화해 붙인다
))
#else
RemoteDebugFeedback.start(.init(email: "<받을 메일 주소>", publicKeyBase64: "<공개키>"))   // 배포 빌드는 메일만 쓴다
#endif
.remoteDebugFeedback(isPresented: $showsFeedback)      // 글, 사용자가 고른 사진·파일, 최근 로그를 받는 피드백 화면
RemoteDebugFeedbackConsentSection()                    // 설정 화면에 두는 로그 기록 동의 스위치
```

- 배포 빌드는 사용자가 동의 스위치를 켜기 전에는 로그를 남기지 않고, Mac으로 보내는 코드와 확인 목록이 들어가지 않는다. 글 없이도 첨부, 로그, 확인 목록의 답이 있으면 보낼 수 있다.
- 메일의 암호화 첨부(`.afdiag`)는 Finder에서 열거나 **크래시·피드백** 화면에 끌어다 놓는다. 에이전트는 `remotedebug_import_diagnostics`로 연다. 이전 버전에서 키를 만든 Mac에서는 업데이트 후 **기존 진단 키 이전**을 한 번 실행한다. [서명 및 진단 키 이전 절차](docs/setup.md#기존-진단-키-이전)를 따른다.
- 문의를 처리한 기록은 **처리함으로 표시**해 둔다. 그날부터 90일 뒤에 Mac 앱이 기록과 첨부를 지운다.
- 넣는 차례, 동의, 남기는 것과 한도, 처리방침 점검 목록, 배포 전 확인(`scripts/check-feedback-release.sh`)은 [패키지 안내](Packages/RemoteDebugFeedback/README.md)에 있다.
- 패키지는 iOS 17 이상이다.

- 패키지를 넣지 않은 앱: iPhone 빌드 목록의 **크래시 기록**에서 iPhone 설정을 열고, 분석 데이터의 `.ips` 파일을 공유로 RemoteDebug에 넘긴다.

보낼 때는 iPhone에서 RemoteDebug 앱의 VPN이 켜져 있어야 한다. 꺼져 있으면 앱이 저장해 두었다가 다음에 보낸다. 패키지를 넣은 다른 앱이 실제 iPhone에서 Mac까지 보내는 것은 아직 확인하지 않았다.

## 앱 안에서 업데이트 확인하고 설치하기

RemoteDebug로 설치한 앱의 **Debug 빌드**가 Mac에 게시된 자신의 최신 빌드 정보와 업데이트 내역을 확인하고, RemoteDebug 앱을 열어 바로 설치할 수 있다. **Debug 빌드에서만 표시되고** 배포 빌드(Release)에는 아무것도 나타나지 않는다.

- 저장소 주소(`https://github.com/oozoofrog/remotedebug`)를 Swift 패키지로 추가해 `RemoteDebugUpdate`를 넣는다.
- Mac 앱의 앱 목록에서 그 앱 줄의 더 보기 메뉴 > **앱 안 업데이트 추가…**를 누르거나, 에이전트가 `remotedebug_update_setup`(`rd update-setup <프로젝트>`)을 부르면 Mac 주소가 `#if DEBUG` 안에 든 코드가 나온다.

```swift
import RemoteDebugUpdate

#if DEBUG
RemoteDebugUpdate.start(macHost: "<Mac 주소>")
#endif

.remoteDebugUpdateBanner()       // Debug 빌드에서 새 빌드가 있을 때만 배너 표시
RemoteDebugUpdateSection()       // 설정 화면의 Debug 빌드 업데이트 구역
```

- 자세한 사용법과 배포 빌드 동작은 [패키지 안내](Packages/RemoteDebugUpdate/README.md)에 있다. iOS 17 이상이다.

## 현재 상태

"확인함"은 그 행에 적은 범위까지만 뜻한다. 실기기 확인은 2026-11-12에 iPhone 한 대(iOS 27.2)로 했다. 시험 행은 2026-11-16에 Swiftail revision `400ec44`로 마지막으로 돌렸다.

| 범위 | 상태 | 재현 방법 |
| --- | --- | --- |
| Mac 호스트 로직(`RDHostLogic`): 경로, 페어링과 허용 목록, 설치 세션, 공유 파일, 기기 로그, 크래시, 푸시 토큰, 에이전트 보드, 설치 페이지 파일, 같은 네트워크 등록 | 확인함(시험 통과) | `swift test --package-path Packages/SwiftailHost`(`RDHostLogicTests`의 `SessionTests`, `PairingTests`, `ResourceTests`, `DirectTests`, `PushTests`, `AgentTests`, `HardeningTests`, `WebTests` 등) |
| Mac 호스트 HTTP 전송(`SwiftailHostServer`): 요청 해석, 바이트 범위, 연결 유지, 매니페스트와 경로, 같은 네트워크 리스너, 업데이트 페이지 서버 | 확인함(시험 통과) | `swift test --package-path Packages/SwiftailHost`(`HTTPRequestParserTests`, `ByteRangeTests`, `HTTPTransportTests`, `ManifestAndRoutesTests`, `DirectListenerTests`, `UpdatePageTests`) |
| 검토 요청 및 콘텐츠 검증([U절](docs/protocol-addenda.md#u-검토-요청review-inbox)): 다종 미디어·문서·웹 번들, 자동 점검·체크리스트·후보군·주석·초안 동기화·수정본 비교, Mac 스튜디오와 격리 `rd-bundle://` `WKWebView`, 웹훅, 에이전트 명령, iPhone 보낼 답 대기열(가짜 전송) | 확인함(시험 통과) | `swift test --package-path Packages/SwiftailHost`(`ReviewTests`, `ReviewTransportTests`), `RD_TEST_TMPDIR=<쓰기 가능한 폴더> swift test --package-path Packages/RemoteDebugKit`, `RD_TEST_TMPDIR=<쓰기 가능한 폴더> swift test --package-path Packages/MacHost`, `RD_TEST_TMPDIR=<쓰기 가능한 폴더> swift test --package-path Packages/PhoneClient` |
| 실제 iPhone에서 검토 요청: 잠금 화면 승인·보류, 동영상·오디오·PDF·웹 번들 검증 | 확인하지 않음 | [D17](docs/device-test.md#d17-검토-요청과-잠금-화면-승인), [U.12](docs/protocol-addenda.md#u12-확인하지-못한-것) |
| 같은 네트워크 직접 연결: iPhone 쪽 경로 선택을 가짜 전송으로 | 확인함(시험 통과) | `swift test --package-path Packages/PhoneClient` |
| 실제 Mac과 iPhone 사이의 같은 네트워크 직접 연결 | 확인하지 않음 | [O.9](docs/protocol-addenda.md#o9-보안-속성과-확인하지-못한-것) |
| 다른 앱의 VPN(공식 Tailscale 앱) 노드를 페어링한 iPhone에 묶기: 호스트 로직과 iPhone 쪽 재시도를 가짜 전송으로 | 확인함(시험 통과) | `swift test --package-path Packages/SwiftailHost`(`NodeLinkTests`), `swift test --package-path Packages/PhoneClient`(`OtherVPNLinkTests`) |
| 같은 Tailscale 계정 기기의 페어링 없는 연결([W절](docs/protocol-addenda.md#w-같은-tailscale-계정-기기의-페어링-없는-연결-2-3-5)): 호스트 경로와 계정 판정, 막은 노드, Mac 설정, iPhone 모델(가짜 사용) | 확인함(시험 통과) | `swift test --package-path Packages/SwiftailHost`(`AccountJoinTests`), `swift test --package-path Packages/RemoteDebugKit`(`AccountJoinModelTests`), `RD_TEST_TMPDIR=<쓰기 가능한 폴더> swift test --package-path Packages/MacHost`(`AccountJoinHostTests`), `swift test --package-path Packages/PhoneClient`(`AccountJoinClientTests`) |
| 위 동선을 실제 tailnet과 실기기에서 | 확인하지 않음 | [W.7](docs/protocol-addenda.md#w7-확인하지-못한-것) |
| 실제 iPhone에서 공식 Tailscale 앱의 VPN으로 RemoteDebug 앱 쓰기: 노드 묶기, 빌드 목록, 설치 전송(iPhone 한 대, 2026-11-21, 빌드 68) | 확인함 | [D16](docs/device-test.md#d16-공식-tailscale-앱의-vpn으로-쓰는-remotedebug-앱), 남은 것은 [S.5](docs/protocol-addenda.md#s5-확인하지-못한-것) |
| 새 빌드·파일 알림(APNs): 토큰 등록·삭제 경로 | 확인함(시험 통과) | `swift test --package-path Packages/SwiftailHost`(`PushTests`) |
| 실제 iPhone에 알림이 도착하고 눌러서 탭이 바뀌는지, 알림의 **설치**·**링크 열기** 버튼 | 확인함(iOS 27.2) | [P.9](docs/protocol-addenda.md#p9-확인하지-못한-것) |
| 디버그 빌드 검사와 IPA 묶기: 단위 시험, 픽스처, 작성 환경의 실제 Debug 빌드 | 확인함 | `swift test --package-path Packages/RemoteDebugKit`, `scripts/check-ipa-roundtrip.sh`, `scripts/check-real-builds.sh` |
| Mac 호스트 코어(`SwiftailHostCore`)를 가짜 노드 층으로, 그리고 Mac 모델·코어·로직·HTTP 전송을 루프백 가짜 tailnet으로(`MacHostE2ETests`의 `pairInstallRevokeAndShutdown`). Swiftail 노드, TLS, 인증서는 이 시험에 없다 | 확인함(시험 통과) | `RD_TEST_TMPDIR=<쓰기 가능한 폴더> swift test --package-path Packages/MacHost` |
| iPhone 로직과 앱: 단위 시험, 시뮬레이터 빌드·시험, 기기용 컴파일(서명 없음) | 확인함 | `swift test --package-path Packages/PhoneClient`, [설정 문서의 xcodebuild 명령](docs/setup.md#명령줄-빌드와-시험) |
| 프로젝트 연결 로직(프로젝트 찾기, 스킴, 가짜 빌더, DerivedData 등록 제안, 에이전트 명령, 스킬·`AGENTS.md`) | 확인함 | `RD_TEST_TMPDIR=<쓰기 가능한 폴더> swift test --package-path Packages/MacHost` |
| 실제 iPhone의 RemoteDebug 앱(2026-11-12에 이전 터널 엔진으로 빌드한 앱으로 확인함, Swiftail 빌드는 기록 없음): Tailscale 로그인, VPN, 페어링, 빌드 목록, 다른 앱 설치(실제 TLS, `itms-services`), 진단 로그, 파일 받기 | 일부 확인함 | 작성자가 사용함. 큰 파일은 앱이 백그라운드로 가면 끊겼고, 백그라운드 받기 수정은 확인하지 않음. [실기기 확인 절차](docs/device-test.md)를 모두 거치지는 않음 |
| RemoteDebug 앱이 자기 VPN으로 스스로 업데이트 | 실패 | 설치 중에 iOS가 터널을 멈춘다. 공식 Tailscale 앱을 거치는 업데이트 페이지를 쓴다 |
| 공식 Tailscale 앱으로 내보낸 페이지(`tailscale serve`)에서 iPhone 앱 설치 | 앞서 손으로 만든 페이지로 확인함 | 지금 Mac 앱의 업데이트 페이지를 실제 iPhone에서 쓴 기록은 없음 |
| Mac 앱 화면을 직접 조작: 공유 시작, 페어링 시트, 요청 허용, 네트워크 화면, 설치 창 | 일부 확인함 | 창 캡처와 손쉬운 사용 클릭. VoiceOver, 다크 모드, 다이내믹 타입은 보지 않음 |
| Mac 앱이 실제 `xcodebuild`로 다른 프로젝트 빌드 | 확인함 | 작성자의 에이전트가 게시한 빌드 |
| Xcode 빌드 감지와 알림, 메뉴 막대 상주와 로그인 항목, Dock 아이콘에 끌어 놓기 | 확인하지 않음 | 절차 없음 |
| 설치 웹 페이지: 파일 제공과 경로(`WebTests`), JavaScriptCore의 `logic.js`·`install.js`. 브라우저 엔진 시험은 없다 | 확인함(시험 통과) | `swift test --package-path Packages/SwiftailHost`, `swift test --package-path Packages/WebPage` |
| 설치 웹 페이지를 공식 Tailscale 앱으로 실제 iPhone의 Safari에서 열기 | 확인하지 않음 | [D14](docs/device-test.md#d14-설치-웹-페이지공식-tailscale-앱) |
| 페어링 QR의 1회용 Tailscale 키(OAuth 클라이언트, 실제 Tailscale API) | 확인하지 않음 | 가짜 API로 로직만 시험 |
| Mac 앱이 케이블로 연결한 iPhone에 iPhone 앱 설치 | 확인하지 않음 | 가짜 도구로 로직 시험, 앞부분별 번들 ID는 `xcodebuild -showBuildSettings`로 확인 |
| 실제 iPhone에서 **다른 계정으로 로그인** | 확인하지 않음 | 시뮬레이터에서 초기화 옵션만 시험 |
| Debug 확인 대화상자 | 확인하지 않음 | [D13](docs/device-test.md#d13-debug-확인-대화상자) |
| Network Extension 한도(메모리, 경로, DNS 세부) | 확인하지 않음 | [실기기 확인 절차](docs/device-test.md) |
| 감시 폴더의 실제 FSEvents, 다시 실행한 뒤 감시 폴더 다시 열기 | 확인하지 않음 | 시험은 FSEvents를 끄고 돌렸다 |
| 몇 시간 이상 이어지는 연결, Mac 재시동 뒤 다시 쓰기 | 확인하지 않음 | 절차 없음 |
| iPhone 앱의 Xcode 캔버스 미리보기 | 렌더링 실패 | 아래 "알려진 한계와 문제" |

## 구성과 문서

| 구분 | 이름 | 위치 | 내용 |
| --- | --- | --- | --- |
| 대상 | `RemoteDebugMac` | `Apps/Mac` | Mac 앱의 진입점과 수명 주기 |
| 대상 | `RemoteDebugPhone` | `Apps/iOS` | iPhone 앱 화면과 VPN 관리 |
| 대상 | `RemoteDebugTunnel` | `Apps/iOSTunnel` | 패킷 터널 확장 |
| 대상 | `RemoteDebugWidgets` | `Apps/iOSWidgets` | 파일 전송 라이브 액티비티 |
| 패키지 | `RemoteDebugKit` | `Packages/RemoteDebugKit` | 공용 모델, 디버그 빌드 검사, IPA와 매니페스트 생성, `rdvalidate` |
| 패키지 | MacHost | `Packages/MacHost` | `MacHostKit`(로직, `HostCore` 프로토콜), `MacHostCore`(`SwiftailHostCore`: `HostCore` 뒤의 Swiftail 노드와 호스트 로직), `MacHostUI`(화면과 미리보기, Swiftail을 링크하지 않음) |
| 패키지 | SwiftailHost | `Packages/SwiftailHost` | `RDHostLogic`(경로, 페어링, 세션, 공유 파일, 설치 페이지 파일), `SwiftailHostServer`(HTTP 전송, 같은 네트워크 리스너, 업데이트 페이지 서버), `rd-swiftail-host`(관문·시험 도구) |
| 패키지 | PhoneClient | `Packages/PhoneClient` | iPhone 앱 로직 `PhoneClientKit` |
| 패키지 | WebPage | `Packages/WebPage` | 설치 웹 페이지 로직의 JavaScriptCore 시험. 제품 코드 없음 |
| 의존성 | Swiftail | [github.com/oozoofrog/Swiftail](https://github.com/oozoofrog/Swiftail) | Mac 호스트와 iPhone 터널 확장이 쓰는 순수 Swift tailnet 노드. SwiftPM이 고정한 리비전으로 받는다 |
| 리소스 | 설치 웹 페이지 | `Packages/SwiftailHost/Sources/RDHostLogic/Resources/web` | Mac 호스트가 `/`에서 내주는 HTML·CSS·JS |
| 스크립트 | | `scripts/` | 문서·문자열 검사, IPA 검사, 릴리스와 iPhone 설치 스크립트 |

| 문서 | 내용 |
| --- | --- |
| [docs/setup.md](docs/setup.md) | 요구 사항, 서명, 빌드, 첫 실행, iPhone 앱 설치, 페어링, 파일, 업데이트, 문제 해결 |
| [docs/release.md](docs/release.md) | `main` 병합, 배포, 배포 결과 확인 |
| [docs/device-test.md](docs/device-test.md) | 실기기 확인 절차 |
| [docs/device-test-results.md](docs/device-test-results.md) | 실기기 확인 결과 기록표 |
| [docs/protocol.md](docs/protocol.md) | Mac·iPhone 사이의 프로토콜 v1과 Mac 호스트 노드로 가는 Swift 경계 |
| [docs/protocol-addenda.md](docs/protocol-addenda.md) | `docs/protocol.md`를 고치고 더하는 규칙: 설치 웹 페이지(E), 아이콘(F), 로그(G), 파일(H), 업데이트 페이지(I), 페어링 링크의 Tailscale 키(J), 직접 연결(O), 알림(P), 검토 요청(U), 키 없는 에이전트 페어링·대리 승인·iPad 지원(V) |
| [docs/tunnel.md](docs/tunnel.md) | iPhone 패킷 터널 |
| [docs/architecture.md](docs/architecture.md) | 구조와 초기 가정. 틀린 문장은 아래 "문서 정정" |

문서가 서로 다르면 이 순서로 따른다.

1. `docs/tunnel.md`: `docs/protocol.md`의 §6 전체와 `docs/architecture.md`의 가정 A1을 대체한다.
2. `docs/protocol-addenda.md`: 터널이 다루지 않는 부분에서 `docs/protocol.md`보다 앞선다.
3. `docs/protocol.md`, `docs/architecture.md`의 나머지 부분. 단, 아래 "설계 문서와 달라진 구현"과 "문서 정정"에 적은 내용은 그 표를 따른다.

## 알려진 한계와 문제

- Apple silicon 전용이다. Mac 앱은 arm64로만 빌드한다.
- iPhone 앱의 VPN 권한(Network Extension) 때문에 유료 Apple Developer Program 팀이 필요하다.
- iOS는 VPN을 한 번에 하나만 켠다. RemoteDebug VPN이 켜진 동안 공식 Tailscale VPN은 꺼지고, 반대도 같다.
- RemoteDebug iPhone 앱은 자기 VPN으로 스스로 업데이트하지 못한다. 공식 Tailscale 앱을 거치는 업데이트 페이지를 쓰거나 Mac에서 케이블로 설치한다.
- `docs/tunnel.md`의 실기기 미확인 항목 9개가 남아 있다. [실기기 확인 절차](docs/device-test.md)의 U1~U9에 같은 번호로 있다.
- iPhone 앱의 Xcode 캔버스 미리보기는 작성 환경에서 `Timed out waiting for signal to perform the initial JIT link`로 실패한다. 원인은 확인하지 못했다. 시뮬레이터 실행과 시험은 정상이다.
- Mac 앱의 미리보기는 렌더링되지만, 공유를 시작하는 시나리오는 진행 표시만 찍힐 수 있다.
- iPhone을 백업에서 복원하면 터널 상태 폴더가 백업에서 빠져 있어 tailnet 로그인과 페어링을 다시 해야 한다. 실기기에서 확인하지 않음([D6](docs/device-test.md#d6-백업에서-복원)).
- Mac도 노드 상태 폴더(`state`)와 `identity.json`을 Time Machine 백업과 마이그레이션에서 뺀다. 복원하거나 옮긴 Mac은 새 노드(`rd-mac-<새 8자>`)로 다시 로그인하고, 모든 iPhone이 다시 페어링해야 한다. 실제 복원으로는 확인하지 않음.
- 폴더 이름이나 `*.debug.dylib`로 Debug 구성을 증명할 수 없는 빌드는 대화상자에서 확인하면 게시된다. 확인한 뒤 바뀌었는지는 `.app`이면 파일 메타데이터(경로·종류·크기·수정 시각·inode)로, `.ipa`면 SHA-256으로 비교한다. `.app` 비교는 내용 해시가 아니다.
- 페어링 코드를 다섯 번 틀리면 호스트는 코드를 폐기하지만 `denied` 이벤트가 5초에 하나로 제한되어, Mac 화면은 다음 이벤트가 올 때까지 폐기된 코드를 보여 줄 수 있다. **새 코드 만들기**로 새 코드를 연다.
- 가져오는 중에 Mac 앱을 종료하면 저장 폴더 잠금이 풀린 뒤에도 파일을 쓸 수 있다. 가져오기가 끝난 뒤 종료하고 바로 다시 열지 않는다.
- 두 앱 모두 VoiceOver, 다크 모드, 다이내믹 타입으로 확인하지 않았다.
- Mac 앱은 App Sandbox를 쓰지 않는다. 저장 폴더가 샌드박스 컨테이너에서 `~/Library/Application Support/RemoteDebug`로 바뀌었고, 옮겨 주는 코드는 없다.
- Mac 앱이 시작한 프로젝트 빌드는 `-allowProvisioningUpdates`를 주지 않는다. 프로필이 없거나 기기가 등록되지 않은 프로젝트는 Xcode에서 한 번 기기용으로 빌드해야 한다. iPhone 앱 자체 설치는 이 옵션을 준다.
- Xcode 빌드는 DerivedData의 `info.plist`(`WorkspacePath`)와 Xcode의 빌드 위치 설정(기본, 또는 Custom > Relative to Workspace)으로 찾는다. 그 밖의 빌드 위치 설정은 찾지 못한다.
- Xcode 빌드 감지는 3초마다 `Build/Products/Debug-iphoneos`와 빌드 기록을 보는 방식이라, 빌드가 시작한 순간이 아니라 그 폴더가 바뀐 뒤에 묻는다.
- 에이전트 명령(`~/Library/Application Support/RemoteDebug/agent/rd`)은 키 없는 앱 페어링 링크 열기(`rd pair-app`)와 페어링 요청 조회·거부를 할 수 있다. 허용은 Mac 앱 화면이나 대리 승인이 허용된 기존 기기에서만 한다.
- Mac의 **기기** 화면은 기기별 연결 경로(직접·중계)를 보여 주지 않는다. iPhone의 VPN 칸은 그대로 보여 준다.
- 설치 웹 페이지의 허용 단위는 브라우저가 아니라 iPhone의 tailnet 노드다. 한 번 허용하면 그 iPhone의 모든 앱이 Mac에 닿는다. 끊으려면 Mac의 **기기** 화면에서 그 기기를 제거한다.
- 설치 웹 페이지는 iPhone의 공식 Tailscale VPN과 tailnet의 HTTPS 인증서가 켜져 있어야 열린다. tailnet 정책이 그 iPhone 노드에서 Mac의 443 포트를 막으면 열리지 않는다([설정 문서의 ACL 설명](docs/setup.md#tailnet-정책acl)).
- 설치 웹 페이지를 새로고침하면 진행 중이던 설치의 확인을 이어 가지 않는다. Mac의 설치 세션은 제한 시간이 지나면 스스로 만료된다.

## 설계 문서와 달라진 구현

근거의 숫자는 `.agent-loop/remotedebug-bridge/decisions.jsonl`의 줄 번호다.

| 설계 문서 | 현재 구현 | 근거 |
| --- | --- | --- |
| `docs/architecture.md` 가정 A1: 터널 확장의 로컬 CONNECT 프록시 | IP 패킷을 tailnet으로 중계하는 패킷 터널([`docs/tunnel.md`](docs/tunnel.md)). Apple TN3120이 패킷 터널 안의 리스너·프록시를 권장하지 않는다 | 5, 26 |
| `docs/architecture.md`: 화면을 Mac 앱 대상에 둠 | 화면과 미리보기는 `MacHostUI`에 있고 노드를 링크하지 않으므로 미리보기가 노드 없이 돈다 | 33, 34, 41 |
| `docs/protocol.md` §5: 허용 기기 저장 | 승인한 제어 서버 URL에 묶는다. 서버를 바꾸면 확인 후 다시 페어링한다 | 34, 43 |
| `docs/protocol.md:3`: 바꿀 때 이 문서를 먼저 고친다 | 바뀐 규칙은 [`docs/protocol-addenda.md`](docs/protocol-addenda.md)에 있다. 둘이 다르면 addenda를 따른다 | 6 |
| `docs/architecture.md:5`: 각 앱에 내장한 노드만으로 설치 | 내장 경로는 그대로 두고, 공식 Tailscale 앱만 있는 iPhone이 Safari로 여는 설치 웹 페이지를 사용자 요청으로 더했다([`docs/protocol-addenda.md`](docs/protocol-addenda.md) E) | 61, 62, 63, 64, 65 |
| `docs/architecture.md:88`: Xcode·TestFlight 내부 배포 | Xcode 직접 설치나 Ad Hoc | 2 |
| `docs/architecture.md` 가정 A3: App Sandbox를 켠 Mac 앱 | 같은 표의 대안("비샌드박스 배포로 전환")을 택했다 | 기록 없음(2026-11-11 사용자 요청) |

설계 문서에 없는 현재 동작:

- iPhone 터널은 tailnet 접미사와 역방향 영역만 `100.100.100.100`으로 보내고 기기 전체 DNS는 가로채지 않는다(19, 26).
- 팀 ID는 `Config/Signing.local.xcconfig`에 둔다. `Config/Signing.xcconfig`가 읽으므로 프로젝트 파일에는 들어가지 않는다(38, 39).
- Debug 확인은 `.app`이면 번들 트리의 메타데이터 지문(내용 해시 아님), `.ipa`면 SHA-256에 묶는다. 번들 ID·버전·빌드 번호도 같아야 게시한다(40, 43).
- 노드 키가 든 상태 폴더는 백업에서 뺀다(31, 34, 35).
- Mac 앱은 저장 폴더 잠금으로 한 번에 하나만 실행된다(34, 44).
- 로직은 `MacHostKit`, `PhoneClientKit`에 있어 앱 서명 없이 `swift test`로 시험한다(14, 15).
- Xcode 프로젝트 `RemoteDebug.xcodeproj`를 git에 올린다. 대상과 빌드 설정은 Xcode에서 고친다(25).
- Mac 앱은 `ARCHS=arm64`로만 빌드한다(10).
- Mac 호스트의 통합 시험은 `Packages/MacHost`의 `MacHostE2ETests`다.

## 문서 정정

아래 문장은 구현과 다르다. 해당 문서는 고치지 않았으므로 오른쪽 열을 따른다.

| 위치 | 문서의 문장 | 맞는 내용 |
| --- | --- | --- |
| `docs/architecture.md:86` | "iOS 자체도 배포 서명 IPA의 OTA 설치를 받지 않는다" | iOS는 Ad Hoc·Enterprise 서명 IPA도 OTA로 설치한다. Debug 한정은 Mac 앱의 검사(개발 프로필, `get-task-allow`, Debug 구성)와 호스트의 게시 시 재확인(`debug`, `getTaskAllow`, 크기·SHA-256)으로 막는다 |
| `docs/architecture.md:87` | "비밀(인증 키)은 Keychain에만 저장" | Tailscale 인증 키는 저장하지 않는다. 입력한 키는 다음 시작 한 번에만 노드로 넘긴다. 선택 기능인 Tailscale OAuth 클라이언트는 Mac 키체인에 저장한다. 노드 상태(노드 키)는 `stateDir`에 남고 그 폴더는 백업에서 뺀다 |
| `docs/protocol.md:17` | "노드 이름은 `rd-mac-<id8>`, `rd-phone-<id8>`이다." | RemoteDebug 앱의 노드만 그렇다. 설치 웹 페이지로 페어링한 iPhone은 공식 Tailscale 앱의 노드 이름을 쓴다 |
| `docs/protocol.md:385` | "tailnet ACL 태그(`tag:rd-mac`, `tag:rd-phone`)로 `tcp:443`만 허용하면 네트워크 층에서도 한 번 더 막을 수 있다" | 이 태그 규칙만 남기면 공식 Tailscale 앱을 쓰는 iPhone(`tag:rd-phone`이 없는 사용자 노드)은 Mac에 닿지 못한다. [설정 문서의 ACL 설명](docs/setup.md#tailnet-정책acl)을 따른다 |

## 문서 검사

```
사용: scripts/check-docs.sh [--help]
```

다음이 저장소와 다르면 어긋난 곳마다 한 줄을 출력하고 종료 코드 1로 끝난다: 코드 조각과 코드 블록(json 제외)의 경로(`scripts/`, `docs/`, `Packages/`, `Apps/`, `Config/`, `.agent-loop/`, `RemoteDebug.xcodeproj/` 아래), 문서에 적은 스크립트, 대상·스킴·모듈·번들 ID 이름(`RemoteDebug.xcodeproj/project.pbxproj`와 공유 스킴, `Config/Signing.xcconfig`, `Packages/*/Package.swift`에서 읽는다), U 항목과 `docs/tunnel.md`의 실기기 항목, D 항목과 실행 순서 표, 상대 링크와 `#` 제목 앵커, 설치 웹 페이지 절차(`docs/setup.md`의 웹 페이지 절, `docs/device-test.md`의 D14)에 굵은 글씨나 큰따옴표로 적은 화면 문구(페이지 소스 `Packages/SwiftailHost/Sources/RDHostLogic/Resources/web`, Mac 앱 소스 `Packages/MacHost/Sources`와 글자 그대로 비교). 필요한 문서나 `scripts/check_protocol_examples.py`가 없어도 실패한다. 코드 조각 밖 본문의 경로는 검사하지 않는다.

## 라이선스

MIT. [LICENSE](LICENSE)를 본다. Mac·iPhone 앱은 [Swiftail](https://github.com/oozoofrog/Swiftail)(BSD 3-Clause)을 링크하고, Swiftail은 자기 저장소의 `THIRD-PARTY-NOTICES.md`에 제3자 고지를 둔다.
