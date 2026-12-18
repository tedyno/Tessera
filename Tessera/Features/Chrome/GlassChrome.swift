import SwiftUI
import AppKit

/// The window-wide colour backdrop the Liquid Glass chrome floats on: a
/// behind-window frosted layer (whatever windows/wallpaper sit behind the
/// app, blurred) tinted by a rich mesh gradient — deep blues and purples in
/// dark mode, airy blue-pink in light. The gradient keeps the design's hue;
/// the blur underneath lets the surroundings glow through it.
struct TesseraBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme
    /// The chosen backdrop style; `.none` shows only the frosted blur.
    @AppStorage(BackdropStyle.key) private var backdropRaw = BackdropStyle.monokai.rawValue
    /// When false, skip the behind-window frost. Standard titled windows (the
    /// Settings sheet) render that frost as an opaque band that clashes with the
    /// toolbar strip, leaving a hard seam — there the gradient alone fills the
    /// window edge to edge.
    var frosted = true

    var body: some View {
        let style = BackdropStyle(rawValue: backdropRaw) ?? .monokai
        ZStack {
            if frosted { BehindWindowBlur() }
            if style == .none {
                // No gradient. On the main window the frost is the surface; in a
                // titled window (Settings) draw nothing and keep the native window
                // appearance — a flat solid fill looked dull.
                Color.clear
            } else {
                Self.gradient(for: colorScheme, style: style)
                    // Over the frost the gradient is a translucent tint; without
                    // it (Settings) the gradient is the opaque fill.
                    .opacity(frosted ? 0.8 : 1)
            }
        }
        .ignoresSafeArea()
    }

    /// The 3×3 mesh control points, shared by every style.
    static let meshPoints: [SIMD2<Float>] = [
        [0, 0], [0.5, 0], [1, 0],
        [0, 0.5], [0.55, 0.45], [1, 0.5],
        [0, 1], [0.5, 1], [1, 1],
    ]

    /// The bare gradient for a style, reusable where the environment can't supply
    /// the scheme (offscreen export rendering). `.none` yields its solid fill.
    @ViewBuilder
    static func gradient(for scheme: ColorScheme,
                         style: BackdropStyle = .current) -> some View {
        if style == .none {
            style.solidFill(for: scheme)
        } else {
            MeshGradient(width: 3, height: 3, points: meshPoints,
                         colors: style.meshColors(for: scheme))
        }
    }
}

/// Frosts whatever sits behind the window — other windows and the wallpaper.
private struct BehindWindowBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .underWindowBackground
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// A floating rounded card over the backdrop — the sidebar panels (and later
/// sheets) share this chrome: frosted fill, hairline edge, soft drop shadow.
struct FloatingPanel: ViewModifier {
    /// Floor for the concentric radius. Away from a window corner the container
    /// resolves to a small — or zero — radius, and a square-cornered card isn't
    /// the look; this keeps the card's own rounding wherever it sits.
    var cornerRadius: CGFloat = 16
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(BackdropStyle.key) private var backdropRaw = BackdropStyle.monokai.rawValue

    func body(content: Content) -> some View {
        // Concentric corners: a card tucked against the window's rounded corner
        // now curves in step with it rather than holding a fixed radius, so the
        // gap between card and window edge stays even all the way round.
        let shape = ConcentricRectangle(corners: .concentric(minimum: .fixed(cornerRadius)))
        let style = BackdropStyle(rawValue: backdropRaw) ?? .monokai
        content
            .scrollContentBackground(.hidden)
            .clipShape(shape)
            // Real Liquid Glass frost, but with the theme's own colour laid on top
            // of it as a plain (non-vibrancy) wash. The glass alone greys out when
            // the window goes inactive; the colour wash doesn't, so the card keeps
            // its theme hue whether or not the app is active.
            .background {
                Color.clear
                    .glassEffect(.regular, in: shape)
                    .overlay {
                        shape.fill(style.panelTint(for: colorScheme)
                            .opacity(colorScheme == .dark ? 0.62 : 0.5))
                    }
            }
            .shadow(color: .black.opacity(0.22), radius: 16, y: 6)
    }
}

extension View {
    func floatingPanel(cornerRadius: CGFloat = 16) -> some View {
        modifier(FloatingPanel(cornerRadius: cornerRadius))
    }
}

/// Backs a presented sheet with the app's window backdrop, so modals carry the
/// chosen theme instead of the default flat sheet material. `.none` keeps the
/// native material (the main window's frost has no gradient to echo).
private struct TesseraModalBackground: ViewModifier {
    @AppStorage(BackdropStyle.key) private var backdropRaw = BackdropStyle.monokai.rawValue

    func body(content: Content) -> some View {
        let style = BackdropStyle(rawValue: backdropRaw) ?? .monokai
        return Group {
            if style == .none {
                content
            } else {
                content.presentationBackground {
                    TesseraBackdrop(frosted: false).ignoresSafeArea()
                }
            }
        }
    }
}

