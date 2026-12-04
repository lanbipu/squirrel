//
//  SquirrelPanel.swift
//  Squirrel
//
//  Created by Leo Liu on 5/10/24.
//

import AppKit

final class SquirrelPanel: NSPanel {
  private struct ShadowSignature: Equatable {
    let size: NSSize
    let canPageUp: Bool
    let canPageDown: Bool
    let cornerRadius: CGFloat
    let vertical: Bool
    let translucency: Bool
    let alpha: CGFloat
  }

  private let view: SquirrelView
  private let back: NSView
  weak var inputController: SquirrelInputController?

  var position: NSRect
  private var screenRect: NSRect = .zero
  private var maxHeight: CGFloat = 0

  private var statusMessage: String = ""
  private var activeStatusMessage: String?
  private var statusTimer: Timer?

  private var preedit: String = ""
  private var selRange: NSRange = .empty
  private var caretPos: Int = 0
  private var candidates: [String] = .init()
  private var comments: [String] = .init()
  private var labels: [String] = .init()
  private var index: Int = 0
  private var cursorIndex: Int = 0
  private var pressedIndex: Int?
  private var scrollDirection: CGVector = .zero
  private var scrollTime: Date = .distantPast
  private var page: Int = 0
  private var lastPage: Bool = true
  private var pagingUp: Bool?
  private var lastShadowSignature: ShadowSignature?
  private var isUpdating = false

  var hasPendingStatusMessage: Bool {
    !statusMessage.isEmpty
  }
  var isShowingStatusMessage: Bool {
    statusTimer != nil
  }

  init(position: NSRect) {
    self.position = position
    self.view = SquirrelView(frame: position)
    self.back = Self.makeBackgroundView()
    super.init(contentRect: position, styleMask: .nonactivatingPanel, backing: .buffered, defer: true)
    self.level = .init(Int(CGShieldingWindowLevel()))
    self.hasShadow = true
    self.isOpaque = false
    self.backgroundColor = .clear
    back.wantsLayer = true
    back.layer?.mask = view.shape
    back.isHidden = true
    let contentView = NSView()
    contentView.addSubview(back)
    contentView.addSubview(view)
    contentView.addSubview(view.textView)
    self.contentView = contentView
    view.onAppearanceChange = { [weak self] in
      self?.handleAppearanceChange()
    }
  }

  var linear: Bool {
    view.currentTheme.linear
  }
  var vertical: Bool {
    view.currentTheme.vertical
  }
  var inlinePreedit: Bool {
    view.currentTheme.inlinePreedit
  }
  var inlineCandidate: Bool {
    view.currentTheme.inlineCandidate
  }

