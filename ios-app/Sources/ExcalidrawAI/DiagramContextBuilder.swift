import CoreGraphics
import ExcalidrawCore
import ExcalidrawRenderer
import ExcalidrawSync
import Foundation

/// Builds bounded, high-signal context payloads from the active Excalidraw diagram,
/// quoted selections / circled lasso regions (with cropped PNG snapshots), project scene summaries,
/// and long-term `MEMORY.md` / `GLOBAL_MEMORY.md`.
public enum DiagramContextBuilder {

    // MARK: - Selection & Circle-to-Quote Capture

    /// Creates a `DiagramQuote` + optional cropped PNG from currently selected canvas elements.
    public static func makeSelectionQuote(
        document: ExcalidrawDocument,
        elementIDs: Set<String>,
        projectSlug: String,
        sceneSlug: String,
        sceneName: String,
        darkMode: Bool = false
    ) -> (quote: DiagramQuote, cropPNG: Data?)? {
        let active = document.activeElements
        let byID = Dictionary(uniqueKeysWithValues: active.map { ($0.id, $0) })

        var expandedIDs = Set<String>()
        for id in elementIDs {
            guard let el = byID[id] else { continue }
            expandedIDs.insert(id)
            if let containerID = el.containerId, byID[containerID] != nil {
                expandedIDs.insert(containerID)
            }
            for bound in el.boundElements ?? [] where bound.type == "text" {
                if byID[bound.id] != nil {
                    expandedIDs.insert(bound.id)
                }
            }
        }

        let matched = active.filter { expandedIDs.contains($0.id) }
        guard !matched.isEmpty,
              let bounds = ElementGeometry.sceneBounds(of: matched) else {
            return nil
        }

        let sortedIDs = matched.map(\.id)
        let label = makeQuoteLabel(elements: matched, byID: byID, kind: .selection)
        let summary = describeElements(matched, allByID: byID)
        let cropPNG = CanvasSnapshotRenderer.renderPNG(
            document: document,
            scale: 2.0,
            padding: 24.0,
            maxDimension: 1024.0,
            darkMode: darkMode,
            cropRect: bounds
        )

        let quote = DiagramQuote(
            projectSlug: projectSlug,
            sceneSlug: sceneSlug,
            sceneName: sceneName,
            kind: .selection,
            elementIDs: sortedIDs,
            boundingBox: CodableRect(bounds),
            lassoPoints: [],
            label: label,
            summaryText: summary
        )
        return (quote, cropPNG)
    }

