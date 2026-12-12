import CoreGraphics
import ExcalidrawCore
import ExcalidrawSync
import Foundation

public struct ParsedAssistantResponse: Equatable, Sendable {
    public var displayText: String
    public var extractedTitle: String?
    public var proposals: [CanvasEditProposal]

    public init(displayText: String, extractedTitle: String? = nil, proposals: [CanvasEditProposal] = []) {
        self.displayText = displayText
        self.extractedTitle = extractedTitle
        self.proposals = proposals
    }
}

public struct ProposalApplyResult: Equatable, Sendable {
    public var addedElementIDs: [String]
    public var updatedElementIDs: [String]
    public var deletedElementIDs: [String]

    public var totalChangedCount: Int {
        addedElementIDs.count + updatedElementIDs.count + deletedElementIDs.count
    }

    public init(
        addedElementIDs: [String] = [],
        updatedElementIDs: [String] = [],
        deletedElementIDs: [String] = []
    ) {
        self.addedElementIDs = addedElementIDs
        self.updatedElementIDs = updatedElementIDs
        self.deletedElementIDs = deletedElementIDs
    }
}

/// Parses structured ```excalidraw-proposal``` (and fallback ```mermaid``` / ```plantuml```)
/// blocks from assistant output and applies them atomically to `SceneStore` in a single undo step.
public enum CanvasProposalEngine {

    // MARK: - Parse Assistant Output