  // swiftlint:disable:next cyclomatic_complexity
  override func sendEvent(_ event: NSEvent) {
    switch event.type {
    case .leftMouseDown:
      let (index, _, pagingUp) = view.click(at: mousePosition())
      if let pagingUp {
        self.pagingUp = pagingUp
      } else {
        self.pagingUp = nil
      }
      if let index, index >= 0 && index < candidates.count {
        self.pressedIndex = index
      } else {
        self.pressedIndex = nil
      }
    case .leftMouseUp:
      let (index, preeditIndex, pagingUp) = view.click(at: mousePosition())

      if let pagingUp, pagingUp == self.pagingUp {
        _ = inputController?.page(up: pagingUp)
      }
      self.pagingUp = nil
      if let preeditIndex, preeditIndex >= 0 && preeditIndex < preedit.utf16.count {
        if preeditIndex < caretPos {
          _ = inputController?.moveCaret(forward: true)
        } else if preeditIndex > caretPos {
          _ = inputController?.moveCaret(forward: false)
        }
      }
      if let index, index == self.pressedIndex && index >= 0 && index < candidates.count {
        _ = inputController?.selectCandidate(index)
      }
      self.pressedIndex = nil
    case .mouseEntered:
      acceptsMouseMovedEvents = true
    case .mouseExited:
      acceptsMouseMovedEvents = false
      if cursorIndex != index {
        update(preedit: preedit, selRange: selRange, caretPos: caretPos, candidates: candidates, comments: comments, labels: labels, highlighted: index, page: page, lastPage: lastPage, update: false)
      }
      pagingUp = nil
      pressedIndex = nil
    case .mouseMoved:
      let (index, _, _) = view.click(at: mousePosition())
      if let index = index, cursorIndex != index && index >= 0 && index < candidates.count {
        update(preedit: preedit, selRange: selRange, caretPos: caretPos, candidates: candidates, comments: comments, labels: labels, highlighted: index, page: page, lastPage: lastPage, update: false)
      }
    case .scrollWheel:
      if event.phase == .began {
        scrollDirection = .zero
      } else if event.phase == .ended || (event.phase == .init(rawValue: 0) && event.momentumPhase != .init(rawValue: 0)) {
        if abs(scrollDirection.dx) > abs(scrollDirection.dy) && abs(scrollDirection.dx) > 10 {
          _ = inputController?.page(up: (scrollDirection.dx < 0) == vertical)
        } else if abs(scrollDirection.dx) < abs(scrollDirection.dy) && abs(scrollDirection.dy) > 10 {
          _ = inputController?.page(up: scrollDirection.dy > 0)
        }
        scrollDirection = .zero
      } else if event.phase == .init(rawValue: 0) && event.momentumPhase == .init(rawValue: 0) {
        if scrollTime.timeIntervalSinceNow < -1 {
          scrollDirection = .zero
        }
        scrollTime = .now
        if (scrollDirection.dy >= 0 && event.scrollingDeltaY > 0) || (scrollDirection.dy <= 0 && event.scrollingDeltaY < 0) {
          scrollDirection.dy += event.scrollingDeltaY
        } else {
          scrollDirection = .zero
        }
        if abs(scrollDirection.dy) > 10 {
          _ = inputController?.page(up: scrollDirection.dy > 0)
          scrollDirection = .zero
        }
      } else {
        scrollDirection.dx += event.scrollingDeltaX
        scrollDirection.dy += event.scrollingDeltaY
      }
    default:
      break
    }
    super.sendEvent(event)
  }

  func hide() {
    statusTimer?.invalidate()
    statusTimer = nil
    activeStatusMessage = nil
    if isVisible {
      orderOut(nil)
    }
    maxHeight = 0
    pressedIndex = nil
    pagingUp = nil
    acceptsMouseMovedEvents = false
    lastShadowSignature = nil
  }

