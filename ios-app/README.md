# Excalidraw Studio — Native macOS & iOS/iPadOS App (SwiftUI + Metal + PencilKit)

A 100% native **macOS 14+** desktop `.app` and **iOS 17+ / iPadOS 17+** universal app built with **SwiftUI**, a **120Hz ProMotion Metal** vector/CoreText renderer, and **PencilKit** hardware-predicted Apple Pencil ink — fully compatible with Excalidraw v2 `.excalidraw` files and the **Excalidraw Studio Rust + MCP server**.

## Architecture

| Module | Role |
|---|---|
| `ExcalidrawCore` | Lossless Excalidraw v2 JSON schema, deterministic seeded RoughJS-style sketch geometry, Apple Pencil freehand smoothing (`FreehandConverter`), and `@MainActor` `SceneStore` with 100-step undo/redo & bound element tracking. |
| `ExcalidrawRenderer` | 120Hz Metal GPU renderer (`MetalCanvasRenderer`) with dirty-flagged vertex buffer caching, runtime-compiled MSL shaders, CoreText glyph texture cache, plus CoreGraphics/CoreText PNG & SVG offscreen snapshot export (`CanvasSnapshotRenderer`). |
| `ExcalidrawSync` | Unified `StudioWorkspaceClient` supporting on-device / Apple Files / iCloud Drive atomic storage (`LocalFileWorkspaceStore` with `NSFileCoordinator`), remote Mac Studio REST + live SSE client (`RemoteStudioClient`), and offline native Swift Mermaid & PlantUML two-way sync (`DiagramCodeBridge`). |
| `ExcalidrawApp` | Shared cross-platform SwiftUI `NavigationSplitView` app shell, floating Excalidraw tool dock, compact Open Color style inspector, live Mermaid/PlantUML editor sheet, Settings & Export sheet, 120Hz `MTKView` (`InteractiveMetalUIView` on iOS + `InteractiveMetalNSView` on macOS), and transient `PKCanvasView` ink overlay on iPadOS/iOS. |
| `ExcalidrawStudioMac` | Native macOS executable entry point (`WindowGroup`, unified toolbar, macOS menu bar commands, activation lifecycle) bundled into a signed `ExcalidrawStudio.app` without requiring full Xcode. |

---

## Native macOS Desktop App (No Xcode Required)

### Download Prebuilt `.app` (Apple Silicon, macOS 14+)

