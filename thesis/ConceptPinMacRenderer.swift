//
//  ConceptPinMacRenderer.swift
//  thesis
//
//  Draws concept pins in an NSTextView via NSLayoutManager temporary attributes — display-only
//  by construction, so the "derived, never stored" rule in ConceptDecoration holds for free.
//

#if canImport(AppKit) && !canImport(UIKit)
import AppKit

/// Renders `ConceptDecoration`s under a block's `NSTextView` and reports clicks on them.
///
/// Kind picks the colour; state picks the underline: dotted for provisional, thick dashed for
/// contested, solid for confirmed. Temporary attributes repaint with layout, so unlike the iOS
/// overlay there is no geometry to keep in step — and no appear animation, which AppKit's
/// mechanism does not offer. The popover still carries the contested choices.
@MainActor
final class ConceptPinMacRenderer: NSObject, ConceptPinRendering {

    var onTap: ((ConceptDecoration, CGRect) -> Void)?
    var calloutText: ((ConceptDecoration) -> String)?

    private weak var host: NSTextView?
    private var decorations: [ConceptDecoration] = []
    private var click: NSClickGestureRecognizer?
    /// Transient name pills currently on screen, keyed by the span that raised them.
    private var callouts: [Range<Int>: NSView] = [:]

    init(host: NSTextView) {
        self.host = host
        super.init()

        let click = NSClickGestureRecognizer(target: self, action: #selector(handleClick(_:)))
        click.delaysPrimaryMouseButtonEvents = false
        click.delegate = self
        host.addGestureRecognizer(click)
        self.click = click
    }

    func setDecorations(_ decorations: [ConceptDecoration], flash: [Range<Int>]) {
        self.decorations = decorations
        guard let host else { return }
        guard let layoutManager = host.layoutManager else {
            // The one silent killer on macOS: temporary attributes are a
            // TextKit 1 mechanism. A TextKit 2 NSTextView reports no
            // layoutManager and pins can never render through this path.
            ConceptTagLog.log("mac renderer: NO layoutManager (TextKit 2 text view?) — pins CANNOT render")
            return
        }

        let full = NSRange(location: 0, length: (host.string as NSString).length)
        layoutManager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: full)
        layoutManager.removeTemporaryAttribute(.underlineColor, forCharacterRange: full)

        var painted = 0
        for decoration in decorations {
            let range = decoration.nsRange
            guard NSMaxRange(range) <= full.length else { continue }
            let style = decoration.state.macUnderline
            layoutManager.addTemporaryAttributes([
                .underlineStyle: style.style.rawValue,
                .underlineColor: decoration.kind.macPinColor.withAlphaComponent(style.alpha)
            ], forCharacterRange: range)
            painted += 1
        }
        if !decorations.isEmpty {
            let placement = host.window == nil ? "NO WINDOW — view is off screen" : "in window"
            ConceptTagLog.log("mac renderer: painted \(painted)/\(decorations.count) pin(s) — \(placement), frame \(host.frame.size)")

            // Painted is not the same as displayed: if something rewrites the storage after us
            // (RichTextKit's update pass, say), the attributes are gone by the next runloop turn.
            // Probe one span a turn later and report which world we are in.
            let probeLocation = decorations[0].nsRange.location
            DispatchQueue.main.async { [weak self] in
                guard let host = self?.host, let layoutManager = host.layoutManager,
                      probeLocation < (host.string as NSString).length else { return }
                let survived = layoutManager.temporaryAttribute(
                    .underlineStyle, atCharacterIndex: probeLocation, effectiveRange: nil)
                ConceptTagLog.log(survived != nil
                    ? "mac renderer: probe at \(probeLocation) still underlined next runloop ✓"
                    : "mac renderer: probe at \(probeLocation) WIPED by next runloop — something is clearing temporary attributes after we paint")
            }
        }

        // A newly appeared tag announces itself: the concept's name springs in under the word,
        // holds for three seconds, and fades. The underline stays behind as the quiet residue.
        for decoration in decorations where flash.contains(decoration.range) {
            showCallout(for: decoration)
        }
    }

    // MARK: - Transient callouts

    /// The word just became a tag — say so, under the word, briefly. This is a subview of the
    /// text view (so it scrolls with the text), never an attribute, so it cannot leak into the
    /// document the way display formatting can.
    private func showCallout(for decoration: ConceptDecoration) {
        guard let host, host.window != nil else { return }
        guard callouts[decoration.range] == nil else { return }
        guard let anchor = rect(for: decoration.nsRange) else { return }

        // The sense, not the word again — the controller decides what discriminates (label,
        // parent taxonomy, or gloss). The fallback only fires if no closure was installed.
        let text = calloutText?(decoration) ?? decoration.label ?? "concept"

        let pillColor = decoration.kind.macPinColor
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 10, weight: .semibold)
        // Notepad yellow is light; white text vanished on it. Pick per background.
        label.textColor = pillColor.prefersDarkText ? NSColor.black.withAlphaComponent(0.85) : .white
        label.sizeToFit()