  // swiftlint:disable:next cyclomatic_complexity function_parameter_count
  func update(preedit: String, selRange: NSRange, caretPos: Int, candidates: [String], comments: [String], labels: [String], highlighted index: Int, page: Int, lastPage: Bool, update: Bool) {
    let wasUpdating = isUpdating
    isUpdating = true
    defer { isUpdating = wasUpdating }

    if update {
      self.preedit = preedit
      self.selRange = selRange
      self.caretPos = caretPos
      self.candidates = candidates
      self.comments = comments
      self.labels = labels
      self.index = index
      self.page = page
      self.lastPage = lastPage
    }
    cursorIndex = index

    if !candidates.isEmpty || !preedit.isEmpty {
      statusMessage = ""
      activeStatusMessage = nil
      statusTimer?.invalidate()
      statusTimer = nil
    } else {
      if !statusMessage.isEmpty {
        show(status: statusMessage)
        statusMessage = ""
      } else if statusTimer == nil {
        hide()
      }
      return
    }

    view.refreshAppearance()
    let theme = view.currentTheme
    let isLinear = theme.linear
    let isVertical = theme.vertical

    let text = NSMutableAttributedString()
    let preeditRange: NSRange
    let highlightedPreeditRange: NSRange

    if !preedit.isEmpty {
      preeditRange = NSRange(location: 0, length: preedit.utf16.count)
      let clampedSelRange: NSRange
      if selRange.location != NSNotFound && selRange.location >= 0 && selRange.length > 0 && selRange.location <= preeditRange.length {
        let clampedLength = min(selRange.length, preeditRange.length - selRange.location)
        clampedSelRange = clampedLength > 0 ? NSRange(location: selRange.location, length: clampedLength) : .empty
      } else {
        clampedSelRange = .empty
      }
      highlightedPreeditRange = clampedSelRange

      let line = NSMutableAttributedString(string: preedit, attributes: theme.preeditAttrs)
      if clampedSelRange.location != NSNotFound && clampedSelRange.length > 0 {
        line.addAttributes(theme.preeditHighlightedAttrs, range: clampedSelRange)
      }
      text.append(line)

      text.addAttribute(.paragraphStyle, value: theme.preeditParagraphStyle, range: NSRange(location: 0, length: text.length))
      if !candidates.isEmpty {
        text.append(NSAttributedString(string: "\n", attributes: theme.preeditAttrs))
      }
    } else {
      preeditRange = .empty
      highlightedPreeditRange = .empty
    }

    var candidateRanges = [NSRange]()
    let hasLabelPlaceholder = theme.hasLabelPlaceholder
    let lineSeparator = theme.lineSeparator
    let formatSegments = theme.candidateFormatSegments
    if !candidates.isEmpty {
      view.separatorWidth = theme.linearSeparatorWidth
    }
    let specialCommentIndices = inputController?.specialCommentIndices
    let hasSpecialComments = !(specialCommentIndices?.isEmpty ?? true)
    let candidatesStartLocation = text.length

    for i in 0..<candidates.count {
      let isHighlighted = i == index
      let attrs = isHighlighted ? theme.highlightedAttrs : theme.attrs
      let labelAttrs = isHighlighted ? theme.labelHighlightedAttrs : theme.labelAttrs
      var commentAttrs = isHighlighted ? theme.commentHighlightedAttrs : theme.commentAttrs

      let label = if hasLabelPlaceholder {
        if labels.count > 1 && i < labels.count {
          labels[i]
        } else if labels.count == 1 && i < labels.first!.count {
          String(labels.first![labels.first!.index(labels.first!.startIndex, offsetBy: i)])
        } else {
          "\(i + 1)"
        }
      } else {
        ""
      }

      let candidate = normalizedNFC(candidates[i])
      let comment = normalizedNFC(comments[i])

      // Apply semantic accent/warning colors only for non-highlighted rows
      if !comment.isEmpty && hasSpecialComments && !isHighlighted, let specialCommentIndices {
        if let accent = specialCommentIndices[.commentHighlight], accent.contains(i) {
          commentAttrs[.foregroundColor] = theme.accentCommentTextColor
        } else if let warning = specialCommentIndices[.commentWarning], warning.contains(i) {
          commentAttrs[.foregroundColor] = theme.warningCommentTextColor
        }
      }

      let line = NSMutableAttributedString()
      var labelPrefixLength: Int?
      var candidateSegmentRanges = [NSRange]()
      for segment in formatSegments {
        switch segment {
        case .literal(let literal):
          line.append(NSAttributedString(string: literal, attributes: labelAttrs))
        case .label:
          if !label.isEmpty {
            line.append(NSAttributedString(string: label, attributes: labelAttrs))
          }
        case .candidate:
          if !isLinear && labelPrefixLength == nil {
            labelPrefixLength = line.length
          }
          if !candidate.isEmpty {
            let start = line.length
            line.append(NSAttributedString(string: candidate, attributes: attrs))
            candidateSegmentRanges.append(NSRange(location: start, length: line.length - start))
          }
        case .comment:
          if !isLinear && labelPrefixLength == nil {
            labelPrefixLength = line.length
          }
          if !comment.isEmpty {
            line.append(NSAttributedString(string: comment, attributes: commentAttrs))
          }
        }
      }

      if line.length <= 10 || (isLinear && line.length <= 32 && !candidate.contains(where: \.isWhitespace)) {
        preventLineBreaks(in: line)
      } else {
        if isLinear, let firstRange = candidateSegmentRanges.first, !candidate.isEmpty {
          let lineStart = line.string.dropFirst().startIndex.utf16Offset(in: line.string)
          let firstCharLen = candidate.index(after: candidate.startIndex).utf16Offset(in: candidate)
          let glueEnd = min(line.length, firstRange.location + firstCharLen)
          if glueEnd > lineStart {
            line.addAttribute(.noBreak, value: true, range: NSRange(location: lineStart, length: glueEnd - lineStart))
          }
        }
        if candidate.count <= 5 && !candidateSegmentRanges.isEmpty {
          let firstCharUTF16 = candidate.dropFirst().startIndex.utf16Offset(in: candidate)
          for range in candidateSegmentRanges where range.length > firstCharUTF16 {
            line.addAttribute(.noBreak, value: true, range: NSRange(location: range.location + firstCharUTF16, length: range.length - firstCharUTF16))
          }
        }
      }

      if i > 0 {
        text.append(lineSeparator)
      }

      if !isLinear {
        let baseStyle = i == 0 ? theme.firstParagraphStyle : theme.paragraphStyle
        if let labelPrefixLength, labelPrefixLength > 0 {
          let labelString = line.attributedSubstring(from: NSRange(location: 0, length: labelPrefixLength))
          let labelWidth = labelString.boundingRect(with: .zero, options: [.usesLineFragmentOrigin]).width
          let paragraphStyleCandidate = baseStyle.mutableCopy() as! NSMutableParagraphStyle
          paragraphStyleCandidate.headIndent = labelWidth
          line.addAttribute(.paragraphStyle, value: paragraphStyleCandidate, range: NSRange(location: 0, length: line.length))
        } else {
          line.addAttribute(.paragraphStyle, value: baseStyle, range: NSRange(location: 0, length: line.length))
        }
      }

      candidateRanges.append(NSRange(location: text.length, length: line.length))
      text.append(line)
    }

    if isLinear && text.length > candidatesStartLocation {
      text.addAttribute(.paragraphStyle, value: theme.linearParagraphStyle, range: NSRange(location: candidatesStartLocation, length: text.length - candidatesStartLocation))
    }

    view.textView.textContentStorage?.attributedString = text
    let desiredOrientation: NSLayoutManager.TextLayoutOrientation = isVertical ? .vertical : .horizontal
    if view.textView.layoutOrientation != desiredOrientation {
      view.textView.setLayoutOrientation(desiredOrientation)
    }

    view.drawView(candidateRanges: candidateRanges, hilightedIndex: index, preeditRange: preeditRange, highlightedPreeditRange: highlightedPreeditRange, canPageUp: page > 0, canPageDown: !lastPage)
    show()
  }

