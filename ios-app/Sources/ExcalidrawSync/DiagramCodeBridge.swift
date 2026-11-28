import Foundation
import CoreGraphics
import ExcalidrawCore

// MARK: - Diagram AST Models

public enum DiagramCodeFormat: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case mermaid
    case plantuml
}

public enum DiagramFlowDirection: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case td = "TD"
    case tb = "TB"
    case lr = "LR"
    case bt = "BT"
    case rl = "RL"

    public var isVertical: Bool {
        self == .td || self == .tb || self == .bt
    }

    public var isReversed: Bool {
        self == .bt || self == .rl
    }
}

public enum DiagramNodeShape: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case rectangle
    case rounded
    case diamond
    case ellipse
    case database
    case subroutine
}

public enum DiagramEdgeStyle: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case solid
    case dashed
    case dotted
    case thick
}

public struct DiagramSubgraph: Equatable, Hashable, Sendable {
    public var id: String
    public var label: String

    public init(id: String, label: String) {
        self.id = id
        self.label = label
    }
}

public struct DiagramFlowNode: Equatable, Hashable, Sendable {
    public var id: String
    public var label: String
    public var shape: DiagramNodeShape
    public var subgraphId: String?
    public var backgroundColor: String?
    public var strokeColor: String?

    public init(
        id: String,
        label: String,
        shape: DiagramNodeShape = .rectangle,
        subgraphId: String? = nil,
        backgroundColor: String? = nil,
        strokeColor: String? = nil
    ) {
        self.id = id
        self.label = label
        self.shape = shape
        self.subgraphId = subgraphId
        self.backgroundColor = backgroundColor
        self.strokeColor = strokeColor
    }
}

public struct DiagramFlowEdge: Equatable, Hashable, Sendable {
    public var from: String
    public var to: String
    public var label: String?
    public var style: DiagramEdgeStyle
    public var bidirectional: Bool
    public var undirected: Bool

    public init(
        from: String,
        to: String,
        label: String? = nil,
        style: DiagramEdgeStyle = .solid,
        bidirectional: Bool = false,
        undirected: Bool = false
    ) {
        self.from = from
        self.to = to
        self.label = label
        self.style = style
        self.bidirectional = bidirectional
        self.undirected = undirected
    }
}

public struct DiagramFlowGraph: Equatable, Sendable {
    public var direction: DiagramFlowDirection
    public var subgraphs: [DiagramSubgraph]
    public var nodes: [DiagramFlowNode]
    public var edges: [DiagramFlowEdge]

    public init(
        direction: DiagramFlowDirection = .lr,
        subgraphs: [DiagramSubgraph] = [],
        nodes: [DiagramFlowNode] = [],
        edges: [DiagramFlowEdge] = []
    ) {
        self.direction = direction
        self.subgraphs = subgraphs
        self.nodes = nodes
        self.edges = edges
    }
}

public struct DiagramSequenceParticipant: Equatable, Hashable, Sendable {
    public var id: String
    public var label: String
    public var isActor: Bool

    public init(id: String, label: String, isActor: Bool = false) {
        self.id = id
        self.label = label
        self.isActor = isActor
    }
}

public struct DiagramSequenceMessage: Equatable, Hashable, Sendable {
    public var from: String
    public var to: String
    public var label: String
    public var isDashed: Bool

    public init(from: String, to: String, label: String, isDashed: Bool = false) {
        self.from = from
        self.to = to
        self.label = label
        self.isDashed = isDashed
    }
}

public struct DiagramSequenceModel: Equatable, Sendable {
    public var participants: [DiagramSequenceParticipant]
    public var messages: [DiagramSequenceMessage]

    public init(
        participants: [DiagramSequenceParticipant] = [],
        messages: [DiagramSequenceMessage] = []
    ) {
        self.participants = participants
        self.messages = messages
    }
}

public enum DiagramModel: Equatable, Sendable {
    case flowchart(DiagramFlowGraph)
    case sequence(DiagramSequenceModel)
}

public struct DiagramConversionResult: Equatable, Sendable {
    public var model: DiagramModel
    public var elements: [ExcalidrawElement]
    public var mermaid: String
    public var plantuml: String

    public init(
        model: DiagramModel,
        elements: [ExcalidrawElement],
        mermaid: String,
        plantuml: String
    ) {
        self.model = model
        self.elements = elements
        self.mermaid = mermaid
        self.plantuml = plantuml
    }
}

public enum DiagramBridgeError: Error, LocalizedError, Equatable, Sendable {
    case emptyInput(DiagramCodeFormat)
    case unsupportedDiagram(String)
    case parseError(line: Int, message: String)
    case noElements(DiagramCodeFormat)

    public var errorDescription: String? {
        switch self {
        case .emptyInput(let fmt):
            return "\(fmt == .mermaid ? "Mermaid" : "PlantUML") input is empty"
        case .unsupportedDiagram(let msg):
            return msg
        case .parseError(let line, let message):
            return line > 0 ? "Parse error on line \(line): \(message)" : "Parse error: \(message)"
        case .noElements(let fmt):
            return "\(fmt == .mermaid ? "Mermaid" : "PlantUML") diagram contains no elements"
        }
    }
}

// MARK: - DiagramCodeBridge

/// 100% native offline bidirectional Mermaid & PlantUML parser, serializer, and layered
/// auto-layout engine producing native `ExcalidrawElement` arrays without WebKit.
public enum DiagramCodeBridge {
    private static let mermaidReserved: Set<String> = [
        "end", "subgraph", "graph", "flowchart", "style",
        "class", "classdef", "click", "direction", "linkstyle"
    ]

    private static let graphElementTypes: Set<ElementType> = [
        .rectangle, .ellipse, .diamond, .arrow, .line, .text, .frame
    ]

    // MARK: - High-Level Convenience API

    public static func mermaidToExcalidraw(
        _ code: String,
        existingElements: [ExcalidrawElement] = []
    ) throws -> DiagramConversionResult {
        let model = try parseMermaid(code)
        let elements = buildElements(from: model, existingElements: existingElements)
        return DiagramConversionResult(
            model: model,
            elements: elements,
            mermaid: serializeMermaid(model),
            plantuml: serializePlantUML(model)
        )
    }

    public static func plantUMLToExcalidraw(
        _ code: String,
        existingElements: [ExcalidrawElement] = []
    ) throws -> DiagramConversionResult {
        let model = try parsePlantUML(code)
        let elements = buildElements(from: model, existingElements: existingElements)
        return DiagramConversionResult(
            model: model,
            elements: elements,
            mermaid: serializeMermaid(model),
            plantuml: serializePlantUML(model)
        )
    }

    public static func codeToExcalidraw(
        _ code: String,
        format: DiagramCodeFormat,
        existingElements: [ExcalidrawElement] = []
    ) throws -> DiagramConversionResult {
        switch format {
        case .mermaid:
            return try mermaidToExcalidraw(code, existingElements: existingElements)
        case .plantuml:
            return try plantUMLToExcalidraw(code, existingElements: existingElements)
        }
    }

    public static func excalidrawToMermaid(_ elements: [ExcalidrawElement]) -> String {
        serializeMermaid(extractModel(from: elements))
    }

    public static func excalidrawToPlantUML(_ elements: [ExcalidrawElement]) -> String {
        serializePlantUML(extractModel(from: elements))
    }

    public static func excalidrawToCode(
        _ elements: [ExcalidrawElement],
        format: DiagramCodeFormat
    ) -> String {
        switch format {
        case .mermaid:
            return excalidrawToMermaid(elements)
        case .plantuml:
            return excalidrawToPlantUML(elements)
        }
    }

    // MARK: - Identifier & Color Utilities

    public static func sanitizeIdentifier(
        _ raw: String,
        used: inout Set<String>,
        fallbackPrefix: String = "Node"
    ) -> String {
        let base = sanitizeIdentifier(raw, fallbackPrefix: fallbackPrefix)
        var candidate = base
        var suffix = 2
        while used.contains(candidate) {
            candidate = "\(base)_\(suffix)"
            suffix += 1
        }
        used.insert(candidate)
        return candidate
    }

    public static func sanitizeIdentifier(
        _ raw: String,
        fallbackPrefix: String = "Node"
    ) -> String {
        var clean = ""
        var prevUnderscore = false
        for scalar in raw.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars {
            let v = scalar.value
            let isAllowed = (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || (v >= 0x30 && v <= 0x39)
                || v == 0x5F
            if isAllowed {
                if v == 0x5F {
                    if !prevUnderscore && !clean.isEmpty {
                        clean.append("_")
                        prevUnderscore = true
                    }
                } else {
                    clean.unicodeScalars.append(scalar)
                    prevUnderscore = false
                }
            } else if !prevUnderscore && !clean.isEmpty {
                clean.append("_")
                prevUnderscore = true
            }
        }
        while clean.hasSuffix("_") { clean.removeLast() }
        if clean.isEmpty {
            clean = fallbackPrefix
        }
        if let first = clean.unicodeScalars.first {
            let isLetter = (first.value >= 0x41 && first.value <= 0x5A)
                || (first.value >= 0x61 && first.value <= 0x7A)
            if !isLetter {
                clean = "\(fallbackPrefix)_\(clean)"
            }
        }
        if clean.count > 28 {
            clean = String(clean.prefix(28))
            while clean.hasSuffix("_") { clean.removeLast() }
        }
        if mermaidReserved.contains(clean.lowercased()) {
            clean = "\(clean)_node"
        }
        return clean
    }

    private static func isCustomHexColor(_ color: String?) -> Bool {
        guard let raw = color?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              raw.hasPrefix("#") else {
            return false
        }
        let hex = raw.dropFirst()
        guard (3...8).contains(hex.count),
              hex.allSatisfy({ $0.isHexDigit }) else {
            return false
        }
        return raw != "#ffffff" && raw != "#fff" && raw != "#000000" && raw != "transparent"
    }

    private static func isCustomStrokeColor(_ color: String?) -> Bool {
        guard let raw = color?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              raw.hasPrefix("#") else {
            return false
        }
        let hex = raw.dropFirst()
        guard (3...8).contains(hex.count),
              hex.allSatisfy({ $0.isHexDigit }) else {
            return false
        }
        return raw != "#1e1e1e" && raw != "#000000" && raw != "#000" && raw != "transparent"
    }

    // MARK: - Mermaid Parser

    public static func parseMermaid(_ code: String) throws -> DiagramModel {
        let normalized = code.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DiagramBridgeError.emptyInput(.mermaid)
        }

        let lines = normalized.components(separatedBy: "\n")
        var headerLineIndex: Int?
        var headerText = ""

        for (idx, rawLine) in lines.enumerated() {
            let line = stripMermaidComment(rawLine).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            headerLineIndex = idx
            headerText = line
            break
        }

        guard let startIdx = headerLineIndex else {
            throw DiagramBridgeError.emptyInput(.mermaid)
        }

        let lowerHeader = headerText.lowercased()
        if lowerHeader == "sequencediagram" || lowerHeader.hasPrefix("sequencediagram ") {
            return try parseMermaidSequence(lines: lines, startIndex: startIdx + 1)
        }

        if let flowHeader = matchRegex(
            #"^(?:flowchart|graph)\s+(TD|TB|LR|BT|RL)\b"#,
            in: headerText,
            caseInsensitive: true
        ) {
            let dirToken = flowHeader[1].uppercased()
            let direction = DiagramFlowDirection(rawValue: dirToken) ?? .td
            return try parseMermaidFlowchart(lines: lines, startIndex: startIdx + 1, direction: direction)
        }

        if lowerHeader == "flowchart" || lowerHeader == "graph" {
            return try parseMermaidFlowchart(lines: lines, startIndex: startIdx + 1, direction: .td)
        }

        throw DiagramBridgeError.unsupportedDiagram(
            "Unsupported Mermaid header '\(headerText)'. Expected 'flowchart LR/TB/TD/RL/BT', 'graph ...', or 'sequenceDiagram'."
        )
    }

    private static func stripMermaidComment(_ line: String) -> String {
        guard let range = line.range(of: "%%") else { return line }
        return String(line[..<range.lowerBound])
    }

