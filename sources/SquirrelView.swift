//
//  SquirrelView.swift
//  Squirrel
//
//  Created by Leo Liu on 5/9/24.
//

import AppKit

private class SquirrelLayoutDelegate: NSObject, NSTextLayoutManagerDelegate {
  func textLayoutManager(_ textLayoutManager: NSTextLayoutManager, shouldBreakLineBefore location: any NSTextLocation, hyphenating: Bool) -> Bool {
    guard let attributedString = textLayoutManager.textContainer?.textView?.textContentStorage?.attributedString else {
      return true
    }
    let index = textLayoutManager.offset(from: textLayoutManager.documentRange.location, to: location)
    guard index >= 0 && index < attributedString.length else {
      return true
    }
    if let noBreak = attributedString.attribute(.noBreak, at: index, effectiveRange: nil) as? Bool, noBreak {
      return false
    }
    return true
  }
}

extension NSAttributedString.Key {
  static let noBreak = NSAttributedString.Key("noBreak")
}

final class SquirrelView: NSView {
  let textView: NSTextView

  private let squirrelLayoutDelegate: SquirrelLayoutDelegate
  var candidateRanges: [NSRange] = []
  var hilightedIndex = 0
  var preeditRange: NSRange = .empty
  var canPageUp: Bool = false
  var canPageDown: Bool = false
  var highlightedPreeditRange: NSRange = .empty
  var separatorWidth: CGFloat = 0
  let shape = CAShapeLayer()
  var onAppearanceChange: (() -> Void)?

  private let panelLayer = SquirrelView.makeShapeLayer()
  private let panelLayerMask = SquirrelView.makeShapeLayer()
  private let preeditLayer = SquirrelView.makeShapeLayer()
  private let preeditLayerMask = SquirrelView.makeShapeLayer()
  private let highlightedPreeditLayer = SquirrelView.makeShapeLayer()
  private let candidateLayer = SquirrelView.makeShapeLayer()
  private let highlightedLayer = SquirrelView.makeShapeLayer()
  private let highlightedShadowLayer = CAShapeLayer()
  private let highlightedShadowMask = SquirrelView.makeShapeLayer()
  private let borderLayer = SquirrelView.makeShapeLayer()
  private let downLayer = SquirrelView.makeShapeLayer()
  private let upLayer = SquirrelView.makeShapeLayer()
  private lazy var managedLayers: [CALayer] = [
    shape, panelLayer, panelLayerMask,
    preeditLayer, preeditLayerMask, highlightedPreeditLayer,
    candidateLayer, highlightedLayer, highlightedShadowLayer, highlightedShadowMask,
    borderLayer, downLayer, upLayer
  ]

  private var backgroundHitPath: CGPath?
  private var downPath: CGPath?
  private var upPath: CGPath?
  private(set) var isDark: Bool = false

  var lightTheme = SquirrelTheme()
  var darkTheme = SquirrelTheme()
  var currentTheme: SquirrelTheme {
    if isDark && darkTheme.available { darkTheme } else { lightTheme }
  }
  var textLayoutManager: NSTextLayoutManager {
    textView.textLayoutManager!
  }
  var textContentStorage: NSTextContentStorage {
    textView.textContentStorage!
  }
  var textContainer: NSTextContainer {
    textLayoutManager.textContainer!
  }

  override init(frame frameRect: NSRect) {
    squirrelLayoutDelegate = SquirrelLayoutDelegate()
    textView = NSTextView(frame: frameRect)
    textView.drawsBackground = false
    textView.isEditable = false
    textView.isSelectable = false
    textView.textLayoutManager?.delegate = squirrelLayoutDelegate
    super.init(frame: frameRect)
    textContainer.lineFragmentPadding = 0
    shape.fillRule = .evenOdd
    self.wantsLayer = true
    self.layerContentsRedrawPolicy = .onSetNeedsDisplay
    self.layer?.masksToBounds = true
    setupPersistentLayers()
    refreshAppearance()
    updateLayerContentsScale()
  }
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override var isFlipped: Bool {
    true
  }
  override var wantsUpdateLayer: Bool {
    true
  }

  @discardableResult
  func refreshAppearance() -> Bool {
    let newIsDark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    let changed = newIsDark != isDark
    isDark = newIsDark
    return changed
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    if refreshAppearance() {
      onAppearanceChange?()
    } else if currentTheme.native {
      needsDisplay = true
    }
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    updateLayerContentsScale()
  }

  func convert(range: NSRange) -> NSTextRange? {
    guard range != .empty else { return nil }
    guard let startLocation = textLayoutManager.location(textLayoutManager.documentRange.location, offsetBy: range.location) else { return nil }
    guard let endLocation = textLayoutManager.location(startLocation, offsetBy: range.length) else { return nil }
    return NSTextRange(location: startLocation, end: endLocation)
  }

  var contentRect: NSRect {
    guard !candidateRanges.isEmpty || preeditRange.length > 0 else { return .zero }
    let usageBounds = textLayoutManager.usageBoundsForTextContainer
    guard !usageBounds.isNull && !usageBounds.isEmpty else { return .zero }
    let originX = min(0, usageBounds.minX)
    let originY = min(0, usageBounds.minY)
    return NSRect(x: originX, y: originY, width: usageBounds.maxX - originX, height: usageBounds.maxY - originY)
  }