  func updateStatus(long longMessage: String, short shortMessage: String) {
    view.refreshAppearance()
    let theme = view.currentTheme
    switch theme.statusMessageType {
    case .mix:
      statusMessage = shortMessage.isEmpty ? longMessage : shortMessage
    case .long:
      statusMessage = longMessage
    case .short:
      if !shortMessage.isEmpty {
        statusMessage = shortMessage
      } else if let initial = longMessage.first {
        statusMessage = String(initial)
      } else {
        statusMessage = ""
      }
    }
  }

  func load(config: SquirrelConfig, forDarkMode isDark: Bool) {
    if isDark {
      view.darkTheme = SquirrelTheme()
      view.darkTheme.load(config: config, dark: true)
    } else {
      view.lightTheme = SquirrelTheme()
      view.lightTheme.load(config: config, dark: isDark)
    }
    view.refreshAppearance()
  }
}

private extension SquirrelPanel {
  func handleAppearanceChange() {
    guard isVisible, !isUpdating else { return }
    if !candidates.isEmpty || !preedit.isEmpty {
      update(preedit: preedit, selRange: selRange, caretPos: caretPos, candidates: candidates, comments: comments,
             labels: labels, highlighted: cursorIndex, page: page, lastPage: lastPage, update: false)
    } else if let activeStatusMessage, statusTimer != nil {
      show(status: activeStatusMessage)
    }
  }

  func mousePosition() -> NSPoint {
    var point = NSEvent.mouseLocation
    point = self.convertPoint(fromScreen: point)
    return view.convert(point, from: nil)
  }

  func currentScreen() {
    screenRect = NSScreen.main?.frame ?? NSScreen.screens.first?.frame ?? .zero
    guard position != .zero else { return }
    if let screen = NSScreen.screens.first(where: { $0.frame.contains(position.origin) }) {
      screenRect = screen.frame
    } else if let screen = NSScreen.screens.first(where: { $0.frame.intersects(position) }) {
      screenRect = screen.frame
    } else {
      let target = NSPoint(x: position.midX, y: position.midY)
      if let screen = NSScreen.screens.first(where: {
        target.x >= $0.frame.minX && target.x <= $0.frame.maxX &&
        target.y >= $0.frame.minY && target.y <= $0.frame.maxY
      }) {
        screenRect = screen.frame
      }
    }
  }

