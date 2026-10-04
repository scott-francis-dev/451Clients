//
//  ConceptPinOverlayView.swift
//  thesis
//
//  Draws concept pins over a block's text view. Derived from the live match set and thrown away —
//  never written into the attributed string. See ConceptDecoration for why storage stays untouched.
//

#if canImport(UIKit)
import UIKit

/// Renders `ConceptDecoration`s over a `UITextView` and reports taps on them.
///
/// Kind picks the colour; state picks the line: dotted for provisional, dashed with a count badge
/// for contested, solid for confirmed. Contested is deliberately the loudest — it is the only
/// state that asks the author for something, and spending attention on the rest would overdraw
/// the one budget this feature has.
final class ConceptPinOverlayView: UIView, ConceptPinRendering {

    /// A pin was tapped. The rect is the tapped line fragment, in the text view's coordinates,
    /// for anchoring a popover.
    var onTap: ((ConceptDecoration, CGRect) -> Void)?
    /// Unused here — iOS has no transient callout pills yet. Present to satisfy the renderer
    /// protocol so the controller wires both platforms the same way.
    var calloutText: ((ConceptDecoration) -> String)?

    private weak var host: UITextView?
    private var decorations: [ConceptDecoration] = []
    private var flashRanges: Set<Range<Int>> = []
    private var pinLayers: [CALayer] = []
    private var hitZones: [(zone: CGRect, anchor: CGRect, decoration: ConceptDecoration)] = []
    private var lastLayoutWidth: CGFloat = 0

    init(host: UITextView) {
        self.host = host
        super.init(frame: host.bounds)
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // Never intercepts touches itself — editing must stay untouched. Taps arrive through a
        // recognizer on the host that only fires inside a pin's hit zone.
        isUserInteractionEnabled = false
        backgroundColor = .clear
        host.addSubview(self)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.delegate = self
        host.addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setDecorations(_ decorations: [ConceptDecoration], flash: [Range<Int>]) {
        self.decorations = decorations
        flashRanges = Set(flash)
        rebuild()
    }

    func tearDown() {
        removeFromSuperview()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Re-wrapping moves every line, so rects go stale when the width changes.
        if bounds.width != lastLayoutWidth {
            lastLayoutWidth = bounds.width
            rebuild()
        }
    }

    // MARK: - Drawing

    private func rebuild() {
        for pinLayer in pinLayers { pinLayer.removeFromSuperlayer() }
        pinLayers = []
        hitZones = []
        guard let host else { return }

        for decoration in decorations {
            let rects = lineRects(for: decoration.nsRange, in: host)
            guard !rects.isEmpty else { continue }

            let color = decoration.kind.pinColor
            let style = decoration.state.lineStyle
            let shouldFlash = flashRanges.contains(decoration.range)

            for rect in rects {
                let path = UIBezierPath()
                path.move(to: CGPoint(x: rect.minX, y: rect.maxY - 1.5))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - 1.5))

                let line = CAShapeLayer()
                line.path = path.cgPath
                line.strokeColor = color.withAlphaComponent(style.alpha).cgColor
                line.lineWidth = style.width
                line.lineDashPattern = style.dash
                line.lineCap = .round
                line.fillColor = nil
                layer.addSublayer(line)
                pinLayers.append(line)
                if shouldFlash { flash(line) }

                // The tap target is the underline strip, not the word — a tap in the middle of a
                // tagged word must keep placing the caret.
                hitZones.append((
                    zone: CGRect(x: rect.minX - 4, y: rect.maxY - 10, width: rect.width + 8, height: 16),
                    anchor: rect,
                    decoration: decoration
                ))
            }

            if case .contested(let alternatives) = decoration.state, let last = rects.last {
                // Superscript over the span's own last glyph — hanging it past maxX put it on top
                // of the next word (and the caret), which is where the eye and the finger go next.
                let badge = badgeLayer(count: alternatives, color: color,
                                       at: CGPoint(x: last.maxX - 6, y: last.minY - 12))
                layer.addSublayer(badge)
                pinLayers.append(badge)
                if shouldFlash { flash(badge) }
                hitZones.append((
                    zone: badge.frame.insetBy(dx: -8, dy: -8),
                    anchor: last,
                    decoration: decoration
                ))
            }
        }
        flashRanges = []
    }

    /// Line-fragment rects for a range, via UITextInput geometry so it holds under either TextKit.
    private func lineRects(for range: NSRange, in host: UITextView) -> [CGRect] {
        guard let start = host.position(from: host.beginningOfDocument, offset: range.location),
              let end = host.position(from: start, offset: range.length),
              let textRange = host.textRange(from: start, to: end)
        else { return [] }
        return host.selectionRects(for: textRange)
            .map(\.rect)
            .filter { $0.width > 1 && $0.height > 1 }
    }

    private func badgeLayer(count: Int, color: UIColor, at origin: CGPoint) -> CALayer {
        let size = CGSize(width: 15, height: 15)
        let badge = CAShapeLayer()
        badge.frame = CGRect(origin: origin, size: size)
        badge.path = UIBezierPath(ovalIn: CGRect(origin: .zero, size: size)).cgPath
        badge.fillColor = color.cgColor

        let text = CATextLayer()
        text.frame = badge.bounds.offsetBy(dx: 0, dy: 1.5)
        text.string = "\(count)"
        text.font = UIFont.systemFont(ofSize: 10, weight: .semibold)
        text.fontSize = 10
        text.alignmentMode = .center
        // Notepad yellow is light; white text vanishes on it. Pick per background.
        text.foregroundColor = (color.prefersDarkText ? UIColor.black.withAlphaComponent(0.85) : .white).cgColor
        text.contentsScale = traitCollection.displayScale
        badge.addSublayer(text)
        return badge
    }

    /// The flash for a newly settled tag — the pin arrives one word late (see LiveConceptTagger),
    /// so the fade is what carries "this just happened" while the author's eye is still nearby.
    private func flash(_ pinLayer: CALayer) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.35
        pinLayer.add(fade, forKey: "pin-appear")
    }

    // MARK: - Taps

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard let host else { return }
        let point = gesture.location(in: host)
        guard let hit = hitZones.first(where: { $0.zone.contains(point) }) else { return }
        onTap?(hit.decoration, hit.anchor)
    }
}