  func contentRect(range: NSTextRange) -> NSRect {
    // swiftlint:disable:next identifier_name
    var x0 = CGFloat.infinity, x1 = -CGFloat.infinity, y0 = CGFloat.infinity, y1 = -CGFloat.infinity
    textLayoutManager.enumerateTextSegments(in: range, type: .selection, options: [.rangeNotRequired]) { _, rect, _, _ in
      x0 = min(rect.minX, x0)
      x1 = max(rect.maxX, x1)
      y0 = min(rect.minY, y0)
      y1 = max(rect.maxY, y1)
      return true
    }
    if x1 == -CGFloat.infinity { return .zero }
    return NSRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
  }

  // swiftlint:disable:next function_parameter_count
  func drawView(candidateRanges: [NSRange], hilightedIndex: Int, preeditRange: NSRange, highlightedPreeditRange: NSRange, canPageUp: Bool, canPageDown: Bool) {
    self.candidateRanges = candidateRanges
    self.hilightedIndex = hilightedIndex
    self.preeditRange = preeditRange
    self.highlightedPreeditRange = highlightedPreeditRange
    self.canPageUp = canPageUp
    self.canPageDown = canPageDown
    self.needsDisplay = true
  }

  // swiftlint:disable:next cyclomatic_complexity
  override func updateLayer() {
    guard bounds.width > 0 && bounds.height > 0 else { return }
    setupPersistentLayers()
    updateLayerContentsScale()

    var preeditPath: CGPath?
    var candidatePaths: CGMutablePath?
    var highlightedPath: CGMutablePath?
    var highlightedPreeditPath: CGMutablePath?
    let theme = currentTheme

    var containingRect = self.bounds
    containingRect.size.width -= theme.pagingOffset
    let backgroundRect = containingRect

    let needsFirstCandidateRect = !candidateRanges.isEmpty && (preeditRange.length > 0 || (theme.showPaging && (canPageUp || canPageDown)))
    let firstCandidateTextRect: NSRect? = if needsFirstCandidateRect,
                                             let firstCandidate = candidateRanges.first,
                                             let firstRange = convert(range: firstCandidate) {
      contentRect(range: firstRange)
    } else {
      nil
    }

    var preeditRect = NSRect.zero
    var preeditTextRect = NSRect.zero
    var firstCandidateTop: CGFloat?
    if preeditRange.length > 0, let preeditTextRange = convert(range: preeditRange) {
      preeditTextRect = contentRect(range: preeditTextRange)
      preeditRect = preeditTextRect
      preeditRect.size.width = backgroundRect.size.width
      preeditRect.origin = backgroundRect.origin
      if candidateRanges.isEmpty {
        preeditRect.size.height = preeditTextRect.height + theme.edgeInset.height * 2
      } else if let firstCandidateTextRect, !nearEmpty(firstCandidateTextRect) {
        let outerInset = theme.hilitedCornerRadius > 0 ? max(0, theme.hilitedCornerRadius + theme.borderLineWidth) / 2 : 0
        let bottomPadding = max(0, theme.edgeInset.height - outerInset)
        let preeditBottom = backgroundRect.origin.y + theme.edgeInset.height + preeditTextRect.maxY
        let firstCandTop = backgroundRect.origin.y + theme.edgeInset.height + firstCandidateTextRect.minY
        let gap = max(0, firstCandTop - preeditBottom)
        let hasHighlightedPreedit = highlightedPreeditRange.length > 0 && theme.highlightedPreeditColor != nil
        let preeditMaxY: CGFloat
        if theme.preeditBackgroundColor != nil || hasHighlightedPreedit {
          let minPreeditMaxY = hasHighlightedPreedit ? (preeditBottom + outerInset) : (preeditBottom + min(outerInset, gap * 0.25))
          let desiredPreeditMaxY = firstCandTop - bottomPadding - outerInset
          preeditMaxY = min(max(minPreeditMaxY, desiredPreeditMaxY), max(minPreeditMaxY, firstCandTop - outerInset))
        } else {
          let minOuterMinY = preeditBottom + min(outerInset, gap * 0.25)
          let desiredOuterMinY = firstCandTop - bottomPadding
          let outerMinY = min(max(minOuterMinY, desiredOuterMinY), max(minOuterMinY, firstCandTop))
          preeditMaxY = max(backgroundRect.origin.y, outerMinY - outerInset)
        }
        preeditRect.size.height = max(0, preeditMaxY - backgroundRect.origin.y)
        firstCandidateTop = firstCandTop
      } else {
        preeditRect.size.height += theme.edgeInset.height + theme.preeditLinespace / 2 + theme.hilitedCornerRadius / 2
      }
      containingRect.size.height -= preeditRect.size.height
      containingRect.origin.y += preeditRect.size.height
      if theme.preeditBackgroundColor != nil {
        preeditPath = drawSmoothLines(rectVertex(of: preeditRect), straightCorner: Set(), alpha: 0, beta: 0)
      }
    }

    containingRect = carveInset(rect: containingRect, theme: theme)
    for i in 0..<candidateRanges.count {
      let candidate = candidateRanges[i]
      if i == hilightedIndex {
        if candidate.length > 0 && theme.highlightedBackColor != nil {
          highlightedPath = drawPath(highlightedRange: candidate, backgroundRect: backgroundRect, preeditRect: preeditRect,
                                     containingRect: containingRect, extraExpansion: 0, firstCandidateTop: firstCandidateTop, theme: theme)?.mutableCopy()
        }
      } else {
        if candidate.length > 0 && theme.candidateBackColor != nil {
          let candidatePath = drawPath(highlightedRange: candidate, backgroundRect: backgroundRect, preeditRect: preeditRect,
                                       containingRect: containingRect, extraExpansion: theme.surroundingExtraExpansion,
                                       firstCandidateTop: firstCandidateTop, theme: theme)
          if candidatePaths == nil {
            candidatePaths = CGMutablePath()
          }
          if let candidatePath = candidatePath {
            candidatePaths?.addPath(candidatePath)
          }
        }
      }
    }

    if (highlightedPreeditRange.length > 0) && (theme.highlightedPreeditColor != nil), let highlightedPreeditTextRange = convert(range: highlightedPreeditRange) {
      var innerBox = preeditRect
      innerBox.size.width -= (theme.edgeInset.width + 1) * 2
      innerBox.origin.x += theme.edgeInset.width + 1
      innerBox.origin.y += theme.edgeInset.height + 1
      innerBox.size.height = max(0, preeditTextRect.height - 2)
      let outerInset = theme.hilitedCornerRadius > 0 ? max(0, theme.hilitedCornerRadius + theme.borderLineWidth) : 0
      var outerBox = preeditRect
      outerBox.size.height -= outerInset
      outerBox.size.width -= outerInset
      outerBox.origin.x += outerInset / 2
      outerBox.origin.y += outerInset / 2

      let (leadingRect, bodyRect, trailingRect) = multilineRects(forRange: highlightedPreeditTextRange, extraSurounding: 0, bounds: outerBox, theme: theme)
      var (highlightedPoints, highlightedPoints2, rightCorners, rightCorners2) = linearMultilineFor(body: bodyRect, leading: leadingRect, trailing: trailingRect)

      let preeditContainingRect = carveInset(rect: preeditRect, theme: theme)
      highlightedPoints = expand(vertex: highlightedPoints, innerBorder: innerBox, outerBorder: outerBox)
      rightCorners = removeCorner(highlightedPoints: highlightedPoints, rightCorners: rightCorners, containingRect: preeditContainingRect)
      highlightedPreeditPath = drawSmoothLines(highlightedPoints, straightCorner: rightCorners, alpha: 0.3 * theme.hilitedCornerRadius, beta: 1.4 * theme.hilitedCornerRadius)?.mutableCopy()
      if !highlightedPoints2.isEmpty {
        highlightedPoints2 = expand(vertex: highlightedPoints2, innerBorder: innerBox, outerBorder: outerBox)
        rightCorners2 = removeCorner(highlightedPoints: highlightedPoints2, rightCorners: rightCorners2, containingRect: preeditContainingRect)
        if let highlightedPreeditPath2 = drawSmoothLines(highlightedPoints2, straightCorner: rightCorners2, alpha: 0.3 * theme.hilitedCornerRadius, beta: 1.4 * theme.hilitedCornerRadius) {
          highlightedPreeditPath?.addPath(highlightedPreeditPath2)
        }
      }
    }

    let backgroundPath = drawSmoothLines(rectVertex(of: backgroundRect), straightCorner: Set(), alpha: 0.3 * theme.cornerRadius, beta: 1.4 * theme.cornerRadius)
    let (downPath, upPath) = pagingPaths(theme: theme, firstCandidateTextRect: firstCandidateTextRect)

    applyLayerPaths(
      theme: theme,
      backgroundPath: backgroundPath,
      preeditPath: preeditPath,
      highlightedPreeditPath: highlightedPreeditPath,
      candidatePaths: candidatePaths,
      highlightedPath: highlightedPath,
      downPath: downPath,
      upPath: upPath
    )
  }