  func maxTextWidth(theme: SquirrelTheme) -> CGFloat {
    let font: NSFont = theme.font
    let fontScale = font.pointSize / 12
    let textWidthRatio = min(1, 1 / (theme.vertical ? 4 : 3) + fontScale / 12)
    let maxWidth = if theme.vertical {
      screenRect.height * textWidthRatio - theme.edgeInset.height * 2
    } else {
      screenRect.width * textWidthRatio - theme.edgeInset.width * 2
    }
    return max(0, maxWidth)
  }

  // swiftlint:disable:next cyclomatic_complexity
  func show() {
    currentScreen()
    let theme = view.currentTheme
    let isVertical = theme.vertical
    let desiredAppearance: NSAppearance? = if theme.native || view.darkTheme.available {
      nil
    } else {
      // user configured only a light theme, set window appearance to light.
      NSAppearance(named: .aqua)
    }
    if self.appearance != desiredAppearance {
      self.appearance = desiredAppearance
    }

    if view.textView.textContainerInset != theme.edgeInset {
      view.textView.textContainerInset = theme.edgeInset
    }

    var textWidth = maxTextWidth(theme: theme)
    // Measure natural text height before constraining the panel.
    let desiredContainerSize = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
    if view.textContainer.size != desiredContainerSize {
      view.textContainer.size = desiredContainerSize
    }

    // Do not let NSTextView shrink the container to the current view width; it can loop or hide text.
    if view.textContainer.widthTracksTextView {
      view.textContainer.widthTracksTextView = false
    }
    if view.textContainer.heightTracksTextView {
      view.textContainer.heightTracksTextView = false
    }

    view.textLayoutManager.ensureLayout(for: view.textLayoutManager.documentRange)
    if view.textView.bounds.origin != .zero {
      view.textView.bounds.origin = .zero
    }

    var contentRect = view.contentRect

    // Compute the largest size possible for a giant panel
    var naturalPanelSize = NSSize.zero
    if isVertical {
      naturalPanelSize.width = ceil(max(0, contentRect.height + theme.edgeInset.height * 2))
      naturalPanelSize.height = ceil(max(0, contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset))
    } else {
      naturalPanelSize.width = ceil(max(0, contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset))
      naturalPanelSize.height = ceil(max(0, contentRect.height + theme.edgeInset.height * 2))
    }

    let maxAllowedWidth = screenRect.width * 0.95
    let maxAllowedHeight = screenRect.height * 0.95
    let hasValidScreen = maxAllowedWidth > 0 && maxAllowedHeight > 0

    let requiresFullScreen = hasValidScreen && (naturalPanelSize.width > maxAllowedWidth || naturalPanelSize.height > maxAllowedHeight)

    if requiresFullScreen {
      // Expand line length before fullscreen scaling to avoid wasting screen space on narrow text.
      let area = contentRect.width * contentRect.height
      let screenRatio = maxAllowedWidth / maxAllowedHeight

      let optimalTextWidth: CGFloat
      if isVertical {
        // Width = screen height in vertical mode
        optimalTextWidth = sqrt(area / screenRatio)
      } else {
        optimalTextWidth = sqrt(area * screenRatio)
      }

      // If there's extra room for text, tighten the layout
      if optimalTextWidth > textWidth {
        textWidth = optimalTextWidth
        view.textContainer.size = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
        view.textLayoutManager.ensureLayout(for: view.textLayoutManager.documentRange)

        contentRect = view.contentRect

        if isVertical {
          naturalPanelSize.width = ceil(max(0, contentRect.height + theme.edgeInset.height * 2))
          naturalPanelSize.height = ceil(max(0, contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset))
        } else {
          naturalPanelSize.width = ceil(max(0, contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset))
          naturalPanelSize.height = ceil(max(0, contentRect.height + theme.edgeInset.height * 2))
        }
      }
    }

    var panelRect = NSRect.zero

    if requiresFullScreen && naturalPanelSize.width > 0 && naturalPanelSize.height > 0 {
      let scaleX = maxAllowedWidth / naturalPanelSize.width
      let scaleY = maxAllowedHeight / naturalPanelSize.height
      let scale = min(scaleX, scaleY)

      panelRect.size = NSSize(width: ceil(naturalPanelSize.width * scale), height: ceil(naturalPanelSize.height * scale))

      panelRect.origin = NSPoint(
        x: round(screenRect.minX + (screenRect.width - panelRect.width) / 2),
        y: round(screenRect.minY + (screenRect.height - panelRect.height) / 2)
      )

      maxHeight = 0
    } else {
      if hasValidScreen {
        let maxMemorizedWidth = max(0, (isVertical ? maxAllowedHeight : maxAllowedWidth) - theme.edgeInset.width * 2 - theme.pagingOffset)
        if maxHeight > maxMemorizedWidth {
          maxHeight = maxMemorizedWidth
        }
      }
      if theme.memorizeSize && ((isVertical && position.midY < screenRect.midY) ||
          (!isVertical && position.minX + max(contentRect.width, maxHeight) + theme.edgeInset.width * 2 + theme.pagingOffset > screenRect.maxX)) {
        if contentRect.width >= maxHeight {
          if hasValidScreen {
            let maxMemorizedWidth = max(0, (isVertical ? maxAllowedHeight : maxAllowedWidth) - theme.edgeInset.width * 2 - theme.pagingOffset)
            maxHeight = min(contentRect.width, maxMemorizedWidth)
          } else {
            maxHeight = contentRect.width
          }
        } else {
          contentRect.size.width = maxHeight
          if isVertical {
            naturalPanelSize.height = ceil(max(0, contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset))
          } else {
            naturalPanelSize.width = ceil(max(0, contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset))
          }
        }
      }

      panelRect.size = naturalPanelSize

      if isVertical {
        // Anchor vertical panels on one side of the cursor to avoid jumping while typing.
        if position.midY >= screenRect.midY {
          panelRect.origin.y = position.minY - SquirrelTheme.offsetHeight - panelRect.height + theme.pagingOffset
        } else {
          panelRect.origin.y = position.maxY + SquirrelTheme.offsetHeight
        }
        panelRect.origin.x = position.minX - panelRect.width - SquirrelTheme.offsetHeight
        if view.preeditRange.length > 0, let preeditTextRange = view.convert(range: view.preeditRange) {
          let preeditRect = view.contentRect(range: preeditTextRange)
          panelRect.origin.x += preeditRect.height + theme.edgeInset.height
        }
      } else {
        panelRect.origin = NSPoint(x: position.minX - theme.pagingOffset, y: position.minY - SquirrelTheme.offsetHeight - panelRect.height)
      }

      if panelRect.maxX > screenRect.maxX { panelRect.origin.x = screenRect.maxX - panelRect.width }
      if panelRect.minX < screenRect.minX { panelRect.origin.x = screenRect.minX }
      if panelRect.minY < screenRect.minY {
        if isVertical { panelRect.origin.y = screenRect.minY } else { panelRect.origin.y = position.maxY + SquirrelTheme.offsetHeight }
      }
      if panelRect.maxY > screenRect.maxY { panelRect.origin.y = screenRect.maxY - panelRect.height }
      if panelRect.minY < screenRect.minY { panelRect.origin.y = screenRect.minY }

      panelRect.origin.x = round(panelRect.origin.x)
      panelRect.origin.y = round(panelRect.origin.y)
    }

    let wasVisible = isVisible
    if frame != panelRect {
      self.setFrame(panelRect, display: false)
    }

    // Keep the window frame at the scaled physical size while drawing in natural coordinates through bounds.
    let contentView = self.contentView!
    let targetContentFrame = NSRect(origin: .zero, size: panelRect.size)
    if contentView.frame != targetContentFrame {
      contentView.frame = targetContentFrame
    }
    let targetContentBounds = NSRect(origin: .zero, size: naturalPanelSize)
    let targetRotation: CGFloat = isVertical ? -90 : 0
    if contentView.bounds != targetContentBounds || contentView.boundsRotation != targetRotation {
      contentView.bounds = targetContentBounds
      if isVertical {
        contentView.boundsRotation = -90
        contentView.setBoundsOrigin(NSPoint(x: 0, y: naturalPanelSize.width))
      } else {
        contentView.boundsRotation = 0
        contentView.setBoundsOrigin(.zero)
      }
    }

    if view.textView.boundsRotation != 0 {
      view.textView.boundsRotation = 0
    }
    if view.textView.bounds.origin != .zero {
      view.textView.setBoundsOrigin(.zero)
    }

    // Subviews must read the post-rotation bounds; Cocoa adjusts the origin and swaps dimensions in vertical mode.
    let subviewFrame = contentView.bounds
    if view.frame != subviewFrame {
      view.frame = subviewFrame
    }

    var textFrame = subviewFrame
    textFrame.size.width -= theme.pagingOffset
    textFrame.origin.x += theme.pagingOffset
    if view.textView.frame != textFrame {
      view.textView.frame = textFrame
    }

    if theme.translucency {
      if back.frame != subviewFrame {
        back.frame = subviewFrame
      }
      if back.appearance != desiredAppearance {
        back.appearance = desiredAppearance
      }
      if back.isHidden {
        back.isHidden = false
      }
    } else if !back.isHidden {
      back.isHidden = true
    }

    if alphaValue != theme.alpha {
      alphaValue = theme.alpha
    }

    let shadowSignature = ShadowSignature(
      size: panelRect.size,
      canPageUp: theme.showPaging && view.canPageUp,
      canPageDown: theme.showPaging && view.canPageDown,
      cornerRadius: theme.cornerRadius,
      vertical: isVertical,
      translucency: theme.translucency,
      alpha: theme.alpha
    )
    let shouldInvalidateShadow = !wasVisible || lastShadowSignature != shadowSignature
    view.displayIfNeeded()
    orderFront(nil)
    if shouldInvalidateShadow {
      invalidateShadow()
      lastShadowSignature = shadowSignature
    }
    // voila!
  }