    /// Creates a `DiagramQuote` + cropped PNG from a freehand circle / lasso loop drawn on the canvas.
    /// Captures every element whose center, corners, or bounding box intersects the drawn loop,
    /// AND supports quoting empty/handwritten regions even if zero structured elements intersect.
    public static func makeLassoQuote(
        document: ExcalidrawDocument,
        lassoPoints: [CGPoint],
        projectSlug: String,
        sceneSlug: String,
        sceneName: String,
        darkMode: Bool = false
    ) -> (quote: DiagramQuote, cropPNG: Data?)? {
        guard lassoPoints.count >= 3 else { return nil }
        let polygonBounds = boundsOfPoints(lassoPoints)
        guard polygonBounds.width >= 10 || polygonBounds.height >= 10 else { return nil }

        let active = document.activeElements
        let byID = Dictionary(uniqueKeysWithValues: active.map { ($0.id, $0) })

        var capturedIDs = Set<String>()
        for el in active {
            let box = ElementGeometry.boundingBox(of: el)
            guard box.intersects(polygonBounds) else { continue }
            if elementIntersectsPolygon(element: el, box: box, polygon: lassoPoints) {
                capturedIDs.insert(el.id)
                if let containerID = el.containerId, byID[containerID] != nil {
                    capturedIDs.insert(containerID)
                }
                for bound in el.boundElements ?? [] where bound.type == "text" {
                    if byID[bound.id] != nil {
                        capturedIDs.insert(bound.id)
                    }
                }
            }
        }

        let matched = active.filter { capturedIDs.contains($0.id) }
        let cropBounds: CGRect
        if let elemBounds = ElementGeometry.sceneBounds(of: matched) {
            cropBounds = polygonBounds.union(elemBounds)
        } else {
            cropBounds = polygonBounds
        }

        let label = makeQuoteLabel(elements: matched, byID: byID, kind: .lassoRegion)
        let summary: String
        if matched.isEmpty {
            summary = "Circled canvas region at (\(Int(polygonBounds.minX)), \(Int(polygonBounds.minY)), \(Int(polygonBounds.width))×\(Int(polygonBounds.height))) with no structured shapes."
        } else {
            summary = describeElements(matched, allByID: byID)
        }

        let cropPNG = CanvasSnapshotRenderer.renderPNG(
            document: document,
            scale: 2.0,
            padding: 20.0,
            maxDimension: 1024.0,
            darkMode: darkMode,
            cropRect: cropBounds
        )

        // Downsample lasso polygon cleanly for compact JSON persistence.
        let simplified = downsamplePoints(lassoPoints, maxPoints: 48).map(CodablePoint.init)
        let quote = DiagramQuote(
            projectSlug: projectSlug,
            sceneSlug: sceneSlug,
            sceneName: sceneName,
            kind: .lassoRegion,
            elementIDs: matched.map(\.id),
            boundingBox: CodableRect(cropBounds),
            lassoPoints: simplified,
            label: label,
            summaryText: summary
        )
        return (quote, cropPNG)
    }

    // MARK: - Polygon Hit-Testing Helpers

    public static func pointInPolygon(_ point: CGPoint, polygon: [CGPoint]) -> Bool {
        guard polygon.count >= 3 else { return false }
        var inside = false
        var j = polygon.count - 1
        for i in 0..<polygon.count {
            let pi = polygon[i]
            let pj = polygon[j]
            let intersects = ((pi.y > point.y) != (pj.y > point.y)) &&
                (point.x < (pj.x - pi.x) * (point.y - pi.y) / ((pj.y - pi.y) == 0 ? 1e-9 : (pj.y - pi.y)) + pi.x)
            if intersects {
                inside.toggle()
            }
            j = i
        }
        return inside
    }

    private static func elementIntersectsPolygon(
        element: ExcalidrawElement,
        box: CGRect,
        polygon: [CGPoint]
    ) -> Bool {
        // Sample center + 4 corners + 4 edge midpoints of the element's bounding box.
        let samplePoints: [CGPoint] = [
            CGPoint(x: box.midX, y: box.midY),
            CGPoint(x: box.minX, y: box.minY),
            CGPoint(x: box.maxX, y: box.minY),
            CGPoint(x: box.maxX, y: box.maxY),
            CGPoint(x: box.minX, y: box.maxY),
            CGPoint(x: box.midX, y: box.minY),
            CGPoint(x: box.midX, y: box.maxY),
            CGPoint(x: box.minX, y: box.midY),
            CGPoint(x: box.maxX, y: box.midY)
        ]
        for pt in samplePoints where pointInPolygon(pt, polygon: polygon) {
            return true
        }
        // Check if any vertex of the lasso lies directly inside the element's bounding box.
        for pt in polygon where box.contains(pt) {
            return true
        }
        // For lines / arrows / freedraw, also test vertices along the stroke.
        if let pts = element.packedPoints, !pts.isEmpty {
            let step = max(1, pts.count / 16)
            for i in stride(from: 0, to: pts.count, by: step) {
                let scenePt = CGPoint(x: element.x + pts[i].x, y: element.y + pts[i].y)
                if pointInPolygon(scenePt, polygon: polygon) {
                    return true
                }
            }
        }
        return false
    }

