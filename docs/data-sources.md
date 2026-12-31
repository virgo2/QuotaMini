# 세 서비스 조회 방식 (1단계 확정, 2026-12-19)

참고: 공개 오픈소스 CodexBar(steipete/CodexBar, MIT, 커밋 1a9a8cb)의 조회 코드·문서를 읽고 같은 경로를 썼다. 코드는 복사하지 않고 새로 작성했다.
아래 주소는 **공식 공개 API가 아니다**(Antigravity 제외). 서비스 쪽 변경으로 예고 없이 깨질 수 있다.

| 서비스 | 로그인 정보(읽기만) | 조회 | 쓰는 값 |
|---|---|---|---|
| Codex | `~/.codex/auth.json` → `tokens.access_token`, `tokens.account_id` (`CODEX_HOME` 우선) | `GET https://chatgpt.com/backend-api/wham/usage` + `Authorization: Bearer`, `ChatGPT-Account-Id` | `rate_limit.primary_window`/`secondary_window` 중 `limit_window_seconds == 18000`인 창의 `used_percent`, `reset_at`(epoch 초) |
| Claude | 키체인 `Claude Code-credentials` (`/usr/bin/security find-generic-password -w`) → `claudeAiOauth.accessToken`, `expiresAt`(ms), `refreshToken` 존재 여부, `refreshTokenExpiresAt`(ms). 없으면 `~/.claude/.credentials.json`. 단기 `accessToken`만 만료되고 리프레시 토큰이 유효할 때는 아래 "Claude 토큰 갱신 위임"대로 CLI에 맡긴 뒤 다시 읽음 | `GET https://api.anthropic.com/api/oauth/usage` + `Authorization: Bearer`, `anthropic-beta: oauth-2025-04-20` | `five_hour.utilization`(사용 %), `five_hour.resets_at`(ISO8601) |
| Antigravity | agy 자체 로그인 | `agy usage --json` (공식 문서화 명령, agy v1.5.22+). 환경 `AGY_CLI_DISABLE_AUTO_UPDATE=true`, 임시 폴더에서 실행, 90초 제한 | `command.data.groups[]` 중 이름에 "Gemini"가 든 묶음의 `window == "5h"` 버킷 `remaining_fraction`, `reset_time` |

## Claude 토큰 갱신 위임
1. `HEAD https://api.anthropic.com/`(토큰 없음, 5초)로 연결 확인. 응답이 없거나 서버 장애(5xx)면 CLI를 실행하지 않고 `-`(네트워크 오류). 쿨다운도 걸지 않아 연결되면 곧바로 다시 시도한다.
2. `claude --version`으로 2.1.317 이상이 확인될 때만 진행한다. 2.1.317 미만이면 실행하지 않고 `?`(업데이트 필요), 종료 코드가 0이 아니거나 버전을 판독할 수 없으면 실행하지 않고 `-`(토큰 갱신 실행 실패)로 표시해 실제 로그인 만료(`?`)와 구분한다. 옛 판은 느린 갱신을 저장하기 전에 끝나 로그인이 풀릴 수 있다(anthropics/claude-code#105645).
3. `claude plugin list` 실행(임시 폴더, `BROWSER=/usr/bin/false`, 20초 제한, 출력 미보관, 같은 만료 토큰에 60초 쿨다운). Claude Code 2.1.358부터 `claude auth status --json`이 네트워크 호출 없이 로컬 상태만 반환해 토큰을 갱신하지 않으므로, 2.1.355·2.1.358 모두에서 OAuth 토큰을 갱신·저장하고 MCP 서버를 띄우지 않는 `claude plugin list`를 쓴다(`plugin list`가 0이 아닌 종료 코드를 반환할 때만 `claude auth status --json`으로 1회 폴백하며, 시간 초과·실행 오류·0 종료 후 미갱신에는 추가 명령을 실행하지 않음).
4. 키체인을 다시 읽는다. 갱신에 실패해도 종료 코드가 0이라 만료 시각으로 판단한다. 여전히 만료면 `-`(토큰 갱신 안 됨), 같은 토큰으로 3번 실행해도 그대로면 `?`.

한계: 2.1.355·2.1.358 모두 토큰 서버 응답이 늦으면 약 8.5초 뒤 새 토큰을 저장하지 않고 스스로 끝난다(가짜 서버: 6초 응답은 저장됨, 12초는 저장 안 됨). 앱에서 막을 수 없다.

## Antigravity 재승인 판정
agy는 토큰(약 1시간)이 만료된 채 인터넷이 끊겨 있으면 갱신에 실패하고 로그아웃 때와 같이 로그인을 요구한다. 부팅·잠자기 해제 직후 첫 조회에서 생긴다.
1. `agy usage --json`이 로그인을 요구하면 `HEAD https://oauth2.googleapis.com/`(토큰 없음, 5초)로 연결을 확인한다. 응답이 없거나 서버 장애(5xx)면 `-`(네트워크 오류).
2. 연결돼 있으면 한 번 더 실행해 그 결과를 쓴다. 또 로그인을 요구할 때만 `?`. 첫 실행이 실패한 직후에 연결되는 경우가 있어 연결 확인만으로는 가릴 수 없다.

## 확인한 사실
- `security -w`로 Claude 키체인 항목을 읽을 때 개발 Mac에서 허용 창이 뜨지 않았다(Claude Code가 같은 도구로 항목을 만들기 때문으로 추정).
- Antigravity에도 5시간 한도가 있다. 묶음 2개: "Gemini Models"(Gemini Neon 등), "Claude and GPT models". 각각 weekly·5h 버킷.
- 2026-12-19 실조회: Codex 2% · Claude 63% · Antigravity 47%, 전체 약 5.6초(대부분 agy 실행 시간).
- User-Agent `QuotaMini/0.1`로 Claude·Codex 모두 200 응답.

## 미검증
- Claude·Codex 값을 각 CLI의 `/usage`·`/status` 화면과 직접 대조하지 않았다(Antigravity는 `agy usage` 표 출력과 일치).
- 토큰 만료·로그아웃 상태의 실제 응답(401 등)은 합성 시험으로만 확인.
- agy 로그아웃 상태에서 `agy usage --json`의 실제 출력 형태.
