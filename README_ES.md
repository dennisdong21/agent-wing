<div align="center">
  <img src="docs/assets/icon_256.png" width="112" height="112" alt="Agent Wing Logo" />
  <h1>Agent Wing</h1>
  <p><strong>Deja que tus Agentes de IA vuelen libremente, mientras usas tu Mac con total comodidad.</strong></p>
  <p>
    Una app nativa de barra de menús para macOS escrita en Swift puro y sin dependencias externas. Da a tus Agentes de IA su propia
    <strong>pantalla virtual 2x Retina</strong>, una ventana dedicada de <strong>Standby Chrome</strong>,
    <strong>auto-park y retorno automático</strong> para apps de escritorio y un <strong>HUD translúcido click-through</strong>
    para que los agentes nunca más secuestren tu cursor, foco o navegador.
  </p>

  <p>
    <a href="README.md">English</a> · <a href="README_CN.md">简体中文</a> · <a href="README_JA.md">日本語</a> · <a href="README_KO.md">한국어</a> · <strong>Español</strong>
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

## ¿Por qué Agent Wing?

Si ejecutas **Claude Code**, **Codex CLI**, **Cursor**, **OpenClaw**, **Playwright MCP** o agentes de uso de escritorio en Mac, conoces bien el problema:

| Sin Agent Wing | Con Agent Wing |
| :--- | :--- |
| El agente secuestra tu ventana activa de Chrome y cambia tus pestañas | **Standby Chrome dedicado** espera en la pantalla virtual; tu Chrome principal **nunca se toca** |
| Las apps automatizadas saltan encima de tu editor y roban el foco | **Auto-Park y retorno automático** desliza las apps a la pantalla virtual durante la tarea y las devuelve al terminar |
| No sabes qué app está controlando un agente ni cuánto le falta | **HUD Liquid Glass click-through** en la esquina superior derecha con progreso y tiempo restante sin bloquear clics |
| Las pantallas virtuales se ven borrosas o son una caja negra | **Pantalla Virtual 2x Retina + Vista previa en vivo (`⌘P`)** con control interactivo opcional y regreso instantáneo con `Esc` |
| Wrappers pesados de Electron o controladores externos complejos | **100% Swift AppKit nativo** + CLI en biblioteca estándar de Python (cero dependencias) |

---

## Características Principales

1. **Pantalla Virtual 2x Retina HiDPI + Vista Previa Interactiva (`⌘P`)**: Crea una pantalla virtual nativa `CGVirtualDisplay` a 2x HiDPI con vista previa en vivo 30fps vía `ScreenCaptureKit`, reenvío opcional de clics/scroll/teclado y retorno inmediato con `Esc`.
2. **Standby Chrome + Auto-Park Nativo (`AXUIElement`)**: Mantiene una ventana de Chrome dedicada para tus agentes web y mueve temporalmente cualquier app de escritorio a la pantalla virtual usando bloqueos por referencia, devolviéndola a su posición original tras el periodo de enfriamiento.
3. **HUD Flotante Translúcido Click-Through**: Basado en `NSGlassEffectView` (macOS 26+) con respaldo automático en `NSVisualEffectView` (macOS 13–15), opacidad ajustable (15%–100%) y modos codificados por color.

<p align="center">
  <img src="docs/assets/hud-modes.png" width="100%" alt="Agent Wing HUD Modes" />
</p>

4. **Historial de Actividad e Inspector de Origen (`⌘H`)**: Registra las últimas 500 acciones en un archivo JSONL local para auditar exactamente qué agente o hook controló cada app.

<p align="center">
  <img src="docs/assets/history-window.png" width="88%" alt="Agent Wing Activity History Window" />
</p>

---

## Inicio Rápido (30 Segundos)

```bash
git clone https://github.com/dennisdong21/agent-wing.git
cd agent-wing
./install.sh
```

```bash
agent-wing health              # Verificar el servicio local
agent-wing demo                # Ver demostración del HUD (8s)
agent-wing stage on            # Activar Pantalla Virtual 2x + Standby Chrome
agent-wing stage preview open  # Abrir vista previa 2x (Esc para volver)
```

### Integraciones
- **Hook universal para Claude Code / Codex CLI**: añade `integrations/agent_wing_hook.py` en `~/.claude/settings.json` (`PreToolUse` / `PostToolUse`).
- **SDK de Python sin dependencias**: usa el context manager `WingLease` desde `agent_wing.py`.
- **API HTTP local**: `http://127.0.0.1:18765` (configurable con `AGENT_WING_PORT`).

---

## Permisos y Firma en macOS 15+

En macOS 15+, `ScreenCaptureKit` rechaza firmas ad-hoc (`-`). Basta crear un certificado gratuito **Apple Development** en **Xcode → Settings → Accounts → Manage Certificates** (sin necesidad de cuenta de pago de $99) y ejecutar `./build.sh` para firmar `Agent Wing.app` de forma estable.

Consulta la documentación completa en [README.md](README.md) y [CONTRIBUTING.md](CONTRIBUTING.md). Distribuido bajo [MIT License](LICENSE).