    private static func decodeMermaidLabel(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("\"") && text.hasSuffix("\"") && text.count >= 2 {
            text = String(text.dropFirst().dropLast())
        }
        return text
            .replacingOccurrences(of: "<br/>", with: "\n")
            .replacingOccurrences(of: "<br />", with: "\n")
            .replacingOccurrences(of: "<br>", with: "\n")
            .trimmingCharacters(in: .whitespaces)
    }

    private static func parseMermaidSequence(
        lines: [String],
        startIndex: Int
    ) throws -> DiagramModel {
        var participantOrder: [String] = []
        var participantMap: [String: DiagramSequenceParticipant] = [:]
        var messages: [DiagramSequenceMessage] = []
        var blockDepth = 0

        func ensureParticipant(_ rawId: String, label: String? = nil, isActor: Bool = false) -> String {
            let id = sanitizeIdentifier(rawId, fallbackPrefix: "P")
            if var existing = participantMap[id] {
                if let label, !label.isEmpty, existing.label == existing.id {
                    existing.label = label
                }
                if isActor {
                    existing.isActor = true
                }
                participantMap[id] = existing
                return id
            }
            participantOrder.append(id)
            participantMap[id] = DiagramSequenceParticipant(
                id: id,
                label: (label?.isEmpty == false ? label! : rawId.trimmingCharacters(in: .whitespaces)),
                isActor: isActor
            )
            return id
        }

        for idx in startIndex..<lines.count {
            let lineNum = idx + 1
            let line = stripMermaidComment(lines[idx]).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            let lower = line.lowercased()
            if lower == "autonumber"
                || lower.hasPrefix("note ")
                || lower.hasPrefix("activate ")
                || lower.hasPrefix("deactivate ")
                || lower.hasPrefix("title ") {
                continue
            }
            if lower.hasPrefix("loop ") || lower.hasPrefix("alt ") || lower.hasPrefix("opt ") || lower.hasPrefix("par ") || lower.hasPrefix("rect ") {
                blockDepth += 1
                continue
            }
            if lower.hasPrefix("else") || lower.hasPrefix("and ") {
                continue
            }
            if lower == "end" {
                if blockDepth > 0 {
                    blockDepth -= 1
                    continue
                }
                throw DiagramBridgeError.parseError(line: lineNum, message: "unexpected 'end'")
            }

            // participant / actor declaration
            if let decl = matchRegex(
                #"^(participant|actor)\s+([A-Za-z0-9_.-]+)(?:\s+as\s+(.+))?$"#,
                in: line,
                caseInsensitive: true
            ) {
                let isActor = decl[1].lowercased() == "actor"
                let rawId = decl[2]
                let label = decl.count > 3 && !decl[3].isEmpty ? decodeMermaidLabel(decl[3]) : rawId
                _ = ensureParticipant(rawId, label: label, isActor: isActor)
                continue
            }

            // Sequence message: A->>B: label, A-->>B: label, A->B: label, A-->B: label, A-xB: label, A--)B: label
            if let msg = matchRegex(
                #"^([A-Za-z0-9_]+(?:[.-][A-Za-z0-9_]+)*)\s*(-->>|->>|-->|->|--x|-x|--\)|-\))\s*([+-]?)([A-Za-z0-9_]+(?:[.-][A-Za-z0-9_]+)*)\s*:\s*(.*)$"#,
                in: line,
                caseInsensitive: false
            ) {
                let fromId = ensureParticipant(msg[1])
                let arrow = msg[2]
                let toId = ensureParticipant(msg[4])
                let label = decodeMermaidLabel(msg[5])
                let isDashed = arrow.hasPrefix("--")
                messages.append(
                    DiagramSequenceMessage(
                        from: fromId,
                        to: toId,
                        label: label.isEmpty ? "message" : label,
                        isDashed: isDashed
                    )
                )
                continue
            }

            throw DiagramBridgeError.parseError(line: lineNum, message: "unrecognized sequence syntax '\(line)'")
        }

        let participants = participantOrder.compactMap { participantMap[$0] }
        guard !participants.isEmpty else {
            throw DiagramBridgeError.noElements(.mermaid)
        }
        return .sequence(DiagramSequenceModel(participants: participants, messages: messages))
    }

    private struct ParsedMermaidNodeToken {
        let id: String
        let label: String?
        let shape: DiagramNodeShape?
    }

    private struct ParsedMermaidArrow {
        let style: DiagramEdgeStyle
        let bidirectional: Bool
        let undirected: Bool
        let label: String?
        let endIndex: String.Index
    }

    private static func parseMermaidFlowchart(
        lines: [String],
        startIndex: Int,
        direction: DiagramFlowDirection
    ) throws -> DiagramModel {
        var subgraphs: [DiagramSubgraph] = []
        var subgraphStack: [String] = []
        var nodeOrder: [String] = []
        var nodeMap: [String: DiagramFlowNode] = [:]
        var edges: [DiagramFlowEdge] = []

        func ensureNode(
            _ rawId: String,
            label: String? = nil,
            shape: DiagramNodeShape? = nil,
            subgraphId: String? = nil,
            bgColor: String? = nil,
            strokeColor: String? = nil
        ) -> String {
            let id = sanitizeIdentifier(rawId, fallbackPrefix: "N")
            if var existing = nodeMap[id] {
                if let label, !label.isEmpty, existing.label == existing.id {
                    existing.label = label
                }
                if let shape, (existing.shape == .rectangle || shape != .rectangle) {
                    existing.shape = shape
                }
                if let subgraphId, existing.subgraphId == nil {
                    existing.subgraphId = subgraphId
                }
                if let bgColor {
                    existing.backgroundColor = bgColor
                }
                if let strokeColor {
                    existing.strokeColor = strokeColor
                }
                nodeMap[id] = existing
                return id
            }
            nodeOrder.append(id)
            nodeMap[id] = DiagramFlowNode(
                id: id,
                label: (label?.isEmpty == false ? label! : rawId),
                shape: shape ?? .rectangle,
                subgraphId: subgraphId,
                backgroundColor: bgColor,
                strokeColor: strokeColor
            )
            return id
        }

        for idx in startIndex..<lines.count {
            let lineNum = idx + 1
            let rawLine = stripMermaidComment(lines[idx]).trimmingCharacters(in: .whitespaces)
            if rawLine.isEmpty { continue }

            // Split semicolon-separated statements on a single line outside quotes
            let statements = splitStatementsOutsideQuotes(rawLine, separator: ";")
            for stmt in statements {
                let line = stmt.trimmingCharacters(in: .whitespaces)
                if line.isEmpty { continue }

                let lower = line.lowercased()
                if lower.hasPrefix("classdef ") || lower.hasPrefix("class ")
                    || lower.hasPrefix("click ") || lower.hasPrefix("linkstyle ")
                    || lower.hasPrefix("direction ") {
                    continue
                }

                // Style directive: `style NodeId fill:#e7f5ff,stroke:#1971c2`
                if let styleMatch = matchRegex(
                    #"^style\s+([A-Za-z][A-Za-z0-9_]*)\s+(.+)$"#,
                    in: line,
                    caseInsensitive: true
                ) {
                    let targetId = sanitizeIdentifier(styleMatch[1], fallbackPrefix: "N")
                    var bg: String?
                    var stroke: String?
                    for prop in styleMatch[2].components(separatedBy: ",") {
                        let parts = prop.split(separator: ":", maxSplits: 1).map {
                            $0.trimmingCharacters(in: .whitespaces)
                        }
                        if parts.count == 2 {
                            if parts[0].lowercased() == "fill", isCustomHexColor(parts[1]) {
                                bg = parts[1]
                            } else if parts[0].lowercased() == "stroke", isCustomStrokeColor(parts[1]) {
                                stroke = parts[1]
                            }
                        }
                    }
                    if var node = nodeMap[targetId] {
                        if let bg { node.backgroundColor = bg }
                        if let stroke { node.strokeColor = stroke }
                        nodeMap[targetId] = node
                    }
                    continue
                }

                // Subgraph start
                if lower.hasPrefix("subgraph ") || lower == "subgraph" {
                    let rest = line.dropFirst("subgraph".count).trimmingCharacters(in: .whitespaces)
                    let sgId: String
                    let sgLabel: String
                    if let m = matchRegex(#"^([A-Za-z0-9_.-]+)\s*\[\s*(?:"([^"]*)"|([^\]]+))\s*\]$"#, in: rest) {
                        sgId = sanitizeIdentifier(m[1], fallbackPrefix: "sg")
                        sgLabel = decodeMermaidLabel(!m[2].isEmpty ? m[2] : m[3])
                    } else if rest.hasPrefix("\"") && rest.hasSuffix("\"") && rest.count >= 2 {
                        sgLabel = decodeMermaidLabel(rest)
                        sgId = sanitizeIdentifier(sgLabel, fallbackPrefix: "sg")
                    } else if !rest.isEmpty {
                        sgId = sanitizeIdentifier(rest, fallbackPrefix: "sg")
                        sgLabel = decodeMermaidLabel(rest)
                    } else {
                        sgId = "sg_\(subgraphs.count + 1)"
                        sgLabel = "Group \(subgraphs.count + 1)"
                    }
                    if !subgraphs.contains(where: { $0.id == sgId }) {
                        subgraphs.append(DiagramSubgraph(id: sgId, label: sgLabel))
                    }
                    subgraphStack.append(sgId)
                    continue
                }

                // Subgraph end
                if lower == "end" {
                    guard !subgraphStack.isEmpty else {
                        throw DiagramBridgeError.parseError(line: lineNum, message: "unexpected 'end' outside subgraph")
                    }
                    subgraphStack.removeLast()
                    continue
                }

                // Parse node or edge chain (e.g. `A["UI"] -->|HTTPS| B{"Auth?"} -.-> C[("DB")]`)
                let currentSg = subgraphStack.last
                var cursor = line.startIndex
                guard let firstNode = try parseMermaidNodeToken(in: line, from: &cursor, lineNum: lineNum) else {
                    throw DiagramBridgeError.parseError(line: lineNum, message: "unrecognized Mermaid syntax '\(line)'")
                }

                var previousId = ensureNode(
                    firstNode.id,
                    label: firstNode.label,
                    shape: firstNode.shape,
                    subgraphId: currentSg
                )

                skipHorizontalWhitespace(in: line, cursor: &cursor)
                while cursor < line.endIndex {
                    guard let arrow = parseMermaidArrow(in: line, from: cursor) else {
                        let remainder = String(line[cursor...]).trimmingCharacters(in: .whitespaces)
                        if remainder.isEmpty { break }
                        throw DiagramBridgeError.parseError(
                            line: lineNum,
                            message: "unexpected token '\(remainder)'"
                        )
                    }
                    cursor = arrow.endIndex
                    skipHorizontalWhitespace(in: line, cursor: &cursor)

                    guard let nextNode = try parseMermaidNodeToken(in: line, from: &cursor, lineNum: lineNum) else {
                        throw DiagramBridgeError.parseError(
                            line: lineNum,
                            message: "expected target node after edge connector"
                        )
                    }
                    let nextId = ensureNode(
                        nextNode.id,
                        label: nextNode.label,
                        shape: nextNode.shape,
                        subgraphId: currentSg
                    )
                    edges.append(
                        DiagramFlowEdge(
                            from: previousId,
                            to: nextId,
                            label: arrow.label,
                            style: arrow.style,
                            bidirectional: arrow.bidirectional,
                            undirected: arrow.undirected
                        )
                    )
                    previousId = nextId
                    skipHorizontalWhitespace(in: line, cursor: &cursor)
                }
            }
        }

        if let unclosed = subgraphStack.last {
            throw DiagramBridgeError.parseError(line: lines.count, message: "unclosed subgraph '\(unclosed)'")
        }

        let nodes = nodeOrder.compactMap { nodeMap[$0] }
        guard !nodes.isEmpty || !subgraphs.isEmpty else {
            throw DiagramBridgeError.noElements(.mermaid)
        }

        return .flowchart(
            DiagramFlowGraph(
                direction: direction,
                subgraphs: subgraphs,
                nodes: nodes,
                edges: edges
            )
        )
    }

    private static func skipHorizontalWhitespace(in s: String, cursor: inout String.Index) {
        while cursor < s.endIndex && (s[cursor] == " " || s[cursor] == "\t") {
            cursor = s.index(after: cursor)
        }
    }

