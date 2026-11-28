import SwiftUI
import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Open Color Swatches & Theme

public struct ColorSwatch: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let hex: String

    public init(name: String, hex: String) {
        self.id = hex
        self.name = name
        self.hex = hex
    }

    public var isTransparent: Bool {
        hex.lowercased() == "transparent"
    }
}

public enum StudioPalette {
    public static let accentHex = "#6965db"
    public static let accentColor = Color(studioHex: "#6965db")
    public static let liveGreen = Color(studioHex: "#2b8a3e")
    public static let warningOrange = Color(studioHex: "#d9480f")
    public static let dangerRed = Color(studioHex: "#c92a2a")

    public static let strokeSwatches: [ColorSwatch] = [
        ColorSwatch(name: "Charcoal", hex: "#1e1e1e"),
        ColorSwatch(name: "Red", hex: "#e03131"),
        ColorSwatch(name: "Green", hex: "#2f9e44"),
        ColorSwatch(name: "Blue", hex: "#1971c2"),
        ColorSwatch(name: "Orange", hex: "#f08c00"),
        ColorSwatch(name: "Indigo", hex: "#6965db"),
        ColorSwatch(name: "Grape", hex: "#862e9c"),
        ColorSwatch(name: "Cyan", hex: "#0c8599"),
    ]

    public static let backgroundSwatches: [ColorSwatch] = [
        ColorSwatch(name: "Transparent", hex: "transparent"),
        ColorSwatch(name: "Red Tint", hex: "#ffc9c9"),
        ColorSwatch(name: "Green Tint", hex: "#b2f2bb"),
        ColorSwatch(name: "Blue Tint", hex: "#a5d8ff"),
        ColorSwatch(name: "Yellow Tint", hex: "#ffec99"),
        ColorSwatch(name: "Violet Tint", hex: "#d0bfff"),
        ColorSwatch(name: "Grape Tint", hex: "#eebefa"),
        ColorSwatch(name: "Paper", hex: "#f8f9fa"),
    ]
}

public extension Color {
    /// Parses standard Excalidraw CSS hex strings (`#RGB`, `#RRGGBB`, `#RRGGBBAA`, or `"transparent"`).
    init(studioHex raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed == "transparent" || trimmed.isEmpty {
            self = .clear
            return
        }
        let hex = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        var value: UInt64 = 0
        guard Scanner(string: hex).scanHexInt64(&value) else {
            self = .primary
            return
        }
        switch hex.count {
        case 3:
            let r = Double((value >> 8) & 0xF) / 15.0
            let g = Double((value >> 4) & 0xF) / 15.0
            let b = Double(value & 0xF) / 15.0
            self = Color(red: r, green: g, blue: b)
        case 6:
            let r = Double((value >> 16) & 0xFF) / 255.0
            let g = Double((value >> 8) & 0xFF) / 255.0
            let b = Double(value & 0xFF) / 255.0
            self = Color(red: r, green: g, blue: b)
        case 8:
            let r = Double((value >> 24) & 0xFF) / 255.0
            let g = Double((value >> 16) & 0xFF) / 255.0
            let b = Double((value >> 8) & 0xFF) / 255.0
            let a = Double(value & 0xFF) / 255.0
            self = Color(red: r, green: g, blue: b, opacity: a)
        default:
            self = .primary
        }
    }
}

// MARK: - Export Payload & Cross-Platform Share Sheet

public struct ExportedFilePayload: Identifiable, Sendable {
    public let id = UUID()
    public let filename: String
    public let data: Data
    public let mimeType: String

    public init(filename: String, data: Data, mimeType: String) {
        self.filename = filename
        self.data = data
        self.mimeType = mimeType
    }

    /// Writes the export payload into a uniquely scoped temporary directory preserving the target filename.
    public func writeTemporaryFile() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExcalidrawStudioExports", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(filename)
        try data.write(to: url, options: .atomic)
        return url
    }
}

#if canImport(UIKit)
struct ActivityShareSheet: UIViewControllerRepresentable {
    let fileURL: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#elseif canImport(AppKit)
struct ActivityShareSheet: View {
    let fileURL: URL
    @Environment(\.dismiss) private var dismiss
    @State private var savedMessage: String?

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "square.and.arrow.up.circle.fill")
                .font(.system(size: 40))
                .foregroundStyle(StudioPalette.accentColor)
            Text("Export Ready")
                .font(.headline)
            Text(fileURL.lastPathComponent)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if let savedMessage {
                Text(savedMessage)
                    .font(.caption)
                    .foregroundStyle(StudioPalette.liveGreen)
            }
            HStack(spacing: 12) {
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                }
                Button("Save As…") {
                    let panel = NSSavePanel()
                    panel.nameFieldStringValue = fileURL.lastPathComponent
                    if panel.runModal() == .OK, let destination = panel.url {
                        do {
                            let data = try Data(contentsOf: fileURL)
                            try data.write(to: destination, options: .atomic)
                            savedMessage = "Saved to \(destination.lastPathComponent)"
                        } catch {
                            savedMessage = "Failed: \(error.localizedDescription)"
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                Button("Close") {
                    dismiss()
                }
            }
        }
        .padding(24)
        .frame(minWidth: 340)
    }
}
#endif
