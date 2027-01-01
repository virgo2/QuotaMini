<img src="assets/AppIcon-1024.png" width="112" height="112" alt="QuotaMini 아이콘">

# QuotaMini

[English](README.md) · **한국어**

macOS 메뉴바 한 칸에 **Codex**, **Claude Code**, **Antigravity**의 **5시간 사용 창 남은 양(%)**을
보여 주는 초경량 앱입니다.

<img src="docs/screenshots/menubar-light.png" height="28" alt="메뉴바(라이트)"> &nbsp;
<img src="docs/screenshots/menubar-dark.png" height="28" alt="메뉴바(다크)"> &nbsp;
<img src="docs/screenshots/menubar-mini-light.png" height="28" alt="메뉴바 초미니(라이트)"> &nbsp;
<img src="docs/screenshots/menubar-mini-dark.png" height="28" alt="메뉴바 초미니(다크)">

<img src="docs/screenshots/popover-light.png" width="300" alt="팝오버(라이트)"> &nbsp;
<img src="docs/screenshots/popover-dark.png" width="300" alt="팝오버(다크)">

## 기능
- 메뉴바 항목 하나에 서비스별 로고와 남은 %(또는 사용량 %). `?`는 다시 로그인 필요, `-`는 조회 실패, `…`는 조회 전.
- 팝오버의 `메뉴바 표시`(`기본`·`초미니`)로 가로 1줄 모드와 **초미니 모드**(컬러 도트 · 활성 에이전트 1~3개에 맞춰 세로 1~3줄 자동 크기 조절, 3개 기준 약 24pt 폭)를 바로 전환할 수 있습니다.
- 누르면 팝오버: 초기화까지 남은 시간, `다시 로그인`(터미널 창 없이 각 CLI의 로그인 명령을 백그라운드에서 실행해
  브라우저 로그인 페이지를 바로 열고, 완료되면 해당 서비스를 자동 새로고침 · CLI가 빠르게 오류로 끝나면 터미널로 자동 전환,
  대기 중에는 `터미널에서 열기`·`취소`, 미완료 시에는 `다시 로그인`·`터미널에서 열기` 제공 · 터미널 로그인은 다음 정기 조회나 수동 새로고침 때 반영),
  `표시할 에이전트` 선택과 개별 자동 갱신 간격 1·2·5분(기본 Codex·Antigravity 2분, Claude 5분),
  로그인 시 자동 실행, 지금 새로고침, 종료, 앱 버전.
- 팝오버의 `5시간 한도`(`남은 양`·`사용량`) 버튼으로 메뉴바와 팝오버의 %를 함께 바꿀 수 있습니다(기본은 남은 양).
- 안 쓰는 서비스는 숨길 수 있고, 숨긴 서비스는 아예 조회하지 않습니다.
- 잠자기에서 깨어나면 곧 다시 조회하고, 네트워크 복구를 감지하면 요청 제한 중이 아닌 실패 서비스의 재조회를 예약합니다. Dock 아이콘 없음.
- 시스템 언어에 따라 영어·한국어. 라이트·다크 앱 아이콘.
- 외부 라이브러리 0개(Swift와 Apple 기본 프레임워크만 사용).

