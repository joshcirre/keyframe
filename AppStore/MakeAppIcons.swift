#!/usr/bin/env swift
// Run from the project root with swift AppStore/MakeAppIcons.swift.
// The opaque iOS asset is the master. The system masks it on iPad and iPhone.
// Mac catalog sizes have their own inset, with room around the Dock silhouette.
import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct Catalog: Decodable {
    struct Image: Decodable {
        let size: String
        let scale: String
        let filename: String
    }
    let images: [Image]
}

let project = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let master = project.appending(path: "iOS/Keyframe/Assets.xcassets/AppIcon.appiconset/AppIcon.png")
let mac = project.appending(path: "KeyframeMac/Assets.xcassets/AppIcon.appiconset")
let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: mac.appending(path: "Contents.json")))
guard let file = CGImageSourceCreateWithURL(master as CFURL, nil),
      let art = CGImageSourceCreateImageAtIndex(file, 0, nil),
      art.width == 1024, art.height == art.width, art.alphaInfo == .none || art.alphaInfo == .noneSkipLast else {
    fatalError("Use an opaque square RGB PNG with 1024 pixels per side.")
}

func writeIcon(_ size: Int, to url: URL, inset: Bool) {
    let info: CGImageAlphaInfo = inset ? .premultipliedLast : .noneSkipLast
    let canvas = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                           space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info.rawValue)!
    canvas.interpolationQuality = .high
    let rect = CGRect(x: 0, y: 0, width: size, height: size)
    let margin = inset ? (CGFloat(size) * 100 / 1024).rounded() : 0
    let frame = rect.insetBy(dx: margin, dy: margin)
    if inset {
        let corner = RoundedRectangle(cornerRadius: frame.width * 0.224, style: .continuous)
        canvas.addPath(corner.path(in: frame).cgPath)
        canvas.clip()
    }
    canvas.draw(art, in: frame)
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, canvas.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(dest), url.lastPathComponent)
}

for item in catalog.images {
    let side = Int(item.size.split(separator: "x")[0])! * Int(item.scale.dropLast())!
    writeIcon(side, to: mac.appending(path: item.filename), inset: true)
    if side == 1024 {
        try Data(contentsOf: mac.appending(path: item.filename))
            .write(to: project.appending(path: "AppStore/Mac-AppIcon-1024.png"), options: .atomic)
    }
}
writeIcon(512, to: project.appending(path: "website/public/keyframe-app-icon.png"), inset: false)
