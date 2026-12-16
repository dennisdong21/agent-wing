<div align="center">
  <img src="docs/assets/icon_256.png" width="112" height="112" alt="Agent Wing Logo" />
  <h1>Agent Wing · エージェントの翼</h1>
  <p><strong>AI エージェントを自由に飛ばしながら、あなたも快適に Mac を使う。</strong></p>
  <p>
    ネイティブ Swift 製・外部依存ゼロの macOS メニューバーアプリ。AI エージェント専用の <strong>2x Retina 仮想ディスプレイ</strong>、
    常駐する <strong>専用 Standby Chrome ウィンドウ</strong>、デスクトップアプリの <strong>オンデマンド自動退避＆自動復帰</strong>、
    そして <strong>クリックスルー対応のフロストガラス HUD</strong> を提供し、マウスやフォーカスの奪い合いを終わらせます。
  </p>

  <p>
    <a href="README.md">English</a> · <a href="README_CN.md">简体中文</a> · <strong>日本語</strong> · <a href="README_KO.md">한국어</a> · <a href="README_ES.md">Español</a>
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

## なぜ Agent Wing が必要なのか？

Mac 上で **Claude Code**、**Codex CLI**、**Cursor**、**OpenClaw**、**Playwright MCP**、あるいは Computer Use エージェントを動かすと、次のようなストレスが頻繁に起こります。

| Agent Wing なし | Agent Wing あり |
| :--- | :--- |
| エージェントがあなたの Chrome を乗っ取り、作業中のタブを邪魔する | **専用 Standby Chrome** が仮想ディスプレイ上で待機。メイン画面の Chrome には**一切触れない** |
| 操作対象のデスクトップアプリが突然前面に出て、入力フォーカスを奪う | **オンデマンド自動退避＆復帰**で操作中だけ仮想ディスプレイへ移動し、完了後に元の位置へ戻す |
| バックグラウンドで何のアプリを操作中なのか、いつ終わるのか分からない | **クリックスルー対応フロストガラス HUD** が画面右上にアプリ名・ステップ・残り時間を表示（クリック透過） |
| 仮想ディスプレイの中身が見えない、または解像度がぼやける | **2x Retina 仮想ディスプレイ + ライブプレビュー（`⌘P`）**で鮮明に監視し、そのまま操作して `Esc` で瞬時に復帰 |
| 重い Electron アプリや複雑な外部 GUI ドライバーが必要 | **100% 純粋な Swift AppKit** + Python 標準ライブラリ CLI（外部依存ゼロ） |

---

## 主な機能

1. **2x Retina HiDPI 仮想ディスプレイ + ライブプレビュー（`⌘P`）**：`CGVirtualDisplay` でメイン画面と同じ論理解像度の 2x 仮想ディスプレイを作成。`ScreenCaptureKit` の 2x `.best` 30fps で鮮明にプレビューでき、必要に応じてクリック・スクロール・キーボード入力の透過操作も可能です。
2. **専用 Standby Chrome + 自動退避＆自動復帰**：エージェント用の Chrome ウィンドウを 1 つ仮想ディスプレイに常駐させつつ、他のアプリ（Figma、Keynote、Numbers など）は `AXUIElement` による参照カウントロックで必要な間だけ仮想ディスプレイへ退避し、クールダウン後に元の位置へ戻します。
3. **クリックスルー液状フロストガラス HUD**：macOS 26 の `NSGlassEffectView`（macOS 13–15 では `NSVisualEffectView`）を採用。15%〜100% の透明度スライダーとモード別カラー（青：仮想ディスプレイ / 赤：メイン画面 / 緑：バックグラウンド）に対応。

<p align="center">
  <img src="docs/assets/hud-modes.png" width="100%" alt="Agent Wing HUD Modes" />
</p>

4. **操作履歴 & コマンド元インスペクター（`⌘H`）**：直近 500 件の操作履歴をローカル JSONL に自動保存し、ネイティブウィンドウで「どのエージェントが・どのアプリを・何秒操作したか」をいつでも監査できます。

<p align="center">
  <img src="docs/assets/history-window.png" width="88%" alt="Agent Wing Activity History Window" />
</p>

---

## 30 秒クイックスタート

```bash
git clone https://github.com/dennisdong21/agent-wing.git
cd agent-wing
./install.sh
```

```bash
agent-wing health              # 起動確認
agent-wing demo                # 8 秒間の HUD デモを表示
agent-wing stage on            # 2x 仮想ディスプレイ + Standby Chrome を起動
agent-wing stage preview open  # 2x ライブプレビューを開く（Esc で戻る）
```

### Claude Code / Codex CLI 連携（ユニバーサル Hook）

`~/.claude/settings.json` に `integrations/agent_wing_hook.py` を登録するだけで、Playwright / Puppeteer / Chrome DevTools / Computer Use / AppleScript 呼び出し時に自動で HUD 表示とアプリ自動退避が動きます。

### Python SDK（外部パッケージ不要）

```python
from agent_wing import WingLease

with WingLease(
    "スライドを PDF に書き出し中",
    target_app="Keynote",
    mode="vdisplay",
    est_sec=20,
    auto_park=True,
) as lease:
    lease.update(step=1, total_steps=2, detail="グラフを更新中")
    # ... エージェント処理 ...
```

---

## macOS 権限と署名について

macOS 15 以降の `ScreenCaptureKit` は、アドホック署名（`-`）のアプリの画面収録をシステム設定がオンでも拒否します。無料 Apple ID で Xcode から **Apple Development 証明書**（1 年間有効・無料更新可）を 1 つ作成し `./build.sh` を実行すれば、自動で署名され権限も再ビルド時に保持されます。

詳しくは英語版の [README.md](README.md) または [CONTRIBUTING.md](CONTRIBUTING.md) をご覧ください。ライセンスは [MIT License](LICENSE) です。