## 요구 사항
- macOS 14 Sonoma 이상(유니버설: Apple Silicon · Intel).
- 아래 CLI 중 하나 이상이 설치·로그인돼 있어야 합니다:
  [Codex CLI](https://github.com/openai/codex)(`codex`),
  [Claude Code](https://docs.anthropic.com/en/docs/claude-code)(`claude`),
  Antigravity CLI(`agy` 1.5.22 이상).

## 설치
[Homebrew](https://brew.sh)로:
```sh
brew install --cask virgo2/tap/quotamini
```
또는 [Releases](https://github.com/virgo2/QuotaMini/releases)에서 `QuotaMini-<판>-universal.zip`을 받아
풀고 `QuotaMini.app`을 `/Applications`로 옮깁니다. Developer ID 서명과 Apple 공증을 거친 앱입니다.

처음 켤 때 macOS가 `Claude Code-credentials` 키체인 항목 사용을 물을 수 있습니다(창에는 QuotaMini가
읽을 때 쓰는 시스템 도구 `security`가 표시될 수 있습니다).
다시 묻지 않게 하려면 **항상 허용**을 고르세요(**거부**하고 Claude 표시를 꺼도 됩니다).

## 동작 방식과 개인정보
QuotaMini는 각 CLI가 이미 저장해 둔 로그인 정보를 **읽기만** 합니다. 앱이 직접 토큰을 수정·갱신하지
않으며, 토큰은 각 서비스의 사용량 조회 주소로만 보냅니다. 로그인이 완전히 만료되면 `?`를 표시하고
해당 CLI의 로그인 명령을 실행하도록 안내합니다.

Claude의 액세스 토큰은 약 8시간만 유효합니다. 이 토큰만 만료되고 리프레시 토큰이 유효하면
`claude plugin list`를 실행해 Claude Code가 스스로 갱신하도록 맡깁니다. `claude plugin list`가
0이 아닌 종료 코드로 끝나면 `claude auth status --json`을 한 번 더 시도합니다. Anthropic 서버에
연결되고 `claude --version`으로 2.1.317 이상이 확인될 때만 실행합니다(옛 판은 갱신이 느리면
로그인이 풀릴 수 있습니다). 드물게 로그인 서버가 매우 느리면 Claude Code가 새 토큰을 저장하기
전에 끝나 다시 로그인해야 할 수 있습니다.

| 서비스 | 로그인 정보(읽기만) | 조회 |
|---|---|---|
| Codex | `~/.codex/auth.json`(`CODEX_HOME`이 있으면 그쪽 · 파일 저장 방식) | `GET https://chatgpt.com/backend-api/wham/usage` |
| Claude | 기본 키체인 `Claude Code-credentials`, 없으면 `~/.claude/.credentials.json`(별도 `CLAUDE_CONFIG_DIR` 미사용) | `GET https://api.anthropic.com/api/oauth/usage` |
| Antigravity | `agy`가 직접 처리 | `agy usage --json` 실행(Gemini 5시간 창) |

- QuotaMini가 직접 보내는 요청은 위 두 주소로만 가며, 쿠키·캐시를 남기지 않는 일회용 세션을 씁니다.
  예외는 토큰 없이 연결만 확인하는 두 경우뿐입니다. Claude Code에 갱신을 맡기기 전에
  `https://api.anthropic.com/`을, `agy`가 로그인을 요구할 때 `https://oauth2.googleapis.com/`을
  확인합니다(`agy`는 인터넷만 끊겨도 로그인을 요구할 수 있기 때문입니다).
  토큰 갱신 통신은 `claude`가, Antigravity의 통신은 `agy`가 처리합니다.
- 분석·원격 수집·자체 서버가 없습니다.
- 토큰과 응답 본문은 로그나 오류 문구에 넣지 않습니다(HTTP 상태 코드만).
- 설정 파일: `~/Library/Preferences/com.eungillee.QuotaMini.plist`.

> **비공식 주소 주의 및 `-`(요청 제한) 안내.** Codex·Claude 사용량 주소는 공개 API가 아니라
> 공식 앱이 쓰는 주소라 예고 없이 바뀌거나 요청 제한(`HTTP 429`)이 걸릴 수 있습니다(특히 Claude).
> `429`가 나면 그 서비스만 자동 조회 간격을 5분 → 10분 → 15분으로 늘립니다. `429`나 네트워크 오류
> 같은 일시 오류 동안에는 마지막 정상 조회 뒤 20분까지(그 전에 5시간 창이 초기화되면 그때까지) 직전
> `%`를 그대로 보여 주고, 그 뒤에는 `-`를 표시합니다. `-`가 잦다면 팝오버에서 그 서비스의 자동 갱신
> 간격을 `5`분(Claude 기본값)으로 두세요. 요청 제한 중에 **지금 새로고침**을 거듭 누르면 제한이 더
> 길어질 수 있으니 5분쯤 기다려 주세요. Antigravity는 문서화된 `agy usage --json` 명령을 씁니다.

## 팁: 노치가 있는 MacBook
팝오버의 **메뉴바 표시**에서 **초미니**를 선택하면 세 서비스가 약 25pt(기존 1개 서비스 자리의 절반) 폭에 3줄로 수납됩니다. 안 쓰는 서비스를 숨기면 폭이 더 줄어듭니다.

다른 메뉴바 항목까지 포함해 전체 간격을 더 줄이고 싶다면 아래 명령 실행 후 로그아웃했다가 다시 로그인하세요:
```sh
defaults -currentHost write -globalDomain NSStatusItemSpacing -int 8
defaults -currentHost write -globalDomain NSStatusItemSelectionPadding -int 8
```
되돌리려면 두 값을 지우고 로그아웃했다가 다시 로그인합니다:
```sh
defaults -currentHost delete -globalDomain NSStatusItemSpacing
defaults -currentHost delete -globalDomain NSStatusItemSelectionPadding
```

## 소스에서 굽기
```sh
swift build && swift test        # 빌드와 시험
scripts/build-app.sh             # dist/QuotaMini.app (Developer ID 인증서 필요)
scripts/build-app.sh --notarize  # 공증과 배포용 zip까지
scripts/make-icon.sh             # assets/icon/*.svg에서 앱 아이콘 다시 만들기
```
`.build/debug/quota-probe`는 터미널에 실조회 결과를 출력합니다(토큰은 출력하지 않음).

## 라이선스
[MIT](LICENSE). 서비스 로고는 [CodexBar](https://github.com/steipete/CodexBar)(MIT)에서 가져왔으며
각 회사의 상표입니다. [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)를 보세요.
QuotaMini는 OpenAI, Anthropic, Google과 관계가 없습니다.
