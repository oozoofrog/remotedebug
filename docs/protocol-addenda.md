# RemoteDebug 프로토콜 보충 규칙 (v1)

`protocol.md`가 정하지 않았거나 구현과 다르게 적힌 규칙을 모은다. 이 문서와 `protocol.md`가 다르면 이 문서가 구현과 같다. 절 번호는 `protocol.md`의 절이다.

## A. 설정과 Swift 경계 (§9)

### A.1 선택 설정 필드

`CoreConfig`에 다음 두 필드를 더 받는다. 둘 다 생략할 수 있다.

```json
{
  "hostDisplayName": "작업용 Mac",
  "appVersion": "0.1.0"
}
```

- `hostDisplayName`: `/v1/info`와 승인된 페어링 요청의 `hostName`. 비면 `hostname`을 쓴다.
- `appVersion`: `/v1/info`의 `appVersion`.

### A.2 값 범위

- `HostCore.openPairing(ttlSeconds:)`는 3600 이하여야 한다. 넘으면 `bad_request`. 0 이하이면 300초를 쓴다.
- `start`의 값 검사는 §9에 있다. 범위를 벗어나면 `invalid_config`다.

### A.3 상태 디렉터리 하나에 노드 하나

`SwiftailHostCore`는 한 번에 한 실행만 갖는다. 실행 중에 `start`를 다시 부르면 `invalid_config`(`코어가 이미 실행 중입니다.`)다. `stop`이 끝나면 다시 시작할 수 있다.

같은 상태 디렉터리를 다른 노드가 쓰고 있으면 Swiftail 노드가 시작하지 못하고(`stateDirectoryInUse`) 상태는 `Error`, `errorMessage`는 `다른 노드가 같은 상태 폴더를 쓰고 있습니다.`다. Mac 앱은 한 번에 하나만 실행되도록 저장소 잠금도 쓴다.

### A.4 `HostCore.setDevices`

허용 목록 전체를 바꾼다. JSON으로 쓰면 `devices` 키에 배열이 있는 객체여야 한다. `devices`가 없거나 `null`이거나 배열이 아니면 `bad_request`를 돌려주고 허용 목록은 바뀌지 않는다. 목록을 비우려면 `{"devices":[]}`를 보낸다.

목록에서 빠진 노드의 열린 세션은 `failed`가 된다(C.3).

앱 QR 페어링(B.5)의 짝 목록은 허용 목록의 부분집합으로 맞춘다. `setDevices`마다 허용 목록에 없는 짝을 짝 목록에서 지운다(허용한 뒤 저장을 기다리는 짝은 둔다). 기기를 지우면 이렇게 짝 목록에서도 빠지고, 공유가 꺼졌을 때 지운 기기는 다음 시작의 첫 `setDevices`에서 빠진다. 허용 목록에만 있는 기기(설치 페이지 코드로 페어링한 기기, 앱 QR 동선 전에 페어링한 기기)는 그대로 쓴다. 다시 페어링하지 않아도 된다.

### A.5 상태(`CoreStatus`)

`backendState`는 언제나 `Stopped`, `Starting`, `NeedsLogin`, `NeedsMachineAuth`, `Running`, `Error` 중 하나다.

| 노드 상태·조건 | `backendState` |
| --- | --- |
| Swiftail 노드가 등록·netmap·첫 연결을 기다림 | `Starting` |
| 사용자가 로그인해야 함(노드가 준 주소를 `authURL`에 채움) | `NeedsLogin` |
| 노드 키가 만료돼 노드가 끝남(다시 로그인해야 함) | `NeedsLogin` |
| tailnet 관리자가 이 기기를 승인해야 함 | `NeedsMachineAuth` |
| 인증 키 거부, 등록 거절, 상태 폴더 사용 중, UDP 소켓 실패, 설정 오류, 포트 열기 실패, 그 밖에 노드가 끝남 | `Error` |
| `Running`이고 인증서를 받지 못한 사유가 사용자가 고쳐야 하는 것(MagicDNS 꺼짐, 이 Mac의 이름이 TLS 도메인 목록에 없음, 발급 한도) | `Error` |
| 노드가 `Running` | `Running` |

`Error`일 때만 `errorMessage` 필드가 있다. Swift는 모르는 필드를 무시한다. 노드가 끝나면 `listening`과 `tlsReady`는 `false`다. 노드가 끝난 `Error`는 사용자가 공유를 다시 시작할 때까지 그대로 둔다(스스로 다시 켜지 않는다).

```json
{
  "backendState": "Error",
  "errorMessage": "host listener: tailnet의 MagicDNS가 꺼져 있습니다.",
  "authURL": "",
  "hostname": "rd-mac-ab12cd34",
  "fqdn": "rd-mac-ab12cd34.example-tailnet.ts.net",
  "tailscaleIPs": ["100.64.0.10"],
  "certDomains": [],
  "tlsReady": false,
  "listening": false,
  "publishedBuilds": 0,
  "pairedDevices": 1,
  "rssMiB": 31.5
}
```

- 로그인 주소(`authURL`)는 상태와 `state` 이벤트로만 화면에 간다. 로그 파일과 `log` 이벤트에는 쓰지 않는다.
- HTTPS 인증서가 꺼진 tailnet은 `Running`이고 `certDomains`가 비어 있다(화면이 "HTTPS 인증서 꺼짐"을 고른다). 첫 인증서 발급과 시간을 두고 다시 하는 실패는 `Running`, `tlsReady == false`다(화면의 "인증서 발급 중"). 사용자가 공유를 (다시) 시작하면 조건을 기다리던 발급을 곧바로 다시 본다.
- 인증서의 발급·갱신·재시도는 Swiftail의 `CertificateManager`가 한다. 재시도 간격과 한도는 Swiftail 저장소의 호스트 계약(`contracts/SwiftailHost.md`, `docs` 폴더 안)이 정한다.
- tailnet lock 서명 대기는 `lockWait`(Q)다.
- 상태는 노드가 `Running`이 되기 전에는 250ms, 그 뒤에는 1초마다 읽어 바뀌었을 때만 `state` 이벤트로 낸다. 이때 호스트 로직의 만료 처리(`sweep`)도 돈다.
- `stop`은 노드와 인증서 관리자가 끝나기를 기다린다.

### A.6 로그

- `logPath` 파일은 5 MiB를 넘기 전에 `<logPath>.1`로 한 번 돌리고 새로 쓴다(이전 `.1`은 지운다). 파일은 `0600`으로 만든다.
- 인증 키, 토큰, 페이로드 바이트, 로그인 주소, 노드 이름과 주소는 로그·이벤트에 남기지 않는다. 오류는 종류 이름만 남긴다. `/i/{token}/…` 경로는 `/i/…/app.ipa`처럼 토큰을 가린다.

## B. REST 인증과 라우팅 (§3, §4, §8)

### B.1 추가 오류 코드

§8 표에 다음을 더한다.

| HTTP | code | 의미 |
| --- | --- | --- |
| 404 | `not_found` | 알 수 없는 경로 또는 요청 id(V.3) |
| 405 | `method_not_allowed` | 경로는 있지만 메서드가 다름 |
| 404 | `review_not_found` | 검토 항목이나 그 미디어가 없음(U) |
| 403 | `forbidden` | 대리 초대를 처리하는 사이에 허용 목록에서 빠진 기기의 요청(V.3) |
| 409 | `conflict` | 이미 처리 중이거나 처리된 페어링 요청, 제어 서버 불일치, 또는 결정 시점에 승인 기기가 허용 목록에서 빠짐(V.3) |
| 409 | `review_changed` | 답의 수정본이 지금 수정본과 다름(U.5) |
| 409 | `review_closed` | 이미 승인했거나 수정을 요청한 수정본(U.5) |
| 410 | `expired` | 만료된 페어링 요청에 대한 대리 승인·거부(V.3) |
| 500 | `internal` | 대리 승인 결정 처리 중 내부 오류(V.3) |

이 응답들도 `X-RD-Protocol: 1`과 §8 오류 형식을 쓴다.

### B.2 인증 세부

- `/i/{token}/…`는 세션 인증에 더해 허용 목록 인증도 거친다. 목록에 없는 노드는 403 `not_paired`.
- `GET /v1/pair/request/{requestId}`: 없는 요청이나 다른 노드가 만든 요청은 403 `not_paired`.
- `GET /v1/sessions/{sessionId}`: 없는 세션이나 다른 노드의 세션은 403 `token_invalid`.
- 끝난 세션(`completed`, `expired`, `failed`)의 기록은 `expiresAt`에서 1시간이 지나면 지운다. 그 뒤 같은 토큰·세션 id 요청은 410이 아니라 403 `token_invalid`와 `denied` 이벤트를 받는다.

### B.3 페어링 코드 시도 (§2)

- 틀린 코드의 5번째 시도는 403 `pair_code_invalid`로 답하고 코드를 폐기한다.
- 그 뒤 시도는 새 코드가 열리거나 코드의 TTL이 지날 때까지 429 `too_many_attempts`다.
- 만료 확인이 폐기 확인보다 먼저다. TTL이 지난 코드는 폐기되었어도 403 `pair_code_invalid`다.
- 코드는 TTL 시각 정각에 만료된다(그 직전까지 유효).

### B.4 HEAD

`GET` 경로는 `HEAD`도 받는다. `/i/*`의 `HEAD`는 인증과 상태 확인을 똑같이 하되 헤더만 돌려준다.

- 매니페스트 받기 횟수(5번)를 쓰지 않는다.
- 세션 상태를 바꾸지 않고, IPA 만료 연장(600초)을 시작하지 않고, `session` 이벤트를 보내지 않는다.
- `app.ipa`의 `HEAD`는 `Content-Length`와 `Accept-Ranges`를 준다.

### B.5 앱 QR 페어링 (§2)

RemoteDebug 앱이 있는 iPhone의 동선이다. 짝 맺기는 Swiftail `SwiftailPairing`(그 저장소의 페어링 계약 문서 `SwiftailPairing.md`)이 하고, 호스트는 그 결과를 허용 목록으로 옮긴다. REST 경로는 없다.