    private static func boundsOfPoints(_ points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .zero }
        var minX = first.x
        var maxX = first.x
        var minY = first.y
        var maxY = first.y
        for p in points.dropFirst() {
            minX = min(minX, p.x)
            maxX = max(maxX, p.x)
            minY = min(minY, p.y)
            maxY = max(maxY, p.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func downsamplePoints(_ points: [CGPoint], maxPoints: Int) -> [CGPoint] {
        guard points.count > maxPoints, maxPoints >= 4 else { return points }
        let strideVal = Double(points.count - 1) / Double(maxPoints - 1)
        return (0..<maxPoints).map { idx in
            let src = min(points.count - 1, Int((Double(idx) * strideVal).rounded()))
            return points[src]
        }
    }

    // MARK: - Scene & Project Semantic Digests

    /// Builds a fast deterministic 1–2 line summary for `scene_summaries.json` (zero LLM tokens).
    public static func quickSceneSummary(document: ExcalidrawDocument, sceneName: String) -> String {
        let active = document.activeElements
        guard !active.isEmpty else { return "\(sceneName): empty canvas." }

        var counts: [String: Int] = [:]
        var labels: [String] = []
        for el in active {
            counts[el.type.rawValue, default: 0] += 1
            if let text = el.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                let singleLine = text.replacingOccurrences(of: "\n", with: " ")
                labels.append(String(singleLine.prefix(40)))
            }
        }
        let breakdown = counts.sorted { $0.value > $1.value }
            .prefix(4)
            .map { "\($0.value) \($0.key)" }
            .joined(separator: ", ")
        let sampleLabels = Array(NSOrderedSet(array: labels).compactMap { $0 as? String }).prefix(6)
        if sampleLabels.isEmpty {
            return "\(active.count) elements (\(breakdown))."
        }
        return "\(active.count) elements (\(breakdown)). Key labels: \(sampleLabels.joined(separator: ", "))."
    }

    /// Builds a structured semantic digest of the current diagram (topology + element IDs + labels)
    /// stripped of noisy freedraw paths and binary file payloads.
    public static func buildSceneDigest(
        document: ExcalidrawDocument,
        sceneName: String,
        companionMermaid: String? = nil,
        companionPlantUML: String? = nil
    ) -> String {
        let active = document.activeElements
        if active.isEmpty {
            return "Current scene \"\(sceneName)\" is currently empty (0 elements)."
        }

        let byID = Dictionary(uniqueKeysWithValues: active.map { ($0.id, $0) })
        var sections: [String] = []
        sections.append("Scene \"\(sceneName)\" (\(active.count) active elements, background \(document.appState.viewBackgroundColor)):")

        let mermaid = DiagramCodeBridge.excalidrawToMermaid(active).trimmingCharacters(in: .whitespacesAndNewlines)
        if !mermaid.isEmpty {
            let truncatedMermaid = mermaid.count > 2200 ? String(mermaid.prefix(2200)) + "\n... (truncated)" : mermaid
            sections.append("Graph topology (Mermaid):\n```mermaid\n\(truncatedMermaid)\n```")
        }

        let primaryElements = active.filter { el in
            // Skip container-bound text because we print it inline with its container.
            !(el.type == .text && el.containerId != nil)
        }
        let maxListed = 60
        let listed = primaryElements.prefix(maxListed).map { el in
            formatSingleElementLine(el, allByID: byID)
        }
        var elemBlock = "Elements (id | type | label | rect | style):\n" + listed.joined(separator: "\n")
        if primaryElements.count > maxListed {
            elemBlock += "\n... and \(primaryElements.count - maxListed) more elements"
        }
        sections.append(elemBlock)

        if let mmd = companionMermaid?.trimmingCharacters(in: .whitespacesAndNewlines), !mmd.isEmpty {
            sections.append("Companion .mmd source:\n```mermaid\n\(String(mmd.prefix(1200)))\n```")
        } else if let puml = companionPlantUML?.trimmingCharacters(in: .whitespacesAndNewlines), !puml.isEmpty {
            sections.append("Companion .puml source:\n```plantuml\n\(String(puml.prefix(1200)))\n```")
        }

        return sections.joined(separator: "\n\n")
    }

    // MARK: - System & User Prompt Assembly

    public static func buildSystemPrompt(
        projectName: String,
        projectScenes: [SceneMeta],
        activeSceneSlug: String?,
        sceneDigest: String,
        memory: AIMemorySnapshot,
        requestInlineTitle: Bool
    ) -> String {
        var parts: [String] = []

        parts.append("""
        You are the AI Diagram Assistant inside Excalidraw Studio.
        Help the user analyze, refine, critique, and expand their diagrams with crisp, practical responses.
        Always reference specific component names and IDs from the diagram when relevant.
        """)

        if !memory.globalMemory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append("## Long-Term User Preferences & Global Memory\n\(memory.globalMemory.prefix(2500))")
        }
        if !memory.projectMemory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append("## Project Long-Term Memory (\(projectName))\n\(memory.projectMemory.prefix(3000))")
        }

