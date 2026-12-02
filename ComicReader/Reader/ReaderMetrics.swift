//
//  ReaderMetrics.swift
//  Comic Reader
//
//  Feel values both readers share (the portrait strip and the landscape pages), so a page
//  looks and answers the same whichever way the device is held.
//

import UIKit

enum ReaderMetrics {

    /// Width fraction of each outer navigation zone (page turn / tap-scroll / strip step), where
    /// a single tap fires instantly and the double-tap zoom is suppressed. The centre keeps the
    /// double-tap zoom.
    static let navEdgeFraction: CGFloat = 0.10

    static func isNavEdge(_ x: CGFloat, width: CGFloat) -> Bool {
        x < width * navEdgeFraction || x > width * (1 - navEdgeFraction)
    }

    /// The page shadow: soft, sitting a little below the page, as if lit from above. Sized
    /// generously rather than tightly: a hard, tight shadow reads as a drop-shadowed graphic, a
    /// wide diffuse one reads as paper resting on the mat.
    static let shadowRadius: CGFloat = 16

    static func applyPageShadow(to layer: CALayer) {
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.5
        layer.shadowRadius = shadowRadius
        layer.shadowOffset = CGSize(width: 0, height: 6)
    }

    /// The deepest a peek (a pinch past the closest fit, held only while the fingers stay down)
    /// magnifies, relative to the fit it started on.
    static let peekMaxScale: CGFloat = 2

    /// Where a peek puts a scroll view (filling its superview, `size`) and its transform: the
    /// content point first under the fingers stays under them, magnified by `scale` (clamped to
    /// 1…`peekMaxScale`).
    ///
    /// Moving the fingers moves the CONTENT OFFSET first, within `maxOffset`, and only what that
    /// can't absorb goes into the transform. A transform alone could only magnify what is on screen
    /// already, so the rest of the page showed up black; the scroll view renders whatever the
    /// offset brings in. The transform is kept covering the whole screen, so no mat shows past the
    /// content's ends either.
    ///
    /// `origin` and `finger` are in the superview, `startOffset` is the offset the peek began at.
    static func peek(origin: CGPoint, finger: CGPoint, scale: CGFloat, startOffset: CGPoint,
                     maxOffset: CGPoint, size: CGSize) -> (offset: CGPoint, transform: CGAffineTransform) {
        let s = min(max(scale, 1), peekMaxScale)
        // One axis: o = origin, f = finger, x0 = start offset, length = the screen's.
        func axis(o: CGFloat, f: CGFloat, x0: CGFloat, maxX: CGFloat, length: CGFloat)
            -> (offset: CGFloat, t: CGFloat) {
            let content = x0 + o                       // the content point under the origin
            let pinned = o * (1 - s)                    // translation that magnifies about the origin
            let offset = min(max(content - (f - pinned) / s, 0), max(maxX, 0))
            // Screen x = s·(content x − offset) + t; whatever the offset couldn't take goes here.
            let t = min(max(f - s * (content - offset), length * (1 - s)), 0)
            return (offset, t)
        }
        let x = axis(o: origin.x, f: finger.x, x0: startOffset.x, maxX: maxOffset.x, length: size.width)
        let y = axis(o: origin.y, f: finger.y, x0: startOffset.y, maxX: maxOffset.y, length: size.height)
        // p → s·p + t about the superview's origin; UIKit transforms work about the view's centre.
        let tx = x.t - (1 - s) * size.width / 2
        let ty = y.t - (1 - s) * size.height / 2
        return (CGPoint(x: x.offset, y: y.offset),
                CGAffineTransform(translationX: tx, y: ty).scaledBy(x: s, y: s))
    }
}