  func click(at clickPoint: NSPoint) -> (Int?, Int?, Bool?) {
    var index = 0
    var candidateIndex: Int?
    var preeditIndex: Int?
    if let downPath = self.downPath, downPath.contains(clickPoint) {
      return (nil, nil, false)
    }
    if let upPath = self.upPath, upPath.contains(clickPoint) {
      return (nil, nil, true)
    }
    if let path = backgroundHitPath, path.contains(clickPoint) {
      let theme = currentTheme
      var point = NSPoint(x: clickPoint.x - textView.textContainerInset.width - theme.pagingOffset,
                          y: clickPoint.y - textView.textContainerInset.height)
      if let fragment = textLayoutManager.textLayoutFragment(for: point) {
        point = NSPoint(x: point.x - fragment.layoutFragmentFrame.minX,
                        y: point.y - fragment.layoutFragmentFrame.minY)
        index = textLayoutManager.offset(from: textLayoutManager.documentRange.location, to: fragment.rangeInElement.location)
        guard index != NSNotFound else { return (nil, nil, nil) }
        for lineFragment in fragment.textLineFragments where lineFragment.typographicBounds.contains(point) {
          point = NSPoint(x: point.x - lineFragment.typographicBounds.minX,
                          y: point.y - lineFragment.typographicBounds.minY)
          let charIndex = lineFragment.characterIndex(for: point)
          guard charIndex != NSNotFound else { break }
          index += charIndex
          if index >= preeditRange.location && index < preeditRange.upperBound {
            preeditIndex = index
          } else {
            for i in 0..<candidateRanges.count {
              let range = candidateRanges[i]
              if index >= range.location && index < range.upperBound {
                candidateIndex = i
                break
              }
            }
          }
          break
        }
      }
    }
    return (candidateIndex, preeditIndex, nil)
  }
}

private extension SquirrelView {
  static func makeShapeLayer() -> CAShapeLayer {
    let layer = CAShapeLayer()
    layer.fillRule = .evenOdd
    return layer
  }