extension View {
    /// Gives a presented sheet the themed window backdrop.
    func tesseraModalBackground() -> some View { modifier(TesseraModalBackground()) }
}

/// Capsule chrome for toolbar buttons over the gradient backdrop — the
/// mockups' pill look. `prominent` fills with the accent colour (the primary
/// action of a toolbar); the rest stay translucent.
/// Shared pill metrics, so buttons (`GlassPillButtonStyle`) and menu labels
/// (`PillChrome`) come out the exact same height across the toolbar.
enum PillMetrics {
    static let horizontal: CGFloat = 10
    static let vertical: CGFloat = 4
    /// Minimum content height, so an icon-only pill (Stop) is the same height as a
    /// text pill (Run) — a lone glyph is shorter than a line of caption text.
    static let minContentHeight: CGFloat = 15
}

struct GlassPillButtonStyle: ButtonStyle {
    var prominent = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.caption.weight(.medium))
            // Never wrap: a squeezed toolbar must not fold the title into a
            // one-letter-per-line column.
            .fixedSize()
            .frame(minHeight: PillMetrics.minContentHeight)
            .padding(.horizontal, PillMetrics.horizontal)
            .padding(.vertical, PillMetrics.vertical)
            .foregroundStyle(prominent ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            // Real glass rather than a flat 6%-white capsule: it refracts what
            // scrolls under the toolbar and picks up the accent tint when the
            // button is the pane's primary action.
            .glassEffect(prominent ? .regular.tint(.accentColor).interactive()
                                   : .regular.interactive(),
                         in: Capsule())
            // No scale on press: `interactive()` already gives the glass its own
            // press response, and scaling the pill changes the shape the
            // surrounding `GlassEffectContainer` merges against — which makes
            // every neighbouring pill twitch, not just this one.
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(Capsule())
    }
}

extension ButtonStyle where Self == GlassPillButtonStyle {
    static var glassPill: GlassPillButtonStyle { GlassPillButtonStyle() }
    static var glassPillProminent: GlassPillButtonStyle { GlassPillButtonStyle(prominent: true) }
}

/// The same capsule chrome for `Menu` labels, which take no `ButtonStyle`.
struct PillChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.caption.weight(.medium))
            .fixedSize()
            .frame(minHeight: PillMetrics.minContentHeight)
            .padding(.horizontal, PillMetrics.horizontal)
            .padding(.vertical, PillMetrics.vertical)
            // The same material as `GlassPillButtonStyle`, but not `interactive()`:
            // these labels open a menu or popover, which takes the mouse-up, so the
            // glass never sees the press end — dismissing the menu then plays the
            // press response late and the pill wobbles. The menu opening is the
            // feedback.
            .glassEffect(.regular, in: Capsule())
    }
}

extension View {
    func pillChrome() -> some View { modifier(PillChrome()) }
}

/// Renders an ERD canvas onto the app's gradient backdrop, so an exported PNG
/// looks exactly like the diagram on screen.
@MainActor
enum DiagramExportRenderer {
    static func png(canvas: DiagramCanvasView, colorScheme: ColorScheme) -> Data? {
        let rect = canvas.contentRect
        guard rect.width > 0, rect.height > 0,
              let content = canvas.bitmapImageRepForCachingDisplay(in: rect) else { return nil }
        canvas.cacheDisplay(in: rect, to: content)

        let scale = canvas.window?.backingScaleFactor ?? 2
        // Screenshot-true backdrop: the mesh is rendered at the window's size,
        // then aspect-filled (cropped, never squeezed) behind the content —
        // rendering it at the export's own size would compress the colour
        // flow, making the hues shift much faster than they do on screen.
        let reference = canvas.window?.contentView?.bounds.size
            ?? NSSize(width: 1240, height: 760)
        let fill = max(rect.width / max(reference.width, 1),
                       rect.height / max(reference.height, 1), 1)
        let backdropSize = NSSize(width: reference.width * fill,
                                  height: reference.height * fill)
        let renderer = ImageRenderer(content: TesseraBackdrop.gradient(for: colorScheme)
            .frame(width: backdropSize.width, height: backdropSize.height))
        renderer.scale = scale
        guard let backdrop = renderer.nsImage else { return nil }

        guard let composed = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: content.pixelsWide, pixelsHigh: content.pixelsHigh,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        composed.size = rect.size

        let contentImage = NSImage(size: rect.size)
        contentImage.addRepresentation(content)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: composed)
        backdrop.draw(in: NSRect(x: (rect.width - backdropSize.width) / 2,
                                 y: (rect.height - backdropSize.height) / 2,
                                 width: backdropSize.width,
                                 height: backdropSize.height))
        contentImage.draw(in: NSRect(origin: .zero, size: rect.size))
        NSGraphicsContext.restoreGraphicsState()

        return composed.representation(using: .png, properties: [:])
    }
}
