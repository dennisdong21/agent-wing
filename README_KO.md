<div align="center">
  <img src="docs/assets/icon_256.png" width="112" height="112" alt="Agent Wing Logo" />
  <h1>Agent Wing · 에이전트의 날개</h1>
  <p><strong>AI 에이전트는 자유롭게 날고, 사용자는 Mac을 편안하게.</strong></p>
  <p>
    외부 의존성 제로의 순수 Swift macOS 메뉴 바 앱입니다. AI 에이전트 전용 <strong>2x Retina 가상 디스플레이</strong>,
    전용 <strong>Standby Chrome 창</strong>, 데스크톱 앱 <strong>온디맨드 자동 이동 및 자동 복귀</strong>,
    그리고 <strong>클릭 투과 리퀴드 글래스 HUD</strong>를 제공하여 마우스·포커스·브라우저 방해를 완전히 없앱니다.
  </p>

  <p>
    <a href="README.md">English</a> · <a href="README_CN.md">简体中文</a> · <a href="README_JA.md">日本語</a> · <strong>한국어</strong> · <a href="README_ES.md">Español</a>
  </p>

  <p>
    <img src="https://img.shields.io/badge/macOS-13.0%2B-0A84FF?style=flat-square&logo=apple&logoColor=white" alt="macOS 13+" />
    <img src="https://img.shields.io/badge/Swift-Pure%20Native-F05138?style=flat-square&logo=swift&logoColor=white" alt="Pure Swift" />
    <img src="https://img.shields.io/badge/Dependencies-Zero-30D158?style=flat-square" alt="Zero Dependencies" />
    <img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="MIT License" />
  </p>
</div>

<p align="center">
  <img src="docs/assets/hero-showcase.png" width="100%" alt="Agent Wing macOS Desktop Showcase" />
</p>

---

## 왜 Agent Wing이 필요할까요?

Mac에서 **Claude Code**, **Codex CLI**, **Cursor**, **OpenClaw**, **Playwright MCP**, 또는 Computer Use 에이전트를 실행할 때 겪는 불편함을 한 번에 해결합니다:

| Agent Wing 없이 사용할 때 | Agent Wing과 함께 사용할 때 |
| :--- | :--- |
| 에이전트가 작업 중인 Chrome 창을 가로채 탭을 어지럽힘 | **전용 Standby Chrome**이 가상 디스플레이에서 대기하며, 메인 화면 Chrome은 **절대 건드리지 않음** |
| 제어 대상 앱이 갑자기 맨 앞으로 튀어나와 타이핑 포커스를 빼앗음 | **자동 이동 및 복귀(Auto-Park)**로 제어 중일 때만 가상 화면으로 보냈다가 완료 후 원래 위치로 복귀 |
| 에이전트가 지금 어떤 앱을 얼마나 더 조작하는지 알 수 없음 | **클릭 투과 리퀴드 글래스 HUD**가 우측 상단에 앱·작업 단계·남은 시간을 표시(클릭 방해 없음) |
| 가상 화면이 흐리거나 내부를 확인·조작하기 어려움 | **2x Retina 라이브 프리뷰(`⌘P`)**로 선명하게 모니터링하고 클릭·스크롤·입력 후 `Esc`로 즉시 복귀 |
| 무거운 Electron 앱이나 별도 GUI 드라이버 설치가 필요함 | **100% 네이티브 Swift AppKit** + Python 표준 라이브러리 CLI (외부 의존성 0) |

---

## 핵심 기능

1. **2x Retina HiDPI 가상 디스플레이 + 라이브 프리뷰 (`⌘P`)**: `CGVirtualDisplay`로 메인 디스플레이와 동일한 논리 해상도의 2x 가상 화면을 생성하고, `ScreenCaptureKit` 2x `.best` 30fps 프리뷰와 선택적 마우스/키보드 투과 제어를 지원합니다.
2. **Standby Chrome + 온디맨드 자동 이동/복귀**: 브라우저 에이전트용 Chrome 창을 가상 디스플레이에 상주시키고, 일반 데스크톱 앱은 네이티브 `AXUIElement` 참조 카운트 락으로 제어 중에만 가상 화면으로 이동시켰다가 쿨다운 후 원위치로 돌려놓습니다.
3. **클릭 투과 리퀴드 프로스트 글래스 HUD**: macOS 26 `NSGlassEffectView`(macOS 13–15는 `NSVisualEffectView`) 기반의 투명도 조절 슬라이더(15%–100%)와 모드별 색상 배지를 제공합니다.

<p align="center">
  <img src="docs/assets/hud-modes.png" width="100%" alt="Agent Wing HUD Modes" />
</p>

4. **활동 기록 및 명령 출처 인스펙터 (`⌘H`)**: 최근 500건의 에이전트 제어 기록을 로컬 JSONL에 저장하고 네이티브 창에서 언제든 감사할 수 있습니다.

<p align="center">
  <img src="docs/assets/history-window.png" width="88%" alt="Agent Wing Activity History Window" />
</p>

---

## 30초 빠른 시작

```bash
git clone https://github.com/dennisdong21/agent-wing.git
cd agent-wing
./install.sh
```

```bash
agent-wing health              # 로컬 데몬 상태 확인
agent-wing demo                # 8초 HUD 데모 실행
agent-wing stage on            # 2x 가상 디스플레이 + Standby Chrome 켜기
agent-wing stage preview open  # 2x 라이브 프리뷰 열기 (Esc로 닫기)
```

### Claude Code / Codex CLI 통합 Hook & Python SDK

- `~/.claude/settings.json`에 `integrations/agent_wing_hook.py`를 연결하면 Playwright, Puppeteer, Chrome DevTools, Computer Use, AppleScript 도구 호출 시 자동으로 HUD와 앱 자동 이동이 작동합니다.
- Python에서는 `from agent_wing import WingLease` 컨텍스트 매니저로 단 몇 줄 만에 연동할 수 있습니다.

---

## macOS 권한 및 서명 안내

macOS 15+에서는 `ScreenCaptureKit`이 임시 서명(`-`) 앱의 화면 기록을 차단합니다. 무료 Apple ID로 Xcode에서 **Apple Development 인증서**(1년 유효, 무료 갱신)를 생성한 뒤 `./build.sh`를 실행하면 자동으로 안정적인 서명이 적용됩니다.

자세한 API 명세는 [README.md](README.md) 및 [CONTRIBUTING.md](CONTRIBUTING.md)를 참고하세요. [MIT License](LICENSE)로 배포됩니다.
