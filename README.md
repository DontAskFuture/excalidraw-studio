# Excalidraw Studio (Local Rust Server — No Docker Required)

A self-hosted Excalidraw workspace backed by a lightweight native **Rust (`Axum`) server** ([`rust-server/`](rust-server)) and **`studio-ui/`** wrapper ([`studio-ui/`](studio-ui)). Runs directly on your machine with **no Docker container** and **no runtime Node.js server**.

![Excalidraw Studio — Local Rust Workspace & Atomic Autosave](docs/screenshots/studio-workspace.png)

## Quick Start (Without Docker)

### Prerequisites (for building from source)
- **Rust** (`cargo` / `rustc` via [rustup.rs](https://rustup.rs))
- **Node.js >= 18** + **npm** (or **Yarn**) — used only when building the static UI bundle into `rust-server/dist`

### 1. Start with one command
From the repository root:
```bash
./start-studio.sh
# or:
npm run studio:start
```
On first run (or whenever assets/binary are missing), `start-studio.sh` installs JS dependencies if needed, bundles [`studio-ui/`](studio-ui) into `rust-server/dist`, compiles [`rust-server/`](rust-server) in `--release` mode, and starts the app at:

- **App URL:** `http://127.0.0.1:3001`
- **MCP Streamable HTTP endpoint:** `http://127.0.0.1:3001/mcp`
- **Default local data folder:** `./rust-server/data`

### 2. Custom port / host / save folder
```bash
./start-studio.sh --port 4000 --data-dir ~/Documents/ExcalidrawWorkspace
```
Or force a clean rebuild after modifying UI or Rust source:
```bash
./start-studio.sh --build        # rebuild UI + Rust binary and start
./start-studio.sh --build-only   # rebuild only (same as: npm run studio:build)
```

### 3. Run standalone prebuilt binary directly (no Node.js required)
Once built, you can launch the Rust server binary directly with environment variables:
```bash
cd rust-server
HOST=127.0.0.1 PORT=3001 ./target/release/excalidraw-rust-server
```
Supported environment variables:
- `HOST` (default: `127.0.0.1`)
- `PORT` (default: `3001`)
- `EXCALIDRAW_DATA_DIR` (default: `./rust-server/data`)
- `EXCALIDRAW_DIST_DIR` (default: `./rust-server/dist`)
- `EXCALIDRAW_BASE_URL` (optional Studio URL returned by MCP tools; defaults to `http://${HOST}:${PORT}`)

---

## Native macOS & iOS/iPadOS App (SwiftUI + 120Hz Metal)

Excalidraw Studio also ships a 100% native **macOS 14+ (Apple Silicon)** desktop app and **iOS/iPadOS 17+** universal app in [`ios-app/`](ios-app) built with **SwiftUI**, a **120Hz Metal GPU renderer**, and **PencilKit** on iPadOS — reading and writing the exact same `.excalidraw`, `.mmd`, and `.puml` project layout.

### Download Prebuilt macOS App (Apple Silicon)
1. Download **`ExcalidrawStudio-macOS-arm64.zip`** from the [Latest GitHub Release](https://github.com/DontAskFuture/excalidraw-studio/releases/latest) and unzip it.
2. Move **`ExcalidrawStudio.app`** into `/Applications` (or keep it anywhere you like).
3. Because the prebuilt app is ad-hoc signed (not Apple-notarized), clear macOS Gatekeeper quarantine on first launch (or right-click → **Open**):
   ```bash
   xattr -dr com.apple.quarantine /Applications/ExcalidrawStudio.app
   open /Applications/ExcalidrawStudio.app
   ```

### Or Build the macOS `.app` from Source (No Xcode Required)
Only Apple's free Swift Command Line Tools (`swift 5.9+`, macOS 14+) are required:
```bash
cd ios-app
./scripts/bundle-app.sh             # builds signed build/ExcalidrawStudio.app
open build/ExcalidrawStudio.app

# Optional: build and install straight into /Applications
./scripts/bundle-app.sh --install
```
For iPadOS / iOS builds (requires full Xcode 15.4+ and `xcodegen`), see [`ios-app/README.md`](ios-app/README.md).

### How to Use the Native App
- **Projects & Scenes Sidebar**: Create, rename, or delete projects and scenes; drag and drop a scene onto another project header (or right-click → **Move to Project**) to reorganize.
- **Two Workspace Modes** (open **Settings `⚙`** in the top-right toolbar):
  - **Local / iCloud Drive (Default, Offline)**: Atomically saves `.excalidraw`, `.mmd`, `.puml`, and image assets locally on disk. Click **Reveal Workspace in Finder** to open your local folder directly.
  - **Remote Mac Server (Live MCP + SSE Sync)**: Start `./start-studio.sh` on your Mac, switch Workspace Mode to **Remote Mac Server**, click **Use Localhost (`http://127.0.0.1:3001`)** (or enter your Mac's LAN/Tailscale URL from iPad), click **Test Connection**, then **Apply & Connect**. Changes from AI agents via MCP or browser tabs stream live into the native canvas via SSE (`Live synced`) while preserving your viewport.
- **Canvas Navigation & Shortcuts**:
  - **Pan**: Two-finger trackpad scroll, mouse wheel scroll, **middle-mouse drag**, or hold **Spacebar + drag**.
  - **Zoom**: Trackpad pinch-to-zoom, **`⌘`/`⌥` + scroll wheel**, or `⌘+` / `⌘-` / `⌘0` (100%) / `⌘1` (Fit to Content).
  - **Tools**: `1`/`V` Select · `H` Hand · `2`/`R` Rectangle · `3`/`D` Diamond · `4`/`O` Ellipse · `5`/`A` Arrow (auto-binds to shape edges) · `6`/`L` Line · `7`/`P` Freedraw · `8`/`T` Text · `0`/`E` Eraser.
  - **Editing**: Double-click any shape or empty canvas to edit inline text; `⌘Z` / `⇧⌘Z` Undo/Redo; `⌘A` Select All; `⌘D` Duplicate; `Delete` remove selected; `Esc` clear selection; `⌘N` New Scene.
- **Style Inspector, Two-Way Code & Export**:
  - Toggle the **Style Inspector** (sliders icon) to change stroke/fill colors, fill style (solid/hachure/cross-hatch), stroke width/dash, roughness, opacity, and font size.
  - Click **`</>` (Diagram Code)** to edit **Mermaid** or **PlantUML** offline in native Swift and sync Canvas ↔ Code live.
  - Click **Export (share icon)** or **File → Export Scene** to save as `.excalidraw`, high-DPI `.png`, `.svg`, `.mmd`, or `.puml`.

---

## MCP (Model Context Protocol) Support

Excalidraw Studio includes native **MCP (`2025-03-26` / `2024-11-05`)** support directly inside the Rust server binary with **both transports**:

### Option A: Streamable HTTP (`http://127.0.0.1:3001/mcp`)
When Excalidraw Studio is running (`./start-studio.sh`), point any Streamable HTTP MCP client at:
```json
{
  "mcpServers": {
    "excalidraw-studio": {
      "url": "http://127.0.0.1:3001/mcp"
    }
  }
}
```

### Option B: Stdio (`--mcp`)
For stdio MCP clients (Claude Desktop, Cursor, Antigravity, Claude Code, etc.), launch the prebuilt binary (or `./start-studio.sh --mcp`):
```json
{
  "mcpServers": {
    "excalidraw-studio": {
      "command": "/path/to/excalidraw/rust-server/target/release/excalidraw-rust-server",
      "args": ["--mcp", "--data-dir", "/path/to/excalidraw/rust-server/data"]
    }
  }
}
```

### Exposed MCP Capabilities
- **High-Level Drawing Tools (Native Excalidraw Auto-Layout):**
  - `draw_diagram`: Declarative diagram builder (`nodes`, `edges`, `direction: LR|TB`, `mode: replace|append`, `title`, color presets) with layered auto-layout, bound labels & arrows, overlap checks, and automatic `.mmd`/`.puml` sync.
  - `add_shape`: Adds a labeled `rectangle`, `ellipse`, `diamond`, `text`, or `frame` with auto-placement and bound text.
  - `connect_shapes`: Binds an arrow (with optional label/style) between any two existing element IDs from exact shape borders.
  - `export_scene_svg`: Renders any scene directly to standalone SVG (also served at `GET /api/projects/:project/scenes/:scene/preview.svg`) with overlap diagnostics.
- **Project, Scene & Code Tools:** `list_projects`, `create_project`, `rename_project`, `delete_project`, `create_scene` (supports initial `mermaid` / `plantuml` or `elements`), `get_scene`, `save_scene`, `update_scene_elements`, `get_scene_code`, `save_scene_code`, `rename_or_move_scene`, `delete_scene`, and `get_storage_config`.
- **Live Browser Updates (SSE):** `GET /api/events` pushes MCP mutations (both HTTP `/mcp` and standalone stdio `--mcp`) live to open Studio browser tabs without reloading.
- **Resources & Templates:** `excalidraw://projects`, `excalidraw://projects/{project}/scenes/{scene}`, `.../mermaid`, and `.../plantuml`.
- **Prompts:** `create_architecture_diagram` and `summarize_diagram`.

---

## Included Studio Features

- **Project Organization & Atomic Local Autosave**
  - Group diagrams into projects and switch/re-enter diagrams seamlessly.
  - Every edit autosaves atomically to `<data-dir>/projects/<project>/scenes/<scene>.excalidraw` with embedded images stored once per project.
  - Use **`Copy`**, **`Finder`**, or **`Change…`** in the sidebar (`Local Autosave` card) or `MainMenu` to copy, reveal, or relocate the default save directory (supports `~/...`, Finder folder browsing, and non-destructive project copying).

- **Two-Way Mermaid (`.mmd`) & PlantUML (`.puml`) Sync**
  - Click **`⇄ Mermaid (.mmd)`** or **`⇄ PlantUML (.puml)`** in the left sidebar or top-right toolbar to open the split-pane code editor.
  - Supports **Flowcharts / Component / Architecture** diagrams and **Sequence** diagrams, converting Canvas ↔ Code live while preserving custom node colors and freehand sketches.
  - Companion `<scene>.mmd` and `<scene>.puml` files are saved alongside `<scene>.excalidraw`; external disk edits to `.mmd` or `.puml` are detected and synced automatically when reopening a scene.

## Screenshots

### Live Two-Way PlantUML & Mermaid Split-Pane Sync
![Live Two-Way PlantUML and Mermaid Split-Pane Sync](docs/screenshots/two-way-plantuml-sync.png)

### Built-in Toolbar: `More tools → Generate → PlantUML to Excalidraw`
![Built-in Toolbar PlantUML to Excalidraw Dialog](docs/screenshots/plantuml-toolbar-dialog.png)

## Running Tests

```bash
# Web UI (Vitest) + Rust server / MCP (cargo test)
npm run studio:test

# Native Swift macOS/iOS engine, Metal renderer & sync tests
cd ios-app && swift test
```
This runs:
- Frontend bidirectional Mermaid / PlantUML sync tests (`studio-ui/src/__tests__/diagramSync.test.ts` via Vitest)
- Rust backend unit & integration tests (`rust-server` via `cargo test`)
- Native Swift package tests (`ExcalidrawCore`, `ExcalidrawRenderer` Metal GPU & snapshot tests, and `ExcalidrawSync` local/SSE/Mermaid/PlantUML tests)

## License

Released under the [MIT License](LICENSE) (Excalidraw Studio additions © 2026 Michael Liang; upstream Excalidraw © 2020 Excalidraw).

---

<details>
<summary>Original Upstream Excalidraw README</summary>

<br/>

<a href="https://excalidraw.com/" target="_blank" rel="noopener">
  <picture>
    <source media="(prefers-color-scheme: dark)" alt="Excalidraw" srcset="https://excalidraw.nyc3.cdn.digitaloceanspaces.com/github/excalidraw_github_cover_2_dark.png" />
    <img alt="Excalidraw" src="https://excalidraw.nyc3.cdn.digitaloceanspaces.com/github/excalidraw_github_cover_2.png" />
  </picture>
</a>

<h4 align="center">
  <a href="https://excalidraw.com">Excalidraw Editor</a> |
  <a href="https://plus.excalidraw.com/blog">Blog</a> |
  <a href="https://docs.excalidraw.com">Documentation</a> |
  <a href="https://plus.excalidraw.com">Excalidraw+</a>
</h4>

<div align="center">
  <h2>
    An open source virtual hand-drawn style whiteboard. </br>
    Collaborative and end-to-end encrypted. </br>
  <br />
  </h2>
</div>

<br />
<p align="center">
  <a href="https://github.com/excalidraw/excalidraw/blob/master/LICENSE">
    <img alt="Excalidraw is released under the MIT license." src="https://img.shields.io/badge/license-MIT-blue.svg"  /></a>
  <a href="https://www.npmjs.com/package/@excalidraw/excalidraw">
    <img alt="npm downloads/month" src="https://img.shields.io/npm/dm/@excalidraw/excalidraw"  /></a>
  <a href="https://docs.excalidraw.com/docs/introduction/contributing">
    <img alt="PRs welcome!" src="https://img.shields.io/badge/PRs-welcome-brightgreen.svg?style=flat"  /></a>
  <a href="https://discord.gg/UexuTaE">
    <img alt="Chat on Discord" src="https://img.shields.io/discord/723672430744174682?color=738ad6&label=Chat%20on%20Discord&logo=discord&logoColor=ffffff&widget=false"/></a>
  <a href="https://deepwiki.com/excalidraw/excalidraw">
    <img alt="Ask DeepWiki" src="https://deepwiki.com/badge.svg" /></a>
  <a href="https://twitter.com/excalidraw">
    <img alt="Follow Excalidraw on Twitter" src="https://img.shields.io/twitter/follow/excalidraw.svg?label=follow+@excalidraw&style=social&logo=twitter"/></a>
</p>

<div align="center">
  <figure>
    <a href="https://excalidraw.com" target="_blank" rel="noopener">
      <img src="https://excalidraw.nyc3.cdn.digitaloceanspaces.com/github%2Fproduct_showcase.png" alt="Product showcase" />
    </a>
    <figcaption>
      <p align="center">
        Create beautiful hand-drawn like diagrams, wireframes, or whatever you like.
      </p>
    </figcaption>
  </figure>
</div>

## Features

The Excalidraw editor (npm package) supports:

- 💯&nbsp;Free & open-source.
- 🎨&nbsp;Infinite, canvas-based whiteboard.
- ✍️&nbsp;Hand-drawn like style.
- 🌓&nbsp;Dark mode.
- 🏗️&nbsp;Customizable.
- 📷&nbsp;Image support.
- 😀&nbsp;Shape libraries support.
- 🌐&nbsp;Localization (i18n) support.
- 🖼️&nbsp;Export to PNG, SVG & clipboard.
- 💾&nbsp;Open format - export drawings as an `.excalidraw` json file.
- ⚒️&nbsp;Wide range of tools - rectangle, circle, diamond, arrow, line, free-draw, eraser...
- ➡️&nbsp;Arrow-binding & labeled arrows.
- 🔙&nbsp;Undo / Redo.
- 🔍&nbsp;Zoom and panning support.

## Excalidraw.com

The app hosted at [excalidraw.com](https://excalidraw.com) is a minimal showcase of what you can build with Excalidraw. Its [source code](https://github.com/excalidraw/excalidraw/tree/master/excalidraw-app) is part of this repository as well, and the app features:

- 📡&nbsp;PWA support (works offline).
- 🤼&nbsp;Real-time collaboration.
- 🔒&nbsp;End-to-end encryption.
- 💾&nbsp;Local-first support (autosaves to the browser).
- 🔗&nbsp;Shareable links (export to a readonly link you can share with others).

We'll be adding these features as drop-in plugins for the npm package in the future.

## Quick start

**Note:** following instructions are for installing the Excalidraw [npm package](https://www.npmjs.com/package/@excalidraw/excalidraw) when integrating Excalidraw into your own app. To run the repository locally for development, please refer to our [Development Guide](https://docs.excalidraw.com/docs/introduction/development).

Use `npm` or `yarn` to install the package.

```bash
npm install react react-dom @excalidraw/excalidraw
# or
yarn add react react-dom @excalidraw/excalidraw
```

Check out our [documentation](https://docs.excalidraw.com/docs/@excalidraw/excalidraw/installation) for more details!

## Contributing

- Missing something or found a bug? [Report here](https://github.com/excalidraw/excalidraw/issues).
- Want to contribute? Check out our [contribution guide](https://docs.excalidraw.com/docs/introduction/contributing) or let us know on [Discord](https://discord.gg/UexuTaE).
- Want to help with translations? See the [translation guide](https://docs.excalidraw.com/docs/introduction/contributing#translating).

## Integrations

- [VScode extension](https://marketplace.visualstudio.com/items?itemName=pomdtr.excalidraw-editor)
- [npm package](https://www.npmjs.com/package/@excalidraw/excalidraw)

## Who's integrating Excalidraw

[Google Cloud](https://googlecloudcheatsheet.withgoogle.com/architecture) • [Meta](https://meta.com/) • [CodeSandbox](https://codesandbox.io/) • [Obsidian Excalidraw](https://github.com/zsviczian/obsidian-excalidraw-plugin) • [Replit](https://replit.com/) • [Slite](https://slite.com/) • [Notion](https://notion.so/) • [HackerRank](https://www.hackerrank.com/) • and many others

## Sponsors & support

If you like the project, you can become a sponsor at [Open Collective](https://opencollective.com/excalidraw) or use [Excalidraw+](https://plus.excalidraw.com/).

## Thank you for supporting Excalidraw

[<img src="https://opencollective.com/excalidraw/tiers/sponsors/0/avatar.svg?avatarHeight=120"/>](https://opencollective.com/excalidraw/tiers/sponsors/0/website) [<img src="https://opencollective.com/excalidraw/tiers/sponsors/1/avatar.svg?avatarHeight=120"/>](https://opencollective.com/excalidraw/tiers/sponsors/1/website) [<img src="https://opencollective.com/excalidraw/tiers/sponsors/2/avatar.svg?avatarHeight=120"/>](https://opencollective.com/excalidraw/tiers/sponsors/2/website) [<img src="https://opencollective.com/excalidraw/tiers/sponsors/3/avatar.svg?avatarHeight=120"/>](https://opencollective.com/excalidraw/tiers/sponsors/3/website) [<img src="https://opencollective.com/excalidraw/tiers/sponsors/4/avatar.svg?avatarHeight=120"/>](https://opencollective.com/excalidraw/tiers/sponsors/4/website) [<img src="https://opencollective.com/excalidraw/tiers/sponsors/5/avatar.svg?avatarHeight=120"/>](https://opencollective.com/excalidraw/tiers/sponsors/5/website) [<img src="https://opencollective.com/excalidraw/tiers/sponsors/6/avatar.svg?avatarHeight=120"/>](https://opencollective.com/excalidraw/tiers/sponsors/6/website) [<img src="https://opencollective.com/excalidraw/tiers/sponsors/7/avatar.svg?avatarHeight=120"/>](https://opencollective.com/excalidraw/tiers/sponsors/7/website) [<img src="https://opencollective.com/excalidraw/tiers/sponsors/8/avatar.svg?avatarHeight=120"/>](https://opencollective.com/excalidraw/tiers/sponsors/8/website) [<img src="https://opencollective.com/excalidraw/tiers/sponsors/9/avatar.svg?avatarHeight=120"/>](https://opencollective.com/excalidraw/tiers/sponsors/9/website) [<img src="https://opencollective.com/excalidraw/tiers/sponsors/10/avatar.svg?avatarHeight=120"/>](https://opencollective.com/excalidraw/tiers/sponsors/10/website)

<a href="https://opencollective.com/excalidraw#category-CONTRIBUTE" target="_blank"><img src="https://opencollective.com/excalidraw/tiers/backers.svg?avatarHeight=32"/></a>

Last but not least, we're thankful to these companies for offering their services for free:

[![Vercel](./.github/assets/vercel.svg)](https://vercel.com) [![Sentry](./.github/assets/sentry.svg)](https://sentry.io) [![Crowdin](./.github/assets/crowdin.svg)](https://crowdin.com)

</details>