    private static func parseMermaidNodeToken(
        in line: String,
        from cursor: inout String.Index,
        lineNum: Int
    ) throws -> ParsedMermaidNodeToken? {
        skipHorizontalWhitespace(in: line, cursor: &cursor)
        guard cursor < line.endIndex else { return nil }

        // Parse identifier `[A-Za-z0-9_]+` (starting with alphanumeric or underscore)
        let idStart = cursor
        while cursor < line.endIndex {
            let ch = line[cursor]
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_") {
                cursor = line.index(after: cursor)
            } else {
                break
            }
        }
        guard cursor > idStart else { return nil }
        let rawId = String(line[idStart..<cursor])

        // Optional shape + label suffix immediately following id (or after whitespace only if opening bracket)
        var shape: DiagramNodeShape?
        var label: String?

        let remaining = line[cursor...]
        let shapeDelimiters: [(open: String, close: String, shape: DiagramNodeShape)] = [
            ("([", "])", .ellipse),
            ("((", "))", .ellipse),
            ("[(", ")]", .database),
            ("[[", "]]", .subroutine),
            ("[", "]", .rectangle),
            ("(", ")", .rounded),
            ("{", "}", .diamond)
        ]

        for delim in shapeDelimiters {
            if remaining.hasPrefix(delim.open) {
                let contentStart = line.index(cursor, offsetBy: delim.open.count)
                guard let closeRange = findClosingDelimiter(delim.close, in: line, from: contentStart) else {
                    throw DiagramBridgeError.parseError(
                        line: lineNum,
                        message: "unclosed '\(delim.open)' for node '\(rawId)'"
                    )
                }
                let rawLabel = String(line[contentStart..<closeRange.lowerBound])
                label = decodeMermaidLabel(rawLabel)
                shape = delim.shape
                cursor = closeRange.upperBound
                break
            }
        }

        // Skip optional Mermaid class shorthand `:::className`
        if line[cursor...].hasPrefix(":::") {
            cursor = line.index(cursor, offsetBy: 3)
            while cursor < line.endIndex && !line[cursor].isWhitespace {
                cursor = line.index(after: cursor)
            }
        }

