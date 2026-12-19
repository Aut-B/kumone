#if os(macOS)
import AppKit

public typealias PlatformImage = NSImage
public typealias PlatformColor = NSColor
public typealias PlatformView = NSView
public typealias PlatformFont = NSFont

public extension PlatformImage {
    /// Renders the image into a circle of the given point diameter.
    func circularCropped(diameter: CGFloat) -> PlatformImage {
        let target = NSImage(size: NSSize(width: diameter, height: diameter))
        target.lockFocus()
        let rect = NSRect(x: 0, y: 0, width: diameter, height: diameter)
        NSBezierPath(ovalIn: rect).addClip()
        let sourceAspect = size.width / max(size.height, 1)
        var drawRect = rect
        if sourceAspect > 1 {
            drawRect.size.width = diameter * sourceAspect
            drawRect.origin.x = -(drawRect.width - diameter) / 2
        } else if sourceAspect < 1 {
            drawRect.size.height = diameter / sourceAspect
            drawRect.origin.y = -(drawRect.height - diameter) / 2
        }
        draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1)
        target.unlockFocus()
        return target
    }

    var cgImageRef: CGImage? {
        var rect = NSRect(origin: .zero, size: size)
        return cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }
}

public enum Platform {
    public static var isReduceMotionEnabled: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    public static func copyToPasteboard(string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }
}

#elseif os(iOS)
import UIKit

public typealias PlatformImage = UIImage
public typealias PlatformColor = UIColor
public typealias PlatformView = UIView
public typealias PlatformFont = UIFont

public extension PlatformImage {
    /// Renders the image into a circle of the given point diameter.
    func circularCropped(diameter: CGFloat) -> PlatformImage {
        let size = CGSize(width: diameter, height: diameter)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { _ in
            let rect = CGRect(origin: .zero, size: size)
            UIBezierPath(ovalIn: rect).addClip()
            let sourceAspect = self.size.width / max(self.size.height, 1)
            var drawRect = rect
            if sourceAspect > 1 {
                drawRect.size.width = diameter * sourceAspect
                drawRect.origin.x = -(drawRect.width - diameter) / 2
            } else if sourceAspect < 1 {
                drawRect.size.height = diameter / sourceAspect
                drawRect.origin.y = -(drawRect.height - diameter) / 2
            }
            self.draw(in: drawRect)
        }
    }

    var cgImageRef: CGImage? {
        cgImage
    }
}

public enum Platform {
    public static var isReduceMotionEnabled: Bool {
        UIAccessibility.isReduceMotionEnabled
    }

    public static func copyToPasteboard(string: String) {
        UIPasteboard.general.string = string
    }
}
#endif


import os
import SwiftUI

// MARK: - iOS 15 compatibility shims
//
// `ContinuousClock`, `OSAllocatedUnfairLock`, `Duration` and Swift `Regex`
// are iOS 16+. The deployment target is iOS 15, so these drop-in stand-ins
// keep call sites' shapes unchanged.

struct CompatInstant: Sendable, Hashable, Equatable, Comparable {
    let date: Date
    init() { self.date = Date() }
    static var now: CompatInstant { CompatInstant() }
    static func < (lhs: CompatInstant, rhs: CompatInstant) -> Bool { lhs.date < rhs.date }
    func duration(to other: CompatInstant) -> TimeInterval {
        other.date.timeIntervalSince(self.date)
    }
}

struct CompatElapsed: Sendable { let milliseconds: Int }

extension CompatInstant {
    static func - (lhs: CompatInstant, rhs: CompatInstant) -> CompatElapsed {
        CompatElapsed(milliseconds: Int((lhs.date.timeIntervalSince(rhs.date) * 1000).rounded()))
    }
}

enum CompatClock {
    static var now: CompatInstant { .now }
    typealias Instant = CompatInstant
}

final class CompatUnfairLock<Value>: @unchecked Sendable {
    private var value: Value
    private var unfairLock = os_unfair_lock()
    init(initialState: Value) { self.value = initialState }
    func withLock<T>(_ body: (inout Value) throws -> T) rethrows -> T {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }
        return try body(&value)
    }
}

struct CompatViewThatFits<Wide: View, Narrow: View>: View {
    @ViewBuilder var wide: () -> Wide
    @ViewBuilder var narrow: () -> Narrow
    var body: some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            ViewThatFits(in: .horizontal) { wide(); narrow() }
        } else {
            wide()
        }
    }
}

/// mm:ss for a millisecond value.
enum CompatDuration {
    static func mmss(_ milliseconds: Int) -> String {
        guard milliseconds > 0 else { return "--:--" }
        let total = milliseconds / 1000
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

extension View {
    /// `autocorrectionDisabled` is iOS 16+; older systems keep the default.
    func compatAutocorrectionDisabled() -> AnyView {
        if #available(iOS 16.0, macOS 13.0, *) {
            return AnyView(self.autocorrectionDisabled())
        }
        return AnyView(self)
    }
}

/// iOS 15 SwiftUI navigation fallback for the grafted plugin/favorites pages.
struct AppNavStack<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            NavigationStack { content() }
        } else {
            NavigationView { content() }
                .navigationViewStyle(.stack)
        }
    }
}
