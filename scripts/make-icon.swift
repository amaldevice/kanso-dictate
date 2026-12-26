#!/usr/bin/env swift
// Reproducible app-icon pipeline for Kanso Dictate.
//
//   swift scripts/make-icon.swift docs/assets/app-icon-1024.png \
//        docs/assets/app-icon-small.svg Sources/KansoDictate/Resources/AppIcon.icns
//
// The large art (3D render) fills the slots from 128 px up; the small, flat
// art fills those of 64 px and below, where 3D shading is unreadable. Both
// must be square and transparent around an 824/1024 rounded tile, because
// macOS shows .icns art as it is.

import AppKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

let args = CommandLine.arguments
guard args.count == 4 else {
    print("usage: swift scripts/make-icon.swift <large.png|svg> <small.png|svg> <output.icns>")
    exit(64)
}

func load(_ path: String) -> NSImage {
    guard let image = NSImage(contentsOfFile: path) else { fail("cannot load \(path)") }
    guard image.size.width == image.size.height else { fail("\(path) must be square, got \(image.size)") }
    return image
}
let large = load(args[1])
let small = load(args[2])
let outPath = args[3]

func writePNG(_ image: NSImage, _ path: String, _ size: Int) throws {
    guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { fail("context") }
    context.interpolationQuality = .high
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    image.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
    NSGraphicsContext.current = nil
    guard let cgImage = context.makeImage(),
          let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
    else { fail("cannot encode \(path)") }
    try png.write(to: URL(fileURLWithPath: path))
}

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("kanso-icon-\(UUID().uuidString)")
let iconset = tmp.appendingPathComponent("AppIcon.iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = points * scale
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        try writePNG(pixels <= 64 ? small : large, iconset.appendingPathComponent(name).path, pixels)
    }
}

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", "-o", outPath, iconset.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { fail("iconutil failed") }
print("wrote \(outPath)")