- 페어링 포트: 호스트 노드가 tailnet TCP **4747**에서 짝 맺기 연결을 받는다(`PairingHost`, 노드가 돌 때만). 고정이라 tailnet 정책(ACL)에 적을 수 있다. iPhone 노드에서 호스트의 443과 4747로 가는 연결이 허용되어야 한다.
- 제안: 호스트 화면이 "RemoteDebug 앱이 있는 iPhone"을 고르면 제안 하나를 연다(수명 300초, 한 번만 쓰임, 새로 열면 앞의 것은 못 씀). 링크는 `<base>#v=1&h=<fqdn>&p=4747&s=<비밀 43자>&e=<만료 유닉스 초>[&k=<1회용 Tailscale 키>]`이고 화면은 이것을 QR(Swiftail `qrCode(base:)`)과 **페어링 링크 복사**로 보인다. 값은 모두 조각(`#` 뒤)에 있다. 링크·QR은 비밀이라 로그와 활동 기록에 넣지 않는다. 에이전트가 `remotedebug_pairing_offer`(`rd pair-app`)로 여는 앱 페어링 링크는 Tailscale 키를 싣지 않는 키 없는 제안(`k` 없음)만 돌려주며, 대상 기기가 이미 같은 tailnet에 있어야 한다(V.1).
- 링크의 `base`: 기본은 사용자 지정 스킴 `remotedebug://pair`다. 이 스킴은 같은 스킴을 선언한 다른 앱이 받을 수 있으므로 1회용 Tailscale 키를 실은 제안은 QR만 보이고 링크 복사가 없다(iPhone 앱 안 카메라로 읽는다). 코어는 그 제안의 링크를 화면에 넘기지 않는다. 빌드 설정 `RD_PAIR_LINK_HOST`(와 `RD_PAIR_LINK_PATH`)로 Info.plist RDPairLinkBase에 연결 도메인 주소 `https://<호스트><경로>`를 넣어 빌드하면 `base`는 그 주소이고(예: `https://example.com/remotedebug/pair#v=1&h=…`), 키를 실은 제안도 링크 복사가 있다. 그 값은 https이고, 호스트가 DNS 이름이고, 루트가 아닌 경로가 있고, 포트·사용자 정보·쿼리·조각·`%`가 없어야 한다. 아니면 없는 것으로 다룬다. 설정과 그 도메인에 올릴 파일은 [setup.md](setup.md#페어링-링크를-웹-주소로연결-도메인).
- iPhone·iPad 앱이 받는 링크: `remotedebug://pair#…`는 언제나 읽는다(값 없이 빌드한 호스트). https 링크는 자기 RDPairLinkBase와 호스트(대소문자 무시)와 경로(끝의 `/` 하나 허용)가 같고 포트·사용자 정보·쿼리가 없을 때만 읽는다. 앱 안 카메라, **페어링 링크 붙여넣기**, OS 배달(`onOpenURL`, `NSUserActivityTypeBrowsingWeb`) 모두 같다. 링크를 붙여넣거나 OS가 배달한 링크는 짝을 맺기 전에 호스트 주소를 보이고 묻는다(1회용 Tailscale 키가 포함된 링크는 VPN 연결·전환 가능성을 함께 경고한다). 다른 https 주소에 실린 제안이면 설정이 어긋난 것으로 보고 안내한다: 앱에 값이 없으면 "그 주소 없이 빌드되었습니다", 있으면 "다른 웹 주소로 빌드한 Mac 앱". `http`와 제안이 없는 https 주소는 페어링 링크가 아니다.
- 승인 요청: iPhone·iPad가 제안의 비밀을 증명하면 호스트는 `pair-request`(§10)를 낸다. `requestId`는 `pr_`로 시작하고, `deviceName`은 기기가 밝힌 이름(1~64바이트), `nodeName`·`loginName`은 연결의 노드 신원, 대기 시간은 120초다. Swift 값에만 `confirmationCode`(확인 숫자 6자리)가 있다. 승인 화면(Mac 앱 또는 이미 페어링한 기기, V절)은 동선("RemoteDebug 앱의 QR로 요청")과 확인 숫자를 보이고, 새 기기 화면의 숫자와 같을 때만 허용하라고 한다. 같은 OAuth 클라이언트의 키로 들어온 노드들은 로그인 이름이 같으므로 확인 숫자로 가린다. 에이전트 통로(`remotedebug_pair_requests`)에는 확인 숫자가 실리지 않으며 에이전트는 허용할 수 없다.
- 허용: `decidePairing(requestID:allow: true)`가 짝 맺기에 허용을 알리고, `PairingHost`가 그 노드를 짝 목록(`<저장 루트>/pairing/paired-peers.json`)에 저장하기를 5초까지 기다린다. 저장은 그 노드의 짝 기록(`pairedAt`)이 허용하기 전과 달라진 것으로 판단한다(같은 노드의 예전 짝 기록은 이번 저장이 아니다). 저장되면 설치 페이지 코드의 허용과 같은 결과를 낸다: 허용 목록 항목(`StableID` 기준, 같은 노드면 기기 id를 이어 씀), `device-added`, `pair-decided`(`approved`). 저장되지 않으면(iPhone이 끊음, 승인 순간 그 주소의 노드 신원이 바뀜, 저장 실패) 허용 목록에 넣지 않고 `pair-decided`(`expired`)와 `pair_incomplete` 오류를 낸다. iPhone은 거절로 끝난다. 5초 뒤에 늦게 저장된 짝은 허용 목록에 없으므로 짝 목록 맞추기가 지운다.
- 거절·끊김: 거절하면 `pair-decided`(`denied`). iPhone이 끊거나 120초가 지나면 그 요청은 곧 거절로 돌아가고 `pair-decided`(`expired`)다. 같은 요청에 다시 답하면 `bad_request`.
- 공유를 멈추면 페어링 포트를 닫고 기다리던 요청은 `expired`로 끝낸다. 허용한 뒤 저장을 기다리던 요청도 `expired`로 끝내고(`not_running` 오류) 허용 목록에 넣지 않는다. 멈춤은 이 마무리가 끝난 뒤에 끝나고, 멈춘 실행의 사건은 다음 실행의 구독자에게 가지 않는다.
- 짝 목록 맞추기: 짝 목록은 허용 목록의 부분집합으로 둔다. 화면이 허용 목록을 넣을 때와 상태를 읽을 때(2초)마다 허용 목록에 없고 허용 중도 아닌 짝을 지운다. 화면이 허용 목록을 한 번도 넣지 않았으면 지우지 않는다.
- 짝이 된 앱은 허용 목록 인증으로 `GET /v1/info`를 불러 호스트 정보를 얻는다. 모양은 §4.2와 같다:

```json
{
  "hostId": "h_4be0c7a1",
  "hostName": "작업용 Mac",
  "fqdn": "rd-mac-ab12cd34.example-tailnet.ts.net",
  "protocol": 1,
  "appVersion": "0.1.0",
  "buildCount": 1,
  "updatePage": "https://…/"
}
```

  `updatePage`는 I.2대로 열렸을 때만 있다. `hostId`·`hostName`·`fqdn`은 §4.3 `approved` 응답의 `host`와 같은 값이다.
- tailnet lock: lock이 켜진 tailnet에서 링크의 키로 처음 들어온 iPhone 노드는 서명 기기에서 서명될 때까지 호스트의 netmap에 없어 짝 맺기가 끝나지 않는다. 키를 실은 QR이면 화면에 "서명한 뒤 새 QR로 다시 페어링하세요"를 보인다. 서명된 뒤에는 이미 tailnet에 든 노드라 새 QR의 키를 쓰지 않는다.
- 로그(`core.log`)에는 요약만 남긴다(QR을 엶과 키의 유무, 요청을 받음, 허용·거절·답 없이 끝남, 실패 종류). 비밀·키·확인 숫자·이름·주소는 남기지 않는다.

## C. 설치 세션 (§4.4)

### C.1 상태 전이

```
created → manifest_served → downloading → completed | expired | failed
```

`created`와 `manifest_served`에서도 바로 `expired`나 `failed`가 될 수 있다. 끝난 상태는 다시 바뀌지 않고, 그 토큰의 `/i/*` 요청은 410 `session_expired`다. 같은 빌드를 다시 게시해도 마찬가지다.

### C.2 완료

- 보낸 바이트 범위를 합쳐 `[0, size)` 전체를 덮으면 `completed`다. 한 번의 200 응답이든, 여러 Range 응답의 합이든 같다. 같은 범위를 반복해 받거나 겹친 부분은 한 번만 센다.
- 응답이 쓰기 오류로 끊기면 마지막 조각은 보낸 것으로 치지 않는다.
- 범위가 둘 이상인 Range 요청(`bytes=0-9,20-29`)은 multipart 대신 파일 전체를 200으로 보낸다.
- `bytesServed`(상태 응답과 `session` 이벤트)는 지금까지 보낸 서로 다른 바이트 수다. `size`를 넘지 않는다.

### C.3 실패(`failed`)

다음 경우 세션은 `failed`가 되고 `session` 이벤트가 나간다. 진행 중인 IPA 전송은 바로 끊긴다.

| 원인 | 시점 |
| --- | --- |
| 빌드 게시 취소(`HostCore.unpublish`) | 그 빌드의 열린 세션 전부 |
| `HostCore.setDevices`에서 세션을 만든 노드가 빠짐 | 그 노드의 열린 세션 전부 |
| 서빙 때 사본이 바뀐 것을 발견(409 `build_changed`) | 그 세션 |
| IPA 읽기 오류 | 그 세션 |
| `HostCore.stop` | 열린 세션 전부 |

노드를 허용 목록에 다시 넣어도 `failed` 세션은 살아나지 않는다. 새 세션을 만들어야 한다.

### C.4 만료(`expired`)

- 만료는 시간으로만 일어나고, IPA 전송이 진행 중인 세션은 만료시키지 않는다(주기 정리와 상태 조회 모두).
- 만료 시각을 넘긴 전송이 끝나면 그때 판정한다. 파일 전체를 덮었으면 `completed`, 아니면 `expired`.
- 한 응답은 세션 생성 후 600초(`SessionMaxTTL`)를 넘겨 이어지지 않는다. 그 시각에 쓰기 기한이 걸려 전송이 끊긴다.

### C.5 게시본 사본 (§4.4, §7, §12)

- 호스트 로직은 `publishDir` 안에 `.rd-snapshots` 폴더를 만들어 소유한다. 시작할 때 비우므로 한 `publishDir`는 한 번에 호스트 하나만 쓴다.
- 게시하면 IPA를 `.rd-snapshots/<buildId>.ipa`로 복제(APFS clonefile, 안 되면 복사)하고 읽기 전용(0400)으로 둔다. 크기·SHA-256은 이 사본에서 계산해 `BuildDescriptor`의 값과 비교한다(다르면 `hash_mismatch`).
- 서빙은 이 사본에서만 한다. 게시 뒤 앱이 원본 파일을 바꾸거나 지워도 이미 게시한 빌드의 내용은 바뀌지 않는다. 새 내용을 내보내려면 다시 게시한다.
- `.rd-snapshots` 안의 파일은 게시할 수 없다(`path_outside_publish_dir`).
- 이미 게시된 빌드 id를 다시 게시하면 기존 사본을 그대로 쓰고 설명(`BuildDescriptor`)만 바꾼다.
- 세션 생성 때 사본의 크기·SHA-256을 다시 계산한다. 매니페스트·IPA 서빙 때는 사본의 파일 식별자(inode)·크기·수정 시각이 게시 때와 같은지 확인한다. 다르면 409 `build_changed`다. §12의 "서빙 직전에도 크기·해시를 확인한다"는 이 두 확인을 뜻한다.
- 게시 취소와 `HostCore.stop`은 사본을 지운다.

## D. 이벤트 (§10)

### D.1 `denied` 이벤트 속도 제한

같은 노드·같은 경로의 `denied` 이벤트는 5초에 하나만 보낸다. 그사이 생략한 수는 다음 이벤트의 `suppressed`에 담는다(생략이 없으면 필드가 없다). 요청 자체는 매번 거부된다.

```json
{
  "type": "denied",
  "path": "/v1/info",
  "reason": "not_paired",
  "nodeName": "rd-phone-ab12cd34",
  "suppressed": 12
}
```

### D.2 큐가 찼을 때

이벤트 큐는 256개와 인코딩한 페이로드 8MiB를 함께 제한한다. 넘치면 `denied`, `log`, `state`, `device-log`, `device-crash` 중 가장 오래된 것부터 버린다. `pair-request`, `pair-decided`, `device-added`, `session`은 큐에 이것들만 남았을 때만 가장 오래된 것을 버린다. 한도를 혼자 넘는 이벤트는 들어가지 않는다. 버린 수는 다음 이벤트로 `log`가 알린다.

```json
{
  "type": "log",
  "level": "warn",
  "message": "event queue full: dropped 3 events"
}
```

## E. 설치 웹 페이지

Mac 호스트는 RemoteDebug iPhone 앱 없이 Tailscale 공식 앱만 켠 기기가 Safari로 페어링하고 빌드를 설치할 수 있는 페이지를 같은 주소(`https://<fqdn>/`)에서 내준다. 페이지 파일은 호스트 로직 패키지의 리소스다(`Packages/SwiftailHost/Sources/RDHostLogic/Resources/web`). iPhone 앱의 내장 VPN 경로는 그대로다.

### E.1 경로

| 메서드·경로 | 인증 | 응답 |
| --- | --- | --- |
| `GET /` | 없음 | 페이지(`text/html; charset=utf-8`) |
| `GET /assets/install.css` | 없음 | `text/css; charset=utf-8` |
| `GET /assets/install.js` | 없음 | `text/javascript; charset=utf-8` |
| `GET /assets/logic.js` | 없음 | `text/javascript; charset=utf-8` |

- 경로는 글자 그대로 같아야 한다. `/foo`, `//`, `/index.html`, `/assets/`, `..`·`.` 조각, 퍼센트 인코딩(`%2e`, `%2F`, `%61`), 역슬래시, 하위 경로는 모두 404 `not_found`(§8 형식)다. 디렉터리 목록은 없다.
- `HEAD`는 본문 없이 같은 헤더를 준다. 다른 메서드는 405 `method_not_allowed`와 `Allow: GET, HEAD`다.
- 쿼리 문자열은 무시한다.

모든 페이지 응답(405 포함)에 붙는 헤더:

```
Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'
X-Content-Type-Options: nosniff
Referrer-Policy: no-referrer
Cache-Control: no-store
X-Frame-Options: DENY
X-RD-Protocol: 1
```

인라인 스크립트·스타일, 외부 리소스, 쿠키는 쓰지 않는다.

### E.2 허용 목록 밖의 기기

- 페이지 경로는 노드 신원을 확인하지 않고, `denied` 이벤트를 보내지 않으며, `denied` 속도 제한(D.1)에 세지 않는다.
- 페이지 파일에는 빌드 정보가 없다. 허용 목록 밖의 기기는 페이지를 받을 수 있지만 `/v1/*`와 `/i/*`는 지금처럼 403 `not_paired`다. 할 수 있는 것은 페어링 요청(§4.3)뿐이다.
- 다른 경로의 응답과 인증은 바뀌지 않는다.

### E.3 페이지가 쓰는 API

페이지는 같은 출처의 `/v1/*`를 iPhone 앱(`HostAPI`)과 같은 방식으로 부른다. 응답에 `X-RD-Protocol: 1`이 없거나 값이 다르면 앱과 같이 연결 실패·규약 불일치로 본다.

1. 열 때 `GET /v1/builds`. 200이면 목록, 403 `not_paired`면 페어링 입력, 그 밖의 오류면 앱과 같은 안내와 ‘다시 시도’.
2. 페어링: 코드는 앱과 같은 규칙으로 정규화한다(대소문자·하이픈·공백·탭 무시, O→0, I/L→1, U와 영숫자가 아닌 글자 거부, 8자). 본문은 `{"code":<정규화한 8자>,"deviceName":<기본 iPhone(Safari), UTF-8 200바이트까지>,"platform":"Web","clientVersion":"web-1"}`다. 주소의 `#code=<코드>` 조각이 있으면 입력란에 미리 넣고 조각을 지운다(자동으로 보내지는 않는다).
3. 승인 대기: `GET /v1/pair/request/{requestId}`를 1초마다 묻는다. 마감은 120초와 `expiresAt` 중 이른 쪽이고, 마감이 지나면 한 번 더 묻는다. 요청 id와 마감은 `sessionStorage`에 두어 새로고침해도 이어 간다(저장소가 없으면 이어 가지 못할 뿐 동작한다).
4. 설치: `POST /v1/builds/{id}/sessions` 뒤 `GET /v1/sessions/{sessionId}`를 1초마다, 최대 600초 묻는다. 같은 빌드의 설치가 진행 중이면 새 세션을 만들지 않는다.
5. 페이지 아래에 `GET /v1/info`의 `hostName`과 `fqdn`을 보여 준다(허용 목록에 든 뒤에만 받는다).

### E.4 설치 주소 확인

세션 응답의 `installUrl`이 다음을 모두 만족할 때만 ‘설치 창 열기’ 링크(`<a href="itms-services://…">`)를 보여 준다. 링크는 사용자가 직접 누른다. 페이지가 비동기 호출 뒤에 스스로 이동하지 않는다.

- `itms-services://?`로 시작한다(스킴 소문자, authority·경로 없음). 조각(`#`)과 공백이 없다.
- 쿼리는 `action`과 `url` 두 항목뿐이고 각각 한 번, `action`은 `download-manifest`다.
- `url`을 디코딩한 값이 정확히 `<location.origin>/i/<43자 base64url 토큰>/manifest.plist`다. 출처가 글자 그대로 같아야 하므로 다른 호스트, `http`/`https` 차이, 명시한 포트, 사용자 정보는 받지 않는다.
- 같은 응답의 `manifestUrl`과 같다.

페이지가 받는 주소는 iPhone 앱의 `isTrustedInstallURL`도 받는다(`Packages/WebPage` 테스트가 확인한다).

### E.5 한계

- iPhone에서 Tailscale VPN이 켜져 있어야 페이지와 설치가 동작한다. tailnet의 HTTPS 인증서가 켜져 있어야 한다(iOS 설치기는 `https` 매니페스트만 받는다).
- 승인되는 것은 브라우저가 아니라 iPhone의 tailnet **노드**다. 승인한 뒤에는 그 iPhone에서 Mac에 닿는 모든 앱과 브라우저가 같은 허용을 쓴다.
- 페이지를 새로고침하면 진행 중이던 설치의 확인은 이어 가지 않는다. Mac의 세션은 제한 시간이 지나면 만료되고, 다시 설치하면 새 세션을 연다.

## F. 빌드 아이콘 (§4.1)

`BuildDescriptor`에 선택 필드 `icon`을 더한다. 값은 앱 아이콘 PNG의 base64(표준 알파벳, 패딩 포함) 문자열이다.

- Mac 앱은 `.app` 원본에서 가져온 빌드에만 넣는다. `Info.plist`의 `CFBundleIcons > CFBundlePrimaryIcon > CFBundleIconFiles`가 가리키는 PNG 가운데 가장 큰 것을 120×120 표준 PNG로 다시 쓴다. `.ipa` 원본이나 아이콘이 없는 빌드에는 키를 넣지 않는다.
- 아이콘을 담기 전에 가져온 빌드는 Mac 앱이 다시 시작해 게시를 되살릴 때 원본 `.app`이 남아 있으면 채운다.
- `HostCore.publish`는 `icon`이 64KiB(65536바이트)를 넘거나 PNG 서명(`89 50 4E 47 0D 0A 1A 0A`)으로 시작하지 않으면 `bad_request`로 거부한다. 받은 값은 `GET /v1/builds`에 그대로 싣는다. `id` 계산에는 쓰지 않는다.
- iPhone 앱은 `icon`이 없거나, base64가 아니거나, 64KiB를 넘거나, PNG가 아니면 아이콘만 버리고 빌드는 받는다. 아이콘이 없으면 이름 첫 글자 타일을 보여 준다.
- 설치 웹 페이지는 `icon`을 쓰지 않는다.

목록과 아이콘을 따로 받을 수 있다. 빌드 하나가 바뀔 때마다 모든 아이콘을 다시 보내지 않기 위해서다.

- `iconHash`(선택): `icon` PNG 바이트의 SHA-256, 소문자 16진수 64자. 호스트는 아이콘이 있는 빌드에 늘 싣고, 아이콘이 없으면 키를 넣지 않는다. 받는 쪽은 `icon`이 있으면 그 내용에서 다시 계산하고, 없으면 실려 온 값을 쓴다. 16진수 64자가 아니면 해시만 버린다.
- `GET /v1/builds`에 `X-RD-Icons: none`을 실으면 호스트는 `icon`을 빼고 `iconHash`만 보낸다. 이 헤더가 없거나 값이 다르면 `icon`과 `iconHash`를 함께 보낸다. 두 모양의 `ETag`는 다르고, `200`과 `304` 모두 `Vary: X-RD-Icons`를 싣는다(본문을 압축할 수 있으면 `Accept-Encoding`도 붙는다).
- `GET /v1/builds/{id}/icon`은 그 빌드의 PNG를 `Content-Type: image/png`로 준다. 인증은 `GET /v1/builds`와 같고 모든 리스너(tailnet, 직접 연결, 공식 Tailscale)가 받는다. `ETag`는 따옴표로 감싼 `iconHash`, `Cache-Control`은 `private, max-age=31536000, immutable`이다. `If-None-Match`가 맞으면 본문 없이 `304`다. 빌드가 없으면 404 `build_not_found`, 빌드에 아이콘이 없으면 404 `not_found`다.
- iPhone 앱은 목록을 `X-RD-Icons: none`으로 받고, 아이콘을 `iconHash`별로 `Caches/RemoteDebug/BuildIcons`에 보관한다. 보관하지 않은 아이콘만 목록을 보여 준 뒤에 받는다. 같은 해시는 한 번만, 한꺼번에 4개까지 받고, 내용의 SHA-256이 `iconHash`와 다르면 버린다. 아이콘을 받지 못해도 새로고침은 실패하지 않으며 다음 새로고침 때 다시 받는다.
- 호환: 이전 iPhone 앱은 헤더를 보내지 않으므로 지금처럼 `icon`을 받는다. 이전 Mac 앱은 헤더를 무시하고 `icon`을 함께 보내며, 새 iPhone 앱은 그 아이콘을 그대로 쓰고 보관한다.

## G. iPhone 진단 로그

페어링한 기기는 진단 로그를 Mac에 보낼 수 있다. 호스트는 로그를 저장하지 않고 Mac 앱에 이벤트로 넘긴다.

### G.1 `POST /v1/logs`

인증은 다른 `/v1/*`와 같다(허용 목록, §3). 본문:

```
{"entries":[{"at":"2026-11-12T00:00:01.250Z","level":"info","source":"install","message":"설치 요청: …"}]}
```

- `entries`는 1~200개, 본문은 128KiB 이하. 어기면 400 `bad_request`.
- `at`은 ISO-8601(소수 초 허용). 읽지 못하면 호스트가 받은 시각으로 바꾼다.
- `level`은 `debug`, `info`, `warning`, `error` 가운데 하나. 그 밖의 값은 `info`로 바꾼다.
- `source`는 40바이트, `message`는 4096바이트에서 UTF-8 글자 경계로 자른다. 잘못된 UTF-8은 `?`로 바꾼다.
- 성공하면 202와 `{"accepted":<줄 수>}`.

### G.2 `device-log` 이벤트

```
{"type":"device-log","deviceId":"…","deviceName":"…","nodeName":"…","entries":[…]}
```

`deviceId`, `deviceName`, `nodeName`은 보낸 기기의 허용 목록 항목에서 채운다(본문 값이 아니다). 큐에서는 `denied`·`log`·`state`와 같이 낮은 우선순위라 큐가 차면 먼저 버린다(D.2).

### G.3 앱 동작

- iPhone 앱은 로그를 앱 데이터 폴더의 파일(`device-log.json`, 최근 2000줄)에 쌓고 보내면 지운다. 앱이 업데이트되거나 강제로 꺼져도 남아서 다음 실행에서 보낸다.
- 빌드 목록을 받은 뒤 자동으로 보낸다. 새로고침이 실패해도 Mac에 닿을 수 있으면(직접 경로가 있거나 VPN이 연결됨) 실패를 적은 로그를 바로 보낸다. 앱이 백그라운드에 있으면 보내지 않는다. 설정 > 진단 로그 > **Mac에 지금 보내기**로도 보낸다. 실패하면 남겨 두고 다음에 다시 보낸다.
- Mac 앱은 기기마다 `DeviceLogs/<기기 id>.jsonl`(4MiB에서 앞 절반을 버림)에 덧붙이고 **iPhone 로그** 화면에 보여 준다. MCP 도구 `remotedebug_device_logs`는 이 파일을 직접 읽는다.

## H. Mac에서 iPhone으로 파일 보내기

Mac 앱이 고른 파일을 페어링한 기기가 받는다. 빌드와 달리 설치 세션 없이 허용 목록 인증(§3)만으로 받는다.

### H.1 Swift 경계

| 메서드 | 입력 | 결과 |
| --- | --- | --- |
| `HostCore.publishResource(_:)` | `{"name","size","sha256","path"}`. `id`·`publishedAt`·`project`(H.6)는 생략 가능 | `r_…` 형식의 id를 가진 게시 |
| `HostCore.unpublishResource(id:)` | | 없는 id는 `resource_not_found` |

- `path`는 `publishDir` 안의 일반 파일이어야 한다(`path_outside_publish_dir`). 호스트 로직은 빌드처럼 `.rd-snapshots`에 사본을 만들고 사본의 크기·SHA-256을 확인한다(`hash_mismatch`). 이후 원본이 바뀌어도 사본만 내준다.
- `name`은 1~255바이트의 UTF-8 파일 이름. `/`, `\`, `:`, 제어 문자, `.`, `..`는 400 `bad_request`. 크기는 4GiB, 개수는 500개까지.
- `id`는 `"r_"` + `sha256("rd-resource\n" + name + "\n" + sha256)`의 앞 8자리 16진수다. 같은 이름·같은 내용을 다시 게시하면 같은 id로 설명만 바뀐다(구역 옮기기도 이렇게 한다).
- `HostCore.stop`은 사본을 모두 지운다. Mac 앱은 공유를 시작할 때 저장한 목록을 다시 게시한다.

### H.2 `GET /v1/resources`

```
{"resources":[{"id":"r_1a2b3c4d","name":"config.json","size":7,"sha256":"…","publishedAt":"2026-11-12T01:00:00Z"}]}
```

최근에 게시한 것부터. 허용 목록 밖이면 403 `not_paired`.

### H.3 `GET /v1/resources/{id}`

파일 내용. `Content-Type`은 확장자로 정한다. `mp4`·`m4v`·`mov`(영상)와 `mp3`·`m4a`·`wav`·`aac`·`aiff`·`aif`·`caf`·`flac`(오디오)은 해당 미디어 타입이고, 그 밖의 확장자는 `application/octet-stream`이다. `Content-Disposition: attachment; filename*=…`, `ETag: "<sha256>"`, `Cache-Control: no-store`. `Range`와 `HEAD`를 받는다. 범위는 하나만 처리한다. 범위가 둘 이상인 요청은 `multipart/byteranges` 대신 파일 전체를 200으로 보낸다. 스트리밍 클라이언트는 `Range`와 `If-Match: "<sha256>"`를 함께 보내며, 파일이 바뀌었으면 본문 없이 412 `Precondition Failed`를 받는다. 없는 id는 404 `resource_not_found`. 내려받는 중에 게시를 취소해도 이미 연 전송은 끝까지 간다.

### H.4 앱 동작

- Mac 앱: 사이드바 **보낸 파일**에 파일을 끌어 놓거나 **파일 보내기…**로 고른다. 사본을 `Published/Files/<id>`, 목록을 `resources.json`에 둔다. 이름이 같은 파일을 다시 넣으면 이전 것을 바꾼다. 폴더는 받지 않는다(압축해서 보낸다).
- 에이전트: `rd push <파일> [프로젝트]`, `rd files [프로젝트]`, `rd unpush <파일 id>`와 MCP 도구 `remotedebug_push_file`(`file_path`, `project`), `remotedebug_files`(`project`). 구역은 H.6.
- iPhone 앱: 빌드 목록을 받은 뒤 파일 목록을 받는다. 이 경로가 404 `not_found`면(이전 Mac 앱) 빈 목록으로 본다. **받기**는 크기와 SHA-256을 확인한 뒤 앱의 Documents에 같은 이름으로 저장한다(같은 이름은 바꾼다). Documents는 파일 앱의 "나의 iPhone > RemoteDebug"에 보인다. 다른 앱의 샌드박스에 직접 넣지는 않는다.
- 받기는 시스템 백그라운드 세션(식별자는 앱 번들 id 뒤에 `.files`)으로 한다. 앱이 백그라운드로 가거나 멈춰도 iOS가 이어 받고, 끝나면 앱을 깨운다. 끊기거나 취소하면 이어받기 데이터를 남겨 다음 받기에서 `Range`로 이어 받는다. 앱이 종료된 뒤 iOS가 앱을 다시 띄워 넘겨주는 전송은 시작할 때 넘긴 파일 정보로 크기·SHA-256을 확인해 저장하고, 진행 중인 전송은 이어서 보여 준다. 다시 띄운 앱은 전에 띄운 라이브 액티비티를 이어받고, 이어받을 전송이 없으면 "끊겼습니다"로 끝낸다.
- 받는 동안 라이브 액티비티(잠금 화면, Dynamic Island)에 진행을 보인다. 앱이 멈춘 동안에는 iOS가 진행을 알려 주지 않아 마지막 값에 머물고, 끝나면 완료·실패로 바뀐다.
- 화면: **파일** 탭(받는 중, Mac에서 보낸 파일, 이 iPhone에만 있는 파일. 프로젝트 구역이 있으면 H.6처럼 구역별 칸)과 파일마다 상세 화면(진행률·속도·남은 시간, 종류별 미리보기: 이미지·동영상·소리·PDF·텍스트·JSON, 종류·크기·보낸 시각·저장 위치·SHA-256 비교, 열기·다른 앱으로 보내기·파일 앱에서 보기, 이름·SHA-256·경로 복사).

### H.5 링크

`link`가 있는 항목은 링크다. 파일 없이 주소만 보낸다.

- `HostCore.publishResource`에 `{"name","link"}`를 넘긴다(`path`는 무시). `link`는 스킴이 있는 8KiB 이하의 주소다(`https://…`, `앱스킴://…`, `maps://?q=…`, `app-settings:`). 제어 문자는 400.
- 호스트 로직이 `size`를 0으로, `sha256`을 주소 글자의 SHA-256으로 채운다. `id` 규칙은 H.1과 같다.
- `GET /v1/resources`에 `"link":"…"`로 나온다. `GET /v1/resources/{id}`는 링크에 404 `resource_not_found`.
- Mac 앱: **보낸 파일**의 **링크 보내기…**, 웹 주소를 끌어 놓기, `rd link <주소> [이름] [프로젝트]`, MCP `remotedebug_push_link`(`url`, `title`, `project`). 이름이 없으면 주소에서 만든다(`호스트 – 경로 끝`). 같은 주소를 다시 보내면 이전 항목을 바꾼다.
- iPhone 앱: **파일** 탭의 "링크" 칸. 상세 화면에서 Safari나 그 스킴의 앱으로 열고(열 앱이 없으면 안내), 공유·주소 복사, 주소 구성(스킴·호스트·경로·프래그먼트·쿼리 항목)을 보인다. 받기는 없다.

### H.6 프로젝트 구역

파일과 링크는 프로젝트 구역 하나에 속하거나 공통 구역에 있다. 항목에 `project`가 있으면 그 프로젝트 구역이고, 없으면 공통이다.

```
{"resources":[
  {"id":"r_1a2b3c4d","name":"config.json","size":7,"sha256":"…","publishedAt":"2026-11-12T01:00:00Z","project":{"id":"0a1b2c3d4e5f","name":"SampleApp"}},
  {"id":"r_5e6f7a8b","name":"notes.txt","size":3,"sha256":"…","publishedAt":"2026-11-12T00:30:00Z"}
]}
```

- `project.id`: 1~64바이트의 영문자·숫자·`_`·`-`. Mac 앱은 프로젝트 폴더 경로 SHA-256의 앞 6바이트(16진수 12자리)를 쓴다. 경로와 폴더 이름은 보내지 않는다.
- `project.name`: 화면에 보일 프로젝트 이름. 1~255바이트의 UTF-8, 제어 문자 없음.
- `HostCore.publishResource`의 입력에 `project`를 함께 넘긴다. 모양이나 길이가 맞지 않으면 400 `bad_request`다. 같은 id를 다른 `project`로(또는 `project` 없이) 다시 게시하면 구역만 바뀐다.
- 호환: 공통 구역 항목에는 `project` 키가 없어 응답이 이전과 같다. 이전 iPhone 앱은 `project`를 무시하고 한 목록으로 보인다. 이전 Mac 앱의 목록에는 키가 없으므로 모두 공통이다. iPhone 앱은 모양이 맞지 않는 `project`를 공통으로 본다. Mac 앱의 `resources.json`도 같은 모양이라 이전 버전이 쓴 파일은 모두 공통으로 읽는다.
- `id` 규칙(H.1)에는 구역이 들어가지 않는다. 이름이 같은 파일은 구역이 달라도 하나만 두고(나중에 보낸 것이 이전 것을 바꾼다), iPhone은 받은 파일을 지금처럼 이름으로 Documents에 저장한다.
- Mac 앱: **보낸 파일**은 항목이 있는 프로젝트 구역을 이름순으로 보이고 **공통**을 마지막에 둔다. 도구 막대의 **넣을 구역**(연결한 프로젝트와 공통, 기본은 공통)이 **파일 보내기…**, **링크 보내기…**, 끌어 놓기에 적용된다. 앱 화면에서 그 앱 줄의 더 보기 메뉴 **파일 보내기…**는 그 프로젝트 구역에 넣는다. 항목의 오른쪽 클릭 **구역 옮기기**로 다른 구역에 옮긴다(id, 보낸 시각은 그대로). 프로젝트 연결을 끊어도 그 구역의 항목은 지우지 않고, 항목에 저장한 프로젝트 이름으로 계속 보인다.
- 에이전트: `project`는 연결한 프로젝트의 이름(대소문자 무시), `.xcodeproj`·`.xcworkspace` 경로, 또는 프로젝트 폴더 경로다. 비우거나 `공통`이면 공통 구역이다. 연결한 프로젝트와 맞지 않으면 보내지 않고 쓸 수 있는 프로젝트 이름을 오류로 돌려준다. 이름이 같은 프로젝트가 여럿이면 경로로 정한다. `rd files`와 `remotedebug_files`의 항목에는 `project`가 함께 나오고, `project`로 한 구역만 볼 수 있다(연결을 끊은 프로젝트는 저장된 이름으로 찾는다).
- iPhone 앱: 프로젝트 구역에 든 항목이 하나라도 있으면 **파일** 탭이 구역별 칸(프로젝트 이름순, **공통** 마지막)으로 나뉘고, 칸마다 링크 다음에 파일이 온다. 모두 공통이면 이전처럼 "링크", "Mac에서 보낸 파일" 칸으로 보이고 "공통" 제목은 없다. "받는 중"과 "이 iPhone에만 있는 파일" 칸은 그대로다. 상세 화면에 구역 이름이 나온다.

## I. iPhone 앱 자신의 업데이트 페이지

iOS는 앱을 바꾸는 동안 그 앱의 패킷 터널을 멈춘다. 그래서 RemoteDebug iPhone 앱은 자기 VPN으로 Mac의 설치 페이지(E)를 열어 자기 자신을 설치할 수 없다(2026-11-12 실기기에서 0.2.0 (6)·(7) 설치 실패). 이 업데이트만 Mac의 공식 Tailscale로 내준다.

### I.1 업데이트 페이지 서버 설정

Mac 앱이 `UpdatePageServing`(구현 `SwiftailUpdatePage`)으로 `UpdatePageServer.shared`에 넘기는 설정이다. 노드와 무관하게 프로세스에 하나다. 잘못된 설정은 아래 이유와 함께 거절한다(`publicURL`은 `/`로 끝나는 https 주소, `page`에는 `ipaPath`와 `bundleId`가 필요, `listen`은 루프백 주소).

```
{"listen":"127.0.0.1:0","publicURL":"https://<Mac>.<tailnet>.ts.net/remotedebug-update-<32자>/","page":{"bundleId","title","version","buildNumber","minOS","size","sha256","publishedAt","ipaPath","icon"}}
```

- `listen`은 루프백 주소만 받는다. 빈 문자열이면 서버를 멈춘다. 결과는 듣는 주소(`127.0.0.1:P`, 멈췄으면 빈 문자열)다.
- `publicURL`은 `/`로 끝나는 https 주소이거나 빈 문자열(경로가 아직 없음)이다. `page`가 없으면 "게시된 빌드 없음" 페이지를 낸다.
- 경로의 마지막 부분만 본다: `/`(안내와 `itms-services` 링크), `manifest.plist`, `RemoteDebug.ipa`, `icon.png`. 프록시가 앞 경로를 떼든 안 떼든 같다. IPA는 요청마다 `ipaPath`를 열고 크기가 `size`와 다르면 410.

### I.2 `/v1/info`의 `updatePage`

공식 Tailscale 업데이트 페이지 서버가 돌고 `page`와 `publicURL`이 모두 있으면 `/v1/info`에 `"updatePage":"<publicURL>"`을 더한다. 공식 Tailscale 경로가 열려 있지 않고 Mac 호스트에 게시된 `RemoteDebugPhone` 빌드와 HTTPS 기준 주소가 있으면 내장 Swiftail 업데이트 페이지 주소(`https://<fqdn>/update/`, I.4)를 `"updatePage"`로 돌려준다. iPhone 앱은 https 주소만 받아 페어링 정보에 저장하고, 앱 VPN이 꺼져 있을 때도 이 주소를 연다.

### I.3 앱 동작

- Mac 앱: 시작할 때 서버를 연다. 경로(`/remotedebug-update-<32자>`)와 포트는 `update-page.json`에 저장해 다시 쓴다. 게시된 빌드 중 번들 id가 `<앞부분>.RemoteDebugPhone`(기본 앞부분은 `Config/Signing.xcconfig`의 `RD_BUNDLE_PREFIX`, 다른 팀으로 서명한 앞부분도 포함)인 가장 최근 빌드를 자동으로 올린다. 설정 창 **고급 > iPhone 앱 업데이트**에는 공유 중일 때 바로 쓸 수 있는 내장 Tailscale 주소(`https://<fqdn>/update/`)와 공식 Tailscale 경로 제어를 함께 보인다. **공식 Tailscale로 열기**가 `tailscale serve --bg --yes --set-path <경로> http://127.0.0.1:<포트>`를, **닫기**가 `tailscale serve --https=443 --set-path <경로> off`를 실행한다. 공식 Tailscale 상태는 60초마다 다시 읽는다. 공식 Tailscale 명령은 `/Applications/Tailscale.app/Contents/MacOS/Tailscale`, `/opt/homebrew/bin/tailscale`, `/usr/local/bin/tailscale` 순서로 찾는다.
- iPhone 앱: RemoteDebug 앱에는 자기 업데이트 화면이 없다. 자기 빌드는 업데이트 앱이 설치한다(M.4). 업데이트 페이지는 업데이트 앱 없이 설치할 때 Safari에서 직접 연다. 앱은 `updatePage` 값을 페어링 정보에 저장만 한다.
- 에이전트 `status` 응답에 `updatePage`가 있다(공식 Tailscale 경로가 열려 있으면 그 주소, 아니면 게시된 `RemoteDebugPhone` 빌드가 있을 때 내장 Tailscale 주소).

### I.4 내장 Swiftail 노드의 업데이트 페이지(`/update/`)

Mac에 공식 Tailscale 앱이나 `tailscale serve`가 없어도, iPhone·iPad에서 Mac과 같은 Tailscale 계정의 공식 Tailscale VPN(또는 페어링·연결된 노드)을 켜면 Mac 앱의 내장 Swiftail HTTPS 서버(`https://<rd-mac>.<tailnet>.ts.net/update/`)에서 바로 RemoteDebug 앱을 설치할 수 있다.

- 경로(tailnet 리스너 전용, 직접 연결 `.direct`에서는 열지 않음, `GET`·`HEAD`만 허용):
  - `/update`: `301 Moved Permanently`로 `/update/`로 보낸다.
  - `/update/`, `/update/index.html`: 가장 최근 `RemoteDebugPhone` 빌드의 안내와 `itms-services://` 설치 링크를 담은 HTML(없으면 빈 안내).
  - `/update/manifest.plist`: `https://<fqdn>/update/RemoteDebug.ipa`를 가리키는 OTA 매니페스트(`application/xml`). 빌드나 HTTPS 주소가 없으면 404.
  - `/update/RemoteDebug.ipa`: 가장 최근 `RemoteDebugPhone` 빌드의 IPA(`Range` 지원, 전송 중 하드 링크 유지). 파일이 바뀌었으면 410, 빌드가 없으면 404.
  - `/update/icon.png`: 빌드의 PNG 아이콘(없으면 404).
- 접근 제어: 모든 `/update`·`/update/*` 요청은 먼저 tailnet 상대 신원을 확인한다. 허용 목록에 있거나 묶인 노드, 또는 `AccountIdentity.isSameAccount(selfLoginName, peer.loginName)`이 참인 같은 사람 Tailscale 계정 노드만 허용한다(태그 노드와 다른 계정은 403 `account_mismatch`). `accountJoinEnabled`(W절)가 꺼져 있어도 같은 계정의 업데이트 페이지 열람·설치는 허용하며, 허용 목록에는 추가하지 않는다.
- 보안 헤더: 모든 응답에 `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, `Referrer-Policy: no-referrer`를 붙이고 HTML에는 `X-Frame-Options: DENY`와 `Content-Security-Policy`를 붙인다. 매니페스트와 설치 링크의 주소는 요청 `Host` 헤더가 아니라 호스트의 HTTPS 기준 주소(`options.baseURL()`)로 만든다.

## J. 앱 QR의 1회용 Tailscale 키

앱 QR(B.5)의 링크에 선택 값 `k=<tskey-auth-…>`를 싣는다. iPhone은 tailnet에 아직 없으면 이 키로 로그인 없이 들어온 뒤 짝을 맺는다. 설치 페이지 코드 동선에는 키가 없다.

- 사용자가 설정 창 **고급**에 넣은 Tailscale OAuth 클라이언트(클라이언트 ID, 비밀값 `tskey-client-…`, 태그. 키체인 보관)로 Swiftail `AuthKeyIssuer`가 앱 QR을 열 때마다 키를 만든다: 토큰 요청(`POST https://api.tailscale.com/api/v2/oauth/token`, Basic 인증을 먼저 쓰고 실패하면 본문에 자격을 실어 한 번 더), 그다음 `POST …/tailnet/-/keys`. 본문은 `{"capabilities":{"devices":{"create":{"reusable":false,"ephemeral":false,"preauthorized":true,"tags":[<태그>]}}},"expirySeconds":300}`이고 수명은 제안과 같다. 토큰은 호출마다 새로 받고 쥐지 않는다. 만든 키는 지우지 않고 수명이 지나 스스로 끝난다.
- 저장할 때는 형식만 본다(ID·비밀값은 `A-Za-z0-9-_.~` 1~512바이트, 비밀값은 `tskey-client-`로 시작, 태그는 `tag:` + 영문으로 시작하는 영문 소문자·숫자·하이픈). 관리 API에는 보내지 않으므로, 클라이언트가 실제로 받아들여지는지는 다음 앱 QR을 열 때 안다. 기기 목록 API로 이 Mac이 같은 tailnet인지 보던 확인은 없앴다.
- 클라이언트에 필요한 권한은 `auth_keys`(쓰기)와 그 태그다. iPhone 노드는 그 태그를 단 노드가 되므로, 정책 파일이 그 태그에서 이 Mac의 443과 4747로 가는 연결을 허용해야 한다.
- 키를 만들지 못하면 키 없는 QR을 열고, 화면과 설정에 까닭을 보인다(`clientRejected`·`unauthorized`: 클라이언트가 지워졌거나 비밀값이 틀림, `forbidden`: 권한·태그 없음, `http(상태)`, `network` 등). 발급된 키를 링크에 실을 수 없으면(감싼 키 등) 키 없이 연다.
- 키는 저장하지 않고, 로그·오류·에이전트 응답에 넣지 않는다. tailnet lock의 감싼 키는 만들지도 싣지도 않는다.
- 에이전트의 키 없는 앱 페어링 제안(`remotedebug_pairing_offer` / `rd pair-app`, V.1)은 OAuth 클라이언트를 코어에 넘기지 않아(`oauthClient: nil`) 키를 만들지 않으며, 생성된 링크의 쿼리·조각에 `k` 매개변수가 없음을 확인한 뒤에만 반환한다.

## K. 에이전트 요청

현재 앱에서는 꺼져 있다(`AgentFeature.isEnabled`가 `false`). Mac 사이드바와 iPhone 탭에 나오지 않고 Mac 앱은 상태 문서를 넘기지 않는다.

Mac 화면이나 페어링한 iPhone에서 쓴 요청을 Mac의 코딩 에이전트(Claude Code, Codex)에 넘기고 진행과 답을 돌려준다. 호스트는 요청을 이벤트로 넘기고 Mac 앱이 준 상태 문서를 그대로 내줄 뿐, 에이전트를 실행하지 않는다.

### K.1 `HostCore.setAgentBoard(_:)`

`GET /v1/agent`가 낼 문서 전체를 바꾼다(최대 2MiB). 호스트는 `enabled`만 읽는다. 노드를 다시 시작하면 비므로 Mac 앱이 시작할 때마다 다시 넘긴다.

```
{"enabled":true,"projects":[{"id":"3f9a1c2e7b10","name":"MyApp"}],"agents":["claude","codex"],"requests":[AgentJob]}
```

`AgentJob`: `id`, `text`, `project`, `projectName`, `agent`(`claude`|`codex`), `origin`(`Mac` 또는 기기 이름), `state`(`queued`|`running`|`done`|`failed`|`cancelled`), `createdAt`, `finishedAt`(끝났을 때), `activity`(실행 중 진행 내용의 끝 3000자), `output`(마지막 답이나 실패 이유, 8000자까지), `session`(이어 갈 수 있으면 에이전트 세션 id), `continues`(이어 간 앞 요청 id). `requests`는 새 것부터 최대 20개다. 프로젝트 `id`는 폴더 경로의 SHA-256 앞 12자라 경로가 iPhone에 가지 않는다.

### K.2 `GET /v1/agent`

허용 목록의 기기만. Mac 앱이 넘긴 문서를 그대로 낸다. 아직 없으면 `{"enabled":false,"projects":[],"agents":[],"requests":[]}`.

### K.3 `POST /v1/agent/requests`

```
{"text":"실패하는 테스트를 고쳐줘","project":"3f9a1c2e7b10","agent":"claude","continues":""}
```

- 허용 목록의 기기만. `enabled`가 false면 403 `agent_disabled`.
- `text`는 앞뒤 공백을 뗀 뒤 1바이트 이상 16KiB 이하의 UTF-8, 나머지는 128바이트 이하. 본문은 32KiB까지. 어기면 400.
- `continues`에 앞 요청 id를 넣으면 그 요청의 프로젝트·에이전트·세션으로 이어 간다(`project`, `agent`는 무시).
- 202 `{"id":"a_52d9a07e"}`. 호스트는 `agent-request` 이벤트를 넘긴다: `{"type":"agent-request","requestId","deviceId","deviceName","nodeName","text","project","agent","continues"}`.
- 진행과 결과는 `GET /v1/agent`의 `requests`에서 같은 `id`로 본다. Mac 앱이 받지 못하는 요청(없는 프로젝트, 설치되지 않은 에이전트)도 `failed`와 이유로 목록에 나온다.

### K.4 `POST /v1/agent/requests/{id}/cancel`

허용 목록의 기기만, `enabled`일 때만. 202 `{"ok":true}`와 `agent-cancel` 이벤트(`requestId`, `deviceId`, `deviceName`). 어느 기기든 목록의 요청을 멈출 수 있다.

### K.5 앱 동작

- Mac 앱: 사이드바 **에이전트**. 연결한 프로젝트와 에이전트를 골라 요청을 보낸다. 요청마다 로그인 셸(`zsh -lic`)로 프로젝트 폴더에서 `claude -p --output-format stream-json --verbose --permission-mode <모드> [--resume <세션>] -- <요청>`이나 `codex exec [resume <세션>] --json --skip-git-repo-check <샌드박스> -- <요청>`을 띄우고, 한 줄에 하나씩 나오는 JSON에서 글·도구 사용·마지막 답·세션 id를 읽는다. 같은 프로젝트의 요청은 한 번에 하나씩 순서대로 실행한다. 목록과 설정은 `agent-requests.json`에 둔다. 앱을 끄면 실행 중인 에이전트를 끝내고, 다시 열면 그 요청을 실패로 표시한다.
- 권한은 Mac에서만 고른다(기본 **프로젝트 파일 수정**): **읽기만**은 `--permission-mode plan` / `--sandbox read-only`, **프로젝트 파일 수정**은 `acceptEdits` / `workspace-write`, **모든 권한**은 `bypassPermissions` / `--dangerously-bypass-approvals-and-sandbox`. iPhone은 권한을 바꿀 수 없다.
- **페어링한 iPhone의 요청 받기**는 기본으로 꺼져 있다. 꺼져 있어도 iPhone은 `GET /v1/agent`로 목록을 본다.
- iPhone 앱: **에이전트** 탭. 탭이 보이는 동안 `GET /v1/agent`를 6초마다(끝나지 않은 요청이 있으면 2초마다) 받는다. 이 경로가 404 `not_found`면(이전 Mac 앱) Mac 앱을 업데이트하라고 안내한다. 요청을 누르면 진행·답을 보고, 멈추거나 이어서 요청한다.
- 확인한 것: 호스트 경로(`RDHostLogicTests`의 `AgentTests`), Mac 실행기(가짜 실행기 시험), `claude` 2.1.322의 실제 `stream-json` 출력과 `codex` 0.167.2의 실제 `--json` 실패 출력. `codex`의 성공 출력(`agent_message`)과 실제 iPhone에서 보낸 요청은 확인하지 않았다.

## L. iPhone 크래시 기록

페어링한 기기는 크래시 기록을 Mac에 보낼 수 있다. 호스트는 기록을 저장하지 않고 Mac 앱에 이벤트로 넘긴다.

### L.1 `POST /v1/crashes`

인증은 다른 `/v1/*`와 같다(허용 목록, §3). 본문은 기록 하나다.

```
{"kind":"ips","name":"Sample-2026-11-13-140501.ips","bundleId":"com.example.sample","appVersion":"1.2 (7)","crashedAt":"2026-11-13T05:05:01.000Z","text":"…"}
```

- `kind`: `ips`(iOS가 만든 크래시 파일, 사용자가 iPhone 앱으로 넘긴 것), `metrickit`(앱이 자기 크래시를 MetricKit에서 받은 JSON), `feedback`(사람이 앱에서 쓴 피드백, `text`가 내용). 다른 값은 `400 bad_request`.
- `image`: 선택. 사진 한 장(JPEG나 PNG)의 base64. 옛 클라이언트가 쓰던 필드이고 계속 받는다. `kind`가 `feedback`일 때만 받고, 풀었을 때 1MB를 넘거나 base64가 아니면 `400 bad_request`.
- `attachments`: 선택. 사용자가 피드백에 붙인 사진과 파일의 배열 `[{"name":"photo-1.jpg","type":"image/jpeg","base64":"…"}]`. `kind`가 `feedback`일 때만 받고 5개까지다. 하나는 풀었을 때 1MB(1,048,576바이트), 모두 합쳐 1536KB까지이고, 넘거나 비었거나 base64가 아니면 `400 bad_request`. 합계 1536KB는 base64로 2MB여서 `text` 한도와 함께 본문 한도 4MB에 들어간다. `name`은 경로 마디와 제어 문자, 앞의 점을 없애고 100바이트로 줄인다. `type`(MIME)은 100바이트에서 자르고 없으면 `application/octet-stream`이다. 이 필드를 모르는 옛 호스트는 무시하고 글만 받는다.
- `checks`: 선택. 확인 목록(L.4)에 사용자가 고른 답의 배열 `[{"id":"pay.sheet","title":"…","answer":"보임","note":"…","build":"59","answeredAt":"2026-11-13T05:05:01.000Z"}]`. `kind`가 `feedback`일 때만 받고 50개까지다. `answer`가 빈 글자면 아직 답하지 않은 항목이다. `id`가 비면 `400 bad_request`, 나머지 글자는 길이를 잘라 받는다(`title` 600, `answer` 120, `note` 800, `build`와 `answeredAt` 40바이트). 개발 빌드만 보낸다. 이 필드를 모르는 옛 호스트는 무시한다.
- `message`: 선택. 사용자가 쓴 글만 따로 적은 값이다(`kind`가 `feedback`일 때만 읽는다. 글 없이 보냈으면 빈 글자). `text`의 맨 앞에도 같은 글이 있지만, Mac 앱은 이 값으로 글과 그 아래의 로그를 가른다(L.3의 이슈로 올리기). 64KB(65,536바이트)에서 자른다. `RemoteDebugFeedback` 패키지와 iPhone 앱이 보낸다. 이 필드를 모르는 옛 호스트는 무시하고, 옛 클라이언트의 기록에는 없다.
- `text`: 원문. 비어 있거나(빈칸과 줄바꿈뿐인 것 포함) 1536KB를 넘으면 `400 bad_request`. 본문 전체는 4MB까지 읽는다. 사람이 글 없이 보낸 피드백(첨부, 로그, 확인 목록의 답만 있는 것)은 `RemoteDebugFeedback` 패키지가 첫 줄에 `(글 없이 보냄)`을 적고 그 아래에 앱·기기 정보를 붙여 보내므로 `text`가 비지 않는다.
- `name`, `bundleId`, `appVersion`: 200바이트에서 자른다. `crashedAt`이 ISO-8601 시각이 아니면 받은 시각으로 바꾼다.
- 응답: `202`와 `{"accepted":1}`.

### L.2 `device-crash` 이벤트

```
{"type":"device-crash","deviceId":"d_…","deviceName":"…","nodeName":"rd-phone-…","report":{…}}
```

`report`는 L.1의 본문을 정리한 것이다.

### L.4 `GET /v1/feedback/checklist/<bundleId>`

에이전트가 개발 빌드의 사용자에게 남기는 확인 목록이다. 인증은 `POST /v1/crashes`와 같다(허용 목록의 기기, §3). `bundleId`는 영문, 숫자, 점, 붙임표이고 255바이트 이하이며, 아니면 `400 bad_request`.

```
{"bundleId":"com.example.app","updatedAt":"2026-11-13T05:05:01Z","items":[{"id":"pay.sheet","title":"결제 화면이 열린다","place":"설정 › 결제","steps":"결제를 누른다","expect":["금액이 보임"],"choices":["보임","안 보임","모르겠음"],"since":59,"stage":"결제"}]}
```

- 남긴 목록이 없으면 `200`과 `{"bundleId":"…","items":[]}`를 준다.
- 항목: `id`(영문, 숫자, 점, 밑줄, 붙임표, 64자까지, 목록 안에서 하나뿐), `title`(200자), `place`(선택, 200자), `steps`(선택, 2000자), `expect`(10줄까지, 한 줄 300자), `choices`(서로 다른 답 2~6개, 한 개 40자. 비우면 `통과`, `실패`, `확인 못함`. `확인 못함`은 해 보지 못했다는 답이라 실패와도, 아직 답하지 않은 것과도 다르다), `since`(선택, 이 항목이 바뀐 빌드 번호. 그보다 앞선 빌드에서 고른 답은 세지 않는다), `stage`(선택, 묶음 이름, 80자). 목록 하나에 50개까지이고, 저장한 JSON이 256KB(262,144바이트, `FeedbackChecklist.maxEncodedBytes`)를 넘지 않아야 한다(글자 수 한도를 다 채운 50개는 800KB쯤이라 따로 둔 한도다). 한도를 넘는 목록은 자르지 않고 저장할 때 까닭과 함께 거절한다. 호스트는 저장된 파일을 이 크기까지 그대로 주고(더 큰 파일은 빈 목록), 패키지는 512KB까지 받으므로 저장된 목록은 언제나 앱에 닿는다.
- Mac 앱은 목록을 호스트 저장 폴더의 `FeedbackChecklists/<bundleId>.json`에 앱마다 하나씩 둔다. 에이전트 명령 `checklist <번들 ID> [항목 JSON 파일|clear]`과 MCP 도구 `remotedebug_feedback_checklist`(`bundle_id`, `items`, `clear`)가 바꿔 넣고, 읽고, 지운다.
- `RemoteDebugFeedback` 패키지는 Debug 빌드에서만 이 목록을 쓴다. 피드백 화면을 열 때 받아 가고, 받은 것은 앱 데이터 폴더의 `./RemoteDebugFeedbackChecks/checklist.json`에 하나만 남겨 Mac에 닿지 않을 때 보인다. Mac의 목록이 비어 있으면 앱이 코드로 정한 목록(`RemoteDebugFeedback.checklist`)을 쓴다. 답은 `answers.json` 하나에, 지금 목록에 있는 항목 것만 남긴다(메모는 200자까지). 답은 L.1의 `checks`로 피드백과 함께 가고, 메일 경로에서는 암호화한 `.afdiag` 안의 `checklist`에 들어간다(`answer`는 `unchecked`, `passed`, `failed`, `untested` 가운데 하나이고 고른 답은 `choice`에 있다). 메모만 적은 항목은 답한 것으로 세지 않는다. 피드백 화면에서 답하지 않은 항목만 볼 수 있고 답을 모두 지울 수 있다. Release 빌드에는 이 기능의 코드와 파일이 없다.
- Mac 앱은 받은 답을 그 피드백의 원문 끝에 `확인 목록의 답`으로 적는다.

### L.3 앱 동작

- iPhone 앱은 자신의 크래시를 MetricKit에서 받아 다음 실행 때 기록으로 만든다. 다른 앱의 기록은 iOS가 앱에 내주지 않으므로, 사용자가 설정 앱의 분석 데이터에서 `.ips` 파일을 공유로 넘기거나 파일에서 가져온다.
- iPhone 앱의 빌드 목록에서 설치된 앱마다 **크래시 기록**을 열면 그 앱(번들 ID가 같은 것)의 기록만 보이고, iPhone 설정 앱을 여는 버튼이 있다. 버튼은 분석 데이터 화면 주소(`App-prefs:Privacy&path=PROBLEM_REPORTING/DIAGNOSTIC_USAGE_DATA`)를 먼저 시도한다. iOS 27.2 시뮬레이터에서는 이 주소가 설정 앱의 첫 화면만 열었다.
- iPhone 앱의 설정 > 크래시·피드백에서 RemoteDebug 앱에 대한 피드백을 적어 보낸다. 사용자가 고른 사진과 파일(L.1의 `attachments` 한도까지), 최근 진단 로그 100줄을 붙일 수 있다. 사진은 긴 변 1600픽셀 아래의 JPEG로 줄여 한 장에 300KB를 넘지 않게 하고, 1MB가 넘는 파일은 자르지 않고 받지 않는다. 보내지 못한 기록의 첨부는 기록마다 파일 하나로 남겼다가 Mac이 받으면 지운다(기록은 50개까지).
- 다른 앱은 저장소 루트의 Swift 패키지 `RemoteDebugFeedback`(iOS 17 이상)을 넣는다. 패키지는 자기 크래시(`metrickit`)를 모아 보내고, 피드백 화면 하나에서 글, 사용자가 고른 사진과 파일(화면을 저절로 찍지 않는다. 한도는 iPhone 앱과 같다), 최근 로그(앱이 `log`로 남긴 줄과 이 앱의 시스템 로그 최근 15분, 300줄까지)를 받는다. 시스템 로그에서는 줄을 남긴 이미지가 앱의 실행 파일이거나 앱 번들 안의 이미지(앱이 넣은 프레임워크)인 것만 모은다. 시스템 라이브러리와 번들 밖의 이미지가 이 프로세스에서 남긴 줄은 하위 시스템 이름이 무엇이든 넣지 않고, `com.apple.`로 시작하는 하위 시스템의 줄은 앱 이미지가 남겼어도 뺀다.
- Debug 빌드의 피드백은 먼저 Mac으로 직접 보낸다(`feedback`). 요청은 그 iPhone의 RemoteDebug VPN을 지나므로 페어링한 기기의 요청으로 인증된다. Mac에 닿지 않으면 메일로 보내거나 저장했다가(30개, 합쳐 16MB까지. 넘으면 오래된 것부터 지운다) 다음에 보낸다. 고른 사진과 파일은 보낼 때까지 메모리에만 두고 따로 복사해 두지 않는다. Mac 주소가 없는 빌드는 메일만 쓴다.
- 패키지의 Release 빌드에는 Mac으로 보내는 코드(`POST /v1/crashes` 클라이언트, MetricKit 크래시 수집)가 컴파일되지 않는다. 메일만 쓰고 네트워크 요청을 하지 않는다. `scripts/check-feedback-release.sh <App.app 또는 App.ipa>`가 배포판에 Debug 전용 코드(확인 목록, Mac 전송)와 Mac 주소가 없는지 확인한다(`.ipa`·`.zip`은 풀어서 보고, 패키지가 없는 경로나 읽지 못한 파일이 있으면 실패로 끝난다). 패키지는 구성 이름이 아니라 컴파일 조건 `DEBUG`로 갈리므로, 스토어에 올리는 바로 그 구성의 결과물에 돌려야 한다.
- 로그 기록 동의: Release 빌드는 사용자가 설정의 동의 스위치(패키지가 주는 뷰. 이름과 쓰는 법은 패키지 안내 `Packages/RemoteDebugFeedback/README.md`에 있다)에서 설명을 읽고 동의하기 전에는 로그를 남기지도 모으지도 않고, 피드백 화면의 로그 붙이기 스위치도 보이지 않는다. 동의는 앱 데이터 폴더의 빈 파일 `RemoteDebugFeedback/recording-consent`로 남기고, 스위치를 끄면 메모리의 로그와 임시 폴더의 진단 파일, 쌓아 둔 기록, 확인 목록에 고른 답과 메모(`./RemoteDebugFeedbackChecks/answers.json`과 받아 둔 `checklist.json`, Debug 빌드에만 있다)를 지운다. 동의를 거둔 뒤에는 그 사이에 들어온 로그 줄도 남지 않는다(줄을 넣기 직전에 한 번 더 확인한다). Debug 빌드는 동의 없이 남긴다.
- 글이 비어도 첨부, 로그, 확인 목록의 답 가운데 하나가 있으면 보낸다.
- 같은 앱의 다른 기기(Apple Watch 등)가 남긴 로그는 앱이 자기 전송 수단으로 iPhone에 옮기고, 패키지가 기기 이름마다 가장 최근 묶음 하나(256 KiB까지, 기기 3개까지)를 두었다가 로그를 붙여 보낼 때 함께 넣는다. Mac으로 보내는 `text`에서는 `최근 로그` 아래에 빈 줄을 두고 `기기 기록: <이름> (<기기 종류>, <OS>, 앱 <버전>)`, `수집: <그 기기의 시각> (보내면서 요청해 받음 | 요청에 답이 없어 N분 전에 받아 둔 기록을 붙임…)`, `범위: <첫 줄 시각> ~ <마지막 줄 시각>, N줄` 세 줄과 그 기기의 줄이 온다. `.afdiag`에서는 `diagnostics.peers`의 배열이고 항목은 `source`, `device`, `os`, `appVersion`, `capturedAt`, `receivedAt`, `live`, `truncated`, `firstEntryAt`, `lastEntryAt`, `logs`다. Mac 앱은 이 부분을 따로 읽지 않고 글 그대로 보여 준다(이슈에는 로그처럼 올라가지 않는다). 옛 패키지에는 없다.
- 패키지가 Mac으로 보내는 `text`의 줄(`(글 없이 보냄)`, `앱:`, `기기:`, `보낸 시각:`, `첨부:`, `최근 로그`)과 확인 목록의 기본 답(`통과`, `실패`, `확인 못함`)은 기기 언어와 상관없이 이 글자 그대로다. Mac 앱이 글자 그대로 읽는 값이라 번역하지 않는다. 패키지 화면은 기본 답을 기기 언어의 이름으로 보이기만 하고, `checks`의 `answer`와 `.afdiag`의 `choice`에는 저장된 글자가 간다.
- 메일 본문: 사용자가 쓴 글, `---`, 아래 정보를 문제를 살펴보는 데만 쓰고 지울 수 있다는 한 줄, 앱 이름과 버전(빌드), OS 이름과 버전, 기기 종류(모델 식별자. 사용자가 붙인 기기 이름은 읽지 않는다), 검색용 표시 줄 `[rdfeedback:<번들 ID>:<빌드>]`의 차례다. 제목(`<앱 이름> 피드백`)과 그 한 줄은 패키지의 기본 문구라 기기 언어를 따르고(한국어, 영어, 일본어, 중국어 간체·번체, 그 밖에는 영어), 줄 이름 `App:`, `OS:`, `Device:`와 표시 줄은 어느 언어든 같은 ASCII 글자다. 메일함에서는 표시 줄로 찾는다. 암호화한 진단 파일에는 `diagnostics.app`(`bundleId`, `name`, `version`, `build`, `os`, `device`)이 함께 들어가, Mac 앱이 풀 때 어느 앱의 어느 빌드에서 온 것인지 목록에 적는다.
- 메일 경로: iOS 메일 작성 화면을 띄우고, 메일 계정이 없으면 `mailto:` 링크를 연다. 사용자가 고른 사진과 파일은 메일 작성 화면에 그대로 붙인다(`mailto:` 링크로는 붙일 수 없어, 메일 앱에서 직접 붙이라고 알린다). 공개키가 설정돼 있고 사용자가 로그를 붙이기로 하면, 로그를 JSON으로 묶어 암호화한 파일(`.afdiag`, 평문 2MB 이하)을 붙인다. Release 빌드에서는 사용자가 로그 기록에 동의한 뒤에만 로그 붙이기가 보이고, 꺼진 채로 시작한다. 진단 파일은 기기의 임시 폴더 한 곳에 한 개까지만 남고, 앱을 시작할 때와 새 파일을 만들기 전에 지운다.
- `.afdiag` 형식: 머리말 `AFDIAG1\0`(8바이트), 공개키 SHA-256의 앞 8바이트, HPKE 캡슐화 키 32바이트, 암호문. HPKE는 X25519, HKDF-SHA256, ChaCha20-Poly1305이고 info는 `AppFeedback diagnostics v1`, 평문은 LZFSE로 압축한 JSON(2MB까지)이다. 머리말 16바이트는 인증 데이터로 묶는다.
- 개인키는 Mac의 데이터 보호 키체인(서비스 `RemoteDebug feedback diagnostics`, 계정 `<프로젝트 이름> v1`)에 둔다. 항목의 공개키 지문을 조회 조건으로 써서 파일을 열 때 개인키 한 개만 읽는다. Finder, **크래시·피드백** 화면의 드롭과 **암호화된 진단 열기…**, MCP 도구 `remotedebug_import_diagnostics`가 같은 가져오기 경로를 쓴다. MCP 도구에 로컬 `file_path`를 주면 저장된 기록의 `id`나 오류 메시지가 돌아온다. 같은 파일을 다시 열면 기존 기록의 ID를 돌려준다. 이전 로그인 키체인 항목은 [기존 진단 키 이전](setup.md#기존-진단-키-이전)에서 복사한다.
- Mac 앱의 앱 화면(앱 줄의 더 보기 메뉴 > 크래시·피드백 보내기 추가)은 패키지를 쓰지 않는 프로젝트에 넣는 방법, 키 만들기, Mac 주소·메일 주소·공개키가 든 코드를 보여 준다.
- 실기기에서 확인하지 않은 것: 다른 앱의 요청이 VPN을 지나 Mac에 닿는지, 메일 작성 화면과 첨부, 받은 첨부를 Mac에서 푸는 전체 경로.
- 기록은 iPhone에 50개까지 남기고, 페어링한 Mac과 VPN이 연결되면 보내지 않은 것을 보낸다.
- Mac 앱은 `CrashLogs/`에 원문 파일과 `index.json`을 두고(200개까지) **크래시** 화면과 MCP 도구 `remotedebug_crash_logs`로 보여 준다. 같은 기기가 같은 내용의 기록을 다시 보내면 한 번만 남긴다. 기록 id는 `text`의 SHA-256 앞 6바이트(`c_` + 16진수 12자)이고, 사진이나 첨부가 있으면 그 내용의 해시까지 넣어 정한다(글이 같아도 첨부가 다르면 다른 기록이다. 첨부가 없는 기록의 id는 예전과 같다). 다른 기기가 같은 내용을 보내면 버리지 않고, 그 id와 기기 id로 만든 다른 id로 따로 둔다. 피드백의 첨부는 같은 폴더에 `<기록 id>-<순번>-<고친 이름>`으로 두고 기록을 지울 때(보관 한도로 밀려날 때 포함) 함께 지운다. Mac 앱은 첨부를 열거나 실행하지 않고 Finder에서 보여 주기만 하며, 목록 글에는 기록 아랫줄에 `첨부: <경로>`로 나온다.
- 처리함 표시와 보관: 기록마다 문의를 처리했다고 표시할 수 있다(`index.json`의 `handledAt`). Mac 앱의 **크래시·피드백** 화면의 **처리함으로 표시**, 에이전트 명령 `handled <기록 id> [undo]`, MCP 도구 `remotedebug_crash_logs`의 `id`와 `handled`(true는 표시, false는 표시 지우기)가 같은 일을 한다. 표시한 날부터 90일(`CrashLogStore.handledRetentionDays`)이 지나면 그 기록의 원문, 사진, 첨부 파일을 지운다. 지우는 때는 앱을 켤 때, 기록을 받을 때, 목록을 읽거나 화면에 보일 때다. 표시하지 않은 기록은 위의 수 한도로만 밀려난다. 목록 글에는 기록 아랫줄에 `처리함: <표시한 날> (<지울 날> 뒤에 첨부와 함께 지운다)`로 나온다.
- 이슈로 올리기: 연결한 프로젝트마다 GitHub 저장소(`owner/repo`)를 정하면(`projects.json`의 `issueRepo`, 자동 등록은 `issueAuto`) Mac 앱이 그 프로젝트의 피드백을 `gh issue create --repo … --title … --body-file <임시 파일>`로 올린다. 피드백이 어느 프로젝트 것인지는 그 프로젝트에서 게시한 앱의 번들 ID로 정하고, 주인 프로젝트나 저장소가 없는 기록은 올리지 않는다. 프로젝트 폴더의 git origin이 github.com이면 그 저장소를 권하지만 저장해야 쓰인다.
  - 저장소와 자동 등록은 Mac의 주인만 정한다: Mac 앱의 앱 화면(프로젝트의 더 보기 메뉴 > **이슈 저장소…**). 에이전트 명령 `issue-target <경로>`와 MCP 도구 `remotedebug_feedback_issue`의 `project_path`는 지금 값(저장소, 자동 등록, git origin이 권하는 저장소)을 읽기만 한다. 정하기, 지우기, 자동 등록 켜고 끄기(`issue-target`의 셋째 인자, MCP의 `repo`·`auto`)는 받지 않고, 사용자에게 그 화면에서 정해 달라고 하라는 안내로 거절한다.
  - 자동 등록은 주인이 그 화면에서 켰을 때만 켜져 있다(`issueAuto`가 `true`). 값이 없으면(`nil`) 꺼진 것이고, 저장소를 정하는 것만으로는 켜지지 않는다.
  - 올라가는 것은 정해 둔 것뿐이다: 사용자가 쓴 글(제목은 첫 줄 80자까지, 글이 없으면 `앱에서 온 피드백 · <버전>`), 앱 버전과 빌드, OS, 기기 종류(모델 식별자), 받은 시각, 확인 목록의 답(제목, 고른 답, 메모), 첨부 수와 로그가 붙었는지, 그리고 RemoteDebug가 앱 안 피드백에서 등록했고 로그와 첨부는 개발자의 Mac에만 있다는 끝줄. 로그 줄, 첨부 파일과 이름, 기기 이름, 번들 ID, 메일 주소, tailnet·호스트 이름, 경로는 넣지 않는다.
  - 사용자가 쓴 글은 L.1의 `message`에서 읽는다(`index.json`의 `message`). 그 값이 없는 옛 기록은 `text`의 첫 `\n\n---\n` 앞을 글로 본다. 그 줄도 없으면 어디까지가 글인지 알 수 없으므로 `text`를 글로 쓰지 않는다: 그 기록은 저절로 올리지 않고, 에이전트도 올리지 못하며, **이슈로 등록…**의 본문은 글 자리가 빈 채로 열려 주인이 직접 적는다.
  - 글, 확인 목록의 제목·답·메모는 올리기 전에 가린다(`FeedbackScrubber`. 위에서 아래 차례로 적용한다): `file:` 주소와 `~`·`/Users`·`/home`·`/Volumes`·`/private`·`/var`·`/tmp`·`/Library`·`/Applications` 아래 경로는 그 줄 끝까지 `[경로]`. 주소(`스킴://…`)는 모두 `[주소]`이고, 남기는 것은 `https://github.com/<owner>/<repo>`와 그 아래의 `/issues`, `/issues/<번호>`, `/pull/<번호>`뿐이다(쿼리, 조각, 포트, 로그인 정보가 붙으면 가린다). `Bearer …`, JWT, `ghp_`·`gho_`·`ghs_`·`ghu_`·`ghr_`·`github_pat_`·`sk-`·`xox?-`·`AKIA` 토큰과 16진수·base64 글자가 32자 이상 이어진 것은 `[토큰]`. `@`의 앞뒤에 글자가 붙은 것은 `[메일]`(한글 주소, 최상위 도메인이 없는 주소 포함). 기기 UDID와 MAC 주소는 `[기기]`. IPv4·IPv6(IPv4 대응 주소와 `%영역` 포함)는 `[IP]`. `*.ts.net`, `rd-mac-…`·`rd-phone-…`, `tail` 뒤에 16진수 4자 이상, `*.local`, `호스트:포트`는 `[호스트]`. 숫자 9개 이상의 전화번호 모양은 `[번호]`. 남은 `@이름`은 GitHub 알림이 가지 않게 끊는다. 가리는 규칙은 넉넉하게 잡혀 있어 긴 식별자나 `이름:숫자` 같은 글도 가려질 수 있다.
  - 페어링한 기기가 Debug 빌드에서 바로 보낸 피드백은 저장소가 있고 자동 등록이 켜져 있으면 받는 대로 올린다. 번들 ID는 기기가 적어 보내는 값이므로 한도를 둔다: 자동 등록은 프로젝트마다 한 시간에 5개(`ProjectsModel.autoIssueLimit`, `autoIssueWindow`)까지이고, 넘는 기록은 올리지 않은 채 목록에 까닭을 보이며 **이슈로 등록…**으로 직접 올릴 수 있다(한도는 Mac 앱을 다시 켜면 처음부터 센다). 메일에 붙어 온 `.afdiag`에서 넣은 기록은 저절로 올리지 않고, **크래시·피드백** 화면의 **이슈로 등록…**이 제목과 본문을 고칠 수 있게 보여 준 뒤 **등록**을 눌러야 올린다. 같은 단추로 다른 피드백도 올린다. 에이전트 명령 `issue <기록 id>`(MCP `remotedebug_feedback_issue`의 `id`)는 올라갈 제목과 본문만 돌려주고, `issue <기록 id> confirm`(`confirm: true`)이어야 올린다(주인이 정한 저장소에만 올라간다). 메일로 온 기록과 글을 가를 수 없는 기록은 에이전트가 올리지 못한다. `issues`는 올린 기록 목록이다.
  - `gh`는 자동이든 수동이든 한 번에 하나만 돌린다(나머지는 차례를 기다린다). 한 번이 60초(`GHIssueFiler.timeout`) 안에 끝나지 않으면 멈추고 실패로 남긴다. 이때 이슈가 이미 올라갔을 수 있으므로 안내는 저장소의 이슈 목록을 확인하고 다시 시도하라고 한다.
  - 올린 주소와 시각은 `index.json`의 `issueURL`, `issueFiledAt`에 남고 같은 기록은 다시 올리지 않는다. 목록 글에는 기록 아랫줄에 `이슈: <주소>`로, 화면에는 `이슈 #n` 링크로 나온다. 실패(`gh`가 없음, 로그인 안 됨, 저장소를 찾지 못함, 네트워크, 기한 넘김)는 짧은 안내로 남기고 기록은 그대로 두며 다시 시도하지 않는다. 라벨 `feedback`은 저장소에 있을 때만 붙는다(없으면 라벨 없이 한 번 더 올린다). 실제 `gh`로 올려 보는 확인은 하지 않았다.

## M. iPhone 앱 두 개와 공용 VPN 신원

iPhone 앱은 둘이다. RemoteDebug(스킴 `RemoteDebugPhone`)와 업데이트 앱(스킴 `RemoteDebugVPN`, 홈 화면 이름과 앱 안 제목 "RD 업데이트"). 두 앱은 각자 터널 확장을 갖고, 두 확장은 같은 소스(`Apps/iOSTunnel`)로 빌드한다.

- RemoteDebug: 다른 앱의 빌드 설치, 파일, 크래시·피드백, Mac 페어링. 자기 번들 ID의 빌드는 목록에서 뺀다.
- 업데이트 앱: Mac의 빌드 목록에서 RemoteDebug 앱의 번들 ID인 빌드만 보여 주고 설치한다. VPN 켜기·끄기와 로그인도 한다. 페어링 화면은 없다.

업데이트 앱의 대상·스킴 이름, 번들 ID(`<앞부분>.RemoteDebugVPN`), URL 스킴(`remotedebug-vpn`)은 이 앱이 VPN만 맡던 때의 것을 그대로 쓴다. 호스트 API와 메시지 형식은 바뀌지 않았다. 업데이트 앱도 같은 tailnet 기기로 `/v1/info`, `/v1/builds`, 설치 세션을 부르므로 Mac은 두 앱을 같은 페어링한 기기로 본다.

### M.1 공용 저장소

- App Group `group.<번들 ID 앞부분>.RemoteDebug`(Info.plist의 App Group 키)를 두 앱과 두 확장이 함께 쓴다.
- Swiftail 노드 상태(`identity.json`의 노드 키, tailnet lock 상태)는 공용 컨테이너의 `Library/Application Support/RemoteDebug/swiftail`에 둔다. 그래서 어느 앱이 VPN을 켜도 같은 tailnet 기기이고 Mac 페어링이 유지된다.
- 이전 버전의 상태 폴더(`tailscale`, `tailscale.replaced`)는 읽지 않고, 새 노드가 처음 `Running`이 되면 지운다. 로그인과 Mac 페어링은 새로 해야 한다([setup.md](setup.md#이전-버전에서-업데이트한-뒤)).
- 페어링한 Mac(`hostId`, 이름, 주소, 페어링 시각, `updatePage`)은 공용 설정의 `RemoteDebug.pairedHost`에 둔다. RemoteDebug 앱의 예전 값(앱만의 설정)은 처음 한 번 옮기고 `RemoteDebug.pairedHostMigrated`를 적는다. 공용 설정에 값이 이미 있으면 덮지 않는다. 업데이트 앱은 이 값을 읽기만 하고(Mac이 알려 준 이름·`updatePage`가 바뀌면 다시 저장한다), 앞으로 올 때마다 다시 읽어 Mac이 바뀌었으면 목록을 새로 받는다. 값이 없으면 "페어링한 Mac이 없습니다"와 RemoteDebug 앱을 여는 버튼을 보여 준다.
- 기기 식별자(기기 이름의 뒷부분)와 제어 서버 주소는 공용 설정(UserDefaults suite)에 둔다. RemoteDebug 앱의 예전 값은 처음 한 번 옮긴다.
- 확장은 켜지고 꺼질 때 공용 설정에 `{owner, connected, updatedAt}`을 적는다. `owner`는 VPN을 켠 앱의 번들 ID다.

### M.2 VPN을 켠 쪽 알아내기

앱은 자기 VPN이 꺼져 있을 때 기기에 100.64.0.0/10 주소를 가진 `utun` 인터페이스가 있으면 다른 앱의 VPN이 켜져 있다고 보고 연결됨으로 다룬다. 공용 설정의 `owner`가 짝 앱이면 짝 앱의 VPN으로 표시한다. 공식 Tailscale 앱의 VPN도 같은 식으로 잡힌다.

### M.3 서로를 여는 주소

```
remotedebug-vpn://vpn?action=connect&return=1     RemoteDebug → 업데이트 앱
remotedebug://vpn?action=connect&return=1         업데이트 앱 → RemoteDebug
```

- `action`: `connect`(그 앱의 터널로 VPN을 켠다. 다른 앱의 VPN은 iOS가 끈다), `disconnect`, `open`.
- `return=1`: 일을 마친 뒤 요청한 앱으로 돌아간다. 로그인이 필요하면 돌아가지 않고 그 앱에 머문다.
- 다른 `action`이나 `vpn`이 아닌 호스트는 VPN 요청으로 다루지 않는다(페어링 링크 `remotedebug://pair`는 J).

### M.4 업데이트

iOS는 앱을 설치하는 동안 그 앱과 그 앱의 터널 확장을 끝낸다. 설치할 앱의 터널이 VPN을 켜고 있으면 전송이 도중에 끊기므로, 각 앱은 상대 앱이 설치하고 설치 전에 VPN을 자기 터널로 옮긴다.

- RemoteDebug 업데이트: 업데이트 앱에서 한다. VPN이 업데이트 앱의 터널이 아니면(RemoteDebug의 터널, 다른 VPN, 꺼짐) 먼저 자기 터널을 켜고, 연결될 때까지 최대 20초 기다린 뒤 설치 세션을 만든다. 단계("VPN을 이 앱으로 옮기는 중", "VPN이 연결되기를 기다리는 중")를 빌드 줄에 보여 준다. 연결되지 않거나 로그인이 필요하면 설치를 시작하지 않고 이유를 보여 준다.
- RemoteDebug 앱은 지금 빌드를 처음 실행한 시각보다 늦게 게시된 자기 빌드가 Mac에 있으면 "업데이트 앱" 칸에 "새 RemoteDebug 빌드가 있습니다. 업데이트 앱에서 설치하세요."와 **업데이트 앱 열기**(`action=open`)를 보여 준다. 설정 > "이 앱"에도 같은 버튼이 있다. 업데이트 앱이 열리지 않으면 빌드 목록에서 RD 업데이트를 설치하라고 안내한다.
- 업데이트 앱 업데이트: RemoteDebug의 빌드 목록에서 설치한다. 업데이트 앱의 터널이 VPN을 켜고 있으면 RemoteDebug가 같은 순서로 VPN을 넘겨받은 뒤 설치한다. 다른 앱의 빌드를 설치할 때는 VPN을 건드리지 않는다.
- 넘겨받기(다른 앱의 VPN이 켜진 채 자기 터널을 켬)에서 iOS가 상대 터널을 내리는 동안 막 시작한 자기 연결을 곧바로 끊을 수 있다. 끊긴 이유가 확장이 보낸 오류가 아니면(iOS가 끊음) 실패로 보이지 않고 "연결 중"으로 둔 채, tailnet 인터페이스가 내려가기를 최대 8초 기다려 두 번까지 다시 켠다. 사용자가 끈 경우, 오류 없이 꺼진 경우(설정 앱·제어 센터), 확장이 보낸 오류는 다시 켜지 않고 그대로 보인다. 이 앱의 터널이 연결되면 넘겨받기가 끝나며, 그 뒤의 끊김은 평소 규칙을 따른다. 설치 전 넘겨받기에서 다시 켰으면 설치 기록에 횟수와 끊김 오류(도메인·코드)를 남긴다.
- 업데이트 앱이 없을 때 RemoteDebug를 업데이트하려면 공식 Tailscale을 켜고 I의 업데이트 페이지를 Safari로 연다.
- 두 앱 사이의 전환, 상태 이전, 페어링한 Mac 공유, VPN을 옮긴 뒤의 설치는 실기기에서 확인하지 않았다. 시뮬레이터 빌드와 단위 시험(저장소 이전, 빌드 고르기, VPN을 옮길지 정하는 규칙)만 통과했다.

## N. VPN 자동 켜기와 경로 표시

이 절은 tailnet(iPhone에서는 VPN)을 지나는 통신을 다룬다. 두 기기가 같은 네트워크에 있으면 Tailscale이 중계 서버를 거치지 않고 직접 주고받는다. 이 절은 앱이 VPN을 스스로 켜고 끄는 규칙과, 지금 경로가 직접인지 중계인지 알리는 필드를 정한다. VPN 없이 같은 네트워크에서 바로 주고받는 방식은 [O절](#o-같은-네트워크-직접-연결)에 있다.

실기기에서 확인하지 않았다. 단위 시험(켤지 정하는 규칙, 끄는 규칙, 모델의 설치·새로고침 흐름, 상태 필드의 인코딩)과 시뮬레이터 빌드만 통과했다. 시뮬레이터에서는 VPN 확장이 돌지 않는다.

### N.1 자동으로 켜기

앱이 Mac을 필요로 하는 동작을 시작할 때 VPN이 꺼져 있으면 이 앱의 VPN을 켠다. 해당 동작: 빌드 목록 새로고침(앱을 열 때와 앞으로 올 때 포함), 설치, 파일 받기, 진단 로그·크래시·피드백 보내기, 링크로 시작한 페어링.

다음을 모두 만족할 때만 켠다.

- 이 앱의 VPN도, 다른 앱의 VPN(M.2)도 켜져 있지 않다. 다른 앱의 VPN이 켜져 있으면 그것을 그대로 쓰고, 이 앱의 것으로 바꾸지 않는다.
- 이 앱의 VPN 구성이 iOS에 저장돼 있고 선택돼 있다.
- VPN 상태가 꺼짐이다. 연결 중, 로그인 필요, 오류 상태에서는 다시 켜지 않는다.

켠 뒤 연결될 때까지 최대 15초 기다리고, 그동안 VPN 칸과 설치 중인 빌드 줄에 "VPN 켜는 중…"을 보여 준다. 로그인이 필요하거나 연결되지 않으면 동작을 시작하지 않고 기존 안내를 보여 준다. 새로고침과 페어링은 나중에 VPN이 연결되면 이어 간다.

자동으로 하지 않는 것:

- VPN 구성 만들기. iOS의 "VPN 구성 추가" 동의가 필요하므로 사용자가 **VPN 켜기**를 눌러야 한다.
- 선택된 VPN 바꾸기. iOS 설정에서 다른 VPN(공식 Tailscale, 짝 앱)이 선택돼 있으면 사용자가 **VPN 켜기**를 눌러야 이 앱의 구성이 선택된다.
- 다른 앱의 VPN을 이 앱의 터널로 옮기기. **넘겨받기**, **이 앱으로 VPN 옮기기**, 짝 앱 설치 전의 넘겨받기(M.4)는 그대로 사용자의 동작으로만 일어난다.
- Tailscale 로그인.

### N.2 자동으로 끄기

앱이 자동으로 켠 VPN만 끈다. Mac이 필요한 일이 없는 채로 30초가 지나면 끈다. 다음이 남아 있으면 끄지 않는다: 진행 중인 설치와 iOS 설치기를 기다리는 설치 세션, 파일 전송, 새로고침, 로그·크래시 보내기, 진행 중이거나 VPN을 기다리는 페어링. 새 동작이 시작되면 30초를 다시 센다.

- 설치를 누를 때 어느 앱의 VPN도 켜져 있지 않아 설치 전에 이 앱의 VPN을 켠 경우(구성이 없거나 다른 VPN이 선택돼 있을 때, 업데이트 앱이 짝 앱을 설치할 때)도 자동으로 켠 VPN으로 본다. 설치 전송과 iOS 설치기를 기다리는 세션이 끝난 뒤 같은 규칙으로 끈다. 짝 앱이나 다른 앱의 VPN을 넘겨받아 설치한 경우는 원래 켜져 있던 VPN이므로 끄지 않는다.
- 사용자가 켠 VPN, 짝 앱이나 다른 앱의 VPN은 끄지 않는다. 사용자가 VPN을 켜거나 끄면, 또는 이 앱으로 넘겨받으면 그때부터는 자동으로 켠 VPN으로 보지 않는다.
- 로그인을 기다리는 동안에는 끄지 않는다.
- 앱이 백그라운드에서 멈춰 있는 동안에는 시간을 세지 못한다. 그때는 앱으로 돌아온 뒤에 끈다.

### N.3 상태의 경로 필드

`CoreStatus`와 `state` 이벤트의 상태에 선택 필드가 둘 생겼다. 값이 없으면 키도 없다. 이 필드를 모르는 쪽은 무시하면 된다.

- `peerPath`(터널 모드): 앱이 알려 준 피어까지의 경로(아래 `peer`).
- `peerPaths`(호스트 모드): 페어링한 기기별 경로. 키는 기기의 `nodeStableId`다. Mac 호스트(`SwiftailHostCore`)는 이 필드를 아직 내지 않는다. Swiftail이 경로를 이름으로만 묻기 때문이다.

경로 하나의 모양:

```json
{
  "direct": true,
  "addr": "192.168.0.10:41641",
  "relay": "tok"
}
```

| 필드 | 뜻 |
| --- | --- |
| `direct` | 중계 서버를 거치지 않고 피어와 직접 주고받으면 `true` |
| `addr` | 직접일 때 피어의 UDP 주소. 중계면 없다 |
| `relay` | 피어의 중계 지역 코드. 모르면 없다 |

- 피어에 지금 쓰는 UDP 주소가 있으면 직접이다. 없고 최근에 주고받은 것이 있으면 중계(`"direct": false`)다. 최근에 주고받은 것이 없는 피어는 경로를 모르므로 넣지 않는다.
- `backendState`가 `Running`일 때만 넣는다. 2초 상태 점검마다 다시 읽는다.
- 터널 모드에서 대상 피어가 정해져 있으면 확장은 점검마다 그 피어까지의 경로를 읽어 `peerPath`로 낸다.

앱과 터널 확장 사이의 상태 요청에 선택 필드 `peer`가 생겼다.

```
{"cmd":"status","peer":"rd-mac-ab12cd34.example-tailnet.ts.net"}
```

앱은 페어링한 Mac의 주소를 넣는다. 확장은 이름이 바뀌었을 때 노드(`SwiftailTunnelEngine.setPathPeer`)에 알린다. `peer`가 없는 요청은 이전과 같다.

### N.4 화면

- iPhone의 VPN 칸(두 앱 모두): 이 앱의 터널로 연결됐을 때 "연결됨 · 직접 연결(같은 네트워크)", "연결됨 · 직접 경로(중계 없음)", "연결됨 · 중계 서버 경유" 가운데 하나를 보여 주고, 경로를 모르면 "연결됨"만 보여 준다. "같은 네트워크"는 피어 주소가 사설 대역(10/8, 172.16/12, 192.168/16, 169.254/16, fe80::/10, fc00::/7)일 때만 붙인다. 다른 앱의 VPN이 켜져 있으면 경로를 알 수 없으므로 "연결됨"만 보여 준다.
- RemoteDebug 앱의 설정 > VPN 진단: 직접일 때 피어 주소도 보여 준다. 진단 로그에는 주소를 남기지 않는다.
- Mac 앱의 **기기** 화면: 최근에 주고받은 기기의 줄에 "직접 연결(같은 네트워크)", "직접 경로(중계 없음)", "중계 서버 경유"를 보여 준다.
- "직접 경로(중계 없음)"는 다른 네트워크에 있는 피어와 Tailscale로 중계 없이 주고받는다는 뜻이다. VPN 없이 쓰는 O절의 "직접 연결"과 구분하려고 다른 말을 쓴다.

### N.5 주문형 연결(선택)

RemoteDebug 앱의 설정에 "Mac에 연결할 때 VPN 자동으로 켜기(주문형)"가 있다. 기본은 꺼짐이고 값은 공용 설정의 `RemoteDebug.vpnOnDemand`에 둔다.

- 켜면 RemoteDebug 앱의 VPN 구성에 주문형 연결 규칙(연결 평가, 도메인은 페어링한 Mac의 주소, 필요하면 연결)을 저장하고 주문형 연결을 켠다. 끄거나 페어링한 Mac을 잊으면 규칙을 지운다. Mac이 바뀌면 규칙의 도메인을 바꾼다.
- VPN 구성이 없으면 켤 수 없다. 구성을 만들지 않는다.
- 업데이트 앱의 구성에는 규칙을 두지 않는다.
- 이 설정을 켜면 사용자가 VPN을 꺼도 iOS가 Mac 주소로 가는 연결을 볼 때 다시 켠다. N.2의 자동 끄기로 꺼진 VPN도 마찬가지다.
- iOS가 이 규칙으로 패킷 터널을 실제로 켜는지는 실기기에서 확인하지 않았다.

## O. 같은 네트워크 직접 연결

Mac과 iPhone이 같은 네트워크(같은 Wi-Fi)에 있으면 VPN 없이 직접 주고받는다. 빌드 목록, 파일 목록과 파일 받기, 진단 로그, 크래시·피드백 보내기가 여기에 해당한다. 직접 연결이 되지 않으면 N절대로 VPN을 자동으로 켜서 tailnet으로 보낸다. 앱 설치는 직접 연결이 되는 동안에도 VPN으로 한다(O.7).

실기기에서 확인하지 않았다(O.9). 호스트 쪽 리스너·인증·등록의 시험은 `DirectListenerTests`(`SwiftailHostServerTests`)와 `DirectTests`(`RDHostLogicTests`)에, iPhone 쪽 경로 선택의 시험은 `PhoneClientKitTests`에 있다.

모든 새 필드와 경로는 선택이다. 이 절을 모르는 iPhone 앱은 등록하지 않고 이전처럼 tailnet만 쓴다. 이 절을 모르는 Mac 앱은 등록 요청에 `404`를 돌려주고, iPhone 앱은 10분 동안 다시 묻지 않는다.

### O.1 직접 연결 리스너

호스트 모드의 호스트가 tailnet 리스너와 별도로 여는 HTTPS 리스너다. tailnet 상태(로그인, 연결)와 관계없이 열린다.

- 주소: 모든 인터페이스. 포트는 처음 열 때 빈 포트를 하나 골라 직접 연결 신원 폴더(`direct`)의 `direct.json`에 저장하고 계속 쓴다. 그 포트를 열 수 없게 되면 새 포트를 골라 저장한다.
- 받는 상대: 원격 주소가 사설(10/8, 172.16/12, 192.168/16, IPv6 fc00::/7)이나 링크 로컬(169.254/16, fe80::/10)일 때만 받는다. 그 밖의 주소(공인 주소, 100.64/10, Tailscale의 IPv6 대역 fd7a:115c:a1e0::/48, 루프백)는 TLS를 시작하기 전에 연결을 닫는다.
- TLS: 1.3만 받는다. 인증서는 이 리스너만 쓰는 자체 서명 P-256 키로, 처음 한 번 만들어 직접 연결 신원 폴더에 `direct-key.pem`, `direct-cert.pem`(권한 0600)으로 둔다. 키는 바꾸지 않는다(iPhone이 공개 키를 고정한다). tailnet 리스너의 인증서와 무관하다.
- 식별자: 16진수 16자의 무작위 값을 처음 한 번 만들어 `direct.json`에 둔다. Bonjour 인스턴스 이름으로만 쓴다.
- `/v1/info`의 `hostId`: tailnet 노드가 아직 올라오지 않았으면 마지막으로 알던 값(`direct.json`의 `hostId`)을 돌려준다.

`CoreConfig`의 선택 필드 `directListen`이 `true`면 시작할 때 연다. 없으면 열지 않는다. 실행 중에는 `HostCore.setDirect(_:)`로 켜고 끈다. 결과는 다음 `status()`의 `direct`에 나온다.

오류: 종료된 노드 `not_running`, 키를 만들지 못했거나 포트를 열지 못함 `internal`.

상태(`CoreStatus`, `state` 이벤트)의 선택 필드 `direct`. 이번 실행에서 리스너를 한 번도 켜지 않았으면 키가 없다.

```json
{
  "listening": true,
  "port": 49152,
  "id": "0123456789abcdef"
}
```

### O.2 리스너가 받는 경로

| 경로 | 직접 연결 리스너 |
| --- | --- |
| `GET /v1/info`, `GET /v1/builds`, `GET /v1/builds/{id}/icon` | 받는다 |
| `GET /v1/resources`, `GET /v1/resources/{id}` | 받는다 |
| `POST /v1/logs`, `POST /v1/crashes` | 받는다 |
| `PUT /v1/devices/self/push-token`, `DELETE /v1/devices/self/push-token` | 받는다(P절) |
| `GET /v1/agent`, `POST /v1/agent/requests`, `POST /v1/agent/requests/{id}/cancel` | 받는다(tailnet 리스너와 같은 조건) |
| `/`, `/assets/*`(웹 페이지) | `404 not_found` |
| `/v1/pair/*`(페어링) | `404 not_found` |
| `POST /v1/direct/enroll`(등록) | `404 not_found` |
| `POST /v1/devices/self/nodes`(노드 묶기, S절) | `404 not_found` |
| `POST /v1/builds/{id}/sessions`, `/i/*`(설치) | `404 not_found` |
| `POST /v1/builds/{id}/cable-install`, `GET /v1/sessions/{id}` | 받는다(R절. 케이블 설치를 받지 않는 호스트는 앞의 것에 `404 not_found`) |

인증을 경로보다 먼저 본다. 토큰이 없거나 틀린 요청은 어떤 경로든 `403 not_paired`를 받으므로, 페어링하지 않은 쪽은 어떤 경로가 있는지 알 수 없다. 응답 모양과 `X-RD-Protocol: 1` 머리말은 tailnet 리스너와 같다.

### O.3 인증

요청마다 기기 토큰을 싣는다.

```
Authorization: RD-Device <deviceId>.<token>
```

- `deviceId`는 허용 목록 항목의 `id`, `token`은 등록(O.4)에서 받은 값(32바이트 난수의 base64url, 채움 문자 없음)이다.
- 호스트는 토큰 32바이트의 SHA-256(16진수)을 그 기기 항목의 `directTokenHash`와 시간 차 없이 비교한다. 토큰 자체는 Mac 어디에도 저장하지 않는다.
- 맞으면 그 기기의 tailnet 신원(노드 StableID, 노드 이름, 로그인 이름)으로 요청을 처리한다. 그래서 처리기와 이벤트(`device-log`의 `deviceId` 등)는 tailnet으로 온 요청과 같다. 직접 연결에서는 tailnet 노드 신원을 묻지 않는다.
- 틀리면 `403 not_paired`를 돌려주고 기존 `denied` 이벤트(경로와 이유만, 주소 없음)를 낸다.
- 한 원격 IP에서 1분 안에 10번 틀리면 그 1분이 끝날 때까지 그 IP의 요청은 토큰을 보지 않고 `429 too_many_attempts`로 답한다.
- Mac 앱에서 기기를 지우면 허용 목록에서 항목이 빠지므로 다음 요청부터 `403`이다.

### O.4 등록

tailnet 리스너에서만 받는다. 허용 목록에 있는 기기(노드 신원 + 허용 목록)만 부를 수 있다.

```
POST /v1/direct/enroll        (본문 없음)
```

```json
{
  "directId": "0123456789abcdef",
  "port": 49152,
  "tlsSPKI": "47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=",
  "deviceId": "d_9c2e41b7",
  "token": "Zm9vYmFyYmF6cXV4Zm9vYmFyYmF6cXV4Zm9vYmFyYmE"
}
```

| 필드 | 뜻 |
| --- | --- |
| `directId` | Mac이 Bonjour로 광고하는 인스턴스 이름 |
| `port` | 직접 연결 리스너의 포트 |
| `tlsSPKI` | 리스너 인증서의 SubjectPublicKeyInfo(DER) SHA-256, base64 |
| `deviceId`, `token` | O.3의 인증 값 |

- 다시 부르면 토큰이 바뀌고 이전 토큰은 그 즉시 쓸 수 없다.
- 리스너가 꺼져 있으면 `404 direct_off`, 허용 목록에 없으면 `403 not_paired`.
- 호스트는 해시를 기기 항목에 넣고 `device-updated` 이벤트를 낸다. 모양은 `device-added`와 같고(`device`에 항목 전체), 항목에 선택 필드 `directTokenHash`가 있다. 이벤트에 토큰은 없다.
- Mac 앱은 `device-updated`를 받으면 이미 허용한 기기의 해시만 바꿔 `devices.json`에 저장하고, 다음 시작 때 `HostCore.setDevices`로 해시까지 넣는다. 그래서 Mac 앱을 다시 시작해도 iPhone이 다시 등록하지 않아도 된다. 그사이 지운 기기의 `device-updated`는 무시한다.
- 같은 기기를 다시 페어링하면 새 항목에는 해시가 없다. iPhone은 `403`을 받고 다시 등록한다.

### O.5 찾기

- Mac 앱(Swift)이 Bonjour 서비스 `_remotedebug._tcp`를 직접 연결 포트로 광고한다. 인스턴스 이름은 O.1의 식별자, TXT는 `v=1` 하나다. Mac 이름, tailnet 주소, 호스트 id는 광고에 없다. 리스너가 열려 있고 스위치가 켜져 있을 때만 광고한다.
- iPhone은 등록할 때 받은 `directId`와 이름이 같은 광고만 찾는다. 찾으면 그 서비스에 TCP 연결을 한 번 열어 IPv4 주소와 포트를 알아낸 뒤 닫는다(아무것도 보내지 않는다).
- iOS의 로컬 네트워크 권한이 없으면 광고를 찾지 못한다. 그때는 안내 없이 VPN 경로를 쓴다. 마지막으로 알던 주소로 가는 확인 요청도 같은 권한을 탄다.
- 두 iPhone 앱과 Mac 앱의 Info.plist에 `NSLocalNetworkUsageDescription`과 `NSBonjourServices`(`_remotedebug._tcp`)가 있다. iPhone 앱에는 `NSAllowsLocalNetworking`도 있다: 사설 IP 주소로 가는 연결에 한해 ATS의 이름·인증 기관 요구를 푼다. 서버 확인은 O.6의 공개 키 고정이 한다.

### O.6 공개 키 고정

iPhone은 `https://<Mac의 사설 IP>:<포트>`에 연결하고, 서버가 낸 인증서(체인의 첫째)의 SubjectPublicKeyInfo SHA-256이 등록 때 받은 `tlsSPKI`와 같을 때만 연결을 받아들인다. 이름, 만료, 시스템 신뢰는 보지 않는다. 이 규칙은 직접 연결용 전송에만 있고 tailnet 전송은 시스템 신뢰를 그대로 쓴다.

- 다르면 TLS 연결 단계에서 끊는다. 요청 머리말(토큰)은 TLS 연결이 받아들여진 뒤에만 나가므로, 식별자를 흉내 낸 광고에는 토큰이 가지 않는다.
- 주소가 사설·링크 로컬 IP가 아니면 직접 연결용 요청을 만들지 않는다.
- 전송은 TLS 1.3 이상, 셀룰러 금지, 시스템 프록시 사용 안 함, 리다이렉트 따르지 않음이다.
- 공개 키가 같아도 `/v1/info`의 `hostId`가 페어링한 Mac과 다르면 쓰지 않는다.

### O.7 경로 선택

등록 값(`deviceId`, 토큰, 공개 키 고정 값, 포트, `directId`, 마지막 주소)은 iPhone의 Keychain(`AfterFirstUnlockThisDeviceOnly`)에 둔다.

두 iPhone 앱은 같은 tailnet 기기라 Mac의 기기 항목이 하나고 토큰도 하나다. 앱마다 따로 등록하면 서로의 토큰을 무효로 만들기 때문에, 등록 값은 App Group 이름을 Keychain 접근 그룹으로 써서 두 앱이 함께 쓴다. 그 그룹을 쓸 수 없는 빌드에서는 앱마다 따로 저장한다(그때는 앱을 바꿔 쓸 때마다 한 번씩 다시 등록한다). 직접 경로가 `403`을 돌려주면 다시 등록하기 전에 보관소를 다시 읽어, 짝 앱이 받은 새 토큰이 있으면 그것을 쓴다.

요청마다:

1. 등록돼 있고 Wi-Fi(또는 유선)에 붙어 있으면 직접 경로를 찾는다. 마지막 주소에 `GET /v1/info`(제한 1초)를 보내는 것과 Bonjour 찾기(제한 2초)를 함께 시작한다. 마지막 주소가 답하면 Bonjour 결과를 기다리지 않는다. 한 번 찾은 주소는 실패할 때까지 다시 확인하지 않고 쓴다.
2. 직접 경로의 요청이 연결 오류(연결 실패, 시간 초과)로 끝나면 한 번 다시 찾아 보낸다. 또 실패하면 그 요청을 tailnet 경로로 보내고 60초 동안 직접 경로를 찾지 않는다.
3. HTTP 오류 응답은 경로 문제가 아니다. 그대로 알리고 경로를 바꾸지 않는다. `403 not_paired`와 `429 too_many_attempts`만 예외다: 그 요청을 tailnet 경로로 보내고 다시 등록한다.
4. tailnet 경로는 N절대로 VPN이 꺼져 있으면 자동으로 켠다. tailnet 요청이 성공했는데 등록이 없거나 거절됐으면 그 자리에서 등록한다.
5. 방금 받은 토큰이 다시 거절되면 10분 동안 등록하지 않고 tailnet 경로만 쓴다.

다시 찾는 때: 네트워크가 바뀌었을 때(Wi-Fi에 붙거나 떨어짐), 앱이 다시 활성이 됐을 때, 그리고 찾지 못한 지 60초가 지난 뒤의 첫 요청. 요청이 없는 동안에는 찾지 않는다.

직접 경로로 가는 것: 빌드 목록 새로고침(`/v1/info`, `/v1/builds`, `/v1/resources`), 파일 받기, 로그 보내기, 크래시·피드백 보내기.

tailnet으로만 가는 것과 그 이유:

- 설치(`POST /v1/builds/{id}/sessions`, 진행 확인, `/i/*`): iOS 설치기(`itms-services`)는 시스템이 신뢰하는 인증서의 HTTPS 주소에서만 매니페스트와 IPA를 받는다. 그런 주소는 tailnet 이름(`*.ts.net`)뿐이다. 그래서 설치를 누르면 직접 연결 중이어도 VPN을 자동으로 켜고, 설치 주소는 지금처럼 tailnet 이름일 때만 연다.
- 페어링과 등록: 누구인지를 tailnet 노드 신원으로 확인해야 한다.
- 에이전트 요청: iPhone 앱이 VPN 연결을 조건으로 둔 채 그대로다(기능이 숨겨져 있다).

파일 받기는 경로에 따라 방식이 다르다. tailnet 경로는 이전처럼 시스템 백그라운드 세션을 쓴다. 직접 경로는 앱이 떠 있는 동안만 도는 세션으로 받고, 끊긴 전송은 같은 파일을 다시 받을 때 이어 받는다(Range). 백그라운드 세션이 앱이 멈춘 사이의 서버 확인을 고정 값으로 처리한다고 보장할 수 없기 때문이다. 그래서 직접 경로로 받는 큰 파일은 앱을 백그라운드로 보내면 멈출 수 있다.

자동으로 켠 VPN(N.2): 직접 경로로 받는 파일은 VPN이 필요한 일로 세지 않는다. 직접 경로가 되는 동안에는 설치가 끝난 뒤 30초가 지나면 VPN이 꺼진다.

### O.8 화면

- iPhone의 VPN 칸(두 앱 모두): VPN이 꺼져 있고 직접 경로를 쓰고 있으면 "직접 연결(같은 Wi-Fi, VPN 없이)"을 보여 준다. VPN이 켜져 있으면 N.4의 문구를 그대로 보여 준다.
- Mac 앱의 설정 창(⌘,) **고급** 탭: "같은 네트워크에서 직접 연결" 스위치(기본 켜짐)와 상태("켜짐 · 포트 N", "꺼짐" 등). 끄면 리스너와 Bonjour 광고를 멈춘다. 값은 Mac 앱의 설정(UserDefaults)에 저장한다.
- Mac 앱의 **기기** 화면: 등록한 기기의 줄에 "직접 연결 등록됨(같은 네트워크·USB 케이블)"을 보여 준다.
- iPhone의 진단 로그에는 경로가 바뀐 사실만 남기고 주소와 토큰은 남기지 않는다.

### O.9 보안 속성과 확인하지 못한 것

달라진 점: 이전에는 Mac의 API에 닿으려면 tailnet 안에 있어야 했다. 이제 같은 네트워크(LAN)에 있는 누구나 직접 연결 포트의 TLS까지는 닿을 수 있다. API를 쓰려면 페어링한 기기의 토큰이 필요하다. Tailscale ACL은 직접 경로에 적용되지 않는다. 받아들일 수 없으면 Mac 앱의 스위치를 끈다.

- 같은 네트워크의 모르는 기기: 모든 요청이 `403`이다. 직접 연결 포트에는 페어링, 등록, 설치, 웹 페이지가 없다.
- 식별자를 흉내 낸 Bonjour 광고: 공개 키가 달라 TLS에서 끊기고 토큰은 나가지 않는다.
- 토큰은 공개 키를 고정한 TLS 1.3 안에서만 나간다. Mac에는 해시만 있고, iPhone에서는 Keychain에만 있다.
- 직접 연결 리스너에서 토큰을 가진 쪽이 할 수 있는 일은 O.2의 경로뿐이다. 설치 세션을 만들거나 IPA를 받을 수 없다. 단, 토큰과 함께 기기 항목과 같은 Tailscale 계정의 tailnet 노드를 가진 쪽은 S절로 그 노드를 기기에 묶어 설치까지 쓸 수 있다(S.4).
- 리스너의 개인 키 파일을 읽을 수 있는 Mac의 프로세스는 같은 네트워크에서 그 Mac인 척할 수 있다. 상태 폴더의 다른 비밀(tailnet 노드 키)과 같은 수준으로 지킨다.

실기기에서 확인하지 못한 것:

- iOS의 로컬 네트워크 권한 창이 뜨는 때와, 거절했을 때 VPN 경로로 넘어가는지.
- `NSAllowsLocalNetworking`과 공개 키 고정으로 사설 IP의 자체 서명 인증서에 실제로 연결되는지(ATS).
- VPN이 켜진 채 같은 Wi-Fi의 Mac에 직접 연결이 되는지, 다른 앱의 VPN이 모든 트래픽을 가져갈 때 VPN 경로로 넘어가는지.
- App Group 이름을 Keychain 접근 그룹으로 써서 두 앱이 등록 값을 함께 읽는지.
- macOS 방화벽이 켜져 있을 때 들어오는 연결 허용을 묻는지, Mac의 Bonjour 광고가 iPhone에 보이는지.
- 직접 경로의 큰 파일 받기와 이어 받기.

## P. 새 빌드·파일 알림(APNs)

새 빌드가 게시되거나 Mac에서 보낸 파일·링크가 추가되면 Mac 앱이 페어링한 iPhone의 RemoteDebug 앱에 알림을 보낸다. 호스트는 기기 토큰을 보관만 하고, 알림은 Mac 앱이 Apple의 개발(sandbox) 서버로 직접 보낸다. RD 업데이트 앱은 알림을 쓰지 않는다.

### P.1 등록 API

`PUT /v1/devices/self/push-token`, `DELETE /v1/devices/self/push-token`. 호출한 기기는 인증으로 정해지므로 경로에 기기 id를 쓰지 않는다.

PUT 본문(4 KiB 이하):

```json
{"token": "0123abcd0123abcd0123abcd0123abcd0123abcd0123abcd0123abcd0123abcd", "bundleId": "com.oozoofrog.app.RemoteDebugPhone", "environment": "development"}
```

- `token`: 16진수만, 짝수 길이, 64~512자. 호스트가 소문자로 바꿔 저장한다.
- `bundleId`: 1~255자, `A-Z a-z 0-9 . -`만.
- `environment`: 정확히 `"development"`만 받는다.
- 어긋나면 `400 bad_request`, 허용 목록에 없는 기기는 `403 not_paired`다.

PUT 성공은 `200 {"registered":true}`, DELETE(본문 없음, 몇 번을 불러도 같다)는 `200 {"registered":false}`다. 호스트는 값이 실제로 바뀐 때에만 `device-updated`를 낸다. 같은 값을 다시 PUT하거나 이미 없는 것을 DELETE하면 200만 돌려주고 이벤트는 없다. 이 경로를 모르는 이전 Mac은 `404 not_found`를 주고, iPhone은 이를 "이 Mac은 알림을 지원하지 않음"으로 보며 오류로 띄우지 않는다.

### P.2 기기 항목의 `push`와 `device-updated`

기기 항목(protocol §5)에 선택 필드 `push`가 더해진다. 등록하지 않았으면 키가 없다(`null`이나 빈 객체가 아니다). 페어링을 해제하면 Mac이 `HostCore.setDevices`로 목록을 통째로 바꾸므로 토큰도 항목과 함께 사라진다. `setDevices`는 받은 `push`를 그대로 보존한다(Mac을 다시 시작한 뒤 복원).

```json
{"type": "device-updated", "device": {"id": "d_9c2e41b7", "name": "시험용 iPhone", "nodeStableId": "nSTABLE1", "nodeName": "rd-phone-1", "loginName": "user@example.com", "pairedAt": "2026-11-11T09:05:00Z", "push": {"token": "0123abcd0123abcd0123abcd0123abcd0123abcd0123abcd0123abcd0123abcd", "bundleId": "com.oozoofrog.app.RemoteDebugPhone", "environment": "development"}}}
```

### P.3 직접 연결 리스너

두 경로는 tailnet 리스너와 직접 연결 리스너(O절) 양쪽이 받는다. 직접 연결에서는 `RD-Device` 토큰이 기기를 정하고, 토큰이 없으면 O.3대로 `403 not_paired`다. 등록은 VPN 없이도 되므로 iPhone은 등록만을 위해 VPN을 켜지 않는다.

### P.4 발신

Mac 앱이 `https://api.sandbox.push.apple.com/3/device/<token>`으로 HTTP/2 POST를 보낸다. 개발 환경만 쓴다.

- 머리말: `apns-topic: <push.bundleId>`, `apns-push-type: alert`, `apns-priority: 10`, `authorization: bearer <JWT>`(ES256, 약 50분마다 새로 만든다).
- Apple이 `410`이나 `BadDeviceToken`을 돌려주면 Mac 앱이 그 토큰을 지운다.
- 키가 없으면 알림 기능 전체가 꺼져 있다.

### P.5 페이로드

```json
{"aps": {"alert": {"title": "새 빌드", "body": "예시 앱 1.0 (35)", "title-loc-key": "새 빌드"}, "category": "rd.build", "sound": "default"}, "rd": {"kind": "build", "id": "b_0123abcd"}}
```

여러 파일을 묶은 알림:

```json
{"aps": {"alert": {"title": "새 파일", "body": "파일 3개", "title-loc-key": "새 파일", "loc-key": "파일 %@개", "loc-args": ["3"]}, "sound": "default"}, "rd": {"kind": "resource"}}
```

- `rd.kind`: `build`, `resource`, `test`, `review`(검토 요청, U.7. `rd.rev`와 `aps.thread-id`가 더 있다), `pairing`(대리 승인할 페어링 요청, V.4. `aps.thread-id`는 `pairing-<requestId>`). `rd.id`는 선택이다(빌드 id, 리소스 id, 검토 id, 페어링 요청 id). 여러 항목을 묶었거나 빌드·파일에서 "알림에 이름을 넣지 않기"가 켜져 있으면 `id`를 넣지 않는다(`review`와 `pairing`은 이름을 숨겨도 `rd.id`와 `category`를 싣는다).
- `aps.category`는 `rd.id`가 있을 때만 넣는다: 빌드 `rd.build`, 링크 `rd.link`, 파일 `rd.file`, 검토 `rd.review`·`rd.review.inspect`(U.7), 페어링 대리 승인 `rd.pairing`(V.4). iPhone·iPad 앱은 분류마다 동작 버튼을 단다. `rd.build`는 **설치**(`rd.install`), `rd.link`는 **링크 열기**(`rd.open`), `rd.file`은 **받기**(`rd.download`)이고, 모두 목록으로만 가는 버튼(`rd.show`)이 함께 있다. `rd.pairing`은 **페어링 요청 보기**(`rd.show`)만 달아 앱을 앞으로 열어 승인 시트를 띄우며, 잠금 화면 즉시 승인 버튼은 두지 않는다. 버튼은 앱을 앞으로 가져온 뒤 목록을 새로 받아 `rd.id`의 항목에 그 일을 한다. 항목이 그 사이 빠졌으면 목록만 보인다. 분류를 모르는 이전 앱은 버튼 없이 알림만 보인다. 검토 요청은 `rd.review`(**검토 열기**, **승인**, **보류**)이고 U.7에 있다.
- 빌드: 제목 `새 빌드`, 본문 `<앱 이름> <버전> (<빌드 번호>)`. 빌드에 업데이트 내역(T절)이 있으면 본문에 줄바꿈과 내역의 첫 줄을 잇는다(120자를 넘으면 119자와 `…`). 파일·링크 1개: 제목 `새 파일`·`새 링크`, 본문은 이름. 여러 개: `파일 N개`(모두 링크면 제목 `새 링크`, 본문 `링크 N개`). 시험: 제목 `RemoteDebug`, 본문 `시험 알림입니다`, kind `test`. 페어링 대리 승인: 제목 `페어링 요청`, 본문 `<기기 이름> 기기가 페어링을 요청했습니다`(6자리 확인 숫자는 절대 싣지 않는다, V.4).
- "알림에 이름을 넣지 않기"가 켜져 있으면 제목 `RemoteDebug`, 본문 `새 빌드가 있습니다`, `새 파일이 있습니다`, `새 검토 요청이 있습니다`, 또는 `새 페어링 요청이 있습니다`. 빌드·파일에서는 `id`, 이름, 버전, 개수, 업데이트 내역을 넣지 않고 `loc-args`도 보내지 않는다. `pairing`에서는 요청자 이름과 `loc-args`를 빼고 `rd.id`·`category`만 유지한다.
- 알림은 iPhone의 언어로 보인다. `aps.alert`에 `title`·`body`와 함께 iPhone 앱의 문자열 카탈로그(`Localizable`) 키를 넣는다. iOS는 키를 iPhone 앱 번들에서 찾아 그 언어의 문장을 보인다. 키가 있는데 번역을 찾지 못하면 키 자체(한국어 원문)를 문장으로 써서 `loc-args`를 채워 보인다(예: `파일 3개`). `title`·`body`는 Mac의 언어로 만든 문장이고, 키가 없는 알림(이름이 본문인 경우 등)에서만 그대로 보인다.
  - `title-loc-key`: `새 빌드`, `새 파일`, `새 링크`, `검토 요청`, `검토 요청 (수정본)`, `페어링 요청`. 제목이 `RemoteDebug`면 넣지 않는다.
  - `loc-key`: `새 빌드가 있습니다`, `새 파일이 있습니다`, `새 검토 요청이 있습니다`, `새 페어링 요청이 있습니다`, `시험 알림입니다`, `파일 %@개`, `링크 %@개`, `%@ 기기가 페어링을 요청했습니다`. 본문이 이름이거나 `<앱 이름> <버전> (<빌드 번호>)`면 넣지 않는다.
  - `loc-args`: `loc-key`의 `%@` 자리에 들어갈 값. 문자열만 넣는다(개수도 `"3"`처럼 문자열, 자릿수 구분 없이). 비어 있으면 넣지 않는다.
  - 이 키를 모르는 이전 iPhone 앱이나 키의 번역이 아직 없을 때는 한국어 키 문장이 보인다(실제 iPhone에서는 확인하지 않았다).

### P.6 보내는 때와 묶기

- 새 빌드가 게시된 때와 Mac에서 파일·링크를 추가한 때만 보낸다. 앱을 시작하며 기존 목록을 다시 읽은 것만으로는 보내지 않는다.
- 마지막 변화 뒤 5초 동안 조용하면 보낸다. 빌드는 앱(bundleId)별로 묶어 가장 최근 것 하나만, 파일·링크는 그 사이 더해진 것을 한 알림으로 보낸다.

### P.7 iPhone 앱 동작

- 알림 권한은 앱을 시작할 때 묻지 않고, 설정 화면의 **새 빌드·파일 알림**을 켤 때 묻는다. 거부되어 있으면 **iOS 설정 열기** 버튼으로 안내한다.
- 토큰을 받으면 페어링한 Mac에 등록한다. 토큰이 바뀌거나 Mac이 바뀌면 다시 등록하고, Mac에 닿지 못하면 다음 목록 새로고침 때 다시 시도한다. 스위치를 끄면 DELETE를 보낸다.
- 알림을 아래로 당기거나 길게 누르면 동작 버튼이 나온다(P.5). 버튼을 누르면 앱이 열려 그 항목을 바로 설치하거나 열거나 받는다.
- 알림을 누르면 앱이 열리고 `build`는 빌드 탭, `resource`는 파일 탭으로 가서 새로고침한다. `rd`가 없거나 `kind`를 모르거나 `id`가 없어도 탭을 바꾸지 않고 새로고침만 한다. 앱이 앞에 있을 때는 배너를 띄우고 목록도 새로고침한다.

### P.8 개인정보

- 알림의 제목과 본문은 Apple의 서버를 거친다. 앱 이름·버전·파일 이름·업데이트 내역의 첫 줄을 거기에 두고 싶지 않으면 Mac 앱 설정 창(⌘,) **알림** 탭 **iPhone 알림**의 **알림에 이름을 넣지 않기**를 켠다.
- APNs 인증 키(`.p8`)는 Mac 키체인에만 두고, Key ID와 Team ID는 Mac 앱 설정에 둔다. 저장소에는 두지 않는다.
- 기기 토큰은 Mac의 `devices.json`에 저장된다. 진단 로그와 화면에는 토큰 앞 8자까지만 남긴다.

### P.9 확인하지 못한 것

- 앱이 꺼진 상태에서 알림이나 동작 버튼을 눌러 시작하는 경우, 파일 알림의 **받기** 버튼, 스위치를 껐을 때 Mac에서 토큰이 지워지는지.
- 실제 iPhone(iOS 27.2)에서 확인한 것: 알림 도착, 본문을 눌러 탭 이동, **링크 열기**와 **설치** 버튼.
- 등록·삭제 경로는 `DirectAndPushTests`(`RDHostLogicTests`)에 단위 시험이 있다.

## Q. Tailnet Lock 서명 대기 (`CoreStatus.lockWait`)

tailnet에 Tailnet Lock이 켜져 있고 이 노드의 키가 아직 서명되지 않았으면, 다른 노드가 이 노드의 통신을 버린다. 백엔드 상태는 `Running`인 채다. 호스트는 그동안 상태에 `lockWait`를 넣는다.

```json
{"backendState": "Running", "lockWait": {"nodeKey": "nodekey:<hex 64>", "lockKey": "tlpub:<hex 64>"}}
```

- `nodeKey`, `lockKey`는 공개 키다. 서명 기기에서 `tailscale lock sign <nodeKey> <lockKey>`에 그대로 넣는다.
- 있는 때: lock이 켜져 있고(`Enabled`) 이 노드가 서명되지 않았고(`NodeKeySigned == false`) 백엔드가 `Running`일 때만. 그 밖에는 필드가 없다.
- 호스트는 `Running`인 동안 상태를 물을 때마다 lock 상태를 다시 읽고, 서명되면 필드를 빼고 `state` 사건을 낸다. 서명된 뒤에는 그 실행에서 다시 묻지 않는다.
- 호스트 모드와 터널 모드 모두 같다.
- Mac 앱: 안내 종류 "서명 필요"와 서명 명령 복사. iPhone 앱: VPN 카드에 같은 안내와 명령 복사.

## R. USB 케이블 직접 연결

iPhone을 케이블로 Mac에 꽂으면 둘 사이에 네트워크 인터페이스가 생긴다(Mac에서는 `en*`와 `anri*`, iPhone에서는 `en*`와 `anpi*`. 주소는 링크 로컬뿐이다). O절의 직접 연결을 이 인터페이스로도 쓴다. 리스너, 토큰, 공개 키 고정, 받는 경로는 O절과 같고, 여기에 앱 설치가 더해진다. 그래서 케이블을 꽂은 동안에는 Wi-Fi와 VPN 없이 빌드 목록, 파일, 로그, 크래시, 알림 등록, 앱 설치가 된다.

실기기에서 확인하지 않았다(R.5).

모든 새 필드와 경로는 선택이다. 이 절을 모르는 Mac 앱은 케이블로 온 요청도 O절대로 받고 설치 요청에 `404 not_found`를 준다(iPhone은 VPN 설치로 넘어간다). 이 절을 모르는 iPhone 앱은 케이블 인터페이스를 찾지 않는다.

### R.1 찾기와 주소

- Mac의 Bonjour 광고(O.5)는 케이블 인터페이스에도 나간다. iPhone은 광고가 보이는 인터페이스 가운데 케이블일 수 있는 것(유선, 또는 터널·AirDrop·핫스팟이 아닌 그 밖의 인터페이스)을 먼저 골라 그 인터페이스로만 연결해 본다. 안 되면 O.5대로 IPv4로 연결한다.
- 케이블 경로로 치는 것은 케이블일 수 있는 인터페이스로 닿은 링크 로컬 주소(169.254/16, fe80::/10)다. IPv6 링크 로컬 주소에는 인터페이스를 붙여 쓴다: `https://[fe80::1c2d:3e4f:5a6b:7c8d%25anpi0]:49152`(RFC 6874). 인터페이스 이름은 영문자와 숫자만 받는다.
- 케이블이 꽂혀 있는지는 iPhone의 충전 상태로 안다. 꽂혀 있으면 Wi-Fi가 없어도 직접 경로를 찾고(Bonjour 제한 1초: 충전기일 수도 있다), 마지막 주소가 케이블 것이 아니면 Bonjour 결과를 먼저 봐서 케이블 경로가 있으면 그쪽을 쓴다. 꽂거나 뽑으면 경로를 다시 찾는다.
- 등록(O.4)은 지금처럼 tailnet으로만 한다. 한 번도 tailnet으로 이 Mac에 닿은 적이 없는 iPhone은 케이블 경로를 쓸 수 없다. 페어링도 tailnet으로만 한다.

### R.2 케이블 설치

직접 연결 리스너에서만 받는다.

```
POST /v1/builds/{id}/cable-install        (본문 없음)
```

```json
{ "sessionId": "s_52d9a07e", "state": "downloading" }
```

- 호스트는 요청이 들어온 자기 네트워크 인터페이스(`anri0` 등)가 USB로 꽂은 iPhone의 것인지 본다. Mac 앱이 IORegistry에서 그 인터페이스 위의 USB 기기(Apple, 일련번호)를 찾아 UDID로 바꾼다. 설치할 기기는 이것으로만 정한다. 요청에는 기기를 가리키는 값이 없다.
- 케이블로 온 요청으로 치는 조건은 둘이다. ① 보낸 쪽 주소가 링크 로컬이다(fe80::/10, 169.254/16). ② 리스너가 받은 인터페이스를 확실히 안다. 받은 인터페이스는 상대가 IPv6 링크 로컬 주소일 때 그 주소의 영역(커널이 적은, 패킷을 받은 인터페이스)으로만 안다. IPv4 연결과 링크 로컬이 아닌 IPv6 연결은 받은 인터페이스를 모르는 것으로 본다(쓸 수 있는 인터페이스 목록의 첫째를 대지 않는다). 그래서 케이블 설치는 케이블의 IPv6 링크 로컬 주소로 온 요청만 받는다. iPhone이 케이블의 IPv4 링크 로컬 주소로 붙었으면 `409 cable_required`를 받고 VPN 설치로 넘어간다(R.3).
- 조건에 맞지 않으면 `409 cable_required`.
- 기기 묶기: 기기(토큰)가 처음 케이블 설치를 요청해 받아들여지면, 그 케이블에 꽂혀 있던 iPhone의 UDID를 허용 목록 항목의 `cableUDID`에 적는다(`device-updated` 이벤트로 Mac 앱이 저장한다). 그 뒤 같은 토큰의 요청이 다른 iPhone의 케이블로 오면 설치하지 않고 `409 cable_device_mismatch`와 안내(iPhone을 바꿨다면 Mac 앱의 기기 목록에서 이 기기를 빼고 다시 페어링)를 준다. 묶음은 Mac의 주인이 그 기기를 허용 목록에서 빼면 항목과 함께 사라지고, 다시 페어링해 생긴 항목에는 없다. UDID는 이 Mac의 기기 목록 파일에만 남고 iPhone으로 가는 응답에는 싣지 않는다.
- 한 iPhone에는 한 번에 하나만 설치한다. 그 iPhone에 설치가 도는 동안 온 요청은 `409 cable_busy`다(끝나면 다시 받는다). 케이블 설치를 받지 않는 호스트는 `404 not_found`. 빌드가 없으면 `404 build_not_found`, 게시 뒤 파일이 바뀌었으면 `409 build_changed`(§4.4의 세션 생성과 같은 확인).
- 받으면 설치 세션을 하나 만들고(`state`는 `downloading`) Mac 앱이 게시본을 풀어 `xcrun devicectl device install app --device <UDID>`로 설치한다. iOS 설치 창과 `/i/*`는 쓰지 않는다. 이 세션에는 매니페스트·IPA 주소가 없다.
- 진행은 `GET /v1/sessions/{id}`로 본다(직접 연결 리스너와 tailnet 리스너 모두 받는다. 세션을 만든 기기만 볼 수 있다). 설치가 끝나면 `completed`, 실패하면 `failed`이고 선택 필드 `message`에 이유가 온다(잠김, 개발자 모드 꺼짐 등). 설치가 도는 동안에는 만료되지 않는다.
- 기한: Mac 앱은 `ditto`를 300초, `devicectl`을 1200초(`CableInstallTools.unpackTimeout`, `installTimeout`) 안에 끝나지 않으면 멈춘다(`SIGTERM`, 5초 뒤 `SIGKILL`). 호스트 로직은 설치가 1800초(`HostLogic.Limits.cableInstallTimeout`) 안에 끝났다고 알려 오지 않으면 세션을 `failed`로 끝낸다. 어느 쪽이든 `message`에 기한을 넘겼다는 안내가 실리고, 게시본의 사본과 푼 폴더(`rd-cable-*`)를 지우며, 그 iPhone의 자리가 빈다. Mac 앱은 켤 때 임시 폴더에 남은 `rd-cable-*` 폴더를 지운다.
- `message`에 도구가 낸 줄을 그대로 싣는 경우(아는 원인이 아닌 실패)에는 이 Mac의 경로, 기기 식별자, 호스트 이름을 가린 뒤 싣는다(L.3의 `FeedbackScrubber`).
- `session` 이벤트는 다른 세션과 같다(`downloading` → `completed`/`failed`).

### R.3 iPhone 앱 동작

- 설치를 누르면: 케이블이 꽂혀 있고 케이블 직접 경로가 잡히면 `cable-install`을 보낸다. VPN은 켜지 않는다. 그 요청이 연결 오류, `404 not_found`, `405`, `409 cable_required`, `403 not_paired`, `429`로 끝나면 이전처럼 VPN으로 설치한다(O.7). 그 밖의 오류(`409 cable_device_mismatch`, `409 cable_busy` 포함)는 Mac이 준 안내와 함께 그대로 보여 준다.
- 진행을 1초마다 묻는다. 케이블 경로가 잠깐 끊기면 다시 찾아 묻고, 이미 연결된 VPN이 있으면 그쪽으로 묻는다(VPN을 켜지는 않는다).
- 화면: 연결 칸에 "USB 연결(케이블, VPN 없이)", 빌드 줄에 "Mac이 USB 케이블로 설치하는 중" → "설치 완료". 진단 로그에는 경로가 바뀐 사실("USB 케이블로 Mac에 직접 연결")만 남기고 주소와 토큰은 남기지 않는다.
- 파일 받기는 O.7의 직접 경로와 같다(앱이 떠 있는 동안만).

### R.4 보안 속성

- 케이블 경로의 인증은 O절과 같다: 공개 키가 고정 값과 같은 TLS 1.3 안에서만 기기 토큰이 나가고, 호스트는 토큰 해시로 기기를 가린다. 케이블 건너편이 광고 이름만 흉내 내면 TLS에서 끊긴다.
- 케이블 설치는 토큰을 가진 쪽이, 그 요청이 실제로 지나온 케이블의 iPhone에만 시킬 수 있다. 같은 네트워크(Wi-Fi)에서 토큰을 가진 쪽은 `409`를 받는다. 설치하는 것은 그 Mac이 게시한 빌드뿐이다.
- 토큰은 처음 케이블 설치를 한 iPhone에 묶인다(R.2). 토큰을 얻은 쪽이 자기 iPhone을 이 Mac에 꽂아도, 그 토큰이 이미 다른 iPhone에 묶여 있으면 설치시키지 못한다. 아직 묶이지 않은 토큰은 처음 요청한 케이블의 iPhone에 묶인다.
- 호스트 리스너가 받는 상대 대역(O.1)은 그대로다. 케이블의 주소는 이미 받던 링크 로컬 대역이다.
- iPhone 앱은 새 리스너를 열지 않는다.

### R.5 확인하지 못한 것

- iPhone 앱이 케이블 인터페이스에서 Mac의 Bonjour 광고를 찾고 그 인터페이스의 링크 로컬 주소로 TCP 연결을 열 수 있는지(Mac → iPhone 방향은 Apple 개발자 포럼의 시험 보고가 있다). 개발자 모드나 Xcode가 있어야만 되는지.
- 케이블 인터페이스가 `NWInterface`에서 어떤 종류와 이름으로 보이는지, 로컬 네트워크 권한이 케이블 인터페이스에도 적용되는지.
- `URLSession`이 iOS에서 `https://[fe80::…%25anpi0]:포트`로 연결하는지(macOS에서는 된다), `NSAllowsLocalNetworking`이 이 주소에 적용되는지.
- 설치 중인 앱이 자기 자신(RemoteDebug 앱)일 때의 동작, iPhone이 잠겨 있을 때 `devicectl`이 내는 오류 문구.
- Mac에 iPhone을 두 대 꽂았을 때 인터페이스와 기기가 맞게 이어지는지.

## S. 다른 앱의 VPN 노드 묶기

iPhone에서 RemoteDebug 앱의 VPN 대신 다른 앱의 VPN(공식 Tailscale 앱 등)이 켜져 있으면, iPhone 앱의 요청은 그 앱의 tailnet 노드에서 Mac으로 간다. Mac은 요청한 노드의 StableID로 기기를 찾는다(protocol §5). 그래서 그 노드를 모르고 `403 not_paired`를 준다. iOS는 VPN을 하나만 켜므로 두 VPN을 함께 쓸 수 없다. 이 절은 같은 Tailscale 계정의 그 노드를 이미 페어링한 기기 항목에 묶는다. 묶은 뒤에는 다른 앱의 VPN으로도 빌드 목록, 파일, 로그, 크래시, 알림 등록, 설치를 쓴다.

2026-11-21 실기기(Mac·iPhone 0.2.0 (68))에서 묶기, 빌드 목록, 설치 전송을 확인했다(D16). 확인하지 못한 것은 S.5에 있다. 호스트 쪽 시험은 `NodeLinkTests`(`RDHostLogicTests`)에, iPhone 쪽 시험은 `OtherVPNLinkTests`(`PhoneClientKitTests`)에 있다.

### S.1 묶기 경로

tailnet 리스너에서만 받는다. 직접 연결 리스너는 `404 not_found`를 준다(O.2).

```
POST /v1/devices/self/nodes        (본문 없음)
Authorization: RD-Device <deviceId>.<token>
```

```json
{
  "deviceId": "d_9c2e41b7",
  "nodeName": "iphone-1"
}
```

라우터는 이 경로에서 요청한 노드를 허용 목록과 대조하지 않는다. 처리기가 다음을 차례로 본다.

1. 같은 노드가 1분 안에 토큰을 10번 틀렸으면, 그 1분이 끝날 때까지 `429 too_many_attempts`를 준다. 틀린 횟수는 요청한 노드의 StableID마다 센다.
2. `Authorization`의 토큰을 O.3과 같은 방법으로 확인한다. 없거나 틀리면 `403 not_paired`를 주고 `denied` 이벤트를 낸다.
3. 요청한 노드가 이미 허용 목록에 있으면(그 기기 자신이거나 따로 페어링한 기기) 아무것도 바꾸지 않는다. `200`과 그 항목의 `deviceId`를 준다.
4. 요청한 노드의 로그인 이름이 비어 있거나 토큰의 기기 항목의 `loginName`과 다르면 `403 node_login_mismatch`를 주고 `denied` 이벤트를 낸다.
5. 노드를 기기 항목의 `linkedNodes`(S.2)에 넣고 `device-updated` 이벤트를 낸다. 이미 있으면 이름과 시각을 바꾼다. 같은 값으로 이미 묶여 있으면 이벤트를 내지 않는다. 그 노드가 다른 항목에 묶여 있었으면 그 항목에서 빼고 그 항목의 `device-updated`도 낸다.

- 기기 하나에 노드를 4개(`HostLogic.maxLinkedNodes`)까지 둔다. 넘으면 가장 오래전에 묶은 것부터 뺀다.
- 응답에는 `Cache-Control: no-store`가 붙는다. 응답과 이벤트에 토큰은 없다.

### S.2 허용 목록 항목의 `linkedNodes`

선택 필드다. 묶은 노드가 없으면 키가 없다.

```json
{
  "linkedNodes": [
    {
      "nodeStableId": "nOTHER1CNTRL",
      "nodeName": "iphone-1",
      "loginName": "user@example.com",
      "linkedAt": "2026-11-21T03:00:00Z"
    }
  ]
}
```

- 묶은 노드에서 tailnet 리스너로 온 요청은 라우터가 그 기기 항목의 신원(노드 StableID, 노드 이름, 로그인 이름)으로 바꾼 뒤 처리한다. 직접 연결(O.3)과 같은 방식이다. 그래서 세션, 로그, 크래시, 알림 등록은 그 기기의 것이 된다. iOS 설치기는 매니페스트와 IPA를 머리말 없이 가져가지만 같은 노드에서 오므로 받는다.
- 허용 목록에 따로 있는 노드는 묶인 노드로 보지 않는다. 묶인 노드를 따로 페어링해 허용하면, 호스트가 그 노드를 묶인 목록에서 뺀다.
- 페어링 경로(`/v1/pair/*`)와 묶기 경로는 요청한 노드의 신원을 그대로 쓴다.
- Mac 앱은 `device-updated`를 받으면 `linkedNodes`도 `devices.json`에 저장한다(O.4의 해시와 같다). 새로 묶은 노드마다 활동에 "노드 묶음" 줄을 남긴다. 기기 화면에는 "다른 앱의 VPN으로도 접속: <노드 이름>"을 보인다.
- 기기를 제거하면 묶인 노드도 함께 빠진다. 다시 페어링해 생긴 항목에는 묶인 노드가 없다.

### S.3 iPhone 앱 동작

- 조건: tailnet 경로의 요청(빌드 목록, 파일, 로그, 크래시, 알림 등록, 설치 세션 만들기)이 `403 not_paired`로 끝났고, 지금 VPN을 켠 쪽이 다른 앱(`VPNHolder.other`)이다.
  결과: iPhone 앱이 묶기 요청을 보낸다. 토큰은 O.4에서 받은 값을 쓰고, 짝 앱과 함께 쓰는 보관소를 다시 읽는다. 묶으면 원래 요청을 한 번 다시 보낸다.
- 조건: 이 앱이나 짝 앱의 VPN이 켜져 있다.
  결과: 묶지 않는다. `not_paired`는 이전처럼 "이 iPhone은 Mac에서 승인되지 않았습니다. 다시 페어링하세요."다.
- 조건: 토큰이 없다(이 Mac에 직접 연결 등록을 한 적이 없다). 또는 Mac이 묶기를 거절했거나 이 경로를 모른다.
  결과: "다른 앱의 VPN(공식 Tailscale 앱 등)으로는 이 Mac에 연결하지 못했습니다. 위쪽의 Mac 이름을 누른 뒤 ‘이 앱으로 VPN 가져오기’를 누르세요."를 보인다. 계정이 다르면(`node_login_mismatch`) 같은 계정으로 로그인하라는 문구를 보인다.
- 연결 상세의 VPN 칸: 다른 앱의 VPN이 켜져 있으면 **이 앱으로 VPN 가져오기**를 보인다. 누르면 이 앱의 VPN을 켜고, iOS가 다른 앱의 VPN을 끈다.
- 토큰은 묶기 요청에만 싣는다. 받는 곳은 페어링한 Mac의 tailnet 이름(`*.ts.net`)이고, 시스템이 신뢰하는 인증서로 확인한다. 진단 로그에는 결과와 오류 코드만 남긴다.

### S.4 보안 속성과 결정

- 달라진 점: 이전에는 기기 토큰으로 O.2의 경로만 쓸 수 있었다. 이제 토큰과 같은 Tailscale 계정의 tailnet 노드를 함께 가진 쪽은 그 노드를 기기에 묶어 설치까지 쓸 수 있다.
- 묶으려면 세 가지가 모두 필요하다: Mac과 같은 tailnet 안의 노드(Tailscale ACL과 Tailnet Lock이 적용된다), 기기 토큰, 기기 항목과 같은 로그인 이름. 다른 계정의 노드와 태그 노드(로그인 이름이 다르다)는 토큰이 있어도 묶을 수 없다.
- 같은 까닭으로, RemoteDebug 앱 노드가 태그 노드인 기기(키를 실은 QR로 로그인했다. D15의 7단계)에는 공식 앱의 노드를 묶을 수 없다. 그 기기는 이 앱의 VPN으로 쓴다.
- 토큰은 iPhone의 Keychain에만 있고 Mac에는 해시만 있다(O.3). 토큰이 나가는 곳이 하나 늘었다: 시스템이 신뢰하는 TLS로 연결한, 페어링한 Mac의 tailnet 이름.
- Mac의 주인은 기기 화면에서 묶인 노드를 본다. 기기를 제거하면 묶인 노드도 함께 빠진다. 노드 하나만 빼는 화면은 없다.
- 결정: Mac 화면의 허용 없이 묶는다(2026-11-21, 사용자 결정). 근거: 밖에서 셀룰러로 다른 앱의 VPN을 켠 채 바로 쓸 수 있어야 한다. Mac 화면의 허용을 요구하면 처음 한 번은 Mac 앞에 있어야 한다. 결과: 토큰이 새면 같은 계정의 다른 노드가 이 기기로 설치까지 할 수 있다. 같은 계정의 노드는 이미 그 사람의 기기이므로 이 위험을 받아들인다.

### S.5 확인하지 못한 것

- 기기를 제거한 뒤, 계정이 다른 노드에서, 기기 토큰이 없는 iPhone에서 보이는 안내 문구(D16의 6단계와 S.3의 실패 조건).
- RemoteDebug 앱 노드가 태그 노드인 기기에서 묶기를 거절하는지.

## T. 빌드 업데이트 내역 (§4.1)

`BuildDescriptor`에 선택 필드 `releaseNotes`를 더한다. 값은 빌드를 게시한 쪽이 적은 일반 글(여러 줄)이다. 설치할 사람이 이 빌드에서 무엇이 바뀌었는지 읽는 데 쓴다.

```json
{"releaseNotes": "로그인 화면의 키보드 가림 고침\n- 목록 정렬 기준 추가"}
```

### T.1 값

- UTF-8로 4KiB(4096바이트) 이하의 문자열이다. 줄바꿈은 `\n`이다. 마크업으로 해석하지 않는다.
- 게시하는 쪽과 호스트는 `\r\n`과 `\r`을 `\n`으로 바꾸고 앞뒤 공백과 빈 줄을 뗀다. 남는 글이 없으면 키를 넣지 않는다.
- `id` 계산에는 쓰지 않는다. 같은 IPA를 내역만 바꿔 다시 게시하면 `id`는 같고 내역만 바뀐다.

### T.2 호스트

- `HostCore.publish`는 다듬은 `releaseNotes`가 4096바이트를 넘으면 `bad_request`로 거부한다(MUST). JSON 게시 입력에서 값이 문자열이 아니면 `bad_request`다.
- 받은 값은 `GET /v1/builds`의 그 빌드에 그대로 싣는다. 내역이 없는 빌드에는 키가 없다(`null`이나 빈 문자열이 아니다).

### T.3 받는 방법 (Mac 앱)

- MCP 도구 `remotedebug_build`의 선택 인자 `release_notes`(문자열).
- 명령 `rd build <프로젝트> [스킴] [업데이트 내역|내역 파일]`. 넷째 인자가 있는 파일의 경로면 그 파일의 글을 쓴다.
- 둘 다 요청 파일의 넷째 줄부터 끝까지에 내역을 싣는다(`build\n<경로>\n<스킴>\n<내역…>`).
- 다듬은 내역이 4096바이트를 넘으면 Mac 앱은 빌드를 시작하지 않고 `ok: false`와 이유를 돌려준다.
- 내역은 그 호출로 새로 게시된 빌드에만 붙는다. 빌드 결과가 앞선 게시와 같아 새로 게시하지 않았으면 붙지 않고, `report.notes`에 그 사실이 온다.
- 응답의 `report.published[].releaseNotes`와 `remotedebug_status`의 `projects[].published[].releaseNotes`에 붙은 내역이 실린다. `report.notes`(Mac이 찾은 점검 사항)와는 다른 값이다.
- Mac 앱은 내역을 빌드 목록 파일에 함께 저장하고, 다시 시작해 게시를 되살릴 때 그대로 싣는다.
- Mac 앱 창에서 직접 가져온 빌드(끌어 놓기, **빌드 가져오기…**, 폴더 감시)에는 내역이 없다.

### T.4 보이는 곳

- iPhone 앱: 빌드 줄의 버전 아래에 **업데이트 내역** 제목과 글을 보인다. 이전 빌드 줄에도 보인다. 네 줄이 넘거나 200자가 넘으면 네 줄까지만 보이고 **더 보기**로 편다.
- 설치 웹 페이지: 빌드 항목에 **업데이트 내역** 제목과 글을 줄바꿈 그대로 보인다. 글은 `textContent`로 넣는다.
- Mac 앱: 앱 목록에서 최신 빌드 줄 아래에 두 줄까지 보이고, 전체는 도움말(마우스를 올리면)에 있다.
- iPhone 앱은 `releaseNotes`가 문자열이 아니거나, 다듬으면 비거나, 4096바이트를 넘으면 내역만 버리고 빌드는 받는다. 이 필드를 모르는 이전 앱과 페이지는 키를 무시한다.
- 새 빌드 알림(P.5): 본문 둘째 줄에 내역의 첫 줄을 싣는다. 이 줄은 Apple 서버를 거친다. "알림에 이름을 넣지 않기"가 켜져 있으면 싣지 않는다.

### T.5 확인하지 못한 것

- 실제 iPhone에서 빌드 줄에 보이는 모양(긴 글, 큰 글자 크기).
- 실제 iPhone 알림에서 내역 첫 줄이 보이는 모양.

## U. 검토 요청(Review Inbox)

봇(예: 스위프티)이나 사용자가 만든 초안 묶음(동영상, 오디오, 이미지/썸네일, VTT 자막, 문서·JSON·Markdown·PDF, 로컬 HTML·정적 웹 번들, 일반 파일, 선택한 `https://` 웹 주소)을 Mac에 등록하면 페어링한 iPhone이 **검토** 탭과 잠금 화면 알림으로 받고, Mac 앱 **검토** 화면에서도 직접 검수·결정할 수 있다. 검증자는 체크리스트·후보군 선택·부분 판정·타임코드/줄/페이지/좌표 주석을 작성하며 자동 저장 초안을 공유하고, 승인(`approve`), 수정 요청(`revise`, 메모·주석·수정 필요 첨부 중 하나 필수), 보류(`hold`)로 답한다. Mac 앱은 답을 결정 파일과 이 Mac의 웹훅으로 봇에 넘긴다. 미디어는 iPhone 앱이 Mac의 이 경로에서 직접 받는다.

호스트 로직(`RDHostLogic`)은 항목·초안·이전 수정본 메타데이터를 메모리에 두고 답·초안 변경을 이벤트로 넘긴다. 자동 검증, 웹 번들 압축, 디스크 저장(현재본과 이전 수정본 스냅샷), 결정 파일, 웹훅, 알림은 Mac 앱이 한다.

### U.1 Swift 경계

| 메서드 | 입력 | 결과 |
| --- | --- | --- |
| `HostCore.publishReview(_:)` | `ReviewPublishRequest`: `{"item": ReviewItem, "mediaPaths": {"<미디어 id>": "<publishDir 안의 경로>"}, "revisionMediaPaths"?: {"<수정본>/<미디어 id>": "<경로>"}}` | 같은 id면 바꾼다 |
| `HostCore.unpublishReview(id:)` | | 없는 id는 `review_not_found` |
| `HostCore.saveReviewDraftLocally(_:request:)` | 검토 id + `ReviewDraftRequest` | 로컬 Mac 초안 저장 및 `review-draft-updated` 발행 |
| `HostCore.decideReviewLocally(_:request:)` | 검토 id + `ReviewDecisionRequest` | 로컬 Mac 결정 기록 및 `review-decided` 발행 |

- 미디어 경로와 이전 수정본 경로(`revisionMediaPaths`)는 모두 `publishDir` 안의 일반 파일이어야 한다(`path_outside_publish_dir`). 호스트 로직은 `.rd-snapshots`에 사본을 만들고 크기·SHA-256을 확인한다(`hash_mismatch`). 같은 미디어 id·같은 SHA-256의 사본이 이미 있으면 다시 복사하지 않는다(답을 받은 뒤 전달 상태만 바꿔 다시 게시할 때).
- 항목은 200개까지다. `HostCore.stop`은 사본을 모두 지운다. Mac 앱은 공유를 시작할 때 저장한 목록을 다시 게시한다.

### U.2 `ReviewItem`

```json
{"id": "rv_3f9a1c2e7b10", "itemId": "SE-0010", "sourceBot": "스위프티", "title": "SE-0010 초안", "summary": "후렴 2절 색감 조정",
 "metadata": [{"key": "회차", "value": "10"}], "revision": 2, "state": "pending",
 "createdAt": "2026-12-01T01:00:00Z", "updatedAt": "2026-12-01T02:00:00Z",
 "media": [
  {"id": "main", "kind": "video", "role": "primary", "name": "main.mp4", "contentType": "video/mp4", "size": 48213312, "sha256": "…", "label": "본편 16:9", "durationSeconds": 42.5, "dimensions": {"width": 1920, "height": 1080}},
  {"id": "bgm", "kind": "audio", "role": "primary", "name": "bgm.m4a", "contentType": "audio/mp4", "size": 1024000, "sha256": "…", "label": "배경음"},
  {"id": "m3", "kind": "image", "role": "thumbnail", "name": "thumb-a.jpg", "contentType": "image/jpeg", "size": 81234, "sha256": "…", "label": "썸네일 A"},
  {"id": "m5", "kind": "subtitle", "role": "primary", "name": "main.vtt", "contentType": "text/vtt; charset=utf-8", "size": 2048, "sha256": "…", "label": "본편 자막", "forMedia": "main"},
  {"id": "preview", "kind": "webBundle", "role": "primary", "name": "preview.zip", "contentType": "application/zip", "size": 16384, "sha256": "…", "label": "인터랙티브 카드", "entryPoint": "index.html"}],
 "checklist": [
  {"id": "sys-m5", "title": "VTT 구문 검사 (main.vtt)", "required": false, "source": "system", "autoStatus": "passed", "forMedia": "m5"},
  {"id": "tone", "title": "전반부 색감 자연스러움", "required": true, "source": "bot"}],
 "optionGroups": [
  {"id": "hero", "title": "메인 썸네일", "required": true, "multiSelect": false, "options": [
   {"id": "opt-a", "label": "A안", "mediaIds": ["m3"]}]}],
 "history": [], "delivery": {"state": "pending", "attempts": 0}}
```

| 필드 | 규칙 |
| --- | --- |
| `id` | `"rv_"` + `sha256("rd-review\n" + sourceBot + "\n" + itemId)`의 앞 12자리 16진수. `itemId`가 없으면 무작위 `rv_` id. 같은 봇의 같은 `itemId`는 같은 id다 |
| `itemId` | 선택. 1~128바이트의 `A-Z a-z 0-9 . _ : -` |
| `sourceBot` | 선택. 64바이트 이하, 제어 문자 없음. 표시용이고 권한이 아니다 |
| `title` | 1~200바이트, 제어 문자 없음 |
| `summary` | 선택. 8KiB 이하(줄바꿈 가능) |
| `reviewUrl` | 선택. 8KiB 이하의 `https://`, `http://`, 또는 안전한 앱 딥 링크(`앱스킴://…`; `javascript:`, `data:`, `file:`, `blob:`, `vbscript:`, `about:`, `rd-bundle:` 등 위험 스킴 차단) |
| `mode` | 선택. `"standard"`(일반 검수) 또는 `"choice"`(최적 후보 1개 선택). 생략해도 `checklist`에 필수 사람 항목이 없고 `optionGroups`가 단일 선택 그룹 1개면 UI에서 자동으로 `choice` 모드로 동작한다 |
| `metadata` | 선택. 32개까지. `key` 1~64바이트, `value` 1KiB 이하. 입력은 `{"key","value"}`와 `["키","값"]`을 모두 받는다 |
| `media` | 0~16개. `reviewUrl`이나 첨부 미디어가 하나 이상 있어야 한다 |
| `media[].kind` | 확장자로 정한다: `video`(mp4, mov, m4v), `audio`(mp3, m4a, wav, aac, aiff, caf, flac), `image`(png, jpg, jpeg, heic, gif, webp), `subtitle`(vtt, `text/vtt; charset=utf-8`), `document`(pdf, md, markdown, json, txt, swift, ts, js, html 제외 텍스트·코드), `webBundle`(`.html`/`.htm` 파일 또는 폴더를 `entryPoint` 기준 `.zip`으로 묶은 번들 — 일반 `.zip` 파일은 `file`), `file`(기타 첨부) |
| `media[].role` | `primary`(상세 화면) 또는 `thumbnail`(목록 줄, 이미지만, 5MiB 이하, 여러 개 가능) |
| `media[].label` | 선택. 64바이트 이하. 화면 이름(예: `본편 16:9`, `쇼츠 9:16`, `썸네일 A`) |
| `media[].forMedia` | 선택. 자막에만. 그 자막이 붙는 미디어 id. 없으면 모든 영상·오디오에 쓴다 |
| `media[].entryPoint` | 선택. `webBundle` 시작 HTML 상대 경로(기본 `index.html`). 상위 경로(`..`) 금지 |
| `media[].durationSeconds`, `dimensions`, `pageCount`, `lineCount` | 선택. Mac 앱이 스테이징 후 백그라운드에서 채우는 보조 정보 |
| 크기 | 하나 4GiB, 자막 2MiB, 모두 합쳐 8GiB 이하 |
| `checklist` | 선택. 64개까지. `id`, `title`, `required`, `source`(`bot`/`user`/`system`), `autoStatus`(`passed`/`warning`/`failed`), `autoDetail`, `forMedia`. 자동 검증(`system`) 항목은 `required: false`다 |
| `optionGroups` | 선택. 16개까지(그룹당 선택지 16개까지). `id`, `title`, `required`, `multiSelect`, `options`(`id`, `label`, `description`, `mediaIds`) |
| `draft` | 선택. 진행 중인 임시 검증 상태(`version`, `revision`, `updatedAt`, `deviceId`, `deviceName`, `note`, `checklist`, `annotations`, `mediaDecisions`, `selections`) |
| `revisions` | 선택. 비교용 이전 수정본 메타데이터(최신 제외 최대 5개; Mac 디스크에는 직전 수정본 전체 파일과 텍스트 비교 가능한 5개 스냅샷을 유지한다) |
| `revision` | 1 이상. 같은 id로 다시 등록할 때마다 1씩 는다 |
| `state` | `pending`, `held`, `approved`, `revisionRequested`, `withdrawn` |
| `decision` | 마지막 답: `decision`, `note`, `revision`, `decidedAt`, `deviceId`, `deviceName`, `via`(`app`/`notification`/`mac`), `decisionId`, 선택 `checklist`, `annotations`(최대 200개, 본문 2000바이트), `mediaDecisions`, `selections` |
| `history` | 앞선 답(새 것부터 20개) |
| `delivery` | 봇에 전달한 상태: `state`(`none`, `pending`, `delivered`, `failed`), `attempts`, `at`, `lastError`. 받을 곳이 없으면 키가 없다 |

iPhone에는 받을 곳(`callbackUrl`, 토큰, `decisionFile`)과 원본 경로를 보내지 않는다. 모르는 `state`는 대기로, 모르는 종류의 미디어는 `file` 또는 제외 규칙으로 호환 읽기를 유지한다.

상태 전이: 등록·다시 등록 → `pending`. `pending`·`held`에서 `approve` → `approved`, `revise` → `revisionRequested`(둘 다 그 수정본을 닫는다), `hold` → `held`(다시 답할 수 있다). Mac·봇의 철회 → `withdrawn`. 새 수정본이 올라올 때 직전 수정본(`revision - 1`)에 닫힌 `draft`·결정 내용은 정리되고, `draft`는 현재 수정본 기준으로 초기화된다.

### U.3 `GET /v1/reviews`, `GET /v1/reviews/{id}`

허용 목록의 기기만. 두 리스너(tailnet, 직접 연결 O절) 모두 받는다. 목록은 `{"reviews":[ReviewItem…]}`이고 열린 것(`pending`, `held`)을 먼저, 그 안에서 최근에 바뀐 것부터 놓는다. `withdrawn`은 빠진다. 항목 하나는 `ReviewItem` 그대로다. 없거나 철회한 id는 404 `review_not_found`. `Cache-Control: no-store`. 이 경로를 모르는 이전 Mac은 404 `not_found`를 준다.

### U.4 `GET /v1/reviews/{id}/media/{mediaId}`, `GET /v1/reviews/{id}/revisions/{rev}/media/{mediaId}`

미디어 파일과 보관된 이전 수정본(`revisions`) 미디어 파일. `Content-Type`은 항목의 `contentType`, `Content-Disposition: attachment; filename*=…`, `ETag: "<sha256>"`, `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`. `Range`와 `HEAD`를 받는다. 범위는 하나만 처리한다(범위가 둘 이상이면 `multipart/byteranges` 대신 파일 전체를 200으로 보낸다). `If-Match: "<sha256>"`가 현재 파일과 다르면 본문 없이 412 `Precondition Failed`를 보낸다. 없으면 404 `review_not_found`.

#### U.4.1 적응형(ABR) 동영상 스트림: `GET /v1/reviews/{id}/media/{mediaId}/stream/{asset}`, `GET /v1/reviews/{id}/revisions/{rev}/media/{mediaId}/stream/{asset}`

검토 동영상(`kind == "video"`)을 통신 상태에 맞춰 자동 대역폭 변경(HLS v7 바이트 범위 CMAF fMP4)으로 재생하기 위한 읽기 전용 경로다. 세 리스너(내장 Swiftail tailnet, LAN/USB 직접 연결, 공식 Tailscale `:53443`) 모두 같은 인증 규칙으로 받는다.

- 허용 `{asset}` 이름(고정 허용 목록, 경로 탈출 금지): `master.m3u8`, `v_<tier>.m3u8`(`application/vnd.apple.mpegurl`), `v_<tier>.mp4`(`video/mp4`). `<tier>`는 `low`(360p), `medium`(480p), `high`(720p), `source`(원본 해상도·최대 1080p 단변)만 허용한다.
- Mac 앱은 검토 등록·활성화 뒤 백그라운드(동시성 1)로 SHA-256 기준 캐시(`Published/ReviewStreams/<sha256>/`)에 2초 세그먼트 단위의 변형 계단을 생성한다. 길이가 4초 미만이거나 비트레이트가 이미 750 kbps 이하인 짧은·저용량 영상은 계단을 만들지 않는다.
- 응답 코드:
  - `200` / `206`: 자산이 준비되어 응답(`v_<tier>.mp4`는 단일 `Range`·`HEAD`·`Accept-Ranges: bytes` 지원). `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`.
  - `202` (`{"status":"preparing"}`, `Retry-After: 2`): Mac이 백그라운드에서 ABR 계단을 생성 중이다. iPhone은 대기하지 않고 기존 원본 파일 스트림(`U.4`)으로 즉시 재생을 시작한 뒤, 준비가 끝나면 현재 위치에서 끊김 없이 ABR HLS로 승격한다.
  - `404` (`stream_unavailable` 또는 이전 Mac의 `not_found`): ABR 미지원 미디어·짧은 영상·이전 Mac. iPhone은 기존 원본 파일 스트림으로 폴백한다.
- **저장·공유·파일 탭 보관**은 항상 `U.4`의 원본 파일과 원본 SHA-256을 그대로 쓴다.

### U.5 `PUT /v1/reviews/{id}/draft` 및 `POST /v1/reviews/{id}/decision`

1. `PUT /v1/reviews/{id}/draft` (본문 128KiB까지, JSON·같은 출처): 현재 수정본에 대한 체크리스트 결과(`checklist`), 앵커 주석(`annotations`: `timecode`, `line`, `page`, `point`, `media`, `general`), 첨부별 판정(`mediaDecisions`), 후보 선택(`selections`), 임시 메모(`note`)를 저장하고 `200 {"review": ReviewItem}`을 돌려준다. `baseVersion`이 서버 `draft.version`과 다르면 409 `draft_conflict`다.
2. `POST /v1/reviews/{id}/decision` (본문 128KiB까지, §3 규칙): 아래 순서로 확인한다.

```json
{"decision": "approve", "note": "", "revision": 2, "decisionId": "4E1C2A9B-6F1D-4C55-9F0A-1B2C3D4E5F60", "via": "notification"}
```

1. 허용 목록의 기기가 아니면 403 `not_paired`. 답의 `deviceId`·`deviceName`은 본문이 아니라 허용 목록 항목에서 정한다.
2. `decision`이 `approve`·`revise`·`hold`가 아니면 400. `note`는 앞뒤 공백을 떼고 4000바이트 이하. `revise`는 메모·앵커 주석·수정 필요(`revise`) 첨부 판정 중 하나 이상이 있어야 하며, 모두 비어 있으면 400 `bad_request`다. `decisionId`는 1~64바이트의 `A-Z a-z 0-9 -`. `via`는 `app`(기본), `notification`, 또는 Mac 로컬 결정의 `mac`.
3. 없거나 철회한 항목은 404 `review_not_found`.
4. 같은 `decisionId`를 이미 받았으면 200과 지금 항목을 돌려주고 이벤트를 내지 않는다(다시 보내도 한 번만 기록된다).
5. `revision`이 지금 수정본과 다르면 409 `review_changed`(그사이 봇이 새 수정본을 보냈다).
6. 이미 `approved`·`revisionRequested`면 409 `review_closed`.
7. `approve`일 때 필수 체크리스트(`required: true`) 미완료·실패, 필수 후보군 미선택, 또는 첨부별 판정에 `revise`가 남아 있으면 409 `verification_incomplete`를 반환한다.
8. 기록하고 `draft`를 정리한 뒤 200 `{"review": ReviewItem}`. 앞 답은 `history`로 간다. 받을 곳이 있으면 `delivery`를 `pending`으로 되돌린다.

### U.6 `review-decided`·`review-draft-updated` 이벤트

```json
{"type": "review-decided", "reviewId": "rv_3f9a1c2e7b10", "revision": 2, "decision": "approve", "note": "", "decisionId": "4E1C…", "via": "notification", "decidedAt": "2026-12-01T02:05:00Z", "deviceId": "d_9c2e41b7", "deviceName": "시험용 iPhone", "nodeName": "rd-phone-1"}
```

```json
{"type": "review-draft-updated", "reviewId": "rv_3f9a1c2e7b10", "draft": {"version": 1, "revision": 2, "updatedAt": "2026-12-01T02:03:00Z", "updatedBy": "시험용 iPhone", "note": "", "checklist": [], "annotations": [], "mediaDecisions": [], "selections": {}}, "deviceId": "d_9c2e41b7", "deviceName": "시험용 iPhone", "nodeName": "rd-phone-1"}
```

이 type을 모르는 이전 소비자는 `unknown`으로 읽는다. Mac 앱은 `review-draft-updated`를 받으면 저장한 초안을 갱신하고, 닫힌 결정에 대해 봇 전달을 이어 간다.

### U.7 알림(APNs)과 잠금 화면 버튼

P절의 알림에 종류 `review`를 더한다. 묶지 않고 등록·새 수정본마다 바로 보낸다.

```json
{"aps": {"alert": {"title": "검토 요청", "body": "스위프티 · SE-0010 초안", "title-loc-key": "검토 요청"}, "category": "rd.review", "sound": "default", "thread-id": "rd.review"}, "rd": {"kind": "review", "id": "rv_3f9a1c2e7b10", "rev": 2}}
```

- 수정본이 2 이상이면 제목 `검토 요청 (수정본)`(`title-loc-key`도 같다).
- "알림에 이름을 넣지 않기"가 켜져 있으면 제목 `RemoteDebug`, 본문 `새 검토 요청이 있습니다`(`loc-key`)이고 제목·봇 이름을 싣지 않는다. P.5와 달리 `rd.id`와 `rd.rev`, `category`는 싣는다(버튼이 쓰고, id는 내용을 드러내지 않는다).
- `rd.review`의 버튼: **검토 열기**(`rd.review.open`, 앱을 연다), **승인**(`rd.review.approve`), **보류**(`rd.review.hold`). 승인·보류는 `authenticationRequired`라 잠긴 iPhone에서는 Face ID나 암호를 먼저 묻고, 앱을 앞으로 가져오지 않는다.
- 필수 체크리스트나 필수 후보군 선택이 있는 항목은 카테고리를 `rd.review.inspect`(**검토 열기**, **보류**)로 보내어 잠금 화면 즉시 승인을 막고 앱 안 검증을 거치도록 한다. 수정 요청은 메모나 주석·부분 판정이 필요해 앱에서 한다.
- 승인·보류 버튼: 앱이 백그라운드에서 깨어나 저장된 Mac만 불러오고(목록을 받지 않는다), 같은 네트워크 직접 연결(O절)이나 이미 연결된 VPN으로 답을 보낸다(20초 한도). 패킷 터널을 켜지 않는다. 결과는 알림으로 보인다: 보냈으면 원래 알림을 지우고 `승인했습니다`·`보류했습니다`, 닿지 못했으면 `Mac에 보내지 못했습니다`(U.10의 보낼 답에 둔다), `409 verification_incomplete`·`review_changed`·`review_closed`면 해당 안내(검증 미완료는 앱에서 열도록 안내)를 띄운다.

### U.8 Mac 앱과 에이전트

- 저장: `reviews.json`(목록·초안·이전 수정본 메타데이터, 받을 곳 포함), 미디어 사본 `Published/Reviews/<id>/rev-<수정본>/<미디어 id>.<확장자>`(이전 단일 평면 경로도 호환 읽기). 새 수정본이 올라오면 직전 수정본 전체와 텍스트 비교 가능한 최대 5개 수정본만 남기고 오래된 바이너리는 정리한다. `callbackToken`은 키체인(서비스 `RemoteDebug.reviewCallback`, 계정 = 검토 id)에만 두고 파일·로그·에이전트 응답에 넣지 않는다.
- 자동 검증: 스테이징 시 백그라운드에서 JSON 구문, VTT 타임스탬프·큐, HTML·웹 번들 내 깨진 상대 링크, 영상·오디오 길이/트랙/해상도, 이미지 크기, PDF 쪽수·텍스트 줄 수를 검사해 `source: "system"`, `required: false` 체크리스트 항목으로 붙인다.
- 정리: 닫힌 항목(`approved`, `revisionRequested`, `withdrawn`)은 마지막으로 바뀐 지 14일이 지나거나 100개를 넘으면 오래된 것부터 사본·토큰과 함께 지운다. `pending`·`held`는 저절로 지우지 않는다.
- 화면: 사이드바 최상위 **파일**(`FilesFeature.isEnabled = true`)과 **검토** 구역에 배치한다. **파일** 화면은 검색, 분류(`전체`/`미디어`/`문서`/`링크`/`기타`), 구역 필터, 정렬(`최신순`/`이름순`/`크기순`), 인스펙터·Quick Look 미리보기와 `"검토 요청으로 보내기…"` 승격으로 전달·참고용 파일/링크를 다루고, **검토** 화면은 승인·수정·후보 선택이 필요한 검수 대상을 다룬다. 검토 캔버스는 **검수 대기**·**완료된 항목** 칸, 다종 콘텐츠 검수(영상/오디오+VTT·무한 반복 재생(15초 이하 클립 기본 켜짐)·후보/참고 구분·전체 화면 라이트박스 갤러리 `크게 보기`, 이미지/좌표 주석, PDF 페이지/텍스트 diff, 격리 `rd-bundle://bundle/...` 웹 번들 미리보기), 우측 인스펙터(`choice` 모드 시 인라인 채택 CTA, `source == "system"` 읽기 전용·통과 항목 접기, 체크리스트·후보 선택·주석·부분 판정·초안 동기화·**승인/수정 요청/보류** 로컬 결정), 새 검토 생성 시트, **다시 전달**, **철회**를 제공한다.
- 에이전트 명령: `rd review <검토 JSON 파일>`, `rd reviews [pending|held|done|all] [봇]`, `rd review-show <검토 id|itemId>`, `rd review-withdraw <검토 id>`, `rd review-redeliver <검토 id>`, `rd review-wait <검토 id|itemId> [--revision N] [--after-decision <decisionId>] [--include-hold] [--timeout 초]`. MCP: `remotedebug_review_request`, `remotedebug_reviews`, `remotedebug_review_withdraw`, `remotedebug_review_redeliver`(전달·참고용 파일/링크는 **파일** 탭 도구 `remotedebug_push_file`·`remotedebug_push_link`·`remotedebug_files`와 `rd push`/`rd link`/`rd files`를 사용한다). **답을 정하는 명령과 도구는 여전히 없다.**
- 등록 JSON(camelCase와 snake_case를 모두 받는다):

```json
{"title": "SE-0010 초안", "summary": "요약", "metadata": [["회차", "10"]],
 "media": [{"path": "/Users/me/out/main.mp4", "role": "primary", "label": "본편 16:9", "id": "main"},
           {"path": "/Users/me/out/main.vtt", "label": "본편 자막", "forMedia": "main"},
           {"path": "/Users/me/out/preview-dist", "entryPoint": "index.html", "label": "웹 카드"}],
 "checklist": [{"id": "tone", "title": "색감 확인", "required": true}],
 "optionGroups": [{"id": "thumb", "title": "썸네일 선택", "required": true, "multiSelect": false, "options": [{"id": "a", "label": "A안", "mediaIds": ["m1"]}]}],
 "itemId": "SE-0010", "sourceBot": "스위프티", "project": "SampleApp",
 "notify": ["auto", {"kind": "orca", "target": "bot:스위프티", "chat": "dbbfcdff-b96b-4bd0-9c3d-21257f6b3131"}],
 "callbackUrl": "http://127.0.0.1:47123/hooks/review", "callbackToken": "선택", "decisionFile": "/Users/me/out/SE-0010.decision.json"}
```

  `media[].path`는 절대 경로다. 폴더 경로면 Mac 앱이 `entryPoint`를 검증한 뒤 `webBundle` `.zip`으로 자동 포장한다. `id`가 없으면 `m1`, `m2` … 순서다. `project`는 H.6의 구역 규칙을 따른다. 256KiB까지.

### U.9 결정 파일, 웹훅, 무토큰 에이전트 푸시·대기

봇에 보내는 문서다(코어 이벤트가 아니다).

```
{"type": "rd.review.decision", "version": 1, "reviewId": "rv_3f9a1c2e7b10", "itemId": "SE-0010", "sourceBot": "스위프티", "title": "SE-0010 초안", "revision": 2, "decision": "revise", "note": "1:05 자막 위치를 위로", "decidedAt": "2026-12-01T02:05:00Z", "via": "app", "decisionId": "4E1C…", "device": {"id": "d_9c2e41b7", "name": "시험용 iPhone"}, "checklist": [{"id": "tone", "state": "needsFix", "note": "0:32 어두움"}], "annotations": [{"id": "a1", "mediaId": "main", "anchor": {"kind": "timecode", "seconds": 65.0}, "body": "자막 위치 조정"}], "mediaDecisions": [{"mediaId": "main", "decision": "revise"}], "selections": {"hero": ["opt-a"]}}
```

- 표준 스냅샷 파일: 등록·결정·철회 때마다 Mac 앱이 `agent/review-decisions/<reviewId>.json`(폴더 `0700`, 파일 `0600`)을 원자적으로 갱신한다(`type: "rd.review.state"`). 닫힌 항목을 `purge`할 때 함께 지운다.
- `decisionFile`: 답마다 위 `rd.review.decision` JSON으로 바꿔 쓴다(임시 파일 → 이름 바꾸기, 권한 0600). 폴더는 등록할 때 있어야 한다. 쓰지 못하면 Mac 화면과 `fileError`에 남긴다.
- `callbackUrl`: `http`·`https`이고 호스트가 `127.0.0.1`, `::1`, `localhost`인 주소만 받는다. 위 JSON을 `POST`한다. 머리말 `Content-Type: application/json`, `X-RD-Event: review.decision`, `X-RD-Delivery: <decisionId>`(받는 쪽이 중복을 거른다), 토큰이 있으면 `Authorization: Bearer <토큰>`. 10초 제한, 리다이렉트를 따르지 않는다. 2xx면 `delivered`.
- `notify`(무토큰 에이전트 푸시·협업, 최대 4개, Mac에만 보관하며 iPhone `ReviewItem`에 넣지 않는다):
  - `notify`를 생략하고 `callbackUrl`도 없거나 `"auto"`를 주면 MCP(`RemoteDebug --mcp`)·`rd review` 호출자 프로세스 환경에서 `PASEO_AGENT_ID`(`PASEO_HOME`), `ORCA_AGENT_SESSION_ID`(`ORCA_SESSION_ID`), `ORCA_BOT_NAME`(`ORCA_CHAT_ID`), `ORCA_TERMINAL_HANDLE`을 자동 감지한다. Codex처럼 MCP 자식 프로세스의 환경 변수를 비우는 호스트나 이미 실행 중인 구버전 MCP·`rd` 호출자에서도 같은 사용자의 상위 프로세스 환경(`KERN_PROCARGS2`)을 최대 8단계까지 조회해 세션 식별자를 복구한다. `"none"`·`[]`는 자동 푸시를 끈다. 여러 에이전트 협업 시 `["auto", {"kind":"orca",...}]`처럼 배열로 지정한다.
  - **Paseo (`kind: "paseo"`)**: 셸 없이 신뢰 경로의 `paseo`를 직접 실행(`paseo send <agentId> --prompt-file <0600 임시 파일> --behavior queue --no-wait [--home <home>]`, 20초 제한). Mac GUI 앱 실행 시 사람 기본값(`interrupt`)으로 턴을 끊지 않도록 `--behavior`를 항상 명시한다.
  - **Orca (`kind: "orca"`)**: Mac 앱은 Orca 터미널 바깥에서 실행되므로 발신 터미널을 요구하는 `orca orchestration send` 대신 외부 호출자용 명령을 셸 없이 직접 실행한다. `orca_session_id:<id>`는 `orca agent send --id <target> --text <본문> --environment local --json`, `bot:<이름>`은 지정 `chat` → `orca bot item show <item>`의 소속 채팅 → `orca bot chats --bot <이름>`의 Home Chat 순으로 세션 id를 해석해 `orca agent send`로 전달한다(닫힌 채팅이면 `orca bot chats open` 후 1회 재시도하고, 그래도 닿지 않으면 `effectsApplied != true`일 때만 Home Chat으로 폴백). 터미널 핸들은 `orca terminal send --terminal <핸들> --text <본문> --enter --environment local --json`, `dispatch:<id>`·`run:<id>`는 상태를 조회해 살아 있는 세션·터미널로 전달한다. `status`·`worker_done`·`@` 브로드캐스트·선두 `-` 옵션 주입을 거부하고, 자식 환경에서 `ORCA_CLI_COMMAND`·`ORCA_ENVIRONMENT`·`ORCA_PAIRING_CODE`·`ORCA_TERMINAL_HANDLE`·`ORCA_AGENT_SESSION_ID`·`ORCA_SESSION_ID`·`PASEO_HOST`·`PASEO_AGENT_ID`를 제거한다.
  - **토큰 절약**: `notify` 대상은 기본값(`onHold: false`)으로 최종 결정(`approve`, `revise`)만 깨우고 `hold`는 건너뛴다(이때 iPhone이 `"전달 중"`에 걸리지 않도록 호스트 `delivery`를 `none`으로 동기화한다). 깨우기 본문은 짧은 요약과 `decisionFile` 경로만 싣는다(점진적 공개).
- **단독 Claude Code / Codex / Antigravity 무토큰 대기 (`rd review-wait`) 및 자동 수신 계약**: `rd review-wait <id|itemId> [--revision N] [--after-decision <decisionId>] [--include-hold] [--timeout 초]`는 Mac 앱의 `--review-wait` 헤드리스 모드로 `agent/review-decisions/`를 `kqueue` 감시한다(CPU·LLM 토큰 소모 0, 앱 재시작에도 유지). `remotedebug_review_request` 응답은 `decisionFile`, `autoDelivery`(`true`/`false`), `deliveryMode`(`"push"` | `"webhook"` | `"background_wait"`), `waitCommand`, `deliveryGuidance`를 돌려준다. `autoDelivery`가 `true`이면 에이전트는 추가 대기 없이 턴을 마치고, `false`이면 턴을 마치기 전에 `waitCommand`를 백그라운드 셸로 실행한다. Mac 앱 시작 시 이미 설치된 전역 `remotedebug/SKILL.md`(`~/.claude/skills`, `~/.codex/skills`, `~/.agents/skills`, `~/.gemini/config/skills`)도 최신 안내로 자동 갱신한다.
- 실패하면 5초, 30초, 2분, 10분, 30분 뒤 다시 보낸다(모두 6번). 대상별(`webhookDelivery`, `notifyDeliveries`)로 상태를 추적해 부분 실패 시 이미 성공한 대상은 중복 깨우지 않는다. 그래도 실패하면 `failed`와 `lastError`(`HTTP 500`, `연결 거부`, `시간 초과`, `paseo를 찾지 못함`, `orca: agent_unknown` 등 안전한 짧은 문구만)다. 앱을 다시 열면 `pending`인 전달을 이어 간다. **다시 전달**·`rd review-redeliver`는 횟수를 처음부터 세고 같은 `decisionId` 멱등 키로 다시 보낸다.

### U.10 iPhone 앱

- **파일** 탭(`FilesFeature.isEnabled = true`): 검색, 분류 필터(`전체`/`미디어`/`문서`/`링크`/`기타`), 구역 필터, 받은 파일만 보기, 정렬(`최신순`/`이름순`/`크기순`), 목록/격자 전환, 원탭 Quick Look 미리보기를 제공해 결정이 필요 없는 참고·전달용 파일과 링크를 빠르게 탐색하고 열 수 있다.
- **검토** 탭: Mac이 `GET /v1/reviews`에 200으로 답한 적이 있을 때만 보인다. 배지는 열린 검토와 보내지 못한 답의 수다. 검토 요청 하나가 한 줄(썸네일, 제목, 봇·프로젝트·첨부 수·시각, 상태)이다. **검수 대기** 칸을 위에 펼쳐 두고 **완료된 항목** 칸은 접어 둔다. 탭이 보이는 동안 대기 항목이 있으면 10초마다 새로 받는다(직접 연결이나 이미 연결된 VPN으로만).
- 상세: 영상·오디오(`.vtt` 자막 겹쳐 보기, 타임라인 점프, 재생 구간 탭 주석, 무한 반복 재생 — 15초 이하 클립 자동 켜짐 및 첨부 전환 시 사용자 토글 유지), 이미지(확대·핀 좌표 주석), 문서(Markdown·JSON·코드 줄 번호 주석·이전 수정본 줄 단위 diff·PDF 페이지), 로컬 웹 번들(`rd-bundle://bundle/...` 비영구 웹 보기 + 로컬망 차단 규칙), `reviewUrl`(`https://` 임시 웹 보기 + `http://`·커스텀 앱 딥 링크 `앱스킴://…` 전용 카드·앱에서 열기·복사·공유·주소 구성 분해), 다중 첨부 전체 화면 스와이프 페이징 갤러리(`TabView(.page)` 및 인라인 `"이 후보 선택"`)를 모두 지원한다. 모든 첨부 미디어에서 `ShareLink`(공유·파일 앱/사진 저장)와 QuickLook 미리보기를 제공한다(스트리밍 영상·오디오는 원탭 저장 후 즉시 공유). `choice` 모드(명시 또는 단일 선택 후보 비교 자동 전환)에서는 후보 전환·선택을 뷰포트 안에 결합하고 `‘<후보>’ 채택` 1단계 결정 바를 제공하며, `source == "system"` 통과 항목은 읽기 전용으로 접어 두고 여분의 첨부별 부분 판정/체크리스트 UI 노이즈를 최소화한다. 우측/하단 검증 섹션에서 체크리스트, 후보 선택, 첨부별 부분 판정, 타임라인·좌표·줄·페이지 주석을 편집하면 1초 디바운스로 `PUT /v1/reviews/{id}/draft`에 자동 동기화된다. 아래에 **보류**, **수정 요청**(메모·주석·빠른 입력 시트), **승인**.
- 보낼 답과 초안 대기열: Mac에 닿지 못한 답과 동기화되지 못한 초안은 앱 지원 디렉터리 JSON 파일(`Application Support/RemoteDebug/review-outbox.json`, `review-drafts.json`, 기존 설정 값 자동 이전)에 둔다. 검토마다 마지막 답·초안 하나를 두고, 답은 7일이 지나면 버린다. 앱이 목록을 새로 받을 때 같은 `decisionId` 또는 최신 `baseVersion`으로 다시 보낸다. 409(`review_changed`, `review_closed`, `verification_incomplete`, `draft_conflict`)·403이면 충돌·사유를 항목에 안내한다.
- 영상·오디오 스트리밍: 아직 저장하지 않은 첨부는 iPhone이 필요한 구간만 `Range`로 받아 재생한다. 첫 조각은 256 KiB, 이후 조각은 512 KiB 이하다. 요청마다 `If-Match: "<sha256>"`를 보내 Mac의 파일이 바뀌면 412로 멈춘다. 전송은 기존 고정 인증서 또는 Tailnet 경로를 그대로 쓰고, `Range` 요청을 보내는 동안과 재생·버퍼링 중에만 VPN 임대를 잡는다. 백그라운드 오디오를 지원한다(오디오 세션 `.playback`, `UIBackgroundModes`의 `audio`). 첨부를 저장하면 이후 재생은 로컬 파일로 전환한다. 영상은 전체 화면 재생과 WebVTT 자막을 Mac과 iPhone 모두에서 지원한다.
- 받은 미디어는 목록에서 빠졌거나 7일 넘게 닫혀 있는 검토의 것을 지우고, 이전 SHA-256 캐시도 정리한다.

### U.11 보안 속성

- 답은 허용 목록의 iPhone 또는 로컬 Mac UI만 보낸다. iPhone 신원은 tailnet 노드(StableID)나 직접 연결의 기기 토큰이다. 알림 내용은 참고일 뿐이고 호스트가 기기와 수정본·검증 요건을 다시 확인한다(`409 verification_incomplete`).
- 에이전트 통로(MCP·CLI)에는 답을 정하거나 초안을 확정하는 명령이 없어 봇이 자기 초안을 승인할 수 없다.
- 잠금 화면의 승인·보류는 기기 잠금 해제(Face ID·암호)가 있어야 실행되며, 필수 체크리스트·후보 선택이 있는 항목(`rd.review.inspect`)은 잠금 화면 승인을 열지 않는다.
- 로컬 웹 번들(`webBundle`)은 추출 단계에서 심볼릭 링크·상위 경로 탐색·비정상 압축 비율을 차단하고, 비영구 `WKWebView`와 사용자 지정 스킴(`rd-bundle://bundle/...`), CSP, `WKContentRuleList`(루프백, RFC1918 사설망, 링크 로컬 `169.254/16`, `.local`/mDNS, CGNAT/Tailscale `100.64/10`, 페어링된 Mac 호스트 차단; 외부 `https://` 정적 자산·CDN은 허용)로 호스트/로컬 네트워크 접근을 막는다.
- 웹훅은 이 Mac의 주소로만 간다. 토큰은 키체인에만 있다. `notify`(Paseo·Orca 푸시) 대상도 로컬 Mac에만 실행되며 셸 보간 없이 허용 목록과 인자 검증으로 제한하고, iPhone `ReviewItem`에 노출하지 않는다.

### U.12 확인하지 못한 것

- 실제 iPhone에서: 잠금 화면 승인·보류·검증 안내(`authenticationRequired`, 20초 한도), 앱이 꺼진 상태에서 버튼으로 깨어나는 경우, 큰 동영상·오디오 받기와 자막 겹쳐 보기·무한 반복 재생·전체 화면 스와이프 페이징 갤러리 제스처, PDF·웹 번들 터치 주석/미리보기, 파일 탭 격자/QuickLook 탐색.
- Orca 웹훅이 받는 본문 모양(이 저장소에는 정의가 없다. U.9의 JSON을 그대로 보낸다).
- 시험: `ReviewTests`·`ReviewTransportTests`(SwiftailHost), `ResourceAreaTests`·`ReviewModelTests`·`ReviewBundleTests`·`ReviewVerificationTests`·`ReviewDiffTests`·`ReviewWebIsolationTests`·`ReviewWebBundleArchiveTests`(RemoteDebugKit), `ReviewDeskTests`·`ReviewVerificationDeskTests`·`ReviewAutoVerifierTests`·`ReviewPushTests`·`ReviewAgentTests`·`ReviewMacWebIsolationTests`·`ReviewsViewTests`(MacHost), `ReviewInboxTests`·`ReviewVerificationClientTests`·`ReviewPushOpenTests`(PhoneClient), `MediaStreamLoaderTests`(RemoteDebugPhoneTests).

## V. 키 없는 에이전트 페어링, 대리 승인, 네이티브 iPad 지원

### V.1 키 없는 에이전트 앱 페어링 제안 (`remotedebug_pairing_offer`, `rd pair-app`)

RemoteDebug 앱이 이미 설치돼 있고 Mac과 같은 tailnet에 연결된 iPhone·iPad용 페어링 제안이다. 기존 `remotedebug_pairing_code`(`rd pair`)가 앱이 없는 기기의 Safari 설치 페이지용 8자 코드를 여는 것과 달리, 앱 QR 동선(B.5)의 페어링 링크를 키 없이 열어 에이전트 응답으로 돌려준다.

- 키 없음 보장: Mac 앱은 코어에 OAuth 클라이언트를 넘기지 않는다(`oauthClient: nil`). 따라서 Tailscale OAuth 1회용 인증 키(`k=`)를 만들지도 링크에 싣지도 않는다. 응답을 만들기 전에 `authKey`가 비어 있고 링크의 쿼리·조각(`#…`) 어디에도 `k` 매개변수가 없음을 다시 검증하며, 어긋나면 제안을 즉시 닫고 실패를 돌려준다.
- 수명과 조건: 유효 시간은 300초(5분), 1회용이다. 대상 기기는 이미 Mac과 같은 tailnet에 연결돼 있어야 한다.
- 응답 모양:

```json
{
  "ok": true,
  "offer": {
    "link": "remotedebug://pair#v=1&h=rd-mac-ab12cd34.example-tailnet.ts.net&p=4747&s=…&e=1796200000",
    "expiresAt": "2026-12-02T10:05:00Z",
    "keyless": true,
    "requiresApproval": true,
    "usage": "…"
  }
}
```

- 비밀 보호와 승인 경계: `link`는 사용자가 대상 기기에서 열거나 **페어링 링크 붙여넣기**로 넣을 수 있도록 에이전트 응답에만 실리며, 로그와 디버그 출력에는 `<가림>`으로 숨긴다. 대상 기기가 링크로 요청을 보내면 6자리 확인 숫자가 생성되고, 사람이 Mac 앱 화면이나 이미 페어링한 기기(V.2)에서 숫자를 대조해 직접 허용해야 페어링이 끝난다. 에이전트에는 여전히 허용 도구가 없고(`remotedebug_pair_decide`는 거부만 가능), `remotedebug_pair_requests`도 확인 숫자를 돌려주지 않는다.

### V.2 페어링 대리 승인 (허용 목록의 모든 기기)

이미 페어링된 기기(iPhone·iPad)는 Mac 대신 다른 기기의 페어링 요청을 확인하고 허용·거부할 수 있다. 기기마다 켜고 끄는 설정은 없다. 허용 목록에 있는 기기는 모두 대리 승인을 할 수 있다.

- 범위: 허용 목록의 기기는 (1) 키 없는 초대 QR 제안을 여는 `POST /v1/pair-offers`와 (2) 대기 요청 확인·허용·거부(`GET /v1/pair-requests`, `POST /v1/pair-requests/{id}/decide`)를 모두 할 수 있다. 페어링(설치 페이지 코드, 앱 QR·링크)으로 들어온 기기와 같은 Tailscale 계정으로 들어온 기기(W절)를 구분하지 않는다.
- 철회: 기기를 허용 목록에서 제거하면 그 즉시 막힌다. 호스트와 모델은 대기 목록 생성 시점(`GET /v1/pair-requests`), 결정 실행 시점(`POST /v1/pair-requests/{id}/decide`), 그리고 APNs 알림 발신 직전마다 그 기기가 현재 활성 허용 목록에 있는지 다시 확인한다. 초대 QR 제안을 연 뒤에 기기가 제거되면 호스트는 열려 있던 제안을 닫고 `403 forbidden`을 돌려준다(링크는 반환하지 않는다).
- 사람의 확인: 허용은 사람이 6자리 확인 숫자를 맞춰 본 뒤에 한다. iOS·iPadOS 앱은 허용을 보내기 전에 기기 소유자 인증을 요구한다(V.3). 에이전트에는 허용 도구가 없다(V.1).
- 예전 설정: 빌드 87까지는 `DeviceEntry.canApprovePairing`(기본 `false`)과 Mac 앱 **기기** 화면의 기기별 **페어링 대리 승인** 스위치로 기기마다 위임했다. 빌드 88부터 그 필드와 스위치, `HostCore.setCanApprovePairing`, 활동 기록 **대리 승인 권한**은 없다. `devices.json`에 남아 있는 `canApprovePairing` 키는 읽지 않고, 목록을 다음에 저장할 때 쓰지 않는다. 사용자가 요청한 결정이다(2026-12-19).
- 보안 영향: 허용 목록의 기기 하나를 잠금이 풀린 채로 손에 넣은 사람은 새 기기를 허용 목록에 넣을 수 있다. 호스트 API는 기기 소유자 인증을 확인하지 못한다(그 인증은 앱 쪽 확인이다). 같은 계정 기기 연결(W절)을 켜 두면 같은 Tailscale 계정의 노드는 페어링 없이 허용 목록에 들어온 직후부터 대리 승인을 할 수 있다. 믿지 않는 기기는 Mac 앱 **기기** 화면에서 제거한다.
- 예전 앱과의 호환: 빌드 87 이하의 iPhone·iPad 앱은 `GET /v1/pair-requests`의 `canApprove`로 화면을 켠다. 빌드 88 이상의 Mac은 허용 목록의 기기에 `true`를 돌려주므로 그 앱들도 그대로 쓴다. 빌드 88 이상의 앱이 빌드 87 이하의 Mac에 붙으면 예전 규칙(Mac의 기기별 스위치)을 따르며 `canApprove: false`나 `403 forbidden`을 받을 수 있다.

### V.3 대리 승인 API (`POST /v1/pair-offers`, `GET /v1/pair-requests`, `POST /v1/pair-requests/{id}/decide`)

tailnet 리스너와 직접 연결 리스너(O절) 양쪽에서 받으며, 허용 목록에 있는 인증된 기기만 부를 수 있다(허용 목록 밖이면 `403 not_paired`와 `denied` 이벤트).

- 공통 보안 헤더와 출처 검사:
  - 두 경로의 모든 응답(조기 인증·출처 오류, 잘못된 JSON 포함)에 `Cache-Control: no-store`와 `X-RD-Protocol: 1`을 붙인다.
  - 브라우저 교차 출처 요청을 막는 `Origin` 검사(`403 origin_not_allowed`)는 상태를 바꾸는 `POST /v1/pair-requests/{id}/decide`뿐 아니라 민감한 6자리 확인 숫자를 반환하는 `GET`·`HEAD /v1/pair-requests`에도 적용한다.
  - `POST /v1/pair-requests/{id}/decide` 본문은 4 KiB 이하 JSON(`Content-Type: application/json`)이어야 한다.
  - `POST /v1/pair-offers`도 같은 규칙을 따른다. 전송 계층 오류(잘못된 요청 줄·헤더, 본문 크기 초과, 잘못된 JSON)를 포함한 모든 응답에 `Cache-Control: no-store`를 붙이고, `Origin` 검사(`403 origin_not_allowed`)를 적용한다.
- `POST /v1/pair-offers` (신뢰 기기가 새 기기용 키 없는 초대 QR 링크를 연다):
  - 인증: tailnet 리스너와 직접 연결 리스너(O절) 양쪽에서 `Authorization: RD-Device <토큰>`으로 인증한 허용 목록 기기만 부를 수 있다.
  - 요청 본문: 빈 JSON 객체 `{}`(`Content-Type: application/json`).
  - 링크를 돌려주기 전에 호스트는 호출 기기가 아직 허용 목록에 있는지와 제안 링크 상태를 실시간으로 다시 확인한다. 그 사이에 기기가 제거됐거나 제안이 닫혔으면 링크 없이 오류를 돌려주고 열었던 제안을 닫는다.
  - 키 없음 보장: V.1과 같이 `authKey`가 비어 있고 링크의 쿼리·조각 어디에도 `k` 매개변수가 없을 때만 응답한다. 어긋나면 제안을 닫고 `500 internal`을 돌려준다.
  - 성공 시 `200`:

```json
{
  "ok": true,
  "link": "remotedebug://pair#v=1&h=rd-mac-ab12cd34.example-tailnet.ts.net&p=4747&s=…&e=1796200000",
  "expiresAt": "2026-12-02T10:05:00Z",
  "keyless": true,
  "issuedByDeviceId": "d_9c2e41b7"
}
```

  - 오류 코드:
    - `403 not_paired`: 허용 목록에 없는 기기.
    - `403 origin_not_allowed`: 허용되지 않은 교차 출처 `Origin` 헤더.
    - `403 forbidden`: 호출 기기가 응답 전에 허용 목록에서 빠짐(제거, 묶은 노드 해제, 직접 연결 토큰 교체).
    - `409 conflict`: 호스트가 공유 중이 아니거나 제안을 열 수 없는 상태.
    - `500 internal`: 제안 생성 또는 키 없음 검증 중 내부 오류.
  - 승인 경계: 이 응답은 사람이 승인하기 전에는 아무 기기도 허용하지 않는다. 새 기기가 링크로 요청을 보내면 V.1과 같이 6자리 확인 숫자를 대조해 사람이 허용해야 한다.
  - iOS·iPadOS 앱 동작: **새 기기 초대** 화면(`InviteDeviceSheet`)이 이 API로 받은 링크를 QR로 보여 주고, 남은 시간과 요청 도착을 주기적으로 갱신한다. 만료되면 **QR 만료됨**을 표시하고 **새 QR 만들기**로 다시 연다.
- `GET /v1/pair-requests` (`HEAD` 지원):
  - 호출한 기기가 실시간 활성 목록 확인을 통과하지 못하면(예: 제어 서버가 바뀌어 목록이 비활성) `200 {"requests":[],"canApprove":false}`를 돌려주며 대기 요청과 확인 숫자를 노출하지 않는다.
  - 통과하면 `canApprove`는 `true`이고, 만료되지 않았고 처리 중이 아닌 요청 목록을 돌려준다:

```json
{
  "requests": [
    {
      "requestId": "pr_4be0c7a1",
      "deviceName": "작업용 iPad",
      "nodeName": "rd-phone-1a2b3c4d",
      "loginName": "user@example.com",
      "expiresAt": "2026-12-02T10:02:00Z",
      "confirmationCode": "482913",
      "kind": "app"
    }
  ],
  "canApprove": true
}
```

  - `kind`는 `"app"`(앱 QR·링크 요청, 6자리 `confirmationCode` 포함) 또는 `"browser"`(설치 페이지 요청, `confirmationCode` 생략)다.
- `POST /v1/pair-requests/{id}/decide`:
  - `{id}`는 1~128바이트의 `A-Z a-z 0-9 _ -`만 받는다.
  - 요청 본문: `{"decision":"approve"}` 또는 `{"decision":"deny"}`.
  - iOS·iPadOS 앱 동작: `approve`는 보내기 전에 기기 소유자 인증(Face ID / Touch ID / 기기 암호)을 먼저 요구한다. 인증이 실패하거나 취소되면 요청을 보내지 않는다. `deny`는 인증 없이 바로 보낸다. 이 인증은 앱 쪽 확인이며 호스트 API 규칙은 바뀌지 않는다.
  - 성공 시 Mac 화면과 같은 단일 결정 경로(중복 결정 방지, 만료·제어 서버 일치 확인, 활동 기록 **대리 승인**)를 거쳐 `200`을 돌려준다:

```json
{
  "ok": true,
  "requestId": "pr_4be0c7a1",
  "decision": "approve",
  "approvedByDeviceId": "d_9c2e41b7"
}
```

  - 오류 코드:
    - `400 bad_request`: `{id}` 형식이 틀렸거나 본문이 올바른 JSON이 아니거나 `decision`이 `"approve"`·`"deny"`가 아님.
    - `403 not_paired`: 허용 목록에 없는 기기.
    - `403 origin_not_allowed`: 허용되지 않은 교차 출처 `Origin` 헤더.
    - `404 not_found`: 해당 `requestId`를 찾을 수 없음.
    - `409 conflict`: 이미 처리 중이거나 처리된 요청, 제어 서버 불일치, 또는 결정 시점에 승인 기기가 허용 목록에서 빠짐.
    - `410 expired`: 요청이 만료됨.
    - `415 unsupported_media_type`: 비어 있지 않은 POST 본문에 `application/json`이 아님.
    - `500 internal`: 결정 적용 중 내부 오류.

### V.4 대리 승인 알림 (`PushCategory.pairing`, `rd.pairing`)

새 `pair-request`가 들어오면 묶지 않고 바로 알림을 보낸다. 발신 대상은 현재 허용 목록에 있고 알림 토큰이 등록된 기기 전부이며, 대기열 등록 시점과 각 기기 발신 직전에 허용 목록과 알림 등록 상태를 다시 확인한다.

```json
{
  "aps": {
    "alert": {
      "title": "페어링 요청",
      "body": "작업용 iPad 기기가 페어링을 요청했습니다",
      "title-loc-key": "페어링 요청",
      "loc-key": "%@ 기기가 페어링을 요청했습니다",
      "loc-args": ["작업용 iPad"]
    },
    "category": "rd.pairing",
    "sound": "default",
    "thread-id": "pairing-pr_4be0c7a1"
  },
  "rd": {"kind": "pairing", "id": "pr_4be0c7a1"}
}
```

- `InviteDeviceSheet`가 이미 열려 있을 때 `.pairing` 푸시가 도착하면 앱은 시트를 바꾸지 않고, 시트 안의 대기 요청 목록만 새로 읽는다.
- 6자리 확인 숫자는 APNs 페이로드에 절대 싣지 않는다(Apple 서버를 거치지 않는다). 알림을 누르거나 **페어링 요청 보기** 버튼을 누르면 앱이 열려 인증된 TLS 연결로 `GET /v1/pair-requests`를 호출해 확인 숫자를 받아 표시한다.
- "알림에 이름을 넣지 않기"(`hideNames`)를 따른다: 켜져 있으면 제목 `RemoteDebug`, 본문 `새 페어링 요청이 있습니다`(`loc-key`, `loc-args` 없음)로 보내고 요청자 기기 이름을 싣지 않는다(`rd.id`와 `category: "rd.pairing"`은 유지한다).

### V.5 네이티브 iPad 지원

- 대상 구성: `RemoteDebugPhone`, `RemoteDebugVPN`, `RemoteDebugWidgets` 대상 모두 `TARGETED_DEVICE_FAMILY = "1,2"`(iPhone·iPad 유니버설)로 빌드한다.
- 화면 방향:
  - `Apps/iOS/Info.plist`와 `Apps/iOSVPN/Info.plist`에 `UISupportedInterfaceOrientations~ipad`로 네 방향(`Portrait`, `PortraitUpsideDown`, `LandscapeLeft`, `LandscapeRight`)을 선언한다.
  - 실행 중 방향 제어(`VideoOrientationLock`): iPad(`userInterfaceIdiom == .pad`)에서는 앱 전체에서 네 방향 회전을 항상 허용하고 전체 화면 동영상의 수동 회전 단추를 숨긴다. iPhone에서는 평소 화면을 세로로 잠그고, 전체 화면 동영상을 열었을 때만 `.allButUpsideDown`과 수동 회전 단추를 연다.
- 넓은 화면 배치: 가로 크기 분류가 `.regular`인 환경(iPad)에서는 **파일** 탭과 **검토** 탭이 `NavigationSplitView` 2단 목록·상세 배치로 전환되며, 이미지·동영상·문서 미리보기 높이도 넓은 화면에 맞춰 확장한다.

## W. 같은 Tailscale 계정 기기의 페어링 없는 연결 (§2, §3, §5)

호스트와 같은 Tailscale 사람 계정으로 로그인한 기기는 QR, 코드, 확인 숫자, 호스트 화면의 승인 없이 자동으로 허용 목록에 들어가 연결된다. 호스트 설정은 기본 켜짐이다(필요하면 Mac 설정 > 고급에서 끌 수 있다). 계정은 처음 진입할 때 한 번만 보고 허용 목록 항목(`DeviceEntry`)을 만들며, 그 뒤의 요청은 페어링한 기기와 똑같이 허용 목록으로 판정한다(§3). 같은 계정의 다른 앱 VPN(공식 Tailscale 앱 등)으로 일반 `/v1/*` 요청이 오거나 공식 Tailscale 프록시(`:53443`)로 `Tailscale-User-Login` 헤더가 같은 계정인 요청이 와도 기기 토큰이나 수동 재페어링 없이 즉시 연결된다. 세션, 알림, 직접 연결(O절), 노드 묶기(S절), 검토 요청(U절)의 규칙은 그대로 유지된다.

### W.1 같은 계정의 판정 (`AccountIdentity`)

- 근거는 tailnet이 알려 주는 로그인 이름이다. 호스트는 연결의 원격 주소로 요청 노드의 로그인 이름을, 자기 tailnet 주소로 자기 로그인 이름을 얻는다(Swiftail `whoIs`). 요청 본문의 값은 판정에 쓰지 않는다.
- 사람 계정: 로그인 이름이 비어 있지 않고, 앞뒤 공백이 없고, `tagged-devices`가 아니고, 처음과 끝이 아닌 자리에 `@`가 있다.
- 같은 계정: 두 노드가 모두 사람 계정이고 로그인 이름이 대소문자를 무시하고 같다.
- 태그 노드는 로그인 이름이 모두 `tagged-devices`다. 이름만 비교하면 서로 다른 태그 노드가 같은 계정이 되므로, 어느 한쪽이라도 사람 계정이 아니면 같은 계정이 아니다. 인증 키나 OAuth 클라이언트의 태그로 로그인한 호스트, QR에 실린 키로 로그인한 iPhone(B.5)이 여기에 든다.
- 판단할 수 없는 이름(빈 값, `@` 없음)은 계정으로 보지 않는다. 그 기기는 페어링한다.

### W.2 `POST /v1/pair/account`

tailnet 리스너만 받는다. 같은 네트워크 직접 연결(O절)에는 이 경로가 없다(404 `not_found`). 라우터는 이 경로에서 노드를 허용 목록과 대조하지 않는다(페어링 경로와 같다). 노드 신원을 알 수 없으면 다른 경로처럼 403 `not_paired`다. §3의 본문·출처 규칙을 그대로 따른다. 본문은 16 KiB까지다.

```json
{"deviceName": "내 iPhone", "platform": "iOS 26.0", "clientVersion": "0.2.0"}
```

세 필드는 문자열이어야 하고 `deviceName`·`platform`은 200바이트, `clientVersion`은 100바이트까지다(아니면 400 `bad_request`). 비밀은 없다.

판정 순서:

1. 요청 노드가 이미 허용 목록에 있으면(페어링했거나 앞서 계정으로 들어왔다) 그 항목으로 200을 답한다. 항목은 바꾸지 않는다. 설정이 꺼져 있어도 같다.
2. 설정이 꺼져 있으면 403 `account_join_off`.
3. 요청 노드가 막은 노드(W.3)면 403 `account_join_blocked`.
4. 호스트 노드와 요청 노드가 같은 계정(W.1)이 아니면 403 `account_mismatch`. 호스트가 자기 로그인 이름을 아직 모를 때도 같다.
5. 허용 목록 항목을 만든다: 새 `id`, `name`은 `deviceName`(비면 노드 이름), `nodeStableId`·`nodeName`·`loginName`은 tailnet이 알려 준 값, `pairedAt`은 지금, `accountJoined`는 `true`. `device-added` 이벤트를 보낸다. 그 노드가 다른 기기에 묶여 있었으면(S절) 묶음을 푼다.

거절(2~4)은 `denied` 이벤트를 남긴다. 응답(200, `Cache-Control: no-store`):

```json
{
  "state": "approved",
  "deviceId": "d_9c2e41b7",
  "host": {"hostId": "h_4be0c7a1", "hostName": "작업용 Mac", "fqdn": "rd-mac-ab12cd34.example-tailnet.ts.net"}
}
```

`DeviceEntry.accountJoined`는 이 경로로 만든 항목에만 `true`로 있고, 페어링한 항목에는 키가 없다. 권한은 페어링한 항목과 같다. 값은 화면 표시에만 쓴다.

### W.3 설정과 막은 노드 (`AccountJoinPolicy`, `HostCore.setAccountJoin`)

```json
{"enabled": true, "blockedNodes": ["nSTABLE1CNTRL"]}
```

- `enabled`: 기본은 `true`다. Mac 앱 설정 창 **고급** 탭의 "같은 계정 기기 연결"에서 끌 수 있고 상태 폴더별 사용자 기본값에 저장한다(`LaunchOptions.accountJoinKey`). 공유 중이면 바로 적용한다. 꺼도 이미 허용 목록에 있는 기기는 남는다.
- 자동 허용 범위: `enabled`가 켜져 있고 노드가 `blockedNodes`에 없으면, `POST /v1/pair/account`뿐 아니라 같은 사람 계정의 tailnet 노드에서 온 일반 `/v1/*` 요청도 즉시 `accountJoined: true` 항목으로 허용한다. 공식 Tailscale 직접 전송(`:53443`)에서도 `RD-Device` 토큰이 없거나 만료됐을 때 `Tailscale-User-Login`이 같은 사람 계정이면 기존 같은 계정 기기 항목(없으면 계정 항목)으로 인증한다.
- `blockedNodes`: Mac 화면에서 허용 목록에서 뺀 기기의 노드 `StableID`다. 이 노드는 계정이 같아도 이 경로로 들어오지 못한다. 페어링(B.5, §4.3)으로 다시 허용하면 호스트와 모델이 모두 목록에서 뺀다.
- 모델은 막은 노드를 `devices.json`의 `blockedAccountNodes`에 허용 목록과 함께 저장한다(없으면 키가 없다). 256개까지이고, 넘으면 가장 먼저 뺀 것부터 잊는다. 다른 제어 서버의 기기를 지울 때 함께 지운다. tailnet에서 로그아웃할 때는 남긴다.
- 기기를 뺄 때 모델은 막는 설정을 `setDevices`보다 먼저 호스트에 넣는다. 허용 목록에서 빠진 뒤 막기 전의 틈에 같은 노드가 다시 들어오지 못하게 한다.
- 같은 전화기의 예전 항목을 자동으로 정리할 때(P절)는 막지 않는다.
- 시작할 때 모델은 `setDevices` 뒤에 `setAccountJoin`을 부른다. 호스트는 그 전까지 꺼진 상태다. 적용하지 못하면 호스트는 앞의 설정으로 남고 모델이 오류를 보인다.
- 계정으로 들어온 항목을 모델이 저장하지 못했으면(제어 서버가 바뀐 경우) 모델이 허용 목록을 다시 넣어 호스트에서도 그 항목을 뺀다.
- 활동 기록: 계정으로 들어온 기기는 기기 이름, 노드 이름, 로그인 이름과 함께 "페어링 없이 허용 목록에 추가했습니다"로 남긴다.

### W.4 상태의 `loginName`과 터널의 `accountHosts`

`CoreStatus`의 선택 필드 두 개다. 모르면 키가 없다.

- `loginName`: 이 노드를 만든 계정의 로그인 이름. 호스트와 터널이 모두 싣는다. Mac 설정 화면은 이 값으로 "켜짐 · <로그인 이름>"이나 태그 노드 안내를 보인다.
- `accountHosts`: 터널만 싣는다. 이 iPhone 노드와 같은 계정(W.1)으로 로그인했고 MagicDNS 이름의 첫 라벨이 `rd-mac-`로 시작하는 피어다. 항목은 `{"fqdn": "…", "nodeName": "rd-mac-ab12cd34"}`이고 이름순으로 8개까지다.

Swiftail은 피어 목록을 내주지 않는다. 터널은 터널 설정의 IPv4 `/32` 경로(피어 주소)마다 `whoIs`로 주인을 되짚는다. 한 번에 512개까지 보고, 경로가 같으면 60초 동안 앞의 결과를 쓴다(이 노드의 계정을 아직 모를 때는 남기지 않는다). 한계:

- 피어가 많아 경로가 `100.64.0.0/10` 하나로 합쳐지면 찾지 못한다. 그때는 페어링한다.
- 이 iPhone 노드가 태그 노드면 빈 목록이다.

### W.5 iPhone 앱 동작

- 페어링하지 않은 상태에서 이 앱의 VPN이 연결되어 있고 `accountHosts`가 1대뿐이면(같은 세션에서 사용자가 "이 Mac 잊기"를 누르지 않았을 때) 자동으로 `POST /v1/pair/account`를 보내 연결한다. 여러 대이면 목록을 보여 사용자가 고르게 한다.
- 다른 앱의 VPN(공식 Tailscale 앱 등)이 켜진 상태에서 `not_paired`를 받으면 기기 토큰 노드 묶기(S절) 뒤에도 실패하거나 토큰이 없을 때 `POST /v1/pair/account`로 자동 복구한다. `RD 업데이트`가 `RemoteDebug` 앱을 설치할 때 공식 Tailscale 앱(`.other`)이 켜져 있으면 터널을 빼앗지 않고 그대로 설치한다.
- 응답의 `host.fqdn`이 요청을 보낸 이름과 같아야 한다. 다르면 저장하지 않는다. 같으면 페어링한 Mac으로 저장하고 빌드 목록을 읽는다. 알림 등록(P절)은 새 항목에 다시 한다.
- 실패하면 페어링 전 화면에 까닭을 보인다: 세 오류 코드의 안내, 예전 Mac 앱의 404. 어느 경우에도 페어링 동선은 그대로 쓸 수 있다.
- 다른 앱의 VPN만 켜진 상태(S절)에서는 목록이 없다. 터널이 꺼져 있어 `accountHosts`를 알 수 없다.
- Safari 설치 페이지는 이 경로를 쓰지 않는다.

### W.6 보안 속성과 결정

- 달라진 점: 이전에는 허용 목록에 호스트 화면의 승인으로만 들어갔다. 설정을 켜면 호스트와 같은 사람 계정의 tailnet 노드는 승인 없이 들어가 페어링한 기기의 권한(빌드 목록·설치, 파일, 검토 요청의 답, 다른 기기의 페어링 대리 승인과 초대(V.2))을 모두 가진다.
- 들어오려면 네 가지가 모두 필요하다: 호스트 사용자가 켠 설정, 호스트와 같은 tailnet 안의 노드(Tailscale ACL과 Tailnet Lock이 적용된다), 호스트와 같은 사람 계정의 로그인 이름, 막은 노드가 아닐 것.
- 신원은 요청 본문이 아니라 WireGuard 노드 키와 제어 서버가 보증한다. 요청에는 비밀이 없고 기록에 남길 비밀도 없다.
- 같은 계정의 노드이면 RemoteDebug 앱이 아니어도(공식 Tailscale 앱이 켜진 기기의 브라우저나 다른 도구) 이 경로를 부를 수 있다. 판정은 계정으로 하고 앱을 가리지 않는다. 같은 계정의 노드는 이미 그 사람의 기기라는 S.4와 같은 전제다.
- 다른 tailnet에서 공유받은 노드라도 로그인 이름이 같으면 같은 계정으로 본다(같은 신원).
- 호스트 사용자가 볼 수 있는 것: **기기** 화면의 표시, 활동 기록, 거절의 `denied` 이벤트. 제거하면 다시 페어링해야 들어온다.
- 결정(2026-12-19, 구현하면서 정했고 사용자에게 보고한 뒤 그대로 배포했다):
  - 기본은 꺼짐이다. 근거: 검토 요청의 답 같은 권한이 계정 신원만으로 열린다. 계정이 탈취되거나 같은 계정의 기기를 남이 쓰면 승인 없이 들어온다. 결과: 한 번은 Mac 설정을 열어 켜야 한다.
  - iPhone 앱은 자동으로 연결하지 않고 한 번 누르게 한다. 근거는 W.5에 있다.
  - Mac 화면에서 뺀 기기는 막는다. 근거: 막지 않으면 제거한 기기가 다음 요청으로 다시 들어와 제거가 뜻이 없다.

### W.7 확인하지 못한 것

- 실제 tailnet과 실기기에서 전체 동선(같은 계정의 iPhone이 연결되는지, 다른 계정·태그 노드가 거절되는지, 제거한 기기가 막히는지).
- Swiftail `whoIs`가 자기 tailnet 주소에 자기 신원(로그인 이름)을 돌려주는지. 돌려주지 않으면 호스트는 `account_mismatch`로 거절하고 iPhone에는 목록이 나오지 않는다.
- 터널 설정의 경로에 피어 주소가 `/32`로 들어오고 `whoIs`로 되짚히는지, 피어가 몇 개부터 경로가 합쳐지는지.
- Tailscale이 모든 사람 계정의 로그인 이름에 `@`를 넣는지(넣지 않는 계정은 페어링으로 돌아간다), 태그 노드의 로그인 이름이 늘 `tagged-devices`인지.
- iPhone·iPad 화면의 목록 배치와 문구(실행 화면으로 보지 않음).
