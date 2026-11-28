#!/usr/bin/env swift
// Generates the macOS AppIcon.icns for Excalidraw Studio.
//
// Usage:
//   swift scripts/generate-app-icon.swift [output.icns]
//   swift scripts/generate-app-icon.swift --output build/AppIcon.icns [--preview-png /tmp/preview.png]
//
// Design:
//   macOS continuous squircle in Excalidraw indigo (#6965db) gradient with subtle canvas dot grid,
//   specular rim, hand-drawn sketchy rounded rectangle + diamond + curved arrow, and a tilted
//   drafting pencil trailing a luminous sketch stroke.

import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// MARK: - CLI Argument Parsing

struct CLIOptions {
    var outputPath: String = "build/AppIcon.icns"
    var previewPNGPath: String? = nil
}

func parseArguments(_ args: [String]) -> CLIOptions {
    var options = CLIOptions()
    var positional: [String] = []
    var i = 1
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "-o", "--output":
            i += 1
            guard i < args.count else {
                fputs("error: missing value for \(arg)\n", stderr)
                exit(2)
            }
            options.outputPath = args[i]
        case "--preview-png":
            i += 1
            guard i < args.count else {
                fputs("error: missing value for --preview-png\n", stderr)
                exit(2)
            }
            options.previewPNGPath = args[i]
        case "-h", "--help":
            print(
                """
                Usage: generate-app-icon.swift [output.icns] [--output <path>] [--preview-png <path>]

                Generates a macOS AppIcon.icns for Excalidraw Studio using CoreGraphics + ImageIO + iconutil.
                Default output path: build/AppIcon.icns
                """
            )
            exit(0)
        default:
            if arg.hasPrefix("-") {
                fputs("error: unknown option '\(arg)'\n", stderr)
                exit(2)
            }
            positional.append(arg)
        }
        i += 1
    }
    if let firstPositional = positional.first {
        options.outputPath = firstPositional
    }
    return options
}

// MARK: - Color & Geometry Helpers

let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(colorSpace: sRGBColorSpace, components: [r / 255.0, g / 255.0, b / 255.0, a])!
}

/// Builds Apple's native macOS continuous-corner squircle inside `rect`
/// (`cornerRadius = 22.37%` of tile width, matching macOS Sequoia HIG Dock icons).
func makeSquirclePath(in rect: CGRect, cornerRatio: CGFloat = 0.2237) -> CGPath {
    let radius = min(rect.width, rect.height) * cornerRatio
    return RoundedRectangle(cornerRadius: radius, style: .continuous)
        .path(in: rect)
        .cgPath
}