    public static func parseAssistantResponse(_ rawText: String) -> ParsedAssistantResponse {
        let (withoutTitle, title) = DiagramContextBuilder.extractInlineTitle(from: rawText)
        var display = withoutTitle
        var proposals: [CanvasEditProposal] = []

        // 1. Parse explicit ```excalidraw-proposal ... ``` JSON blocks and remove raw JSON from prose.
        if let proposalRegex = try? NSRegularExpression(
            pattern: #"```excalidraw-proposal\s*\n([\s\S]*?)```"#,
            options: []
        ) {
            let ns = display as NSString
            let matches = proposalRegex.matches(in: display, options: [], range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                guard match.numberOfRanges >= 2 else { continue }
                let jsonBody = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                if let parsed = decodeFlexibleProposal(jsonBody) {
                    proposals.insert(parsed, at: 0)
                    display = (display as NSString).replacingCharacters(in: match.range, with: "")
                }
            }
        }

        // 2. Fallback: if no explicit proposal block exists, offer one-click Apply for any Mermaid/PlantUML diagram block.
        if proposals.isEmpty,
           let codeRegex = try? NSRegularExpression(
               pattern: #"```(mermaid|plantuml)\s*\n([\s\S]*?)```"#,
               options: [.caseInsensitive]
           ) {
            let ns = display as NSString
            let matches = codeRegex.matches(in: display, options: [], range: NSRange(location: 0, length: ns.length))
            for match in matches {
                guard match.numberOfRanges >= 3 else { continue }
                let lang = ns.substring(with: match.range(at: 1)).lowercased()
                let code = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !code.isEmpty else { continue }
                let format: DiagramCodeFormat = (lang == "plantuml") ? .plantuml : .mermaid
                // Only propose if it parses cleanly into at least 1 diagram element.
                if let preview = try? DiagramCodeBridge.codeToExcalidraw(code, format: format), !preview.elements.isEmpty {
                    let proposal = CanvasEditProposal(
                        title: "Add \(format == .mermaid ? "Mermaid" : "PlantUML") Diagram",
                        summary: "Adds \(preview.elements.count) elements beside existing canvas content",
                        operations: [.addDiagramSnippet(format: format, code: code, placement: .besideExisting)]
                    )
                    proposals.append(proposal)
                }
            }
        }

        let cleanedDisplay = display
            .replacingOccurrences(of: "\n\n\n+", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return ParsedAssistantResponse(
            displayText: cleanedDisplay,
            extractedTitle: title,
            proposals: proposals
        )
    }

    private static func decodeFlexibleProposal(_ jsonText: String) -> CanvasEditProposal? {
        guard let data = jsonText.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawOps = root["operations"] as? [[String: Any]],
              !rawOps.isEmpty else {
            return nil
        }

        var operations: [CanvasEditOperation] = []
        for raw in rawOps {
            let opName = ((raw["op"] as? String) ?? (raw["action"] as? String) ?? "")
                .lowercased()
                .replacingOccurrences(of: "-", with: "_")

            switch opName {
            case "add_diagram_snippet", "adddiagramsnippet", "diagram_snippet":
                guard let code = raw["code"] as? String,
                      !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                let formatStr = (raw["format"] as? String ?? "mermaid").lowercased()
                let format: DiagramCodeFormat = (formatStr == "plantuml" || formatStr == "puml") ? .plantuml : .mermaid
                let placementRaw = (raw["placement"] as? String ?? "beside_existing").lowercased()
                let placement = ProposalPlacement(rawValue: placementRaw) ?? .besideExisting
                operations.append(.addDiagramSnippet(format: format, code: code, placement: placement))

            case "add_element", "addelement":
                let elemType = (raw["type"] as? String ?? "rectangle").lowercased()
                let spec = AddElementSpec(
                    type: elemType,
                    text: raw["text"] as? String ?? raw["label"] as? String,
                    x: doubleValue(raw["x"]),
                    y: doubleValue(raw["y"]),
                    width: doubleValue(raw["width"]),
                    height: doubleValue(raw["height"]),
                    strokeColor: raw["strokeColor"] as? String ?? raw["stroke_color"] as? String,
                    backgroundColor: raw["backgroundColor"] as? String ?? raw["background_color"] as? String,
                    fillStyle: raw["fillStyle"] as? String ?? raw["fill_style"] as? String,
                    roughness: doubleValue(raw["roughness"]),
                    fromElementID: raw["fromElementID"] as? String ?? raw["from_element_id"] as? String,
                    toElementID: raw["toElementID"] as? String ?? raw["to_element_id"] as? String
                )
                operations.append(.addElement(spec))

            case "update_elements", "updateelements", "update_element":
                var ids = raw["elementIDs"] as? [String] ?? raw["element_ids"] as? [String] ?? []
                if ids.isEmpty, let single = raw["elementID"] as? String ?? raw["element_id"] as? String ?? raw["id"] as? String {
                    ids = [single]
                }
                guard !ids.isEmpty else { continue }
                operations.append(.updateElements(
                    elementIDs: ids,
                    text: raw["text"] as? String ?? raw["label"] as? String,
                    strokeColor: raw["strokeColor"] as? String ?? raw["stroke_color"] as? String,
                    backgroundColor: raw["backgroundColor"] as? String ?? raw["background_color"] as? String,
                    strokeWidth: doubleValue(raw["strokeWidth"] ?? raw["stroke_width"]),
                    roughness: doubleValue(raw["roughness"]),
                    opacity: doubleValue(raw["opacity"])
                ))

            case "delete_elements", "deleteelements", "delete_element":
                var ids = raw["elementIDs"] as? [String] ?? raw["element_ids"] as? [String] ?? []
                if ids.isEmpty, let single = raw["elementID"] as? String ?? raw["element_id"] as? String ?? raw["id"] as? String {
                    ids = [single]
                }
                guard !ids.isEmpty else { continue }
                operations.append(.deleteElements(elementIDs: ids))

            default:
                continue
            }
        }

        guard !operations.isEmpty else { return nil }
        let title = (root["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = (root["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return CanvasEditProposal(
            title: (title?.isEmpty == false) ? title! : "Proposed Canvas Edit",
            summary: (summary?.isEmpty == false) ? summary! : defaultSummary(for: operations),
            operations: operations
        )
    }

    private static func defaultSummary(for ops: [CanvasEditOperation]) -> String {
        var added = 0
        var updated = 0
        var deleted = 0
        var snippets = 0
        for op in ops {
            switch op {
            case .addDiagramSnippet: snippets += 1
            case .addElement: added += 1
            case .updateElements(let ids, _, _, _, _, _, _): updated += ids.count
            case .deleteElements(let ids): deleted += ids.count
            }
        }
        var chunks: [String] = []
        if snippets > 0 { chunks.append("+\(snippets) diagram block\(snippets == 1 ? "" : "s")") }
        if added > 0 { chunks.append("+\(added) element\(added == 1 ? "" : "s")") }
        if updated > 0 { chunks.append("~\(updated) updated") }
        if deleted > 0 { chunks.append("-\(deleted) removed") }
        return chunks.joined(separator: " · ")
    }

    private static func doubleValue(_ raw: Any?) -> Double? {
        if let d = raw as? Double { return d }
        if let i = raw as? Int { return Double(i) }
        if let n = raw as? NSNumber { return n.doubleValue }
        return nil
    }

    // MARK: - Atomic Single-Undo-Step Application

    @MainActor
    public static func applyProposal(
        _ proposal: CanvasEditProposal,
        to sceneStore: SceneStore,
        quotedBounds: CGRect? = nil,
        quotedElementIDs: Set<String> = []
    ) throws -> ProposalApplyResult {
        var addedIDs: [String] = []
        var updatedIDs: [String] = []
        var deletedIDs: [String] = []
        var caughtError: Error?

        sceneStore.applyAtomicDocumentMutation { doc in
            let nextAnchorX: Double = {
                if let q = quotedBounds, !q.isEmpty { return Double(q.maxX) + 64.0 }
                if let existing = ElementGeometry.sceneBounds(of: doc.activeElements) {
                    return Double(existing.maxX) + 80.0
                }
                return 120.0
            }()
            var nextAnchorY: Double = {
                if let q = quotedBounds, !q.isEmpty { return Double(q.minY) }
                if let existing = ElementGeometry.sceneBounds(of: doc.activeElements) {
                    return Double(existing.minY)
                }
                return 120.0
            }()

            for op in proposal.operations {
                switch op {
                case .addDiagramSnippet(let format, let code, let placement):
                    do {
                        var generated = try DiagramCodeBridge.codeToExcalidraw(code, format: format).elements
                        guard !generated.isEmpty else { continue }

                        if placement == .replaceQuoted && !quotedElementIDs.isEmpty {
                            markDeleted(ids: quotedElementIDs, in: &doc, deletedAccumulator: &deletedIDs)
                        }

                        if let genBounds = ElementGeometry.sceneBounds(of: generated) {
                            let targetOrigin = resolveSnippetOrigin(
                                placement: placement,
                                doc: doc,
                                quotedBounds: quotedBounds,
                                fallbackX: nextAnchorX,
                                fallbackY: nextAnchorY
                            )
                            let dx = targetOrigin.x - Double(genBounds.minX)
                            let dy = targetOrigin.y - Double(genBounds.minY)
                            for i in generated.indices {
                                generated[i].x += dx
                                generated[i].y += dy
                            }
                            nextAnchorY = targetOrigin.y + Double(genBounds.height) + 60.0
                        }

                        doc.elements.append(contentsOf: generated)
                        addedIDs.append(contentsOf: generated.map(\.id))
                    } catch {
                        caughtError = error
                    }

                case .addElement(let spec):
                    let created = materializeElement(
                        spec: spec,
                        in: &doc,
                        fallbackX: nextAnchorX,
                        fallbackY: nextAnchorY
                    )
                    if !created.isEmpty {
                        doc.elements.append(contentsOf: created)
                        addedIDs.append(contentsOf: created.map(\.id))
                        if let box = ElementGeometry.sceneBounds(of: created) {
                            nextAnchorY = Double(box.maxY) + 32.0
                        }
                    }

                case .updateElements(let elementIDs, let text, let strokeColor, let backgroundColor, let strokeWidth, let roughness, let opacity):
                    let idSet = Set(elementIDs)
                    for idx in doc.elements.indices where !doc.elements[idx].isDeleted && idSet.contains(doc.elements[idx].id) {
                        if let strokeColor { doc.elements[idx].strokeColor = strokeColor }
                        if let backgroundColor { doc.elements[idx].backgroundColor = backgroundColor }
                        if let strokeWidth { doc.elements[idx].strokeWidth = strokeWidth }
                        if let roughness { doc.elements[idx].roughness = roughness }
                        if let opacity { doc.elements[idx].opacity = opacity }
                        doc.elements[idx].version &+= 1
                        doc.elements[idx].versionNonce = Int.random(in: 1...Int.max)
                        updatedIDs.append(doc.elements[idx].id)

                        if let newText = text {
                            updateElementText(elementIndex: idx, newText: newText, in: &doc, addedIDs: &addedIDs)
                        }
                    }

                case .deleteElements(let elementIDs):
                    markDeleted(ids: Set(elementIDs), in: &doc, deletedAccumulator: &deletedIDs)
                }
            }
        }

        if let caughtError, addedIDs.isEmpty && updatedIDs.isEmpty && deletedIDs.isEmpty {
            throw caughtError
        }

        if !addedIDs.isEmpty {
            sceneStore.selectedElementIDs = Set(addedIDs)
        } else if !updatedIDs.isEmpty {
            sceneStore.selectedElementIDs = Set(updatedIDs)
        }

        return ProposalApplyResult(
            addedElementIDs: addedIDs,
            updatedElementIDs: updatedIDs,
            deletedElementIDs: deletedIDs
        )
    }

    // MARK: - Private Materialization Helpers

    private static func resolveSnippetOrigin(
        placement: ProposalPlacement,
        doc: ExcalidrawDocument,
        quotedBounds: CGRect?,
        fallbackX: Double,
        fallbackY: Double
    ) -> (x: Double, y: Double) {
        let existing = ElementGeometry.sceneBounds(of: doc.activeElements)
        switch placement {
        case .replaceQuoted:
            if let q = quotedBounds, !q.isEmpty {
                return (Double(q.minX), Double(q.minY))
            }
            return (fallbackX, fallbackY)
        case .nearQuoted:
            if let q = quotedBounds, !q.isEmpty {
                return (Double(q.maxX) + 64.0, Double(q.minY))
            }
            return (fallbackX, fallbackY)
        case .belowExisting:
            if let existing {
                return (Double(existing.minX), Double(existing.maxY) + 80.0)
            }
            return (120.0, 120.0)
        case .besideExisting:
            if let existing {
                return (Double(existing.maxX) + 80.0, Double(existing.minY))
            }
            return (120.0, 120.0)
        }
    }

    private static func materializeElement(
        spec: AddElementSpec,
        in doc: inout ExcalidrawDocument,
        fallbackX: Double,
        fallbackY: Double
    ) -> [ExcalidrawElement] {
        let x = spec.x ?? fallbackX
        let y = spec.y ?? fallbackY
        let stroke = spec.strokeColor ?? "#1e1e1e"
        let bg = spec.backgroundColor ?? "transparent"
        let fill = spec.fillStyle ?? FillStyle.solid.rawValue
        let rough = spec.roughness ?? 1.0

        switch spec.type {
        case "text":
            let content = spec.text ?? "Note"
            let el = ExcalidrawElement.makeText(
                text: content,
                x: x,
                y: y,
                strokeColor: stroke,
                fontSize: 20
            )
            return [el]

        case "arrow", "line":
            let startPt: CGPoint
            let endPt: CGPoint
            var startBinding: ElementBinding?
            var endBinding: ElementBinding?

            if let fromID = spec.fromElementID,
               let fromEl = doc.element(withID: fromID), !fromEl.isDeleted,
               let toID = spec.toElementID,
               let toEl = doc.element(withID: toID), !toEl.isDeleted {
                let fromBox = ElementGeometry.boundingBox(of: fromEl)
                let toBox = ElementGeometry.boundingBox(of: toEl)
                startPt = CGPoint(x: fromBox.midX, y: fromBox.midY)
                endPt = CGPoint(x: toBox.midX, y: toBox.midY)
                startBinding = ElementBinding(elementId: fromID, focus: 0, gap: 6)
                endBinding = ElementBinding(elementId: toID, focus: 0, gap: 6)
            } else {
                startPt = CGPoint(x: x, y: y)
                endPt = CGPoint(x: x + (spec.width ?? 160), y: y + (spec.height ?? 0))
            }

            let dx = Double(endPt.x - startPt.x)
            let dy = Double(endPt.y - startPt.y)
            let linearID = UUID().uuidString
            var linear: ExcalidrawElement
            if spec.type == "line" {
                linear = ExcalidrawElement.makeLine(
                    id: linearID,
                    x: Double(startPt.x),
                    y: Double(startPt.y),
                    points: [[0, 0], [dx, dy]],
                    strokeColor: stroke,
                    roughness: rough
                )
            } else {
                linear = ExcalidrawElement.makeArrow(
                    id: linearID,
                    x: Double(startPt.x),
                    y: Double(startPt.y),
                    points: [[0, 0], [dx, dy]],
                    strokeColor: stroke,
                    roughness: rough,
                    startBinding: startBinding,
                    endBinding: endBinding
                )
            }

            if let fromID = spec.fromElementID, let fIdx = doc.elements.firstIndex(where: { $0.id == fromID }) {
                var bound = doc.elements[fIdx].boundElements ?? []
                bound.append(BoundElement(id: linearID, type: "arrow"))
                doc.elements[fIdx].boundElements = bound
            }
            if let toID = spec.toElementID, let tIdx = doc.elements.firstIndex(where: { $0.id == toID }) {
                var bound = doc.elements[tIdx].boundElements ?? []
                bound.append(BoundElement(id: linearID, type: "arrow"))
                doc.elements[tIdx].boundElements = bound
            }

            if let label = spec.text?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                let textID = UUID().uuidString
                let midX = Double(startPt.x) + dx * 0.5
                let midY = Double(startPt.y) + dy * 0.5
                var textEl = ExcalidrawElement.makeText(
                    id: textID,
                    text: label,
                    x: midX - 40,
                    y: midY - 12,
                    strokeColor: stroke,
                    fontSize: 16,
                    textAlign: TextAlign.center.rawValue,
                    verticalAlign: VerticalAlign.middle.rawValue,
                    containerId: linearID
                )
                textEl.x = midX - textEl.width * 0.5
                textEl.y = midY - textEl.height * 0.5
                linear.boundElements = [BoundElement(id: textID, type: "text")]
                return [linear, textEl]
            }
            return [linear]

        default:
            let w = max(60, spec.width ?? 180)
            let h = max(44, spec.height ?? 84)
            let shapeID = UUID().uuidString
            var shape: ExcalidrawElement
            switch spec.type {
            case "diamond":
                shape = ExcalidrawElement.makeDiamond(
                    id: shapeID, x: x, y: y, width: w, height: h,
                    strokeColor: stroke, backgroundColor: bg, fillStyle: fill, roughness: rough
                )
            case "ellipse", "circle":
                shape = ExcalidrawElement.makeEllipse(
                    id: shapeID, x: x, y: y, width: w, height: h,
                    strokeColor: stroke, backgroundColor: bg, fillStyle: fill, roughness: rough
                )
            default:
                shape = ExcalidrawElement.makeRectangle(
                    id: shapeID, x: x, y: y, width: w, height: h,
                    strokeColor: stroke, backgroundColor: bg, fillStyle: fill, roughness: rough
                )
            }

            if let label = spec.text?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                let textID = UUID().uuidString
                var textEl = ExcalidrawElement.makeText(
                    id: textID,
                    text: label,
                    x: x + 12,
                    y: y + 12,
                    strokeColor: stroke,
                    fontSize: 18,
                    textAlign: TextAlign.center.rawValue,
                    verticalAlign: VerticalAlign.middle.rawValue,
                    containerId: shapeID
                )
                textEl.x = x + (w - textEl.width) * 0.5
                textEl.y = y + (h - textEl.height) * 0.5
                shape.boundElements = [BoundElement(id: textID, type: "text")]
                return [shape, textEl]
            }
            return [shape]
        }
    }

    private static func updateElementText(
        elementIndex idx: Int,
        newText: String,
        in doc: inout ExcalidrawDocument,
        addedIDs: inout [String]
    ) {
        if doc.elements[idx].type == .text {
            doc.elements[idx].text = newText
            doc.elements[idx].originalText = newText
            return
        }
        // Update existing bound text element if present.
        if let boundTextRef = doc.elements[idx].boundElements?.first(where: { $0.type == "text" }),
           let tIdx = doc.elements.firstIndex(where: { $0.id == boundTextRef.id && !$0.isDeleted }) {
            doc.elements[tIdx].text = newText
            doc.elements[tIdx].originalText = newText
            doc.elements[tIdx].version &+= 1
            doc.elements[tIdx].versionNonce = Int.random(in: 1...Int.max)
            return
        }
        // Otherwise create and bind a new centered text element on the shape.
        let container = doc.elements[idx]
        let textID = UUID().uuidString
        var textEl = ExcalidrawElement.makeText(
            id: textID,
            text: newText,
            x: container.x,
            y: container.y,
            strokeColor: container.strokeColor,
            fontSize: 18,
            textAlign: TextAlign.center.rawValue,
            verticalAlign: VerticalAlign.middle.rawValue,
            containerId: container.id
        )
        textEl.x = container.x + (container.width - textEl.width) * 0.5
        textEl.y = container.y + (container.height - textEl.height) * 0.5
        var bound = doc.elements[idx].boundElements ?? []
        bound.append(BoundElement(id: textID, type: "text"))
        doc.elements[idx].boundElements = bound
        doc.elements.append(textEl)
        addedIDs.append(textID)
    }

    private static func markDeleted(
        ids: Set<String>,
        in doc: inout ExcalidrawDocument,
        deletedAccumulator: inout [String]
    ) {
        var expanded = ids
        for el in doc.elements where !el.isDeleted && ids.contains(el.id) {
            for bound in el.boundElements ?? [] where bound.type == "text" {
                expanded.insert(bound.id)
            }
        }
        for idx in doc.elements.indices where !doc.elements[idx].isDeleted && expanded.contains(doc.elements[idx].id) {
            doc.elements[idx].isDeleted = true
            doc.elements[idx].version &+= 1
            doc.elements[idx].versionNonce = Int.random(in: 1...Int.max)
            deletedAccumulator.append(doc.elements[idx].id)
        }
    }
}