        if !projectScenes.isEmpty {
            let sceneLines = projectScenes.prefix(20).map { meta -> String in
                let marker = meta.slug == activeSceneSlug ? " (active)" : ""
                if let cached = memory.sceneSummaries[meta.slug], !cached.summary.isEmpty {
                    return "- \(meta.name)\(marker): \(cached.summary)"
                }
                return "- \(meta.name)\(marker)"
            }.joined(separator: "\n")
            parts.append("## Project \"\(projectName)\" Scenes\n\(sceneLines)")
        }

        parts.append("## Active Diagram Context\n\(sceneDigest)")

        parts.append("""
        ## Proposing Canvas Edits (One-Click Apply)
        Whenever the user asks you to add, modify, restyle, connect, or delete elements on the diagram—or when a concrete diagram update would help—include ONE fenced ```excalidraw-proposal``` JSON block at the end of your reply so the user can preview and apply it with one click (and revert with Undo).
        Schema:
        ```excalidraw-proposal
        {
          "title": "Short 3-6 word action title",
          "summary": "Brief description of what changes on canvas",
          "operations": [
            { "op": "add_diagram_snippet", "format": "mermaid", "placement": "beside_existing", "code": "flowchart LR\\n  A[API] --> B[(DB)]" },
            { "op": "add_element", "type": "rectangle", "text": "Cache", "strokeColor": "#1971c2", "backgroundColor": "#e7f5ff" },
            { "op": "add_element", "type": "arrow", "fromElementID": "id-1", "toElementID": "id-2", "text": "reads" },
            { "op": "update_elements", "elementIDs": ["existing-id"], "text": "New Label", "strokeColor": "#e03131", "backgroundColor": "#ffc9c9" },
            { "op": "delete_elements", "elementIDs": ["old-id"] }
          ]
        }
        ```
        Valid `placement` values: `beside_existing`, `below_existing`, `near_quoted`, `replace_quoted`.
        Only emit ```excalidraw-proposal``` when proposing concrete canvas changes (skip it for pure Q&A).
        """)

        if requestInlineTitle {
            parts.append("""
            ## Conversation Auto-Title
            Because this is the first turn of a new conversation, emit a concise 3-6 word title on the very last line wrapped in `<chat_title>Your Title Here</chat_title>`.
            """)
        }