func drawLinearGradient(
    in ctx: CGContext,
    colors: [CGColor],
    locations: [CGFloat],
    start: CGPoint,
    end: CGPoint
) {
    guard let gradient = CGGradient(
        colorsSpace: sRGBColorSpace,
        colors: colors as CFArray,
        locations: locations
    ) else { return }
    ctx.drawLinearGradient(
        gradient,
        start: start,
        end: end,
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
}

func drawRadialGlow(
    in ctx: CGContext,
    center: CGPoint,
    radius: CGFloat,
    innerColor: CGColor,
    midColor: CGColor? = nil,
    outerColor: CGColor
) {
    let colors: [CGColor]
    let locations: [CGFloat]
    if let midColor {
        colors = [innerColor, midColor, outerColor]
        locations = [0.0, 0.45, 1.0]
    } else {
        colors = [innerColor, outerColor]
        locations = [0.0, 1.0]
    }
    guard let gradient = CGGradient(
        colorsSpace: sRGBColorSpace,
        colors: colors as CFArray,
        locations: locations
    ) else { return }
    ctx.drawRadialGradient(
        gradient,
        startCenter: center,
        startRadius: 0,
        endCenter: center,
        endRadius: radius,
        options: [.drawsAfterEndLocation]
    )
}

/// Strokes a path with two slightly offset hand-drawn passes to evoke Excalidraw's RoughJS aesthetic.
func strokeSketchyPath(
    _ path: CGPath,
    in ctx: CGContext,
    color: CGColor,
    lineWidth: CGFloat,
    secondaryAlpha: CGFloat = 0.45
) {
    ctx.saveGState()
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    // Primary stroke
    ctx.setStrokeColor(color)
    ctx.setLineWidth(lineWidth)
    ctx.addPath(path)
    ctx.strokePath()

    // Subtle secondary hand-drawn double-stroke offset
    ctx.translateBy(x: lineWidth * 0.28, y: -lineWidth * 0.22)
    ctx.setAlpha(secondaryAlpha)
    ctx.setLineWidth(lineWidth * 0.72)
    ctx.addPath(path)
    ctx.strokePath()
    ctx.restoreGState()
}

// MARK: - Excalidraw Studio Artwork (1024x1024 Design Space)

func renderIcon(pixelSize: Int) -> CGImage? {
    guard let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: sRGBColorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        return nil
    }

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    let scale = CGFloat(pixelSize) / 1024.0
    ctx.scaleBy(x: scale, y: scale)

    let isTiny = pixelSize <= 32
    let isSmall = pixelSize <= 64
    let strokeBoost: CGFloat = isTiny ? 1.55 : (isSmall ? 1.2 : 1.0)

    // macOS HIG squircle tile (824x824 centered inside 1024x1024 canvas).
    let tileRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let squircle = makeSquirclePath(in: tileRect)

    // 1. Soft macOS Dock drop shadow behind the squircle
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -14 * scale),
        blur: 24 * scale,
        color: rgba(24, 18, 72, 0.42)
    )
    ctx.addPath(squircle)
    ctx.setFillColor(rgba(54, 48, 150, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Clip to squircle for all interior artwork
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    // 2a. Rich Excalidraw indigo (#6965db) multi-stop diagonal gradient
    drawLinearGradient(
        in: ctx,
        colors: [
            rgba(128, 123, 246, 1.0), // Luminous periwinkle highlight
            rgba(105, 101, 219, 1.0), // Signature Excalidraw #6965db
            rgba(76, 70, 186, 1.0),   // Rich royal indigo
            rgba(48, 43, 138, 1.0)    // Deep midnight indigo anchor
        ],
        locations: [0.0, 0.34, 0.72, 1.0],
        start: CGPoint(x: 140, y: 924),
        end: CGPoint(x: 880, y: 100)
    )

    // 2b. Soft atmospheric radial accents
    drawRadialGlow(
        in: ctx,
        center: CGPoint(x: 320, y: 740),
        radius: 390,
        innerColor: rgba(196, 181, 253, 0.32),
        midColor: rgba(139, 135, 255, 0.14),
        outerColor: rgba(139, 135, 255, 0.0)
    )
    drawRadialGlow(
        in: ctx,
        center: CGPoint(x: 730, y: 310),
        radius: 360,
        innerColor: rgba(255, 236, 153, 0.22),
        midColor: rgba(165, 216, 255, 0.10),
        outerColor: rgba(165, 216, 255, 0.0)
    )

    // 2c. Subtle Excalidraw canvas dot grid (omitted on small sizes for crispness)
    if !isSmall {
        ctx.saveGState()
        let step: CGFloat = 54
        var gx: CGFloat = 154
        while gx <= 870 {
            var gy: CGFloat = 154
            while gy <= 870 {
                let dx = gx - 512
                let dy = gy - 512
                let dist = sqrt(dx * dx + dy * dy)
                let fade = max(0.0, 1.0 - dist / 460.0)
                if fade > 0.05 {
                    ctx.setFillColor(rgba(255, 255, 255, 0.16 * fade))
                    ctx.fillEllipse(in: CGRect(x: gx - 2.0, y: gy - 2.0, width: 4.0, height: 4.0))
                }
                gy += step
            }
            gx += step
        }
        ctx.restoreGState()
    }

    // 3. Hand-Drawn Sketchy Shapes + Curved Arrow Motif (Left / Center-Left)
    drawSketchDiagramMotif(in: ctx, isTiny: isTiny, isSmall: isSmall, strokeBoost: strokeBoost)

    // 4. Tilted Drafting Pencil + Expressive Freehand Ink Ribbon (Right / Bottom-Center)
    drawPencilAndRibbon(in: ctx, isTiny: isTiny, strokeBoost: strokeBoost)

    // 5. Top specular glass sheen
    ctx.saveGState()
    drawLinearGradient(
        in: ctx,
        colors: [
            rgba(255, 255, 255, 0.22),
            rgba(255, 255, 255, 0.05),
            rgba(255, 255, 255, 0.0)
        ],
        locations: [0.0, 0.22, 0.48],
        start: CGPoint(x: 512, y: 924),
        end: CGPoint(x: 512, y: 460)
    )
    ctx.restoreGState()

    // 6. Crisp inner squircle specular rim
    ctx.saveGState()
    let borderRect = tileRect.insetBy(dx: 2.5, dy: 2.5)
    let borderPath = makeSquirclePath(in: borderRect)
    let strokedBorder = borderPath.copy(
        strokingWithWidth: 5.0,
        lineCap: .round,
        lineJoin: .round,
        miterLimit: 4
    )
    ctx.addPath(strokedBorder)
    ctx.clip()
    drawLinearGradient(
        in: ctx,
        colors: [
            rgba(255, 255, 255, 0.56),
            rgba(208, 191, 255, 0.26),
            rgba(165, 216, 255, 0.22),
            rgba(28, 22, 92, 0.45)
        ],
        locations: [0.0, 0.35, 0.72, 1.0],
        start: CGPoint(x: 512, y: 924),
        end: CGPoint(x: 512, y: 100)
    )
    ctx.restoreGState()

    ctx.restoreGState() // End squircle clip

    return ctx.makeImage()
}

func drawSketchDiagramMotif(
    in ctx: CGContext,
    isTiny: Bool,
    isSmall: Bool,
    strokeBoost: CGFloat
) {
    // 3a. Top-left hand-drawn rounded rectangle node
    let rectBox = CGRect(x: 204, y: 562, width: 256, height: 174)
    let rectPath = CGPath(roundedRect: rectBox, cornerWidth: 32, cornerHeight: 32, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 16, color: rgba(25, 20, 88, 0.30))
    ctx.addPath(rectPath)
    ctx.setFillColor(rgba(255, 255, 255, 0.17))
    ctx.fillPath()
    ctx.restoreGState()

    // Subtle hachure fill accent lines inside the rectangle (skipped at tiny sizes)
    if !isSmall {
        ctx.saveGState()
        ctx.addPath(rectPath)
        ctx.clip()
        ctx.setStrokeColor(rgba(208, 191, 255, 0.24))
        ctx.setLineWidth(5.5)
        ctx.setLineCap(.round)
        var offset: CGFloat = -160
        while offset < 340 {
            ctx.move(to: CGPoint(x: rectBox.minX + offset, y: rectBox.minY - 20))
            ctx.addLine(to: CGPoint(x: rectBox.minX + offset + 180, y: rectBox.maxY + 20))
            offset += 36
        }
        ctx.strokePath()
        ctx.restoreGState()
    }

    strokeSketchyPath(
        rectPath,
        in: ctx,
        color: rgba(255, 255, 255, 0.96),
        lineWidth: 16.0 * strokeBoost
    )

    // 3b. Bottom-left hand-drawn diamond node (decision shape with pastel mint glow)
    let dCenter = CGPoint(x: 332, y: 312)
    let dRx: CGFloat = 116
    let dRy: CGFloat = 96
    let diamondPath = CGMutablePath()
    diamondPath.move(to: CGPoint(x: dCenter.x, y: dCenter.y + dRy))
    diamondPath.addQuadCurve(
        to: CGPoint(x: dCenter.x + dRx, y: dCenter.y),
        control: CGPoint(x: dCenter.x + dRx * 0.56, y: dCenter.y + dRy * 0.52)
    )
    diamondPath.addQuadCurve(
        to: CGPoint(x: dCenter.x, y: dCenter.y - dRy),
        control: CGPoint(x: dCenter.x + dRx * 0.54, y: dCenter.y - dRy * 0.54)
    )
    diamondPath.addQuadCurve(
        to: CGPoint(x: dCenter.x - dRx, y: dCenter.y),
        control: CGPoint(x: dCenter.x - dRx * 0.55, y: dCenter.y - dRy * 0.52)
    )
    diamondPath.addQuadCurve(
        to: CGPoint(x: dCenter.x, y: dCenter.y + dRy),
        control: CGPoint(x: dCenter.x - dRx * 0.54, y: dCenter.y + dRy * 0.54)
    )
    diamondPath.closeSubpath()

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 16, color: rgba(25, 20, 88, 0.28))
    ctx.addPath(diamondPath)
    ctx.setFillColor(rgba(178, 242, 187, 0.24)) // Excalidraw Open Color pastel green tint
    ctx.fillPath()
    ctx.restoreGState()

    strokeSketchyPath(
        diamondPath,
        in: ctx,
        color: rgba(235, 251, 238, 0.96),
        lineWidth: 15.0 * strokeBoost
    )

    // 3c. Curved sketchy arrow connecting top-left rectangle down to diamond
    let arrowPath = CGMutablePath()
    arrowPath.move(to: CGPoint(x: 326, y: 554))
    arrowPath.addQuadCurve(
        to: CGPoint(x: 332, y: 422),
        control: CGPoint(x: 312, y: 492)
    )
    strokeSketchyPath(
        arrowPath,
        in: ctx,
        color: rgba(255, 255, 255, 0.95),
        lineWidth: 14.0 * strokeBoost
    )

    // Hand-drawn open chevron arrowhead pointing down onto the diamond
    let chevron = CGMutablePath()
    chevron.move(to: CGPoint(x: 302, y: 454))
    chevron.addLine(to: CGPoint(x: 332, y: 420))
    chevron.addLine(to: CGPoint(x: 360, y: 456))
    strokeSketchyPath(
        chevron,
        in: ctx,
        color: rgba(255, 255, 255, 0.96),
        lineWidth: 13.5 * strokeBoost
    )

    // 3d. Secondary expressive connector sweeping from rectangle toward right canvas
    if !isTiny {
        let rightArrow = CGMutablePath()
        rightArrow.move(to: CGPoint(x: 472, y: 650))
        rightArrow.addCurve(
            to: CGPoint(x: 616, y: 626),
            control1: CGPoint(x: 528, y: 668),
            control2: CGPoint(x: 576, y: 658)
        )
        strokeSketchyPath(
            rightArrow,
            in: ctx,
            color: rgba(165, 216, 255, 0.92),
            lineWidth: 12.5 * strokeBoost
        )

        let rightTip = CGMutablePath()
        rightTip.move(to: CGPoint(x: 584, y: 654))
        rightTip.addLine(to: CGPoint(x: 619, y: 625))
        rightTip.addLine(to: CGPoint(x: 582, y: 602))
        strokeSketchyPath(
            rightTip,
            in: ctx,
            color: rgba(165, 216, 255, 0.95),
            lineWidth: 12.0 * strokeBoost
        )
    }
}