1. Download **`ExcalidrawStudio-macOS-arm64.zip`** from the [Latest GitHub Release](https://github.com/DontAskFuture/excalidraw-studio/releases/latest) and unzip it.
2. Move **`ExcalidrawStudio.app`** to `/Applications` (optional) and clear Gatekeeper quarantine on first launch (ad-hoc signed, not notarized):
   ```bash
   xattr -dr com.apple.quarantine /Applications/ExcalidrawStudio.app
   open /Applications/ExcalidrawStudio.app
   ```

### Build & Launch from Source

Build and launch a signed standalone macOS `.app` bundle directly with Swift Command Line Tools (`Swift 5.9+`, macOS 14+):

```bash
cd ios-app

# Build release binary, generate AppIcon.icns, and sign build/ExcalidrawStudio.app
./scripts/bundle-app.sh

# Launch the native macOS app
open build/ExcalidrawStudio.app
```

### Install to `/Applications`

```bash
./scripts/bundle-app.sh --install
open /Applications/ExcalidrawStudio.app
```

### Bundler Options

```bash
./scripts/bundle-app.sh --configuration debug                       # Fast debug bundle
./scripts/bundle-app.sh --output /tmp/ExcalidrawStudio.app          # Custom output path
./scripts/bundle-app.sh --sign-identity "Developer ID Application: …" # Hardened Runtime signing
```

### macOS Canvas Controls & Shortcuts

- **Pan**: Trackpad two-finger scroll, physical mouse wheel scroll, **middle-mouse drag**, or hold **Spacebar + drag**.
- **Zoom**: Trackpad pinch-to-zoom, **Cmd/Option + scroll wheel**, or `Cmd+=` / `Cmd+-` / `Cmd+0` (100%) / `Cmd+1` (Fit).
- **Tools** (when canvas has focus): `1`/`V` Select, `H` Hand, `2`/`R` Rectangle, `3`/`D` Diamond, `4`/`O` Ellipse, `5`/`A` Arrow, `6`/`L` Line, `7`/`P` Freedraw, `8`/`T` Text, `0`/`E` Eraser.
- **Edit**: `Escape` clear selection & return to Select, `Delete`/`Backspace` delete selection, `Cmd+Z` / `Cmd+Shift+Z` Undo/Redo, `Cmd+D` Duplicate, `Cmd+N` New Scene, double-click shape/canvas to edit inline text.
- **Live Server Sync on the Same Mac**: Open **Settings -> Remote Mac Server**, click **Use Localhost (`http://127.0.0.1:3001`)**, then **Apply & Connect** while `./start-studio.sh` is running!

---

## Swift Package Build & Unit Tests

```bash
cd ios-app
swift build -Xswiftc -warnings-as-errors
swift test
```

---

## iOS & iPadOS App (XcodeGen)

### Prerequisites

- **macOS 14+** with **Xcode 15.4+** (iOS 17 SDK) to run on iPad Simulator or a physical iPad/iPhone.
- Optional: [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`) to generate `ExcalidrawStudio.xcodeproj` from `project.yml`.

### Generate & Open the iOS/iPadOS Xcode Project

```bash
cd ios-app
brew install xcodegen   # if not already installed
xcodegen generate
open ExcalidrawStudio.xcodeproj
```

1. In Xcode, select the **ExcalidrawStudio** scheme and an iPad simulator (e.g., **iPad Pro 13-inch (M4)**) or your USB-connected iPad/iPhone.
2. For a physical device, open **Signing & Capabilities**, select your Apple Developer **Team**, and customize the Bundle Identifier if needed.
3. Press **Run (`Cmd+R`)**.

### Optional: Enable iCloud Drive Sync (iOS/iPadOS)

`Info.plist` includes `UIFileSharingEnabled`, `LSSupportsOpeningDocumentsInPlace`, and `NSUbiquitousContainers` so local workspaces appear in the iPadOS **Files** app ("On My iPad -> Excalidraw Studio").

To also sync across devices via iCloud Drive (paid Apple Developer account):
1. Uncomment the `entitlements:` block in `project.yml` (or enable **iCloud -> iCloud Documents** in Xcode Signing & Capabilities).
2. Assign your ubiquity container identifier matching `NSUbiquitousContainers` in `Info.plist`.

---

## Connecting to Your Mac Excalidraw Studio + MCP Server

Excalidraw Studio works completely offline in **Local / iCloud Drive** mode, or connects live to `excalidraw-rust-server` over localhost, LAN Wi-Fi, or [Tailscale](https://tailscale.com).

### On Your Mac

Start the Rust Studio server bound to all interfaces (`0.0.0.0`) for iPad/iPhone access (or default `127.0.0.1` for the local macOS app):

```bash
# From the repository root:
./start-studio.sh --host 0.0.0.0 --port 3001
```

Find your Mac's LAN IP or Tailscale hostname:
- **Same Mac (macOS `.app`)**: `http://127.0.0.1:3001`
- **Local Wi-Fi (iPad/iPhone)**: `ipconfig getifaddr en0` (e.g., `http://192.168.1.42:3001`) or `http://<your-mac>.local:3001`
- **Tailscale**: `http://<mac-tailscale-name>:3001` or `http://100.x.y.z:3001`

### In Excalidraw Studio

1. Open **Settings** (gear icon).
2. Switch **Workspace Mode** to **Remote Mac Server**.
3. Enter your server URL (or click **Use Localhost** on macOS).
4. Tap **Test Connection**, then **Apply & Connect**.
5. When an AI agent (via MCP) or browser updates the active scene, the canvas updates live via SSE while preserving your pan/zoom viewport and briefly displaying **"Live synced"**.

> **Note on Apple Local Network permission:** On first connection to a LAN IP, iPadOS/macOS prompts to allow Local Network access (`NSLocalNetworkUsageDescription`). Tap **Allow** so the app can reach your Studio server.

## Apple Pencil Tips (iPadOS)

- **Low-Latency PencilKit Ink**: Selecting **Freedraw / Pencil** activates a transparent 120Hz `PKCanvasView` overlay (~9ms hardware-predicted ink). On pen lift, each `PKStroke` is smoothed and converted into a native pressure-sensitive Excalidraw `freedraw` element rendered by Metal.
- **Palm Rejection**: Enabled by default in Settings (`Apple Pencil Palm Rejection`). Finger gestures pan and pinch-zoom the canvas while Apple Pencil draws shapes, arrows, and freehand strokes.
- **Double-Tap**: Apple Pencil (2nd gen / Pro) double-tap toggles between **Eraser** and your previous drawing tool via `UIPencilInteraction`.
- **Hover Preview**: Supported iPads show a live hover cursor via `UIHoverGestureRecognizer`.