  func setupPersistentLayers() {
    guard let rootLayer = self.layer else { return }
    rootLayer.masksToBounds = true
    guard panelLayer.superlayer !== rootLayer else { return }

    panelLayer.mask = panelLayerMask
    highlightedLayer.addSublayer(highlightedShadowLayer)
    panelLayer.addSublayer(preeditLayer)
    panelLayer.addSublayer(highlightedPreeditLayer)
    panelLayer.addSublayer(candidateLayer)
    panelLayer.addSublayer(highlightedLayer)
    // Add borderLayer last so panel border stays crisp above highlight layers.
    panelLayer.addSublayer(borderLayer)

    rootLayer.addSublayer(panelLayer)
    rootLayer.addSublayer(downLayer)
    rootLayer.addSublayer(upLayer)
  }

  func updateLayerContentsScale() {
    let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    for layer in managedLayers where layer.contentsScale != scale {
      layer.contentsScale = scale
    }
  }

  // swiftlint:disable:next function_parameter_count cyclomatic_complexity
  func applyLayerPaths(
    theme: SquirrelTheme,
    backgroundPath: CGPath?,
    preeditPath: CGPath?,
    highlightedPreeditPath: CGPath?,
    candidatePaths: CGPath?,
    highlightedPath: CGPath?,
    downPath: CGPath?,
    upPath: CGPath?
  ) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }

    let drawingAppearance = (window?.appearance == nil) ? NSApp.effectiveAppearance : effectiveAppearance
    drawingAppearance.performAsCurrentDrawingAppearance {
      let backPath = backgroundPath?.mutableCopy()
      if let path = preeditPath {
        backPath?.addPath(path)
      }
      if theme.mutualExclusive {
        if let path = highlightedPath {
          backPath?.addPath(path)
        }
        if let path = candidatePaths {
          backPath?.addPath(path)
        }
      }
      panelLayer.path = backPath
      panelLayer.fillColor = theme.backgroundColor.cgColor
      panelLayerMask.path = backgroundPath
      panelLayer.setAffineTransform(CGAffineTransform(translationX: theme.pagingOffset, y: 0))

      if let color = theme.preeditBackgroundColor, let path = preeditPath {
        preeditLayer.isHidden = false
        preeditLayer.path = path
        preeditLayer.fillColor = color.cgColor
        let maskPath = backgroundPath?.mutableCopy()
        if theme.mutualExclusive, let hilitedPath = highlightedPreeditPath {
          maskPath?.addPath(hilitedPath)
        }
        preeditLayerMask.path = maskPath
        preeditLayer.mask = preeditLayerMask
      } else {
        preeditLayer.isHidden = true
        preeditLayer.path = nil
        preeditLayer.mask = nil
        preeditLayerMask.path = nil
      }

      if let color = theme.highlightedPreeditColor, let path = highlightedPreeditPath {
        highlightedPreeditLayer.isHidden = false
        highlightedPreeditLayer.path = path
        highlightedPreeditLayer.fillColor = color.cgColor
      } else {
        highlightedPreeditLayer.isHidden = true
        highlightedPreeditLayer.path = nil
      }

      if let color = theme.candidateBackColor, let path = candidatePaths {
        candidateLayer.isHidden = false
        candidateLayer.path = path
        candidateLayer.fillColor = color.cgColor
      } else {
        candidateLayer.isHidden = true
        candidateLayer.path = nil
      }

      if let color = theme.highlightedBackColor, let path = highlightedPath {
        highlightedLayer.isHidden = false
        highlightedLayer.path = path
        highlightedLayer.fillColor = color.cgColor
        if theme.shadowSize > 0 {
          highlightedShadowLayer.isHidden = false
          highlightedShadowLayer.shadowColor = NSColor.black.cgColor
          highlightedShadowLayer.shadowOffset = NSSize(width: theme.shadowSize / 2, height: (theme.vertical ? -1 : 1) * theme.shadowSize / 2)
          highlightedShadowLayer.shadowPath = path
          highlightedShadowLayer.shadowRadius = theme.shadowSize
          highlightedShadowLayer.shadowOpacity = 0.2
          let outerPath = backgroundPath?.mutableCopy()
          outerPath?.addPath(path)
          highlightedShadowMask.path = outerPath
          highlightedShadowLayer.mask = highlightedShadowMask
          highlightedLayer.strokeColor = NSColor.black.withAlphaComponent(0.15).cgColor
          highlightedLayer.lineWidth = 0.5
        } else {
          highlightedShadowLayer.isHidden = true
          highlightedShadowLayer.shadowPath = nil
          highlightedShadowLayer.shadowOpacity = 0
          highlightedShadowLayer.mask = nil
          highlightedShadowMask.path = nil
          highlightedLayer.strokeColor = nil
          highlightedLayer.lineWidth = 0
        }
      } else {
        highlightedLayer.isHidden = true
        highlightedLayer.path = nil
        highlightedLayer.strokeColor = nil
        highlightedLayer.lineWidth = 0
        highlightedShadowLayer.isHidden = true
        highlightedShadowLayer.shadowPath = nil
        highlightedShadowLayer.shadowOpacity = 0
        highlightedShadowLayer.mask = nil
        highlightedShadowMask.path = nil
      }

      if theme.borderLineWidth > 0, let color = theme.borderColor, let path = backgroundPath {
        borderLayer.isHidden = false
        borderLayer.path = path
        borderLayer.lineWidth = theme.borderLineWidth * 2
        borderLayer.strokeColor = color.cgColor
        borderLayer.fillColor = nil
      } else {
        borderLayer.isHidden = true
        borderLayer.path = nil
      }

      if let downPath {
        downLayer.isHidden = false
        downLayer.path = downPath
        downLayer.fillColor = theme.backgroundColor.cgColor
      } else {
        downLayer.isHidden = true
        downLayer.path = nil
      }
      if let upPath {
        upLayer.isHidden = false
        upLayer.path = upPath
        upLayer.fillColor = theme.backgroundColor.cgColor
      } else {
        upLayer.isHidden = true
        upLayer.path = nil
      }
    }

    self.downPath = downPath
    self.upPath = upPath
    if theme.pagingOffset != 0 {
      var hitTransform = CGAffineTransform(translationX: theme.pagingOffset, y: 0)
      backgroundHitPath = backgroundPath?.copy(using: &hitTransform)
    } else {
      backgroundHitPath = backgroundPath
    }

    if theme.translucency, let backgroundPath {
      let panelPath = CGMutablePath()
      let flipTransform = CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -self.bounds.height)
      panelPath.addPath(backgroundPath, transform: panelLayer.affineTransform().concatenating(flipTransform))
      if let downPath {
        panelPath.addPath(downPath, transform: flipTransform)
      }
      if let upPath {
        panelPath.addPath(upPath, transform: flipTransform)
      }
      shape.path = panelPath
    } else if shape.path != nil {
      shape.path = nil
    }
  }
  // Soften corner radius when adjacent points are very close.
  func sign(_ number: NSPoint) -> NSPoint {
    if number.length >= 2 {
      return number / number.length
    } else {
      return number / 2
    }
  }

  // Use cubic Bezier corners for continuous rounded paths.
  func drawSmoothLines(_ vertex: [NSPoint], straightCorner: Set<Int>, alpha: CGFloat, beta rawBeta: CGFloat) -> CGPath? {
    guard vertex.count >= 3 else {
      return nil
    }
    let beta = max(0.00001, rawBeta)
    let path = CGMutablePath()
    var previousPoint = vertex[vertex.count-1]
    var point = vertex[0]
    var nextPoint: NSPoint
    var control1: NSPoint
    var control2: NSPoint
    var target = previousPoint
    var diff = point - previousPoint
    if straightCorner.isEmpty || !straightCorner.contains(vertex.count-1) {
      target += sign(diff / beta) * beta
    }
    path.move(to: target)
    for i in 0..<vertex.count {
      previousPoint = vertex[(vertex.count+i-1)%vertex.count]
      point = vertex[i]
      nextPoint = vertex[(i+1)%vertex.count]
      target = point
      if straightCorner.contains(i) {
        path.addLine(to: target)
      } else {
        control1 = point
        diff = point - previousPoint

        target -= sign(diff / beta) * beta
        control1 -= sign(diff / beta) * alpha

        path.addLine(to: target)
        target = point
        control2 = point
        diff = nextPoint - point

        target += sign(diff / beta) * beta
        control2 += sign(diff / beta) * alpha

        path.addCurve(to: target, control1: control1, control2: control2)
      }
    }
    path.closeSubpath()
    return path
  }

  func rectVertex(of rect: NSRect) -> [NSPoint] {
    [rect.origin,
     NSPoint(x: rect.origin.x, y: rect.origin.y+rect.size.height),
     NSPoint(x: rect.origin.x+rect.size.width, y: rect.origin.y+rect.size.height),
     NSPoint(x: rect.origin.x+rect.size.width, y: rect.origin.y)]
  }

  func nearEmpty(_ rect: NSRect) -> Bool {
    return rect.size.height * rect.size.width < 1
  }

  // Split a multiline range into leading, complete-body, and trailing boxes.
  func multilineRects(forRange range: NSTextRange, extraSurounding: Double, bounds: NSRect, theme: SquirrelTheme) -> (NSRect, NSRect, NSRect) {
    let edgeInset = theme.edgeInset
    let linespace = theme.linespace
    var lineRects = [NSRect]()
    textLayoutManager.enumerateTextSegments(in: range, type: .selection, options: [.rangeNotRequired]) { _, rect, _, _ in
      var newRect = rect
      newRect.origin.x += edgeInset.width
      newRect.origin.y += edgeInset.height
      newRect.size.height += linespace
      newRect.origin.y -= linespace / 2
      lineRects.append(newRect)
      return true
    }

    var leadingRect = NSRect.zero
    var bodyRect = NSRect.zero
    var trailingRect = NSRect.zero
    if lineRects.count == 1 {
      bodyRect = lineRects[0]
    } else if lineRects.count == 2 {
      leadingRect = lineRects[0]
      trailingRect = lineRects[1]
    } else if lineRects.count > 2 {
      leadingRect = lineRects[0]
      trailingRect = lineRects[lineRects.count-1]
      // swiftlint:disable:next identifier_name
      var x0 = CGFloat.infinity, x1 = -CGFloat.infinity, y0 = CGFloat.infinity, y1 = -CGFloat.infinity
      for i in 1..<(lineRects.count-1) {
        let rect = lineRects[i]
        x0 = min(rect.minX, x0)
        x1 = max(rect.maxX, x1)
        y0 = min(rect.minY, y0)
        y1 = max(rect.maxY, y1)
      }
      y0 = min(leadingRect.maxY, y0)
      y1 = max(trailingRect.minY, y1)
      bodyRect = NSRect(x: x0, y: y0, width: x1-x0, height: y1-y0)
    }

    if extraSurounding > 0 {
      if nearEmpty(leadingRect) && nearEmpty(trailingRect) {
        bodyRect = expandHighlightWidth(rect: bodyRect, extraSurrounding: extraSurounding)
      } else {
        if !(nearEmpty(leadingRect)) {
          leadingRect = expandHighlightWidth(rect: leadingRect, extraSurrounding: extraSurounding)
        }
        if !(nearEmpty(trailingRect)) {
          trailingRect = expandHighlightWidth(rect: trailingRect, extraSurrounding: extraSurounding)
        }
      }
    }

    if !nearEmpty(leadingRect) && !nearEmpty(trailingRect) {
      leadingRect.size.width = bounds.maxX - leadingRect.origin.x
      trailingRect.size.width = trailingRect.maxX - bounds.minX
      trailingRect.origin.x = bounds.minX
      if !nearEmpty(bodyRect) {
        bodyRect.size.width = bounds.size.width
        bodyRect.origin.x = bounds.origin.x
      } else {
        let diff = trailingRect.minY - leadingRect.maxY
        leadingRect.size.height += diff / 2
        trailingRect.size.height += diff / 2
        trailingRect.origin.y -= diff / 2
      }
    }

    return (leadingRect, bodyRect, trailingRect)
  }

  // Build the highlight polygon from the multiline text boxes.
  func multilineVertex(leadingRect: NSRect, bodyRect: NSRect, trailingRect: NSRect) -> [NSPoint] {
    if nearEmpty(bodyRect) && !nearEmpty(leadingRect) && nearEmpty(trailingRect) {
      return rectVertex(of: leadingRect)
    } else if nearEmpty(bodyRect) && nearEmpty(leadingRect) && !nearEmpty(trailingRect) {
      return rectVertex(of: trailingRect)
    } else if nearEmpty(leadingRect) && nearEmpty(trailingRect) && !nearEmpty(bodyRect) {
      return rectVertex(of: bodyRect)
    } else if nearEmpty(trailingRect) && !nearEmpty(bodyRect) {
      let leadingVertex = rectVertex(of: leadingRect)
      let bodyVertex = rectVertex(of: bodyRect)
      return [bodyVertex[0], bodyVertex[1], bodyVertex[2], leadingVertex[3], leadingVertex[0], leadingVertex[1]]
    } else if nearEmpty(leadingRect) && !nearEmpty(bodyRect) {
      let trailingVertex = rectVertex(of: trailingRect)
      let bodyVertex = rectVertex(of: bodyRect)
      return [trailingVertex[1], trailingVertex[2], trailingVertex[3], bodyVertex[2], bodyVertex[3], bodyVertex[0]]
    } else if !nearEmpty(leadingRect) && !nearEmpty(trailingRect) && nearEmpty(bodyRect) && (leadingRect.maxX>trailingRect.minX) {
      let leadingVertex = rectVertex(of: leadingRect)
      let trailingVertex = rectVertex(of: trailingRect)
      return [trailingVertex[0], trailingVertex[1], trailingVertex[2], trailingVertex[3], leadingVertex[2], leadingVertex[3], leadingVertex[0], leadingVertex[1]]
    } else if !nearEmpty(leadingRect) && !nearEmpty(trailingRect) && !nearEmpty(bodyRect) {
      let leadingVertex = rectVertex(of: leadingRect)
      let bodyVertex = rectVertex(of: bodyRect)
      let trailingVertex = rectVertex(of: trailingRect)
      return [trailingVertex[1], trailingVertex[2], trailingVertex[3], bodyVertex[2], leadingVertex[3], leadingVertex[0], leadingVertex[1], bodyVertex[0]]
    } else {
      return [NSPoint]()
    }
  }

  // Clamp points outside the inner border to the outer border.
  func expand(vertex: [NSPoint], innerBorder: NSRect, outerBorder: NSRect) -> [NSPoint] {
    var newVertex = [NSPoint]()
    for i in 0..<vertex.count {
      var point = vertex[i]
      if point.x < innerBorder.origin.x {
        point.x = outerBorder.origin.x
      } else if point.x > innerBorder.origin.x+innerBorder.size.width {
        point.x = outerBorder.origin.x+outerBorder.size.width
      }
      if point.y < innerBorder.origin.y {
        point.y = outerBorder.origin.y
      } else if point.y > innerBorder.origin.y+innerBorder.size.height {
        point.y = outerBorder.origin.y+outerBorder.size.height
      }
      newVertex.append(point)
    }
    return newVertex
  }

  func direction(diff: CGPoint) -> CGPoint {
    if diff.y == 0 && diff.x > 0 {
      return NSPoint(x: 0, y: 1)
    } else if diff.y == 0 && diff.x < 0 {
      return NSPoint(x: 0, y: -1)
    } else if diff.x == 0 && diff.y > 0 {
      return NSPoint(x: -1, y: 0)
    } else if diff.x == 0 && diff.y < 0 {
      return NSPoint(x: 1, y: 0)
    } else {
      return NSPoint(x: 0, y: 0)
    }
  }

  // Assumes clockwise iteration
  func enlarge(vertex: [NSPoint], by: Double) -> [NSPoint] {
    if by != 0 {
      var previousPoint: NSPoint
      var point: NSPoint
      var nextPoint: NSPoint
      var results = vertex
      var newPoint: NSPoint
      var displacement: NSPoint
      for i in 0..<vertex.count {
        previousPoint = vertex[(vertex.count+i-1) % vertex.count]
        point = vertex[i]
        nextPoint = vertex[(i+1) % vertex.count]
        newPoint = point
        displacement = direction(diff: point - previousPoint)
        newPoint.x += by * displacement.x
        newPoint.y += by * displacement.y
        displacement = direction(diff: nextPoint - point)
        newPoint.x += by * displacement.x
        newPoint.y += by * displacement.y
        results[i] = newPoint
      }
      return results
    } else {
      return vertex
    }
  }

  func expandHighlightWidth(rect: NSRect, extraSurrounding: CGFloat) -> NSRect {
    var newRect = rect
    if !nearEmpty(newRect) {
      newRect.size.width += extraSurrounding
      newRect.origin.x -= extraSurrounding / 2
    }
    return newRect
  }

  func removeCorner(highlightedPoints: [CGPoint], rightCorners: Set<Int>, containingRect: NSRect) -> Set<Int> {
    if !highlightedPoints.isEmpty && !rightCorners.isEmpty {
      var result = rightCorners
      for cornerIndex in rightCorners {
        let corner = highlightedPoints[cornerIndex]
        let dist = min(containingRect.maxY - corner.y, corner.y - containingRect.minY)
        if dist < 1e-2 {
          result.remove(cornerIndex)
        }
      }
      return result
    } else {
      return rightCorners
    }
  }

  // swiftlint:disable:next large_tuple
  func linearMultilineFor(body: NSRect, leading: NSRect, trailing: NSRect) -> (Array<NSPoint>, Array<NSPoint>, Set<Int>, Set<Int>) {
    let highlightedPoints, highlightedPoints2: [NSPoint]
    let rightCorners, rightCorners2: Set<Int>
    if nearEmpty(body) && !nearEmpty(leading) && !nearEmpty(trailing) && trailing.maxX < leading.minX {
      highlightedPoints = rectVertex(of: leading)
      highlightedPoints2 = rectVertex(of: trailing)
      rightCorners = [2, 3]
      rightCorners2 = [0, 1]
    } else {
      highlightedPoints = multilineVertex(leadingRect: leading, bodyRect: body, trailingRect: trailing)
      highlightedPoints2 = []
      rightCorners = []
      rightCorners2 = []
    }
    return (highlightedPoints, highlightedPoints2, rightCorners, rightCorners2)
  }

  // swiftlint:disable:next function_parameter_count
  func drawPath(highlightedRange: NSRange, backgroundRect: NSRect, preeditRect: NSRect, containingRect: NSRect, extraExpansion: Double, firstCandidateTop: CGFloat?, theme: SquirrelTheme) -> CGPath? {
    let resultingPath: CGMutablePath?

    var currentContainingRect = containingRect
    currentContainingRect.size.width += extraExpansion * 2
    currentContainingRect.size.height += extraExpansion * 2
    currentContainingRect.origin.x -= extraExpansion
    currentContainingRect.origin.y -= extraExpansion

    let halfLinespace = theme.linespace / 2
    var innerBox = backgroundRect
    innerBox.size.width -= (theme.edgeInset.width + 1) * 2 - 2 * extraExpansion
    innerBox.origin.x += theme.edgeInset.width + 1 - extraExpansion
    innerBox.size.height += 2 * extraExpansion
    innerBox.origin.y -= extraExpansion
    if preeditRange.length == 0 {
      innerBox.origin.y += theme.edgeInset.height + 1
      innerBox.size.height -= (theme.edgeInset.height + 1) * 2
    } else if let firstCandidateTop {
      let innerTop = firstCandidateTop + 1 - extraExpansion
      let innerBottom = backgroundRect.maxY - theme.edgeInset.height - 1 + extraExpansion
      innerBox.origin.y = innerTop
      innerBox.size.height = max(0, innerBottom - innerTop)
    } else {
      innerBox.origin.y += preeditRect.size.height + theme.preeditLinespace / 2 + theme.hilitedCornerRadius / 2 + 1
      innerBox.size.height -= theme.edgeInset.height + preeditRect.size.height + theme.preeditLinespace / 2 + theme.hilitedCornerRadius / 2 + 2
    }
    innerBox.size.height -= theme.linespace
    innerBox.origin.y += halfLinespace

    let outerInset = theme.hilitedCornerRadius > 0 ? max(0, theme.hilitedCornerRadius + theme.borderLineWidth) : 0
    var outerBox = backgroundRect
    outerBox.size.height -= preeditRect.size.height + outerInset - 2 * extraExpansion
    outerBox.size.width -= outerInset - 2 * extraExpansion
    outerBox.origin.x += outerInset / 2.0 - extraExpansion
    outerBox.origin.y += preeditRect.size.height + outerInset / 2.0 - extraExpansion

    let effectiveRadius: CGFloat
    if theme.hilitedCornerRadius > 0 {
      effectiveRadius = max(0, theme.hilitedCornerRadius + 2 * extraExpansion / theme.hilitedCornerRadius * max(0, theme.cornerRadius - theme.hilitedCornerRadius))
    } else {
      effectiveRadius = 0
    }

    if theme.linear, let highlightedTextRange = convert(range: highlightedRange) {
      let (leadingRect, bodyRect, trailingRect) = multilineRects(forRange: highlightedTextRange, extraSurounding: separatorWidth, bounds: outerBox, theme: theme)
      var (highlightedPoints, highlightedPoints2, rightCorners, rightCorners2) = linearMultilineFor(body: bodyRect, leading: leadingRect, trailing: trailingRect)

      highlightedPoints = enlarge(vertex: highlightedPoints, by: extraExpansion)
      highlightedPoints = expand(vertex: highlightedPoints, innerBorder: innerBox, outerBorder: outerBox)
      rightCorners = removeCorner(highlightedPoints: highlightedPoints, rightCorners: rightCorners, containingRect: currentContainingRect)
      resultingPath = drawSmoothLines(highlightedPoints, straightCorner: rightCorners, alpha: 0.3 * effectiveRadius, beta: 1.4 * effectiveRadius)?.mutableCopy()

      if !highlightedPoints2.isEmpty {
        highlightedPoints2 = enlarge(vertex: highlightedPoints2, by: extraExpansion)
        highlightedPoints2 = expand(vertex: highlightedPoints2, innerBorder: innerBox, outerBorder: outerBox)
        rightCorners2 = removeCorner(highlightedPoints: highlightedPoints2, rightCorners: rightCorners2, containingRect: currentContainingRect)
        if let highlightedPath2 = drawSmoothLines(highlightedPoints2, straightCorner: rightCorners2, alpha: 0.3 * effectiveRadius, beta: 1.4 * effectiveRadius) {
          resultingPath?.addPath(highlightedPath2)
        }
      }
    } else if let highlightedTextRange = convert(range: highlightedRange) {
      var highlightedRect = self.contentRect(range: highlightedTextRange)
      if !nearEmpty(highlightedRect) {
        let textLength = textContentStorage.attributedString?.length ?? 0
        highlightedRect.size.width = backgroundRect.size.width
        highlightedRect.size.height += theme.linespace
        highlightedRect.origin = NSPoint(x: backgroundRect.origin.x, y: highlightedRect.origin.y + theme.edgeInset.height - halfLinespace)
        if highlightedRange.upperBound == textLength {
          highlightedRect.size.height += theme.edgeInset.height - halfLinespace
        }
        if highlightedRange.location - (preeditRange == .empty ? 0 : preeditRange.upperBound) <= 1 {
          if preeditRange.length == 0 {
            highlightedRect.size.height += theme.edgeInset.height - halfLinespace
            highlightedRect.origin.y -= theme.edgeInset.height - halfLinespace
          } else {
            highlightedRect.size.height += theme.hilitedCornerRadius / 2
            highlightedRect.origin.y -= theme.hilitedCornerRadius / 2
          }
        }

        var highlightedPoints = rectVertex(of: highlightedRect)
        highlightedPoints = enlarge(vertex: highlightedPoints, by: extraExpansion)
        highlightedPoints = expand(vertex: highlightedPoints, innerBorder: innerBox, outerBorder: outerBox)
        resultingPath = drawSmoothLines(highlightedPoints, straightCorner: Set(), alpha: effectiveRadius * 0.3, beta: effectiveRadius * 1.4)?.mutableCopy()
      } else {
        resultingPath = nil
      }
    } else {
      resultingPath = nil
    }
    return resultingPath
  }

  func carveInset(rect: NSRect, theme: SquirrelTheme) -> NSRect {
    var newRect = rect
    let horizontalBorder = theme.vertical ? theme.borderHeight : theme.borderWidth
    let verticalBorder = theme.vertical ? theme.borderWidth : theme.borderHeight
    let horizontalInset = max(0, theme.hilitedCornerRadius + horizontalBorder)
    let verticalInset = max(0, theme.hilitedCornerRadius + verticalBorder)
    newRect.size.height -= verticalInset * 2
    newRect.size.width -= horizontalInset * 2
    newRect.origin.x += horizontalInset
    newRect.origin.y += verticalInset
    return newRect
  }

  func triangle(center: NSPoint, radius: CGFloat) -> [NSPoint] {
    [NSPoint(x: center.x, y: center.y + radius),
     NSPoint(x: center.x + 0.5 * sqrt(3) * radius, y: center.y - 0.5 * radius),
     NSPoint(x: center.x - 0.5 * sqrt(3) * radius, y: center.y - 0.5 * radius)]
  }

  func pagingPaths(theme: SquirrelTheme, firstCandidateTextRect: NSRect?) -> (CGPath?, CGPath?) {
    guard theme.showPaging && (canPageUp || canPageDown) else { return (nil, nil) }
    let candidateRect: NSRect
    if let firstCandidateTextRect {
      candidateRect = firstCandidateTextRect
    } else if let firstCandidate = candidateRanges.first, let range = convert(range: firstCandidate) {
      candidateRect = contentRect(range: range)
    } else {
      return (nil, nil)
    }
    guard !nearEmpty(candidateRect) else { return (nil, nil) }
    let height = candidateRect.height + theme.linespace
    let preeditHeight = candidateRect.minY + theme.edgeInset.height - theme.linespace / 2
    let radius = min(0.5 * theme.pagingOffset, 2 * height / 9)
    let effectiveRadius = min(theme.cornerRadius, 0.6 * radius)
    guard let trianglePath = drawSmoothLines(
      triangle(center: .zero, radius: radius),
      straightCorner: [], alpha: 0.3 * effectiveRadius, beta: 1.4 * effectiveRadius
    ) else {
      return (nil, nil)
    }
    var downPath: CGPath?
    var upPath: CGPath?
    if canPageDown {
      var downTransform = CGAffineTransform(translationX: 0.5 * theme.pagingOffset, y: 2 * height / 3 + preeditHeight)
      downPath = trianglePath.copy(using: &downTransform)
    }
    if canPageUp {
      var upTransform = CGAffineTransform(rotationAngle: .pi).translatedBy(x: -0.5 * theme.pagingOffset, y: -height / 3 - preeditHeight)
      upPath = trianglePath.copy(using: &upTransform)
    }
    return (downPath, upPath)
  }
}