func drawPencilAndRibbon(in ctx: CGContext, isTiny: Bool, strokeBoost: CGFloat) {
    // Flowing freehand ink stroke emerging from the pencil tip across lower-right canvas
    let ribbonPath = CGMutablePath()
    ribbonPath.move(to: CGPoint(x: 468, y: 266))
    ribbonPath.addCurve(
        to: CGPoint(x: 618, y: 318),
        control1: CGPoint(x: 518, y: 220),
        control2: CGPoint(x: 562, y: 342)
    )
    ribbonPath.addCurve(
        to: CGPoint(x: 782, y: 256),
        control1: CGPoint(x: 676, y: 294),
        control2: CGPoint(x: 724, y: 218)
    )

    // Soft glow behind freehand ribbon
    ctx.saveGState()
    ctx.setLineCap(.round)
    ctx.setStrokeColor(rgba(255, 236, 153, 0.34))
    ctx.setLineWidth(30.0 * strokeBoost)
    ctx.addPath(ribbonPath)
    ctx.strokePath()

    ctx.setStrokeColor(rgba(255, 243, 191, 0.96))
    ctx.setLineWidth(15.0 * strokeBoost)
    ctx.addPath(ribbonPath)
    ctx.strokePath()
    ctx.restoreGState()

    // Tilted iconic drafting pencil / stylus pointing cleanly at (570, 326)
    ctx.saveGState()
    ctx.translateBy(x: 696, y: 526)
    ctx.rotate(by: -0.68) // Diagonal tilt toward bottom-left tip

    let bodyWidth: CGFloat = isTiny ? 104 : 92
    let halfW = bodyWidth * 0.5
    let bodyTop: CGFloat = 172
    let bodyBottom: CGFloat = -112
    let tipY: CGFloat = -228

    // Shadow behind pencil
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 10, height: -18), blur: 24, color: rgba(18, 12, 68, 0.46))
    let silhouette = CGMutablePath()
    silhouette.move(to: CGPoint(x: -halfW, y: bodyTop + 56))
    silhouette.addLine(to: CGPoint(x: halfW, y: bodyTop + 56))
    silhouette.addLine(to: CGPoint(x: halfW, y: bodyBottom))
    silhouette.addLine(to: CGPoint(x: 0, y: tipY))
    silhouette.addLine(to: CGPoint(x: -halfW, y: bodyBottom))
    silhouette.closeSubpath()
    ctx.addPath(silhouette)
    ctx.setFillColor(rgba(40, 35, 110, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Eraser cap (warm coral pink rounded cap)
    let eraserRect = CGRect(x: -halfW, y: bodyTop + 18, width: bodyWidth, height: 60)
    let eraserPath = CGPath(roundedRect: eraserRect, cornerWidth: 22, cornerHeight: 22, transform: nil)
    ctx.saveGState()
    ctx.addPath(eraserPath)
    ctx.clip()
    drawLinearGradient(
        in: ctx,
        colors: [rgba(255, 168, 168, 1.0), rgba(250, 112, 112, 1.0), rgba(224, 78, 86, 1.0)],
        locations: [0.0, 0.5, 1.0],
        start: CGPoint(x: -halfW, y: bodyTop + 48),
        end: CGPoint(x: halfW, y: bodyTop + 48)
    )
    ctx.restoreGState()

    // Metallic ferrule band
    let ferruleRect = CGRect(x: -halfW, y: bodyTop - 22, width: bodyWidth, height: 48)
    ctx.saveGState()
    ctx.clip(to: ferruleRect)
    drawLinearGradient(
        in: ctx,
        colors: [rgba(241, 245, 249, 1.0), rgba(203, 213, 225, 1.0), rgba(148, 163, 184, 1.0)],
        locations: [0.0, 0.55, 1.0],
        start: CGPoint(x: -halfW, y: bodyTop),
        end: CGPoint(x: halfW, y: bodyTop)
    )
    ctx.restoreGState()

    // Main faceted pencil barrel (luminous warm gold-amber contrasting vividly against indigo)
    let barrelRect = CGRect(x: -halfW, y: bodyBottom, width: bodyWidth, height: (bodyTop - 22) - bodyBottom)
    ctx.saveGState()
    ctx.clip(to: barrelRect)
    drawLinearGradient(
        in: ctx,
        colors: [
            rgba(255, 243, 191, 1.0), // Crisp highlight facet
            rgba(255, 212, 59, 1.0),  // Rich golden center
            rgba(240, 140, 0, 1.0)    // Warm amber shadow edge
        ],
        locations: [0.0, 0.48, 1.0],
        start: CGPoint(x: -halfW, y: 0),
        end: CGPoint(x: halfW, y: 0)
    )
    // Subtle vertical flute line for faceted realism
    if !isTiny {
        ctx.setFillColor(rgba(255, 255, 255, 0.25))
        ctx.fill(CGRect(x: -halfW + 10, y: bodyBottom, width: 16, height: barrelRect.height))
    }
    ctx.restoreGState()

    // Wooden sharpened cone
    let conePath = CGMutablePath()
    conePath.move(to: CGPoint(x: -halfW, y: bodyBottom))
    conePath.addLine(to: CGPoint(x: halfW, y: bodyBottom))
    conePath.addLine(to: CGPoint(x: 0, y: tipY))
    conePath.closeSubpath()

    ctx.saveGState()
    ctx.addPath(conePath)
    ctx.clip()
    drawLinearGradient(
        in: ctx,
        colors: [rgba(255, 244, 230, 1.0), rgba(247, 215, 181, 1.0), rgba(222, 174, 130, 1.0)],
        locations: [0.0, 0.55, 1.0],
        start: CGPoint(x: -halfW, y: bodyBottom - 40),
        end: CGPoint(x: halfW, y: bodyBottom - 40)
    )
    // Graphite tip inside cone clip
    ctx.setFillColor(rgba(30, 30, 36, 1.0))
    ctx.fill(CGRect(x: -halfW, y: tipY - 4, width: bodyWidth, height: 46))
    ctx.restoreGState()

    // Crisp outer chalk stroke around pencil silhouette for cohesive sketched look
    let outline = CGMutablePath()
    outline.addRoundedRect(in: CGRect(x: -halfW, y: bodyBottom, width: bodyWidth, height: (bodyTop + 78) - bodyBottom), cornerWidth: 18, cornerHeight: 18)
    ctx.setStrokeColor(rgba(255, 255, 255, 0.50))
    ctx.setLineWidth(4.5 * strokeBoost)
    ctx.addPath(outline)
    ctx.strokePath()

    ctx.restoreGState()
}

// MARK: - PNG Writing & iconutil Packaging

func writePNG(_ image: CGImage, to url: URL) throws {
    guard let destination = CGImageDestinationCreateWithURL(
        url as CFURL,
        UTType.png.identifier as CFString,
        1,
        nil
    ) else {
        throw NSError(
            domain: "GenerateAppIcon",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG image destination at \(url.path)"]
        )
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
        throw NSError(
            domain: "GenerateAppIcon",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG at \(url.path)"]
        )
    }
}

func runIconutil(iconsetURL: URL, outputICNSURL: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    process.arguments = ["-c", "icns", iconsetURL.path, "-o", outputICNSURL.path]

    let stderrPipe = Pipe()
    process.standardError = stderrPipe
    try process.run()
    process.waitUntilExit()

    if process.terminationStatus != 0 {
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrText = String(data: stderrData, encoding: .utf8) ?? ""
        throw NSError(
            domain: "GenerateAppIcon",
            code: Int(process.terminationStatus),
            userInfo: [NSLocalizedDescriptionKey: "iconutil failed (exit \(process.terminationStatus)): \(stderrText)"]
        )
    }
}

// MARK: - Main Execution

let options = parseArguments(CommandLine.arguments)
let fm = FileManager.default
let outputURL = URL(fileURLWithPath: options.outputPath).standardizedFileURL

try fm.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)