        let hPadding: CGFloat = 7
        let pill = NSView(frame: NSRect(
            x: anchor.midX - (label.frame.width + hPadding * 2) / 2,
            y: anchor.maxY + 2,
            width: label.frame.width + hPadding * 2,
            height: label.frame.height + 6))
        pill.wantsLayer = true
        pill.layer?.backgroundColor = pillColor.withAlphaComponent(0.92).cgColor
        pill.layer?.cornerRadius = pill.frame.height / 2
        label.frame.origin = NSPoint(x: hPadding, y: 3)
        pill.addSubview(label)
        pill.alphaValue = 0
        host.addSubview(pill)
        callouts[decoration.range] = pill
        ConceptTagLog.log("mac renderer: callout '\(text)' under \(decoration.nsRange)")

        // Rise out of the word into place (the text view is flipped, so smaller y is higher).
        let restingY = anchor.maxY + 2
        pill.frame.origin.y = restingY - 6
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            pill.animator().alphaValue = 1
            pill.animator().frame.origin.y = restingY
        }

        let range = decoration.range
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self, weak pill] in
            guard let pill else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.4
                pill.animator().alphaValue = 0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                pill.removeFromSuperview()
                self?.callouts.removeValue(forKey: range)
            }
        }
    }

    func tearDown() {
        if let host {
            let full = NSRange(location: 0, length: (host.string as NSString).length)
            host.layoutManager?.removeTemporaryAttribute(.underlineStyle, forCharacterRange: full)
            host.layoutManager?.removeTemporaryAttribute(.underlineColor, forCharacterRange: full)
            if let click { host.removeGestureRecognizer(click) }
        }
        for pill in callouts.values { pill.removeFromSuperview() }
        callouts = [:]
        decorations = []
    }

    // MARK: - Clicks

    private func decoration(at point: CGPoint) -> (ConceptDecoration, CGRect)? {
        guard let host else { return nil }
        let index = host.characterIndexForInsertion(at: point)
        for decoration in decorations {
            let range = decoration.nsRange
            // characterIndexForInsertion returns a caret slot, so a click on the last glyph can
            // report the index just past it.
            guard index >= range.location, index <= NSMaxRange(range) else { continue }
            guard let rect = rect(for: range) else { continue }
            // The index snaps to the nearest line even for clicks far outside the text; require
            // the click to actually sit on the span, with a little slack below for the underline.
            if rect.insetBy(dx: -2, dy: 0).offsetBy(dx: 0, dy: 2).insetBy(dx: 0, dy: -4).contains(point) {
                return (decoration, rect)
            }
        }
        return nil
    }

    private func rect(for range: NSRange) -> CGRect? {
        guard let host, let layoutManager = host.layoutManager, let container = host.textContainer
        else { return nil }
        let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: container)
        rect.origin.x += host.textContainerOrigin.x
        rect.origin.y += host.textContainerOrigin.y
        return rect
    }

    @objc private func handleClick(_ gesture: NSClickGestureRecognizer) {
        guard let host else { return }
        let point = gesture.location(in: host)
        guard let (decoration, anchor) = decoration(at: point) else { return }
        onTap?(decoration, anchor)
    }
}

extension ConceptPinMacRenderer: NSGestureRecognizerDelegate {

    /// Only claim clicks that land on a pin, so caret placement and selection stay native.
    func gestureRecognizer(
        _ gestureRecognizer: NSGestureRecognizer,
        shouldAttemptToRecognizeWith event: NSEvent
    ) -> Bool {
        guard let host else { return false }
        let point = host.convert(event.locationInWindow, from: nil)
        return decoration(at: point) != nil
    }
}

// MARK: - Styling

extension EntityKind {
    /// Kind is the colour axis — a category with no ordering. State never changes the colour.
    var macPinColor: NSColor {
        switch self {
        case .concept: return .systemYellow
        case .location: return .systemGreen
        case .variable: return .systemPurple
        case .slide: return .systemOrange
        }
    }
}

private extension NSColor {
    /// Whether text over this colour should be dark — light backgrounds like notepad yellow
    /// swallow white text.
    var prefersDarkText: Bool {
        guard let rgb = usingColorSpace(.sRGB) else { return false }
        let luminance = 0.299 * rgb.redComponent + 0.587 * rgb.greenComponent + 0.114 * rgb.blueComponent
        return luminance > 0.6
    }
}

private extension ConceptDecoration.State {
    /// State is the line axis: unsure → sure reads as dotted → solid, and only contested — the
    /// one state that asks the author for something — gets extra weight.
    var macUnderline: (style: NSUnderlineStyle, alpha: CGFloat) {
        switch self {
        // Yellow carries less contrast than the teal these were tuned on; keep the dotted state
        // above the edge of visibility.
        case .provisional: return (NSUnderlineStyle.single.union(.patternDot), 0.65)
        case .contested: return (NSUnderlineStyle.thick.union(.patternDash), 0.9)
        case .confirmed: return (.single, 0.85)
        }
    }
}
#endif