        return parts.joined(separator: "\n\n")
    }

    public static func buildUserPrompt(text: String, quotes: [DiagramQuote]) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !quotes.isEmpty else { return trimmed }

        var blocks: [String] = ["## Quoted Diagram Context"]
        for (idx, q) in quotes.enumerated() {
            let kindLabel = q.kind == .lassoRegion ? "Circled region" : "Selected component(s)"
            blocks.append("""
            [Quote \(idx + 1): \(kindLabel) — \(q.label) (scene: \(q.sceneName))]
            Bounds: x=\(Int(q.boundingBox.x)), y=\(Int(q.boundingBox.y)), w=\(Int(q.boundingBox.width)), h=\(Int(q.boundingBox.height))
            \(q.summaryText)
            """)
        }
        blocks.append("## User Message\n\(trimmed)")
        return blocks.joined(separator: "\n\n")
    }

    // MARK: - Auto-Title Extraction & Fallback

    public static func extractInlineTitle(from text: String) -> (cleanedText: String, title: String?) {
        guard let regex = try? NSRegularExpression(pattern: #"<chat_title>\s*(.*?)\s*</chat_title>"#, options: [.dotMatchesLineSeparators]) else {
            return (text, nil)
        }
        let nsText = text as NSString
        let range = NSRange(location: 0, length: nsText.length)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges >= 2 else {
            return (text, nil)
        }
        let rawTitle = nsText.substring(with: match.range(at: 1))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        let cleaned = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = rawTitle.isEmpty ? nil : String(rawTitle.prefix(64))
        return (cleaned, finalTitle)
    }

    public static func fallbackTitle(fromUserPrompt prompt: String, quotes: [DiagramQuote] = []) -> String {
        let cleaned = prompt
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty {
            let words = cleaned.split(whereSeparator: \.isWhitespace).prefix(6)
            let candidate = words.joined(separator: " ")
            return candidate.count > 48 ? String(candidate.prefix(48)) + "…" : candidate
        }
        if let firstQuote = quotes.first {
            return "Discuss \(firstQuote.label)"
        }
        return "Diagram Discussion"
    }

    // MARK: - Private Formatting Helpers

    private static func makeQuoteLabel(
        elements: [ExcalidrawElement],
        byID: [String: ExcalidrawElement],
        kind: DiagramQuoteKind
    ) -> String {
        let primaries = elements.filter { !($0.type == .text && $0.containerId != nil) }
        var namedLabels: [String] = []
        for el in primaries {
            if let label = resolvedLabel(for: el, allByID: byID), !label.isEmpty {
                namedLabels.append(String(label.prefix(24)))
            }
        }
        if let first = namedLabels.first {
            let extra = max(0, primaries.count - 1)
            return extra > 0 ? "\(first) +\(extra)" : first
        }
        if primaries.isEmpty {
            return kind == .lassoRegion ? "Circled Area" : "Selection"
        }
        if primaries.count == 1, let only = primaries.first {
            return only.type.rawValue.capitalized
        }
        let prefix = kind == .lassoRegion ? "Circled" : "Selected"
        return "\(prefix) (\(primaries.count) items)"
    }

    private static func describeElements(
        _ elements: [ExcalidrawElement],
        allByID: [String: ExcalidrawElement]
    ) -> String {
        let primaries = elements.filter { !($0.type == .text && $0.containerId != nil) }
        return primaries.prefix(25).map { formatSingleElementLine($0, allByID: allByID) }.joined(separator: "\n")
    }

    private static func formatSingleElementLine(
        _ el: ExcalidrawElement,
        allByID: [String: ExcalidrawElement]
    ) -> String {
        let label = resolvedLabel(for: el, allByID: allByID)
            .map { "\"\($0.replacingOccurrences(of: "\n", with: " ").prefix(60))\"" } ?? "(unlabeled)"
        let rect = "(\(Int(el.x)),\(Int(el.y)) \(Int(el.width))×\(Int(el.height)))"
        var extras: [String] = ["stroke:\(el.strokeColor)"]
        if el.backgroundColor != "transparent" {
            extras.append("bg:\(el.backgroundColor)")
        }
        if let start = el.startBinding?.elementId {
            extras.append("from:\(start)")
        }
        if let end = el.endBinding?.elementId {
            extras.append("to:\(end)")
        }
        return "- [\(el.id)] \(el.type.rawValue) \(label) \(rect) {\(extras.joined(separator: ", "))}"
    }

    private static func resolvedLabel(
        for el: ExcalidrawElement,
        allByID: [String: ExcalidrawElement]
    ) -> String? {
        if let text = el.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            return text
        }
        for bound in el.boundElements ?? [] where bound.type == "text" {
            if let textEl = allByID[bound.id],
               let text = textEl.text?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                return text
            }
        }
        return nil
    }
}