let tempBaseURL = fm.temporaryDirectory.appendingPathComponent("excalidraw-icon-\(UUID().uuidString)", isDirectory: true)
let iconsetURL = tempBaseURL.appendingPathComponent("AppIcon.iconset", isDirectory: true)
try fm.createDirectory(at: iconsetURL, withIntermediateDirectories: true)
defer {
    try? fm.removeItem(at: tempBaseURL)
}

let iconSlots: [(filename: String, pixels: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

var renderedImages: [Int: CGImage] = [:]

for slot in iconSlots {
    let image: CGImage
    if let cached = renderedImages[slot.pixels] {
        image = cached
    } else {
        guard let created = renderIcon(pixelSize: slot.pixels) else {
            fputs("error: failed to render \(slot.pixels)x\(slot.pixels) icon image\n", stderr)
            exit(1)
        }
        renderedImages[slot.pixels] = created
        image = created
    }
    try writePNG(image, to: iconsetURL.appendingPathComponent(slot.filename))
}

if let previewPath = options.previewPNGPath, let heroImage = renderedImages[1024] {
    let previewURL = URL(fileURLWithPath: previewPath).standardizedFileURL
    try fm.createDirectory(at: previewURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try writePNG(heroImage, to: previewURL)
}

try runIconutil(iconsetURL: iconsetURL, outputICNSURL: outputURL)

let attrs = try fm.attributesOfItem(atPath: outputURL.path)
let byteCount = (attrs[.size] as? NSNumber)?.intValue ?? 0
print("Generated \(outputURL.path) (\(byteCount) bytes, 10 iconset representations)")