        return ParsedMermaidNodeToken(id: rawId, label: label, shape: shape)
    }

    private static func findClosingDelimiter(
        _ close: String,
        in line: String,
        from start: String.Index
    ) -> Range<String.Index>? {
        var idx = start
        var inQuotes = false
        while idx < line.endIndex {
            let ch = line[idx]
            if ch == "\"" {
                inQuotes.toggle()
                idx = line.index(after: idx)
                continue
            }
            if !inQuotes && line[idx...].hasPrefix(close) {
                return idx..<line.index(idx, offsetBy: close.count)
            }
            idx = line.index(after: idx)
        }
        return nil
    }

    private static func parseMermaidArrow(
        in line: String,
        from start: String.Index
    ) -> ParsedMermaidArrow? {
        let slice = String(line[start...])

        // 1. Inline-text arrows: `-. text .->`, `-- text -->`, `== text ==>`, `-- text ---`
        let inlinePatterns: [(String, DiagramEdgeStyle, Bool, Bool)] = [
            (#"^-\.\s+(.+?)\s+\.->(?=\s|$)"#, .dashed, false, false),
            (#"^--\s+(.+?)\s+-->(?=\s|$)"#, .solid, false, false),
            (#"^==\s+(.+?)\s+==>(?=\s|$)"#, .thick, false, false),
            (#"^--\s+(.+?)\s+---(?=\s|$)"#, .solid, false, true)
        ]
        for (pattern, style, bidi, undir) in inlinePatterns {
            if let (captures, matchEnd) = matchRegexPrefix(pattern, in: slice) {
                let lbl = decodeMermaidLabel(captures[1])
                let endIndex = line.index(start, offsetBy: matchEnd)
                return ParsedMermaidArrow(
                    style: style,
                    bidirectional: bidi,
                    undirected: undir,
                    label: lbl.isEmpty ? nil : lbl,
                    endIndex: endIndex
                )
            }
        }

        // 2. Standard arrows with optional `|label|` suffix
        let opPatterns: [(String, DiagramEdgeStyle, Bool, Bool)] = [
            (#"^<-\.+->(?:\s*\|([^|]*)\|)?(?=\s|$)"#, .dashed, true, false),
            (#"^<--+>(?:\s*\|([^|]*)\|)?(?=\s|$)"#, .solid, true, false),
            (#"^<==+>(?:\s*\|([^|]*)\|)?(?=\s|$)"#, .thick, true, false),
            (#"^-\.->(?:\s*\|([^|]*)\|)?(?=\s|$)"#, .dashed, false, false),
            (#"^-\.->\|([^|]*)\|"#, .dashed, false, false),
            (#"^==+>(?:\s*\|([^|]*)\|)?(?=\s|$)"#, .thick, false, false),
            (#"^==+>\|([^|]*)\|"#, .thick, false, false),
            (#"^--+>(?:\s*\|([^|]*)\|)?(?=\s|$)"#, .solid, false, false),
            (#"^--+>\|([^|]*)\|"#, .solid, false, false),
            (#"^-\.-(?:\s*\|([^|]*)\|)?(?=\s|$)"#, .dashed, false, true),
            (#"^===+(?:\s*\|([^|]*)\|)?(?=\s|$)"#, .thick, false, true),
            (#"^---+(?:\s*\|([^|]*)\|)?(?=\s|$)"#, .solid, false, true)
        ]
        for (pattern, style, bidi, undir) in opPatterns {
            if let (captures, matchEnd) = matchRegexPrefix(pattern, in: slice) {
                let rawLabel = captures.count > 1 ? captures[1] : ""
                let lbl = decodeMermaidLabel(rawLabel)
                let endIndex = line.index(start, offsetBy: matchEnd)
                return ParsedMermaidArrow(
                    style: style,
                    bidirectional: bidi,
                    undirected: undir,
                    label: lbl.isEmpty ? nil : lbl,
                    endIndex: endIndex
                )
            }
        }

        return nil
    }

    private static func splitStatementsOutsideQuotes(_ line: String, separator: Character) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuotes = false
        for ch in line {
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
            } else if ch == separator && !inQuotes {
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        result.append(current)
        return result
    }

    // MARK: - PlantUML Parser (matching packages/excalidraw/components/TTDDialog/plantuml.ts)

    public static func parsePlantUML(_ code: String) throws -> DiagramModel {
        let normalized = code.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DiagramBridgeError.emptyInput(.plantuml)
        }

        let lines = normalized.components(separatedBy: "\n")
        var inBlockComment = false
        var skipBlockDepth = 0

        var direction: DiagramFlowDirection = .td
        var subgraphs: [DiagramSubgraph] = []
        var subgraphStack: [String] = []
        var nodeOrder: [String] = []
        var nodeMap: [String: DiagramFlowNode] = [:]
        var edges: [DiagramFlowEdge] = []

        var forceSequence = false
        var forceFlowchart = false
        var seqOrder: [String] = []
        var seqParticipants: [String: DiagramSequenceParticipant] = [:]

        struct RawArrowRecord {
            let fromId: String
            let toId: String
            let label: String
            let op: String
            let singleDash: Bool
        }
        var rawArrowRecords: [RawArrowRecord] = []

        func decodePlantUML(_ raw: String) -> String {
            raw.replacingOccurrences(of: "\\n", with: "\n")
                .trimmingCharacters(in: .whitespaces)
        }

        func mapShape(_ keyword: String) -> DiagramNodeShape {
            switch keyword.lowercased() {
            case "card": return .rounded
            case "hexagon", "diamond", "cond": return .diamond
            case "circle", "ellipse", "usecase", "actor": return .ellipse
            case "database", "storage": return .database
            case "component": return .subroutine
            default: return .rectangle
            }
        }

        func ensureFlowNode(
            _ rawId: String,
            label: String? = nil,
            shape: DiagramNodeShape? = nil,
            bgColor: String? = nil,
            subgraphId: String? = nil
        ) -> String {
            let id = sanitizeIdentifier(rawId, fallbackPrefix: "N")
            if var existing = nodeMap[id] {
                if let label, !label.isEmpty, existing.label == existing.id {
                    existing.label = label
                }
                if let shape {
                    existing.shape = shape
                }
                if let bgColor, !bgColor.isEmpty {
                    existing.backgroundColor = bgColor
                }
                if let subgraphId, existing.subgraphId == nil {
                    existing.subgraphId = subgraphId
                }
                nodeMap[id] = existing
                return id
            }
            nodeOrder.append(id)
            nodeMap[id] = DiagramFlowNode(
                id: id,
                label: (label?.isEmpty == false ? label! : rawId.trimmingCharacters(in: .whitespaces)),
                shape: shape ?? .rectangle,
                subgraphId: subgraphId,
                backgroundColor: bgColor?.isEmpty == false ? bgColor : nil
            )
            return id
        }

        func ensureSeqParticipant(_ rawId: String, label: String? = nil, isActor: Bool = false) -> String {
            let id = sanitizeIdentifier(rawId, fallbackPrefix: "P")
            if var existing = seqParticipants[id] {
                if let label, !label.isEmpty, existing.label == existing.id {
                    existing.label = label
                }
                if isActor {
                    existing.isActor = true
                }
                seqParticipants[id] = existing
                return id
            }
            seqOrder.append(id)
            seqParticipants[id] = DiagramSequenceParticipant(
                id: id,
                label: (label?.isEmpty == false ? label! : rawId.trimmingCharacters(in: .whitespaces)),
                isActor: isActor
            )
            return id
        }

        func unquoteEndpoint(_ token: String) -> (idRaw: String, label: String?, shape: DiagramNodeShape?) {
            let t = token.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("\"") && t.hasSuffix("\"") && t.count >= 2 {
                let inner = decodePlantUML(String(t.dropFirst().dropLast()))
                return (inner, inner, nil)
            }
            if t.hasPrefix("[") && t.hasSuffix("]") && t.count >= 2 {
                let inner = decodePlantUML(String(t.dropFirst().dropLast()))
                return (inner, inner, .rectangle)
            }
            if t.hasPrefix("(") && t.hasSuffix(")") && t.count >= 2 {
                let inner = decodePlantUML(String(t.dropFirst().dropLast()))
                return (inner, inner, .ellipse)
            }
            return (t, nil, nil)
        }

        let arrowPattern = #"^("[^"]+"|\[[^\]]+\]|\([^)]+\)|[A-Za-z0-9_]+(?:[.-][A-Za-z0-9_]+)*)\s*(<?(?:[-.=]+(?:up|down|left|right|u|d|l|r)?[-.=]*)[<>]?)\s*("[^"]+"|\[[^\]]+\]|\([^)]+\)|[A-Za-z0-9_]+(?:[.-][A-Za-z0-9_]+)*)(?:\s*:\s*(.*))?$"#

        for (idx, rawLine) in lines.enumerated() {
            let lineNum = idx + 1
            var line = rawLine.trimmingCharacters(in: .whitespaces)

            if inBlockComment {
                if let endRange = line.range(of: "'/") {
                    inBlockComment = false
                    line = String(line[endRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                } else {
                    continue
                }
            }

            if line.hasPrefix("/'") {
                let afterOpen = line.index(line.startIndex, offsetBy: 2)
                if let closeRange = line[afterOpen...].range(of: "'/") {
                    line = String(line[closeRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                } else {
                    inBlockComment = true
                    continue
                }
            }

            if line.isEmpty || line.hasPrefix("'") || line.hasPrefix("!") {
                continue
            }

            let lower = line.lowercased()
            if lower.hasPrefix("@startuml") || lower.hasPrefix("@enduml") {
                continue
            }

            if skipBlockDepth > 0 {
                if line.hasSuffix("{") {
                    skipBlockDepth += 1
                } else if line == "}" {
                    skipBlockDepth -= 1
                }
                continue
            }

            if (lower.hasPrefix("skinparam") || lower.hasPrefix("note")) && line.hasSuffix("{") {
                skipBlockDepth += 1
                continue
            }

            if matchRegex(
                #"^(skinparam|title|header|footer|caption|hide|show|autonumber|scale|activate|deactivate|destroy|note)\b"#,
                in: line,
                caseInsensitive: true
            ) != nil {
                continue
            }

            if matchRegex(#"^left\s+to\s+right\s+direction$"#, in: line, caseInsensitive: true) != nil {
                direction = .lr
                continue
            }
            if matchRegex(#"^top\s+to\s+bottom\s+direction$"#, in: line, caseInsensitive: true) != nil {
                direction = .td
                continue
            }

            if line == "}" {
                guard !subgraphStack.isEmpty else {
                    throw DiagramBridgeError.parseError(line: lineNum, message: "unexpected closing '}'")
                }
                subgraphStack.removeLast()
                continue
            }

            // Package / container block
            if let pkg = matchRegex(
                #"^(?:package|node|folder|cloud|frame|namespace)\s+(?:"([^"]+)"|([A-Za-z0-9_.-]+))(?:\s+as\s+([A-Za-z0-9_.-]+))?(?:\s+#[0-9a-fA-F]{3,8})?\s*\{$"#,
                in: line,
                caseInsensitive: true
            ) {
                forceFlowchart = true
                let rawLabel = !pkg[1].isEmpty ? pkg[1] : (!pkg[2].isEmpty ? pkg[2] : "Group")
                let label = decodePlantUML(rawLabel)
                let rawId = !pkg[3].isEmpty ? pkg[3] : (!pkg[2].isEmpty ? pkg[2] : label)
                let sgId = sanitizeIdentifier(rawId, fallbackPrefix: "sg")
                if !subgraphs.contains(where: { $0.id == sgId }) {
                    subgraphs.append(DiagramSubgraph(id: sgId, label: label))
                }
                subgraphStack.append(sgId)
                continue
            }

            // Sequence participant declaration
            if let seqDecl = matchRegex(
                #"^(participant|boundary|control|entity|collections)\s+(?:"([^"]+)"|([A-Za-z0-9_.-]+))(?:\s+as\s+([A-Za-z0-9_.-]+))?(?:\s+#[0-9a-fA-F]{3,8})?$"#,
                in: line,
                caseInsensitive: true
            ) {
                forceSequence = true
                let rawLabel = !seqDecl[2].isEmpty ? seqDecl[2] : seqDecl[3]
                let label = decodePlantUML(rawLabel)
                let rawId = !seqDecl[4].isEmpty ? seqDecl[4] : (!seqDecl[3].isEmpty ? seqDecl[3] : label)
                _ = ensureSeqParticipant(rawId, label: label, isActor: false)
                continue
            }

            // Actor declaration (could be sequence or flowchart)
            if let actorDecl = matchRegex(
                #"^actor\s+(?:"([^"]+)"|([A-Za-z0-9_.-]+))(?:\s+as\s+([A-Za-z0-9_.-]+))?(?:\s+(#[0-9a-fA-F]{3,8}))?$"#,
                in: line,
                caseInsensitive: true
            ) {
                let rawLabel = !actorDecl[1].isEmpty ? actorDecl[1] : actorDecl[2]
                let label = decodePlantUML(rawLabel)
                let rawId = !actorDecl[3].isEmpty ? actorDecl[3] : (!actorDecl[2].isEmpty ? actorDecl[2] : label)
                let color = actorDecl[4].isEmpty ? nil : actorDecl[4]
                _ = ensureSeqParticipant(rawId, label: label, isActor: true)
                _ = ensureFlowNode(
                    rawId,
                    label: label,
                    shape: .ellipse,
                    bgColor: color,
                    subgraphId: subgraphStack.last
                )
                continue
            }

            // Flowchart shape declaration
            if let nodeDecl = matchRegex(
                #"^(rectangle|card|agent|hexagon|diamond|cond|usecase|database|storage|component|circle|ellipse)\s+(?:"([^"]+)"|\[([^\]]+)\]|([A-Za-z0-9_.-]+))(?:\s+as\s+([A-Za-z0-9_.-]+))?(?:\s+(#[0-9a-fA-F]{3,8}))?$"#,
                in: line,
                caseInsensitive: true
            ) {
                forceFlowchart = true
                let kw = nodeDecl[1]
                let rawLabel = !nodeDecl[2].isEmpty
                    ? nodeDecl[2]
                    : (!nodeDecl[3].isEmpty ? nodeDecl[3] : nodeDecl[4])
                let label = decodePlantUML(rawLabel)
                let rawId = !nodeDecl[5].isEmpty ? nodeDecl[5] : (!nodeDecl[4].isEmpty ? nodeDecl[4] : rawLabel)
                let color = nodeDecl[6].isEmpty ? nil : nodeDecl[6]
                _ = ensureFlowNode(
                    rawId,
                    label: label,
                    shape: mapShape(kw),
                    bgColor: color,
                    subgraphId: subgraphStack.last
                )
                continue
            }

            // Shorthand `[Component] as alias #color` or `(Usecase) as alias #color`
            if let shortDecl = matchRegex(
                #"^(?:\[([^\]]+)\]|\(([^)]+)\))(?:\s+as\s+([A-Za-z0-9_.-]+))?(?:\s+(#[0-9a-fA-F]{3,8}))?$"#,
                in: line,
                caseInsensitive: true
            ) {
                forceFlowchart = true
                let isEllipse = !shortDecl[2].isEmpty
                let rawLabel = isEllipse ? shortDecl[2] : shortDecl[1]
                let label = decodePlantUML(rawLabel)
                let rawId = !shortDecl[3].isEmpty ? shortDecl[3] : label
                let color = shortDecl[4].isEmpty ? nil : shortDecl[4]
                _ = ensureFlowNode(
                    rawId,
                    label: label,
                    shape: isEllipse ? .ellipse : .rectangle,
                    bgColor: color,
                    subgraphId: subgraphStack.last
                )
                continue
            }

            // Edge / sequence message
            if let arrow = matchRegex(arrowPattern, in: line, caseInsensitive: true) {
                let lhs = unquoteEndpoint(arrow[1])
                let opRaw = arrow[2]
                let rhs = unquoteEndpoint(arrow[3])
                let label = arrow[4].isEmpty ? "" : decodePlantUML(arrow[4])

                guard opRaw.contains("-") || opRaw.contains(".") || opRaw.contains("=") else {
                    throw DiagramBridgeError.parseError(line: lineNum, message: "invalid connector '\(opRaw)'")
                }

                let currentSg = subgraphStack.last
                let fromFlowId = ensureFlowNode(lhs.idRaw, label: lhs.label, shape: lhs.shape, subgraphId: currentSg)
                let toFlowId = ensureFlowNode(rhs.idRaw, label: rhs.label, shape: rhs.shape, subgraphId: currentSg)
                let fromSeqId = ensureSeqParticipant(lhs.idRaw, label: lhs.label)
                let toSeqId = ensureSeqParticipant(rhs.idRaw, label: rhs.label)

                let cleanOp = replacingRegex(#"(?:up|down|left|right|[udlr]+)"#, in: opRaw, with: "", caseInsensitive: true)
                let hasLeft = cleanOp.hasPrefix("<")
                let hasRight = cleanOp.hasSuffix(">")
                let isDashed = cleanOp.contains(".")
                let isThick = cleanOp.contains("=")
                let isSingleDash = cleanOp == "->" || cleanOp == "->>" || cleanOp == "<-"

                rawArrowRecords.append(
                    RawArrowRecord(
                        fromId: fromSeqId,
                        toId: toSeqId,
                        label: label,
                        op: cleanOp,
                        singleDash: isSingleDash
                    )
                )

                var from = fromFlowId
                var to = toFlowId
                var bidirectional = false
                var undirected = false

                if hasLeft && hasRight {
                    bidirectional = true
                } else if hasLeft && !hasRight {
                    from = toFlowId
                    to = fromFlowId
                } else if !hasLeft && !hasRight {
                    undirected = true
                }

                edges.append(
                    DiagramFlowEdge(
                        from: from,
                        to: to,
                        label: label.isEmpty ? nil : label,
                        style: isDashed ? .dashed : (isThick ? .thick : .solid),
                        bidirectional: bidirectional,
                        undirected: undirected
                    )
                )
                continue
            }

            throw DiagramBridgeError.parseError(line: lineNum, message: "unrecognized PlantUML syntax '\(line)'")
        }

        if let unclosed = subgraphStack.last {
            throw DiagramBridgeError.parseError(line: lines.count, message: "unclosed block '\(unclosed)'")
        }
        if inBlockComment || skipBlockDepth > 0 {
            throw DiagramBridgeError.parseError(line: lines.count, message: "unclosed comment or block")
        }

        let hasSingleDashHint = !forceFlowchart
            && !seqParticipants.isEmpty
            && rawArrowRecords.contains(where: { $0.singleDash })

        if (forceSequence || hasSingleDashHint) && !forceFlowchart {
            let messages = rawArrowRecords.map { rec in
                DiagramSequenceMessage(
                    from: rec.fromId,
                    to: rec.toId,
                    label: rec.label.isEmpty ? "message" : rec.label,
                    isDashed: rec.op.contains("..") || rec.op.contains("--")
                )
            }
            let participants = seqOrder.compactMap { seqParticipants[$0] }
            guard !participants.isEmpty else {
                throw DiagramBridgeError.noElements(.plantuml)
            }
            return .sequence(DiagramSequenceModel(participants: participants, messages: messages))
        }

        let nodes = nodeOrder.compactMap { nodeMap[$0] }
        guard !nodes.isEmpty || !subgraphs.isEmpty else {
            throw DiagramBridgeError.noElements(.plantuml)
        }
        return .flowchart(
            DiagramFlowGraph(
                direction: direction,
                subgraphs: subgraphs,
                nodes: nodes,
                edges: edges
            )
        )
    }

    // MARK: - Layered Auto-Layout -> ExcalidrawElement Array (mirroring rust-server/src/diagram.rs)

    public static func buildElements(
        from model: DiagramModel,
        existingElements: [ExcalidrawElement] = [],
        nowMs: Int64 = ExcalidrawElement.currentTimestampMs()
    ) -> [ExcalidrawElement] {
        // Preserve non-diagram canvas elements (freedraw ink, embedded images, etc.)
        let preservedExtras = existingElements.filter {
            !$0.isDeleted && !graphElementTypes.contains($0.type)
        }

        let generated: [ExcalidrawElement]
        switch model {
        case .flowchart(let graph):
            generated = buildFlowchartElements(graph: graph, existingElements: existingElements, nowMs: nowMs)
        case .sequence(let sequence):
            generated = buildSequenceElements(sequence: sequence, nowMs: nowMs)
        }

        return preservedExtras + generated
    }

    private static func buildFlowchartElements(
        graph: DiagramFlowGraph,
        existingElements: [ExcalidrawElement],
        nowMs: Int64
    ) -> [ExcalidrawElement] {
        let existingStyles = collectExistingStyles(existingElements)
        let nodes = graph.nodes
        guard !nodes.isEmpty else { return [] }

        let keyToIdx = Dictionary(uniqueKeysWithValues: nodes.enumerated().map { ($0.element.id, $0.offset) })
        let isVertical = graph.direction.isVertical
        let isReversed = graph.direction.isReversed

        // Adjacency & predecessors
        var adj = Array(repeating: [Int](), count: nodes.count)
        var preds = Array(repeating: [Int](), count: nodes.count)
        for edge in graph.edges {
            guard let u = keyToIdx[edge.from], let v = keyToIdx[edge.to], u != v else { continue }
            adj[u].append(v)
            preds[v].append(u)
        }

        // Longest-path rank assignment (capped at nodes.count - 1 to handle cycles safely)
        var rank = Array(repeating: 0, count: nodes.count)
        let maxRankCap = max(0, nodes.count - 1)
        for _ in 0..<nodes.count {
            var changed = false
            for u in 0..<nodes.count {
                for v in adj[u] {
                    let candidate = min(rank[u] + 1, maxRankCap)
                    if candidate > rank[v] {
                        rank[v] = candidate
                        changed = true
                    }
                }
            }
            if !changed { break }
        }

        let maxRank = rank.max() ?? 0
        if isReversed && maxRank > 0 {
            for i in 0..<rank.count {
                rank[i] = maxRank - rank[i]
            }
        }

        var layers = Array(repeating: [Int](), count: maxRank + 1)
        for (idx, r) in rank.enumerated() {
            layers[r].append(idx)
        }

        // Barycenter sweep to minimize edge crossings within each layer
        var posInLayer = Array(repeating: 0, count: nodes.count)
        for layer in layers {
            for (pos, idx) in layer.enumerated() {
                posInLayer[idx] = pos
            }
        }
        if maxRank >= 1 {
            for r in 1...maxRank {
                let keyed: [(Double, Int)] = layers[r].map { idx in
                    let prevPositions = preds[idx]
                        .filter { rank[$0] < r }
                        .map { Double(posInLayer[$0]) }
                    let score = prevPositions.isEmpty
                        ? Double(posInLayer[idx])
                        : prevPositions.reduce(0, +) / Double(prevPositions.count)
                    return (score, idx)
                }
                let sorted = keyed.sorted { a, b in
                    if a.0 != b.0 { return a.0 < b.0 }
                    return a.1 < b.1
                }
                layers[r] = sorted.map(\.1)
                for (pos, idx) in layers[r].enumerated() {
                    posInLayer[idx] = pos
                }
            }
        }

        // Measure auto-sized shapes matching rust-server/src/diagram.rs
        let fontSize = 16.0
        var nodeSizes: [CGSize] = []
        nodeSizes.reserveCapacity(nodes.count)
        for node in nodes {
            nodeSizes.append(autoSizeShape(node.shape, label: node.label, fontSize: fontSize))
        }

        // Compute clean coordinates along primary (rank) and cross axes
        let rankGap = 110.0
        let nodeGap = 64.0
        var layerPrimaryExtent = Array(repeating: 0.0, count: maxRank + 1)
        var layerCrossTotal = Array(repeating: 0.0, count: maxRank + 1)

        for (r, layer) in layers.enumerated() {
            var maxP = 0.0
            var sumC = 0.0
            for (i, idx) in layer.enumerated() {
                let size = nodeSizes[idx]
                let pDim = isVertical ? Double(size.height) : Double(size.width)
                let cDim = isVertical ? Double(size.width) : Double(size.height)
                maxP = max(maxP, pDim)
                sumC += cDim
                if i > 0 { sumC += nodeGap }
            }
            layerPrimaryExtent[r] = maxP
            layerCrossTotal[r] = sumC
        }

        let maxCross = layerCrossTotal.max() ?? 0.0
        let originX = 60.0
        let originY = 80.0
        var rects = Array(repeating: CGRect.zero, count: nodes.count)

        var primaryCursor = 0.0
        for (r, layer) in layers.enumerated() {
            var crossCursor = (maxCross - layerCrossTotal[r]) * 0.5
            for idx in layer {
                let w = Double(nodeSizes[idx].width)
                let h = Double(nodeSizes[idx].height)
                let x: Double
                let y: Double
                if isVertical {
                    x = originX + crossCursor
                    y = originY + primaryCursor + (layerPrimaryExtent[r] - h) * 0.5
                    crossCursor += w + nodeGap
                } else {
                    x = originX + primaryCursor + (layerPrimaryExtent[r] - w) * 0.5
                    y = originY + crossCursor
                    crossCursor += h + nodeGap
                }
                rects[idx] = CGRect(x: x, y: y, width: w, height: h)
            }
            primaryCursor += layerPrimaryExtent[r] + rankGap
        }

        // Prepare shape elements & per-node boundElements
        var nodeBindings: [[BoundElement]] = nodes.map { node in
            [BoundElement(id: "\(node.id)-text", type: "text")]
        }
        var shapeElements: [ExcalidrawElement] = []
        shapeElements.reserveCapacity(nodes.count)

        for (idx, node) in nodes.enumerated() {
            let rect = rects[idx]
            let prevStyle = existingStyles[node.id]
            let defaultPalette = defaultPaletteForShape(node.shape)
            let bgColor = node.backgroundColor ?? prevStyle?.bg ?? defaultPalette.bg
            let strokeColor = node.strokeColor ?? prevStyle?.stroke ?? defaultPalette.stroke

            let elType: ElementType
            let roundness: Roundness?
            switch node.shape {
            case .diamond:
                elType = .diamond
                roundness = .proportional
            case .ellipse:
                elType = .ellipse
                roundness = nil
            case .rounded:
                elType = .rectangle
                roundness = .adaptive
            case .rectangle, .database, .subroutine:
                elType = .rectangle
                roundness = node.shape == .rectangle ? .adaptive : nil
            }

            let syncMeta: [String: JSONValue] = [
                "synced": .bool(true),
                "diagramKind": .string("flowchart"),
                "nodeId": .string(node.id),
                "shape": .string(node.shape.rawValue),
                "label": .string(node.label)
            ]
            let seed = deterministicSeed(for: node.id)
            let shapeEl = ExcalidrawElement(
                id: node.id,
                type: elType,
                x: Double(rect.origin.x),
                y: Double(rect.origin.y),
                width: Double(rect.size.width),
                height: Double(rect.size.height),
                strokeColor: strokeColor,
                backgroundColor: bgColor,
                fillStyle: FillStyle.solid.rawValue,
                strokeWidth: 2,
                strokeStyle: StrokeStyle.solid.rawValue,
                roughness: 1,
                opacity: 100,
                frameId: node.subgraphId,
                roundness: roundness,
                seed: seed,
                version: 1,
                versionNonce: (seed &+ 17) & 0x7FFF_FFFF,
                isDeleted: false,
                boundElements: [],
                updated: nowMs,
                extraFields: ["customData": .object(["diagramSync": .object(syncMeta)])]
            )
            shapeElements.append(shapeEl)
        }

        // Build arrows & labels
        var edgeElements: [ExcalidrawElement] = []
        for (eIdx, edge) in graph.edges.enumerated() {
            guard let u = keyToIdx[edge.from], let v = keyToIdx[edge.to] else { continue }
            let arrowId = "edge-\(eIdx + 1)-\(edge.from)-\(edge.to)"
            let elementType: ElementType = edge.undirected ? .line : .arrow
            nodeBindings[u].append(BoundElement(id: arrowId, type: elementType.rawValue))
            if u != v {
                nodeBindings[v].append(BoundElement(id: arrowId, type: elementType.rawValue))
            }

            let fromEl = shapeElements[u]
            let toEl = shapeElements[v]
            let fromRect = rects[u]
            let toRect = rects[v]

            let startPt = ElementGeometry.anchorPoint(
                for: fromEl,
                toward: CGPoint(x: toRect.midX, y: toRect.midY),
                gap: 6.0
            )
            let endPt = ElementGeometry.anchorPoint(
                for: toEl,
                toward: CGPoint(x: fromRect.midX, y: fromRect.midY),
                gap: 6.0
            )
            let dx = Double(endPt.x - startPt.x)
            let dy = Double(endPt.y - startPt.y)

            let strokeStyle: String = (edge.style == .dashed)
                ? StrokeStyle.dashed.rawValue
                : (edge.style == .dotted ? StrokeStyle.dotted.rawValue : StrokeStyle.solid.rawValue)
            let strokeWidth: Double = (edge.style == .thick) ? 4.0 : 2.0
            let startHead: String? = edge.bidirectional ? ArrowheadType.arrow.rawValue : nil
            let endHead: String? = edge.undirected ? nil : ArrowheadType.arrow.rawValue

            var arrowBound: [BoundElement] = []
            var labelEl: ExcalidrawElement?
            if let cleanLabel = edge.label?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanLabel.isEmpty {
                let lblId = "\(arrowId)-label"
                arrowBound.append(BoundElement(id: lblId, type: "text"))
                let lblSize = ExcalidrawElement.estimateTextSize(text: cleanLabel, fontSize: 14)
                let mx = Double(startPt.x) + dx * 0.5 - Double(lblSize.width) * 0.5
                let my = Double(startPt.y) + dy * 0.5 - Double(lblSize.height) * 0.5
                let lblSeed = deterministicSeed(for: lblId)
                labelEl = ExcalidrawElement(
                    id: lblId,
                    type: .text,
                    x: mx,
                    y: my,
                    width: Double(lblSize.width),
                    height: Double(lblSize.height),
                    strokeColor: "#495057",
                    backgroundColor: "transparent",
                    seed: lblSeed,
                    versionNonce: (lblSeed &+ 19) & 0x7FFF_FFFF,
                    boundElements: nil,
                    updated: nowMs,
                    text: cleanLabel,
                    fontSize: 14,
                    fontFamily: 5,
                    textAlign: TextAlign.center.rawValue,
                    verticalAlign: VerticalAlign.middle.rawValue,
                    containerId: arrowId,
                    originalText: cleanLabel,
                    autoResize: true,
                    lineHeight: 1.25
                )
            }

            let arrowSeed = deterministicSeed(for: arrowId)
            let arrowEl = ExcalidrawElement(
                id: arrowId,
                type: elementType,
                x: Double(startPt.x),
                y: Double(startPt.y),
                width: max(abs(dx), 1.0),
                height: abs(dy),
                strokeColor: "#495057",
                backgroundColor: "transparent",
                strokeWidth: strokeWidth,
                strokeStyle: strokeStyle,
                roughness: 1,
                opacity: 100,
                roundness: .proportional,
                seed: arrowSeed,
                versionNonce: (arrowSeed &+ 23) & 0x7FFF_FFFF,
                boundElements: arrowBound,
                updated: nowMs,
                points: [[0.0, 0.0], [dx, dy]],
                startBinding: ElementBinding(elementId: fromEl.id, focus: 0, gap: 6),
                endBinding: ElementBinding(elementId: toEl.id, focus: 0, gap: 6),
                startArrowhead: startHead,
                endArrowhead: endHead,
                elbowed: false
            )
            edgeElements.append(arrowEl)
            if let labelEl {
                edgeElements.append(labelEl)
            }
        }

        // Build subgraph container frames behind nodes
        var result: [ExcalidrawElement] = []
        for sg in graph.subgraphs {
            let memberRects = nodes.enumerated().compactMap { (idx, node) -> CGRect? in
                node.subgraphId == sg.id ? rects[idx] : nil
            }
            guard var unionRect = memberRects.first else { continue }
            for r in memberRects.dropFirst() {
                unionRect = unionRect.union(r)
            }
            let padX = 28.0
            let padTop = 44.0
            let padBottom = 24.0
            let sgRect = CGRect(
                x: Double(unionRect.minX) - padX,
                y: Double(unionRect.minY) - padTop,
                width: Double(unionRect.width) + padX * 2,
                height: Double(unionRect.height) + padTop + padBottom
            )
            let sgSeed = deterministicSeed(for: "sg-\(sg.id)")
            let sgSync: [String: JSONValue] = [
                "synced": .bool(true),
                "diagramKind": .string("flowchart"),
                "nodeId": .string(sg.id),
                "label": .string(sg.label),
                "isSubgraph": .bool(true)
            ]
            result.append(
                ExcalidrawElement(
                    id: sg.id,
                    type: .frame,
                    x: Double(sgRect.origin.x),
                    y: Double(sgRect.origin.y),
                    width: Double(sgRect.size.width),
                    height: Double(sgRect.size.height),
                    strokeColor: "#868e96",
                    backgroundColor: "transparent",
                    roughness: 0,
                    roundness: nil,
                    seed: sgSeed,
                    boundElements: nil,
                    updated: nowMs,
                    name: sg.label,
                    extraFields: ["customData": .object(["diagramSync": .object(sgSync)])]
                )
            )
        }

        // Emit shapes + centered bound text labels
        for (idx, node) in nodes.enumerated() {
            var shapeEl = shapeElements[idx]
            shapeEl.boundElements = nodeBindings[idx]
            result.append(shapeEl)

            let rect = rects[idx]
            let measured = ExcalidrawElement.estimateTextSize(text: node.label, fontSize: fontSize)
            let textW = min(Double(measured.width), max(Double(rect.width) - 20.0, 24.0))
            let textH = min(Double(measured.height), max(Double(rect.height) - 16.0, 20.0))
            let textId = "\(node.id)-text"
            let textSeed = deterministicSeed(for: textId)
            result.append(
                ExcalidrawElement(
                    id: textId,
                    type: .text,
                    x: Double(rect.midX) - textW * 0.5,
                    y: Double(rect.midY) - textH * 0.5,
                    width: textW,
                    height: textH,
                    strokeColor: shapeEl.strokeColor,
                    backgroundColor: "transparent",
                    seed: textSeed,
                    versionNonce: (textSeed &+ 19) & 0x7FFF_FFFF,
                    boundElements: nil,
                    updated: nowMs,
                    text: node.label,
                    fontSize: fontSize,
                    fontFamily: 5,
                    textAlign: TextAlign.center.rawValue,
                    verticalAlign: VerticalAlign.middle.rawValue,
                    containerId: node.id,
                    originalText: node.label,
                    autoResize: true,
                    lineHeight: 1.25
                )
            )
        }

        result.append(contentsOf: edgeElements)
        return result
    }

    private static func buildSequenceElements(
        sequence: DiagramSequenceModel,
        nowMs: Int64
    ) -> [ExcalidrawElement] {
        guard !sequence.participants.isEmpty else { return [] }

        let colSpacing = 220.0
        let topY = 60.0
        let boxH = 52.0
        let msgStepY = 66.0
        let firstMsgY = topY + boxH + 56.0
        let bottomY = firstMsgY + Double(max(sequence.messages.count, 1)) * msgStepY + 32.0

        var centerXById: [String: Double] = [:]
        var result: [ExcalidrawElement] = []

        for (i, p) in sequence.participants.enumerated() {
            let measured = ExcalidrawElement.estimateTextSize(text: p.label, fontSize: 16)
            let boxW = max(140.0, Double(measured.width) + 40.0)
            let cx = 120.0 + Double(i) * colSpacing
            centerXById[p.id] = cx

            let topId = "\(p.id)-top"
            let topTextId = "\(topId)-text"
            let bottomId = "\(p.id)-bottom"
            let bottomTextId = "\(bottomId)-text"
            let lineId = "\(p.id)-lifeline"

            let topMeta: [String: JSONValue] = [
                "synced": .bool(true),
                "diagramKind": .string("sequence"),
                "role": .string("actor-top"),
                "participantId": .string(p.id),
                "label": .string(p.label),
                "isActor": .bool(p.isActor)
            ]
            let bottomMeta: [String: JSONValue] = [
                "synced": .bool(true),
                "diagramKind": .string("sequence"),
                "role": .string("actor-bottom"),
                "participantId": .string(p.id),
                "label": .string(p.label)
            ]
            let lineMeta: [String: JSONValue] = [
                "synced": .bool(true),
                "diagramKind": .string("sequence"),
                "role": .string("lifeline"),
                "participantId": .string(p.id)
            ]

            let stroke = p.isActor ? "#7950f2" : "#1971c2"
            let bg = p.isActor ? "#f3f0ff" : "#e7f5ff"

            // Lifeline behind boxes
            let lineHeight = max(20.0, bottomY - (topY + boxH))
            result.append(
                ExcalidrawElement(
                    id: lineId,
                    type: .line,
                    x: cx,
                    y: topY + boxH,
                    width: 1.0,
                    height: lineHeight,
                    strokeColor: "#868e96",
                    backgroundColor: "transparent",
                    strokeWidth: 1.5,
                    strokeStyle: StrokeStyle.dashed.rawValue,
                    roughness: 0,
                    roundness: nil,
                    seed: deterministicSeed(for: lineId),
                    boundElements: [],
                    updated: nowMs,
                    points: [[0.0, 0.0], [0.0, lineHeight]],
                    extraFields: ["customData": .object(["diagramSync": .object(lineMeta)])]
                )
            )

            // Top actor box + text
            result.append(
                ExcalidrawElement(
                    id: topId,
                    type: .rectangle,
                    x: cx - boxW * 0.5,
                    y: topY,
                    width: boxW,
                    height: boxH,
                    strokeColor: stroke,
                    backgroundColor: bg,
                    roundness: .adaptive,
                    seed: deterministicSeed(for: topId),
                    boundElements: [BoundElement(id: topTextId, type: "text")],
                    updated: nowMs,
                    extraFields: ["customData": .object(["diagramSync": .object(topMeta)])]
                )
            )
            result.append(
                ExcalidrawElement(
                    id: topTextId,
                    type: .text,
                    x: cx - Double(measured.width) * 0.5,
                    y: topY + (boxH - Double(measured.height)) * 0.5,
                    width: Double(measured.width),
                    height: Double(measured.height),
                    strokeColor: stroke,
                    seed: deterministicSeed(for: topTextId),
                    boundElements: nil,
                    updated: nowMs,
                    text: p.label,
                    fontSize: 16,
                    fontFamily: 5,
                    textAlign: TextAlign.center.rawValue,
                    verticalAlign: VerticalAlign.middle.rawValue,
                    containerId: topId,
                    originalText: p.label,
                    autoResize: true,
                    lineHeight: 1.25
                )
            )

            // Bottom actor box + text
            result.append(
                ExcalidrawElement(
                    id: bottomId,
                    type: .rectangle,
                    x: cx - boxW * 0.5,
                    y: bottomY,
                    width: boxW,
                    height: boxH,
                    strokeColor: stroke,
                    backgroundColor: bg,
                    roundness: .adaptive,
                    seed: deterministicSeed(for: bottomId),
                    boundElements: [BoundElement(id: bottomTextId, type: "text")],
                    updated: nowMs,
                    extraFields: ["customData": .object(["diagramSync": .object(bottomMeta)])]
                )
            )
            result.append(
                ExcalidrawElement(
                    id: bottomTextId,
                    type: .text,
                    x: cx - Double(measured.width) * 0.5,
                    y: bottomY + (boxH - Double(measured.height)) * 0.5,
                    width: Double(measured.width),
                    height: Double(measured.height),
                    strokeColor: stroke,
                    seed: deterministicSeed(for: bottomTextId),
                    boundElements: nil,
                    updated: nowMs,
                    text: p.label,
                    fontSize: 16,
                    fontFamily: 5,
                    textAlign: TextAlign.center.rawValue,
                    verticalAlign: VerticalAlign.middle.rawValue,
                    containerId: bottomId,
                    originalText: p.label,
                    autoResize: true,
                    lineHeight: 1.25
                )
            )
        }

        // Messages
        for (mIdx, msg) in sequence.messages.enumerated() {
            guard let fromX = centerXById[msg.from], let toX = centerXById[msg.to] else { continue }
            let y = firstMsgY + Double(mIdx) * msgStepY
            let arrowId = "seq-msg-\(mIdx + 1)"
            let labelId = "\(arrowId)-label"

            let points: [[Double]]
            let labelCenterX: Double
            let labelCenterY: Double
            if abs(toX - fromX) < 1.0 {
                // Self-call loop
                points = [[0, 0], [56, 0], [56, 28], [0, 28]]
                labelCenterX = fromX + 60
                labelCenterY = y + 14
            } else {
                points = [[0, 0], [toX - fromX, 0]]
                labelCenterX = (fromX + toX) * 0.5
                labelCenterY = y - 16
            }

            let msgMeta: [String: JSONValue] = [
                "synced": .bool(true),
                "diagramKind": .string("sequence"),
                "role": .string("message")
            ]

            let arrowW = max(abs(toX - fromX), 56.0)
            let arrowH = abs(toX - fromX) < 1.0 ? 28.0 : 0.0
            result.append(
                ExcalidrawElement(
                    id: arrowId,
                    type: .arrow,
                    x: fromX,
                    y: y,
                    width: arrowW,
                    height: arrowH,
                    strokeColor: "#1e1e1e",
                    strokeWidth: 2,
                    strokeStyle: msg.isDashed ? StrokeStyle.dashed.rawValue : StrokeStyle.solid.rawValue,
                    roughness: 1,
                    roundness: nil,
                    seed: deterministicSeed(for: arrowId),
                    boundElements: [BoundElement(id: labelId, type: "text")],
                    updated: nowMs,
                    points: points,
                    startArrowhead: nil,
                    endArrowhead: ArrowheadType.arrow.rawValue,
                    elbowed: false,
                    extraFields: ["customData": .object(["diagramSync": .object(msgMeta)])]
                )
            )

            let lblSize = ExcalidrawElement.estimateTextSize(text: msg.label, fontSize: 14)
            result.append(
                ExcalidrawElement(
                    id: labelId,
                    type: .text,
                    x: labelCenterX - Double(lblSize.width) * 0.5,
                    y: labelCenterY - Double(lblSize.height) * 0.5,
                    width: Double(lblSize.width),
                    height: Double(lblSize.height),
                    strokeColor: "#1e1e1e",
                    seed: deterministicSeed(for: labelId),
                    boundElements: nil,
                    updated: nowMs,
                    text: msg.label,
                    fontSize: 14,
                    fontFamily: 5,
                    textAlign: TextAlign.center.rawValue,
                    verticalAlign: VerticalAlign.middle.rawValue,
                    containerId: arrowId,
                    originalText: msg.label,
                    autoResize: true,
                    lineHeight: 1.25
                )
            )
        }

        return result
    }

    // MARK: - Extraction (Excalidraw Elements -> DiagramModel)

    public static func extractModel(from elements: [ExcalidrawElement]) -> DiagramModel {
        let active = elements.filter { !$0.isDeleted }
        var boundTextByContainer: [String: ExcalidrawElement] = [:]
        var textById: [String: ExcalidrawElement] = [:]
        var looseTexts: [ExcalidrawElement] = []

        for el in active where el.type == .text {
            textById[el.id] = el
            if let cid = el.containerId, !cid.isEmpty {
                boundTextByContainer[cid] = el
            } else {
                looseTexts.append(el)
            }
        }

        if let seq = tryExtractSequence(
            active: active,
            boundTextByContainer: boundTextByContainer,
            looseTexts: looseTexts
        ) {
            return .sequence(seq)
        }

        var claimedTextIds = Set<String>()
        let rawShapes = active.filter {
            $0.type == .rectangle || $0.type == .ellipse || $0.type == .diamond || $0.type == .frame
        }

        // Separate subgraphs (frames or explicit synced subgraphs or large enclosing rectangles)
        var subgraphRawIds = Set<String>()
        for el in rawShapes {
            if el.type == .frame || syncMeta(of: el)?["isSubgraph"]?.boolValue == true {
                subgraphRawIds.insert(el.id)
                continue
            }
            guard el.type == .rectangle else { continue }
            let myArea = max(0, el.width) * max(0, el.height)
            let hasChild = rawShapes.contains { other in
                guard other.id != el.id, other.type != .frame else { return false }
                let otherArea = max(0, other.width) * max(0, other.height)
                let center = CGPoint(x: other.x + other.width * 0.5, y: other.y + other.height * 0.5)
                return myArea >= otherArea * 1.8 && rectContains(el, point: center, pad: 0)
            }
            if hasChild {
                subgraphRawIds.insert(el.id)
            }
        }

        var usedIds = Set<String>()
        let subgraphEls = rawShapes
            .filter { subgraphRawIds.contains($0.id) }
            .sorted { ($0.y, $0.x) < ($1.y, $1.x) }

        var subgraphByRawId: [String: (el: ExcalidrawElement, sg: DiagramSubgraph)] = [:]
        var subgraphs: [DiagramSubgraph] = []

        for sgEl in subgraphEls {
            let meta = syncMeta(of: sgEl)
            var label = readText(boundTextByContainer[sgEl.id])
            if label.isEmpty, sgEl.type == .frame, let name = sgEl.name?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
                label = name
            }
            if label.isEmpty, let metaLabel = meta?["label"]?.stringValue, !metaLabel.isEmpty {
                label = metaLabel
            }
            let idHint = meta?["nodeId"]?.stringValue ?? (isCleanIdentifierHint(sgEl.id) ? sgEl.id : (label.isEmpty ? "Group" : label))
            let sgId = sanitizeIdentifier(idHint, used: &usedIds, fallbackPrefix: "sg")
            let sg = DiagramSubgraph(id: sgId, label: label.isEmpty ? sgId : label)
            subgraphByRawId[sgEl.id] = (sgEl, sg)
            subgraphs.append(sg)
        }

        let nodeEls = rawShapes
            .filter { !subgraphRawIds.contains($0.id) }
            .sorted { a, b in
                let rowA = Int((a.y / 20.0).rounded())
                let rowB = Int((b.y / 20.0).rounded())
                if rowA != rowB { return rowA < rowB }
                return a.x < b.x
            }

        var nodeByRawId: [String: (el: ExcalidrawElement, node: DiagramFlowNode)] = [:]
        var nodes: [DiagramFlowNode] = []

        for el in nodeEls {
            let meta = syncMeta(of: el)
            var label = readText(boundTextByContainer[el.id])
            if label.isEmpty {
                let candidates = looseTexts.filter { lt in
                    !claimedTextIds.contains(lt.id)
                        && rectContains(el, point: CGPoint(x: lt.x + lt.width * 0.5, y: lt.y + lt.height * 0.5), pad: 4)
                }
                if let best = candidates.min(by: { a, b in
                    let ce = CGPoint(x: el.x + el.width * 0.5, y: el.y + el.height * 0.5)
                    let da = hypot((a.x + a.width * 0.5) - Double(ce.x), (a.y + a.height * 0.5) - Double(ce.y))
                    let db = hypot((b.x + b.width * 0.5) - Double(ce.x), (b.y + b.height * 0.5) - Double(ce.y))
                    return da < db
                }) {
                    claimedTextIds.insert(best.id)
                    label = readText(best)
                }
            }
            if label.isEmpty, let metaLabel = meta?["label"]?.stringValue {
                label = metaLabel
            }

            let firstLine = label.components(separatedBy: "\n").first?.trimmingCharacters(in: .whitespaces) ?? ""
            let idHint = meta?["nodeId"]?.stringValue
                ?? (isCleanIdentifierHint(el.id) ? el.id : (!firstLine.isEmpty ? firstLine : el.id))
            let nodeId = sanitizeIdentifier(idHint, used: &usedIds, fallbackPrefix: "N")
            let finalLabel = label.isEmpty ? nodeId : label

            let shape: DiagramNodeShape
            if el.type == .diamond {
                shape = .diamond
            } else if el.type == .ellipse {
                shape = .ellipse
            } else if let metaShapeRaw = meta?["shape"]?.stringValue,
                      let metaShape = DiagramNodeShape(rawValue: metaShapeRaw) {
                shape = metaShape
            } else if meta?["synced"]?.boolValue == true, el.roundness != nil {
                shape = .rounded
            } else {
                shape = .rectangle
            }

            var subgraphId: String?
            if let fid = el.frameId, let sg = subgraphByRawId[fid] {
                subgraphId = sg.sg.id
            } else {
                let center = CGPoint(x: el.x + el.width * 0.5, y: el.y + el.height * 0.5)
                let enclosing = subgraphByRawId.values
                    .filter { rectContains($0.el, point: center, pad: 0) }
                    .min { ($0.el.width * $0.el.height) < ($1.el.width * $1.el.height) }
                subgraphId = enclosing?.sg.id
            }

            let bgColor = isCustomHexColor(el.backgroundColor) ? el.backgroundColor : nil
            let strokeColor = isCustomStrokeColor(el.strokeColor) ? el.strokeColor : nil

            let node = DiagramFlowNode(
                id: nodeId,
                label: finalLabel,
                shape: shape,
                subgraphId: subgraphId,
                backgroundColor: bgColor,
                strokeColor: strokeColor
            )
            nodeByRawId[el.id] = (el, node)
            nodes.append(node)
        }

        func resolveEndpoint(
            bindingElementId: String?,
            worldPoint: CGPoint
        ) -> (nodeId: String, center: CGPoint)? {
            if let bid = bindingElementId, !bid.isEmpty {
                var targetId = bid
                if let boundText = textById[bid], let cid = boundText.containerId {
                    targetId = cid
                }
                if let direct = nodeByRawId[targetId] {
                    let c = CGPoint(x: direct.el.x + direct.el.width * 0.5, y: direct.el.y + direct.el.height * 0.5)
                    return (direct.node.id, c)
                }
            }
            var best: (el: ExcalidrawElement, node: DiagramFlowNode)?
            var bestDist = 42.0
            for entry in nodeByRawId.values {
                let d = distancePointToRect(entry.el, point: worldPoint)
                if d < bestDist {
                    bestDist = d
                    best = entry
                }
            }
            if let best {
                let c = CGPoint(x: best.el.x + best.el.width * 0.5, y: best.el.y + best.el.height * 0.5)
                return (best.node.id, c)
            }
            return nil
        }

        let edgeEls = active.filter { $0.type == .arrow || $0.type == .line }
        var edges: [DiagramFlowEdge] = []
        var sumDx = 0.0
        var sumDy = 0.0

        for el in edgeEls {
            let pts: [[Double]] = (el.points?.count ?? 0) >= 2
                ? el.points!
                : [[0, 0], [el.width, el.height]]
            let startPt = CGPoint(x: el.x + pts[0][0], y: el.y + pts[0][1])
            let last = pts[pts.count - 1]
            let endPt = CGPoint(x: el.x + last[0], y: el.y + last[1])

            guard let startTarget = resolveEndpoint(bindingElementId: el.startBinding?.elementId, worldPoint: startPt),
                  let endTarget = resolveEndpoint(bindingElementId: el.endBinding?.elementId, worldPoint: endPt) else {
                continue
            }
            if startTarget.nodeId == endTarget.nodeId && el.startBinding?.elementId != el.endBinding?.elementId {
                continue
            }

            let hasStartHead = el.type == .arrow && el.startArrowhead != nil
            let hasEndHead = el.type == .arrow && el.endArrowhead != nil
            let bidirectional = hasStartHead && hasEndHead
            let undirected = el.type == .line || (!hasStartHead && !hasEndHead)

            var from = startTarget.nodeId
            var to = endTarget.nodeId
            var fromCenter = startTarget.center
            var toCenter = endTarget.center

            if hasStartHead && !hasEndHead {
                from = endTarget.nodeId
                to = startTarget.nodeId
                fromCenter = endTarget.center
                toCenter = startTarget.center
            }

            sumDx += Double(toCenter.x - fromCenter.x)
            sumDy += Double(toCenter.y - fromCenter.y)

            var label = readText(boundTextByContainer[el.id])
            if label.isEmpty {
                let mid = pts[pts.count / 2]
                let midWorld = CGPoint(x: el.x + mid[0], y: el.y + mid[1])
                var bestText: ExcalidrawElement?
                var bestDist = 34.0
                for lt in looseTexts where !claimedTextIds.contains(lt.id) {
                    let d = hypot((lt.x + lt.width * 0.5) - Double(midWorld.x), (lt.y + lt.height * 0.5) - Double(midWorld.y))
                    if d < bestDist {
                        bestDist = d
                        bestText = lt
                    }
                }
                if let bestText {
                    claimedTextIds.insert(bestText.id)
                    label = readText(bestText)
                }
            }

            let style: DiagramEdgeStyle
            if el.strokeStyle == StrokeStyle.dashed.rawValue || el.strokeStyle == StrokeStyle.dotted.rawValue {
                style = .dashed
            } else if el.strokeWidth >= 3.5 {
                style = .thick
            } else {
                style = .solid
            }

            edges.append(
                DiagramFlowEdge(
                    from: from,
                    to: to,
                    label: label.isEmpty ? nil : label,
                    style: style,
                    bidirectional: bidirectional,
                    undirected: undirected
                )
            )
        }

        var direction: DiagramFlowDirection = .td
        if !edges.isEmpty {
            if abs(sumDx) >= abs(sumDy) * 1.1 {
                direction = sumDx < 0 ? .rl : .lr
            } else {
                direction = sumDy < 0 ? .bt : .td
            }
        } else if nodeEls.count >= 2 {
            let minX = nodeEls.map(\.x).min() ?? 0
            let maxX = nodeEls.map { $0.x + $0.width }.max() ?? 0
            let minY = nodeEls.map(\.y).min() ?? 0
            let maxY = nodeEls.map { $0.y + $0.height }.max() ?? 0
            direction = (maxX - minX) > (maxY - minY) * 1.15 ? .lr : .td
        }

        return .flowchart(
            DiagramFlowGraph(
                direction: direction,
                subgraphs: subgraphs,
                nodes: nodes,
                edges: edges
            )
        )
    }

    private static func tryExtractSequence(
        active: [ExcalidrawElement],
        boundTextByContainer: [String: ExcalidrawElement],
        looseTexts: [ExcalidrawElement]
    ) -> DiagramSequenceModel? {
        let topRects = active.filter { el in
            guard el.type == .rectangle else { return false }
            let meta = syncMeta(of: el)
            if meta?["diagramKind"]?.stringValue == "sequence" && meta?["role"]?.stringValue == "actor-top" {
                return true
            }
            if el.id.hasSuffix("-top") {
                let base = String(el.id.dropLast(4))
                return active.contains { $0.type == .rectangle && $0.id == "\(base)-bottom" }
            }
            return false
        }.sorted { $0.x < $1.x }

        guard topRects.count >= 2 else { return nil }

        var usedIds = Set<String>()
        var participants: [(id: String, label: String, isActor: Bool, cx: Double)] = []

        for rect in topRects {
            let meta = syncMeta(of: rect)
            let rawBase = meta?["participantId"]?.stringValue
                ?? (rect.id.hasSuffix("-top") ? String(rect.id.dropLast(4)) : rect.id)
            let topLabel = readText(boundTextByContainer[rect.id])
            let label = !topLabel.isEmpty ? topLabel : (meta?["label"]?.stringValue ?? rawBase)
            let isActor = meta?["isActor"]?.boolValue ?? false
            let id = sanitizeIdentifier(rawBase, used: &usedIds, fallbackPrefix: "P")
            participants.append((id: id, label: label, isActor: isActor, cx: rect.x + rect.width * 0.5))
        }

        func nearestParticipantId(_ worldX: Double) -> String {
            participants.min { abs(worldX - $0.cx) < abs(worldX - $1.cx) }!.id
        }

        var claimedTextIds = Set<String>()
        let arrows = active.filter { $0.type == .arrow }.sorted { $0.y < $1.y }
        var messages: [DiagramSequenceMessage] = []

        for arr in arrows {
            let pts: [[Double]] = (arr.points?.count ?? 0) >= 2 ? arr.points! : [[0, 0], [arr.width, arr.height]]
            let startX = arr.x + pts[0][0]
            let endX = arr.x + pts[pts.count - 1][0]
            let from = nearestParticipantId(startX)
            let to = nearestParticipantId(endX)

            var label = readText(boundTextByContainer[arr.id])
            if label.isEmpty {
                let midX = (startX + endX) * 0.5
                let midY = arr.y + (pts[0][1] + pts[pts.count - 1][1]) * 0.5
                var best: ExcalidrawElement?
                var bestDist = 42.0
                for lt in looseTexts where !claimedTextIds.contains(lt.id) {
                    let d = hypot((lt.x + lt.width * 0.5) - midX, (lt.y + lt.height * 0.5) - midY)
                    if d < bestDist {
                        bestDist = d
                        best = lt
                    }
                }
                if let best {
                    claimedTextIds.insert(best.id)
                    label = readText(best)
                }
            }

            let isDashed = arr.strokeStyle == StrokeStyle.dashed.rawValue
                || arr.strokeStyle == StrokeStyle.dotted.rawValue
            messages.append(
                DiagramSequenceMessage(
                    from: from,
                    to: to,
                    label: label.isEmpty ? "message" : label,
                    isDashed: isDashed
                )
            )
        }

        return DiagramSequenceModel(
            participants: participants.map { DiagramSequenceParticipant(id: $0.id, label: $0.label, isActor: $0.isActor) },
            messages: messages
        )
    }

    // MARK: - Serialization (Mermaid & PlantUML)

    public static func serializeMermaid(_ model: DiagramModel) -> String {
        switch model {
        case .sequence(let seq):
            var lines = ["sequenceDiagram"]
            for p in seq.participants {
                let kw = p.isActor ? "actor" : "participant"
                let lbl = escapeMermaid(p.label).replacingOccurrences(of: "<br/>", with: " ")
                if lbl == p.id {
                    lines.append("  \(kw) \(p.id)")
                } else {
                    lines.append("  \(kw) \(p.id) as \(lbl)")
                }
            }
            for msg in seq.messages {
                let arrow = msg.isDashed ? "-->>" : "->>"
                let lbl = escapeMermaid(msg.label.isEmpty ? "message" : msg.label)
                    .replacingOccurrences(of: "<br/>", with: " ")
                lines.append("  \(msg.from)\(arrow)\(msg.to): \(lbl)")
            }
            return lines.joined(separator: "\n") + "\n"

        case .flowchart(let graph):
            var lines = ["flowchart \(graph.direction.rawValue)"]
            var nodesBySubgraph: [String: [DiagramFlowNode]] = [:]
            var topNodes: [DiagramFlowNode] = []

            for n in graph.nodes {
                if let sgId = n.subgraphId {
                    nodesBySubgraph[sgId, default: []].append(n)
                } else {
                    topNodes.append(n)
                }
            }

            for sg in graph.subgraphs {
                lines.append("  subgraph \(sg.id)[\"\(escapeMermaid(sg.label))\"]")
                for child in nodesBySubgraph[sg.id] ?? [] {
                    lines.append("    \(formatMermaidNode(child))")
                }
                lines.append("  end")
            }

            for n in topNodes {
                lines.append("  \(formatMermaidNode(n))")
            }

            for edge in graph.edges {
                lines.append("  \(formatMermaidEdge(edge))")
            }

            for n in graph.nodes {
                var styleParts: [String] = []
                if isCustomHexColor(n.backgroundColor), let bg = n.backgroundColor {
                    styleParts.append("fill:\(bg)")
                }
                if isCustomStrokeColor(n.strokeColor), let stroke = n.strokeColor {
                    styleParts.append("stroke:\(stroke)")
                }
                if !styleParts.isEmpty {
                    lines.append("  style \(n.id) \(styleParts.joined(separator: ","))")
                }
            }

            return lines.joined(separator: "\n") + "\n"
        }
    }

    public static func serializePlantUML(_ model: DiagramModel) -> String {
        switch model {
        case .sequence(let seq):
            var lines = ["@startuml"]
            for p in seq.participants {
                let kw = p.isActor ? "actor" : "participant"
                let lbl = escapePlantUML(p.label).replacingOccurrences(of: "\\n", with: " ")
                lines.append("\(kw) \"\(lbl)\" as \(p.id)")
            }
            for msg in seq.messages {
                let arrow = msg.isDashed ? "-->" : "->"
                let lbl = escapePlantUML(msg.label.isEmpty ? "message" : msg.label)
                    .replacingOccurrences(of: "\\n", with: " ")
                lines.append("\(msg.from) \(arrow) \(msg.to) : \(lbl)")
            }
            lines.append("@enduml")
            return lines.joined(separator: "\n") + "\n"

        case .flowchart(let graph):
            var lines = ["@startuml"]
            if graph.direction == .lr || graph.direction == .rl {
                lines.append("left to right direction")
            } else {
                lines.append("top to bottom direction")
            }

            var nodesBySubgraph: [String: [DiagramFlowNode]] = [:]
            var topNodes: [DiagramFlowNode] = []
            for n in graph.nodes {
                if let sgId = n.subgraphId {
                    nodesBySubgraph[sgId, default: []].append(n)
                } else {
                    topNodes.append(n)
                }
            }

            for sg in graph.subgraphs {
                lines.append("package \"\(escapePlantUML(sg.label))\" as \(sg.id) {")
                for child in nodesBySubgraph[sg.id] ?? [] {
                    lines.append("  \(formatPlantUMLNode(child))")
                }
                lines.append("}")
            }

            for n in topNodes {
                lines.append(formatPlantUMLNode(n))
            }

            for edge in graph.edges {
                lines.append(formatPlantUMLEdge(edge))
            }

            lines.append("@enduml")
            return lines.joined(separator: "\n") + "\n"
        }
    }

    // MARK: - Formatting Helpers

    private static func escapeMermaid(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\"", with: "'")
            .replacingOccurrences(of: "\r\n", with: "<br/>")
            .replacingOccurrences(of: "\n", with: "<br/>")
    }

    private static func formatMermaidNode(_ node: DiagramFlowNode) -> String {
        let lbl = escapeMermaid(node.label)
        switch node.shape {
        case .rounded:
            return "\(node.id)(\"\(lbl)\")"
        case .diamond:
            return "\(node.id){\"\(lbl)\"}"
        case .ellipse:
            return "\(node.id)((\"\(lbl)\"))"
        case .database:
            return "\(node.id)[(\"\(lbl)\")]"
        case .subroutine:
            return "\(node.id)[[\"\(lbl)\"]]"
        case .rectangle:
            return "\(node.id)[\"\(lbl)\"]"
        }
    }

    private static func formatMermaidEdge(_ edge: DiagramFlowEdge) -> String {
        let isDashed = edge.style == .dashed || edge.style == .dotted
        let isThick = edge.style == .thick
        let op: String
        if edge.bidirectional {
            op = isDashed ? "<-.->" : "<-->"
        } else if edge.undirected {
            op = isDashed ? "-.-" : (isThick ? "===" : "---")
        } else {
            op = isDashed ? "-.->" : (isThick ? "==>" : "-->")
        }
        if let label = edge.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            let escaped = escapeMermaid(label).replacingOccurrences(of: "|", with: "/")
            return "\(edge.from) \(op)|\"\(escaped)\"| \(edge.to)"
        }
        return "\(edge.from) \(op) \(edge.to)"
    }

    private static func escapePlantUML(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\"", with: "'")
            .replacingOccurrences(of: "\r\n", with: "\\n")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    private static func formatPlantUMLNode(_ node: DiagramFlowNode) -> String {
        let kw: String
        switch node.shape {
        case .rounded: kw = "card"
        case .diamond: kw = "hexagon"
        case .ellipse: kw = "usecase"
        case .database: kw = "database"
        case .subroutine: kw = "component"
        case .rectangle: kw = "rectangle"
        }
        let lbl = escapePlantUML(node.label)
        let color = isCustomHexColor(node.backgroundColor) ? " \(node.backgroundColor!)" : ""
        return "\(kw) \"\(lbl)\" as \(node.id)\(color)"
    }

    private static func formatPlantUMLEdge(_ edge: DiagramFlowEdge) -> String {
        let isDashed = edge.style == .dashed || edge.style == .dotted
        let isThick = edge.style == .thick
        let op: String
        if edge.bidirectional {
            op = isDashed ? "<..>" : (isThick ? "<==>" : "<-->")
        } else if edge.undirected {
            op = isDashed ? ".." : (isThick ? "==" : "--")
        } else {
            op = isDashed ? "..>" : (isThick ? "==>" : "-->")
        }
        if let label = edge.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return "\(edge.from) \(op) \(edge.to) : \(escapePlantUML(label))"
        }
        return "\(edge.from) \(op) \(edge.to)"
    }

    // MARK: - Layout & Geometry Helpers

    private static func autoSizeShape(_ shape: DiagramNodeShape, label: String, fontSize: Double) -> CGSize {
        let measured = ExcalidrawElement.estimateTextSize(text: label, fontSize: fontSize)
        let tw = Double(measured.width)
        let th = Double(measured.height)
        switch shape {
        case .diamond:
            return CGSize(width: max(tw * 1.45 + 56.0, 150.0), height: max(th * 1.55 + 56.0, 110.0))
        case .ellipse:
            return CGSize(width: max(tw * 1.22 + 52.0, 150.0), height: max(th + 46.0, 80.0))
        case .rectangle, .rounded, .database, .subroutine:
            return CGSize(width: max(tw + 48.0, 168.0), height: max(th + 36.0, 76.0))
        }
    }

    private static func defaultPaletteForShape(_ shape: DiagramNodeShape) -> (stroke: String, bg: String) {
        switch shape {
        case .diamond:
            return ("#e67700", "#fff4e6")
        case .ellipse:
            return ("#2f9e44", "#ebfbee")
        case .database:
            return ("#7950f2", "#f3f0ff")
        case .subroutine:
            return ("#0c8599", "#e3fafc")
        case .rectangle, .rounded:
            return ("#1971c2", "#e7f5ff")
        }
    }

    private static func deterministicSeed(for key: String) -> Int {
        var hash: UInt64 = 14695981039346656037
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        let masked = Int(hash & 0x7FFF_FFFF)
        return masked == 0 ? 1 : masked
    }

    private static func syncMeta(of el: ExcalidrawElement) -> [String: JSONValue]? {
        el.extraFields["customData"]?.objectValue?["diagramSync"]?.objectValue
    }

    private static func collectExistingStyles(_ elements: [ExcalidrawElement]) -> [String: (bg: String?, stroke: String?)] {
        var styles: [String: (bg: String?, stroke: String?)] = [:]
        for el in elements where !el.isDeleted {
            guard el.type == .rectangle || el.type == .ellipse || el.type == .diamond else { continue }
            let key = syncMeta(of: el)?["nodeId"]?.stringValue ?? el.id
            let bg = isCustomHexColor(el.backgroundColor) ? el.backgroundColor : nil
            let stroke = isCustomStrokeColor(el.strokeColor) ? el.strokeColor : nil
            if bg != nil || stroke != nil {
                styles[key] = (bg, stroke)
                if el.id != key {
                    styles[el.id] = (bg, stroke)
                }
            }
        }
        return styles
    }

    private static func readText(_ el: ExcalidrawElement?) -> String {
        guard let el else { return "" }
        if let orig = el.originalText?.trimmingCharacters(in: .whitespacesAndNewlines), !orig.isEmpty {
            return orig
        }
        return el.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func rectContains(_ el: ExcalidrawElement, point: CGPoint, pad: Double) -> Bool {
        let x1 = el.x - pad
        let y1 = el.y - pad
        let x2 = el.x + el.width + pad
        let y2 = el.y + el.height + pad
        return Double(point.x) >= x1 && Double(point.x) <= x2
            && Double(point.y) >= y1 && Double(point.y) <= y2
    }

    private static func distancePointToRect(_ el: ExcalidrawElement, point: CGPoint) -> Double {
        let x1 = el.x
        let y1 = el.y
        let x2 = el.x + el.width
        let y2 = el.y + el.height
        let px = Double(point.x)
        let py = Double(point.y)
        let dx = px < x1 ? x1 - px : (px > x2 ? px - x2 : 0)
        let dy = py < y1 ? y1 - py : (py > y2 ? py - y2 : 0)
        return hypot(dx, dy)
    }

    private static func isCleanIdentifierHint(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 24 else { return false }
        let looksRandom = id.count >= 18
            && id.contains(where: \.isUppercase)
            && id.contains(where: \.isLowercase)
            && id.contains(where: { $0.isNumber || $0 == "_" || $0 == "-" })
        if looksRandom { return false }
        return id.unicodeScalars.allSatisfy { s in
            (s.value >= 0x41 && s.value <= 0x5A)
                || (s.value >= 0x61 && s.value <= 0x7A)
                || (s.value >= 0x30 && s.value <= 0x39)
                || s.value == 0x5F
                || s.value == 0x2D
        }
    }

    // MARK: - Regex Helpers

    private static func matchRegex(
        _ pattern: String,
        in text: String,
        caseInsensitive: Bool = false
    ) -> [String]? {
        let options: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            return nil
        }
        let nsText = text as NSString
        let range = NSRange(location: 0, length: nsText.length)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else {
            return nil
        }
        return (0..<match.numberOfRanges).map { idx in
            let r = match.range(at: idx)
            return r.location == NSNotFound ? "" : nsText.substring(with: r)
        }
    }

    private static func matchRegexPrefix(
        _ pattern: String,
        in text: String
    ) -> (captures: [String], matchLength: Int)? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return nil
        }
        let nsText = text as NSString
        let range = NSRange(location: 0, length: nsText.length)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.range.location == 0 else {
            return nil
        }
        let captures = (0..<match.numberOfRanges).map { idx in
            let r = match.range(at: idx)
            return r.location == NSNotFound ? "" : nsText.substring(with: r)
        }
        let matchedSubstring = nsText.substring(with: match.range)
        return (captures, matchedSubstring.count)
    }

    private static func replacingRegex(
        _ pattern: String,
        in text: String,
        with replacement: String,
        caseInsensitive: Bool = false
    ) -> String {
        let options: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            return text
        }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: replacement)
    }
}
