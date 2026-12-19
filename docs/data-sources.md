# 세 서비스 조회 방식 (1단계 확정, 2026-12-19)

참고: 공개 오픈소스 CodexBar(steipete/CodexBar, MIT, 커밋 1a9a8cb)의 조회 코드·문서를 읽고 같은 경로를 썼다. 코드는 복사하지 않고 새로 작성했다.
아래 주소는 **공식 공개 API가 아니다**(Antigravity 제외). 서비스 쪽 변경으로 예고 없이 깨질 수 있다.

| 서비스 | 로그인 정보(읽기만) | 조회 | 쓰는 값 |
|---|---|---|---|
| Codex | `~/.codex/auth.json` → `tokens.access_token`, `tokens.account_id` (`CODEX_HOME` 우선) | `GET https://chatgpt.com/backend-api/wham/usage` + `Authorization: Bearer`, `ChatGPT-Account-Id` | `rate_limit.primary_window`/`secondary_window` 중 `limit_window_seconds == 18000`인 창의 `used_percent`, `reset_at`(epoch 초) |
| Claude | 키체인 `Claude Code-credentials` (`/usr/bin/security find-generic-password -w`) → `claudeAiOauth.accessToken`, `expiresAt`(ms). 없으면 `~/.claude/.credentials.json` | `GET https://api.anthropic.com/api/oauth/usage` + `Authorization: Bearer`, `anthropic-beta: oauth-2025-04-20` | `five_hour.utilization`(사용 %), `five_hour.resets_at`(ISO8601) |
| Antigravity | agy 자체 로그인 | `agy usage --json` (공식 문서화 명령, agy v1.5.22+). 환경 `AGY_CLI_DISABLE_AUTO_UPDATE=true`, 임시 폴더에서 실행, 90초 제한 | `command.data.groups[]` 중 이름에 "Gemini"가 든 묶음의 `window == "5h"` 버킷 `remaining_fraction`, `reset_time` |

## 확인한 사실
- `security -w`로 Claude 키체인 항목을 읽을 때 개발 Mac에서 허용 창이 뜨지 않았다(Claude Code가 같은 도구로 항목을 만들기 때문으로 추정).
- Antigravity에도 5시간 한도가 있다. 묶음 2개: "Gemini Models"(Gemini Neon 등), "Claude and GPT models". 각각 weekly·5h 버킷.
- 2026-12-19 실조회: Codex 2% · Claude 63% · Antigravity 47%, 전체 약 5.6초(대부분 agy 실행 시간).
- User-Agent `QuotaMini/0.1`로 Claude·Codex 모두 200 응답.

## 미검증
- Claude·Codex 값을 각 CLI의 `/usage`·`/status` 화면과 직접 대조하지 않았다(Antigravity는 `agy usage` 표 출력과 일치).
- 토큰 만료·로그아웃 상태의 실제 응답(401 등)은 합성 시험으로만 확인.
- agy 로그아웃 상태에서 `agy usage --json`의 실제 출력 형태.