  func show(status message: String) {
    let wasUpdating = isUpdating
    isUpdating = true
    defer { isUpdating = wasUpdating }

    view.refreshAppearance()
    let theme = view.currentTheme
    activeStatusMessage = message
    let text = NSMutableAttributedString(string: message, attributes: theme.attrs)
    text.addAttribute(.paragraphStyle, value: theme.paragraphStyle, range: NSRange(location: 0, length: text.length))
    view.textContentStorage.attributedString = text
    let desiredOrientation: NSLayoutManager.TextLayoutOrientation = theme.vertical ? .vertical : .horizontal
    if view.textView.layoutOrientation != desiredOrientation {
      view.textView.setLayoutOrientation(desiredOrientation)
    }
    view.drawView(candidateRanges: [NSRange(location: 0, length: text.length)], hilightedIndex: -1,
                  preeditRange: .empty, highlightedPreeditRange: .empty, canPageUp: false, canPageDown: false)
    show()

    statusTimer?.invalidate()
    statusTimer = Timer.scheduledTimer(withTimeInterval: SquirrelTheme.showStatusDuration, repeats: false) { [weak self] _ in
      self?.hide()
    }
  }

  func normalizedNFC(_ string: String) -> String {
    if string.isEmpty || string.allSatisfy(\.isASCII) {
      return string
    }
    return string.precomposedStringWithCanonicalMapping
  }

  func preventLineBreaks(in text: NSMutableAttributedString) {
    let string = text.string
    let range = convert(range: string.dropFirst().startIndex..<string.endIndex, in: string)
    guard range.length > 0 else { return }
    text.addAttribute(.noBreak, value: true, range: range)
  }

  func convert(range: Range<String.Index>, in string: String) -> NSRange {
    let startPos = range.lowerBound.utf16Offset(in: string)
    let endPos = range.upperBound.utf16Offset(in: string)
    return NSRange(location: startPos, length: endPos - startPos)
  }

  static func makeBackgroundView() -> NSView {
    #if compiler(>=6.2)
    if #available(macOS 26.0, *) {
      let glassView = NSGlassEffectView()
      glassView.style = .regular
      return glassView
    }
    #endif
    let visualEffectView = NSVisualEffectView()
    visualEffectView.blendingMode = .behindWindow
    visualEffectView.material = .hudWindow
    visualEffectView.state = .active
    return visualEffectView
  }
}
