// Renders design/icon.svg as the app icon. Run from the project folder: swift Tools/make_icon.swift
import AppKit

let context = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
NSImage(contentsOfFile: "design/icon.svg")!.draw(in: NSRect(x: 0, y: 0, width: 1024, height: 1024))
let png = NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
try png.write(to: URL(fileURLWithPath: "FreerideCamera/Resources/Assets.xcassets/AppIcon.appiconset/icon.png"))