extension ConceptPinOverlayView: UIGestureRecognizerDelegate {

    /// Only receive touches inside a pin's hit zone, so every other tap reaches the text view's
    /// own gestures (caret placement, selection) untouched.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let host else { return false }
        let point = touch.location(in: host)
        return hitZones.contains { $0.zone.contains(point) }
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

// MARK: - Styling

extension EntityKind {
    /// Kind is the colour axis — a category with no ordering. State never changes the colour.
    var pinColor: UIColor {
        switch self {
        case .concept: return .systemYellow
        case .location: return .systemGreen
        case .variable: return .systemPurple
        case .slide: return .systemOrange
        }
    }
}

private extension UIColor {
    /// Whether text over this colour should be dark — light backgrounds like notepad yellow
    /// swallow white text.
    var prefersDarkText: Bool {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        return (0.299 * r + 0.587 * g + 0.114 * b) > 0.6
    }
}

private extension ConceptDecoration.State {
    /// State is the line axis: unsure → sure reads as dotted → solid, and only contested — the
    /// one state that asks the author for something — gets extra weight.
    var lineStyle: (dash: [NSNumber]?, width: CGFloat, alpha: CGFloat) {
        switch self {
        // Yellow carries less contrast than the teal these were tuned on; the dotted state was
        // sitting at the edge of visibility at 0.45.
        case .provisional: return ([2, 3], 1.5, 0.65)
        case .contested: return ([5, 3], 2, 0.9)
        case .confirmed: return (nil, 1.5, 0.85)
        }
    }
}
#endif
