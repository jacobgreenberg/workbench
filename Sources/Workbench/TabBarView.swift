import AppKit

struct TabItem: Equatable, Sendable { let title: String; let status: PaneStatus; let id: UUID /* the Tab's id: an inline rename ends when its tab is no longer at its position */ }

/// Borderless chrome button that shows the pointing-hand cursor on hover.
final class HandButton: NSButton {
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    // Cursor rects lose to a text view's I-beam tracking underneath (the file preview's zoom bar); a cursorUpdate area wins.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if !trackingAreas.contains(where: { $0.owner === self && $0.options.contains(.cursorUpdate) }) {
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.cursorUpdate, .activeAlways, .inVisibleRect], owner: self))
        }
    }
    override func cursorUpdate(with event: NSEvent) { NSCursor.pointingHand.set() }
    /// Acts on the click that activates the window too (pane header controls, like the header itself).
    var firstMouse = false
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { firstMouse }

    /// A round Liquid Glass icon button (new tab, add project).
    static func glass(_ symbol: String, _ label: String, _ size: NSControl.ControlSize = .regular) -> HandButton {
        let b = HandButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: label)!, target: nil, action: nil)
        b.bezelStyle = .glass
        b.borderShape = .circle
        b.controlSize = size
        b.refusesFirstResponder = true
        return b
    }
}

/// Double-click rename: makes a label an in-place text field. Return or clicking away commits, Esc cancels
/// (`done(nil)`).
@MainActor final class InlineRename: NSObject, NSTextFieldDelegate {
    private static var active: InlineRename?
    private let field: NSTextField
    private let original: String
    private let done: (String?) -> Void
    private var finished = false

    static var isEditing: Bool { active != nil }

    @discardableResult init(_ field: NSTextField, done: @escaping (String?) -> Void) {
        self.field = field
        original = field.stringValue
        self.done = done
        super.init()
        if let previous = InlineRename.active { previous.finish(previous.field.stringValue) }   // its own text, not the new field's
        InlineRename.active = self
        field.isEditable = true
        field.isSelectable = true
        field.delegate = self
        field.window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        finish(nil)
        return true
    }

    func controlTextDidEndEditing(_ obj: Notification) { finish(field.stringValue) }

    /// Ends the edit in progress without reporting it (the owner is already re-rendering): the field it was on is going away
    /// or now shows something else.
    static func cancelActive() { active?.finish(nil, notify: false) }

    private func finish(_ value: String?, notify: Bool = true) {
        guard !finished else { return }
        finished = true
        if InlineRename.active === self { InlineRename.active = nil }
        if value == nil { field.stringValue = original }
        field.delegate = nil
        field.isEditable = false
        field.isSelectable = false
        field.abortEditing()
        if notify { done(value) }
    }
}

@MainActor private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

extension NSView {
    /// Resolves a dynamic system color for this view's current appearance.
    @MainActor func cg(_ c: NSColor) -> CGColor {
        var out = c.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { out = c.cgColor }
        return out
    }
}

@MainActor private final class TabButton: NSView {
    var onSelect: (() -> Void)?
    var onClose: (() -> Void)?
    var onRename: ((String?) -> Void)?
    var onDrag: ((CGFloat, Bool) -> Void)?   // x moved since mouse-down, done
    private let dot = NSView()
    private let label = NSTextField(labelWithString: "")
    private let close = NSImageView(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close Tab")!)
    private var status = PaneStatus.idle
    private(set) var itemID: UUID?
    private(set) var renamingID: UUID?   // the tab being renamed, while its label is a field
    var isRenaming: Bool { label.isEditable }
    private var width: NSLayoutConstraint!
    var preferredWidth: CGFloat { width.constant }
    private var selected = false
    private var hovering = false
    private var theme: Theme?
    /// While dragged, the tab paints its own selected fill (the shared selection indicator stays behind).
    var lifted = false { didSet { refresh() } }

    static func width(for title: String) -> CGFloat {
        let w = (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width
        return max(ceil(w) + 56, 80)   // the full title: an overflowing bar scrolls instead of truncating
    }

    init(height: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: 80, height: height))
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        width = widthAnchor.constraint(equalToConstant: frame.width)
        width.isActive = true
        heightAnchor.constraint(equalToConstant: height).isActive = true

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        label.font = .systemFont(ofSize: 12)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        close.symbolConfiguration = .init(pointSize: 9, weight: .bold)
        close.contentTintColor = .secondaryLabelColor
        close.alphaValue = 0
        layer?.cornerRadius = height / 2
        for v in [dot, label, close] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 26),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -26),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            close.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }

    /// The tab takes every click itself (the toolbar would otherwise treat label/dot clicks as window drags and a
    /// double-click as a title-bar zoom). The label gets clicks only mid-rename.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return label.isEditable ? hit : self
    }

    /// Updates in place.
    func apply(item: TabItem, selected: Bool, theme: Theme) {
        if !label.isEditable {
            if label.stringValue != item.title { label.stringValue = item.title }
            width.constant = Self.width(for: item.title)   // also after a rename, where the label already shows the new title
        }
        status = item.status
        itemID = item.id
        self.selected = selected
        self.theme = theme
        refresh()
    }

    private func refresh() {
        guard let theme else { return }
        label.textColor = selected || hovering ? .labelColor : .secondaryLabelColor
        let fill: CGColor? = (selected && lifted) ? theme.color("foreground").withAlphaComponent(0.15).cgColor : (hovering && !selected) ? cg(.quaternarySystemFill) : nil
        if let layer, layer.backgroundColor != fill {
            if !reduceMotion, window != nil {
                let a = CABasicAnimation(keyPath: "backgroundColor")
                a.fromValue = layer.presentation()?.backgroundColor ?? layer.backgroundColor ?? cg(.clear)
                a.toValue = fill ?? cg(.clear)
                a.duration = 0.15
                layer.add(a, forKey: "fill")
            }
            layer.backgroundColor = fill
        }
        let target: CGFloat = hovering ? 1 : 0
        if close.alphaValue != target {
            if reduceMotion { close.alphaValue = target } else { NSAnimationContext.runAnimationGroup { $0.duration = 0.15; close.animator().alphaValue = target } }
        }
        styleStatusDot(dot, status, theme: theme)
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; refresh() }
    override func mouseExited(with event: NSEvent) { hovering = false; refresh() }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if hovering && p.x >= close.frame.minX - 6 { onClose?() }
        else if event.clickCount == 2 { beginRename() }
        else {
            onSelect?()
            let x = event.locationInWindow.x
            trackDrag(from: event, in: window) { [weak self] p, done in self?.onDrag?(p.x - x, done) }
        }
    }

    func beginRename() {
        renamingID = itemID
        InlineRename(label) { [weak self] in
            self?.renamingID = nil
            self?.onRename?($0)
        }
    }

    /// The edit ended without a commit or cancel callback (InlineRename.cancelActive).
    func renameCancelled() { renamingID = nil }

    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { onClose?() }
    }
}

/// Scrolls only sideways; a mouse wheel's vertical turn scrolls it too.
private final class TabScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        guard abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX), let cg = event.cgEvent?.copy() else { return super.scrollWheel(with: event) }
        cg.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: cg.getIntegerValueField(.scrollWheelEventDeltaAxis1))
        cg.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: 0)
        for (y, x) in [(CGEventField.scrollWheelEventPointDeltaAxis1, CGEventField.scrollWheelEventPointDeltaAxis2),
                       (.scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2)] {
            cg.setDoubleValueField(x, value: cg.getDoubleValueField(y))
            cg.setDoubleValueField(y, value: 0)
        }
        super.scrollWheel(with: NSEvent(cgEvent: cg) ?? event)
    }
}

/// A toolbar item's view: a glass capsule of tab pills plus a round glass +. Fixed height; the width hugs the tabs
/// up to the room the toolbar gives it, past which the tabs scroll sideways (trackpad, or the mouse wheel).
@MainActor final class TabBarView: NSView {
    private static let pill: CGFloat = 26
    private static let height: CGFloat = 34   // pill + 4pt glass inset each side

    var onSelect: ((Int) -> Void)?
    var onClose: ((Int) -> Void)?
    var onNew: (() -> Void)?
    var onRename: ((Int, String?) -> Void)?
    var onMove: ((Int, Int) -> Void)?   // from, to
    var onWindowChange: (() -> Void)?   // in or out of the toolbar's overflow menu: the owner re-measures maxWidth
    /// The room the toolbar has for the bar, set by the owner as the window resizes (the toolbar itself only ever gives a
    /// view item its minimum, its flexible spaces take the rest).
    /// Starts modest: a bar wider than the toolbar's room drops into its overflow menu, out of the window, where the
    /// owner can no longer measure it.
    static let startWidth: CGFloat = 240
    var maxWidth: CGFloat = startWidth { didSet { if maxWidth != oldValue { fit() } } }
    private lazy var barWidth = widthAnchor.constraint(equalToConstant: 0)
    /// Space before the capsule, set by the owner so it starts under the pane header pill below.
    var leadingInset: CGFloat = 0 { didSet { if leadingInset != oldValue { glassStart.constant = leadingInset; fit() } } }
    private lazy var glassStart = glass.leadingAnchor.constraint(equalTo: leadingAnchor)

    private let stack = NSStackView()
    private let plus = HandButton.glass("plus", "New Tab", .large)
    private let more = HandButton.glass("chevron.down", "All Tabs", .large)   // shown while the tabs overflow: a menu of every tab
    private let glass = NSGlassEffectView()
    private let scroll = TabScrollView()   // the tabs, scrolling sideways once they outgrow the bar
    private let indicator = NSView()   // the selected pill, in the theme's foreground at 15%; one view, pinned to the selected tab, slides between tabs
    private var indicatorPins: [NSLayoutConstraint] = []
    /// The capsule ends this far before the +: past the menu button while the tabs overflow. Only its constant changes, and it
    /// is the one non-required constraint, so no toggle can ever conflict with the pins and knock one out.
    private var glassEnd: NSLayoutConstraint!
    private var buttons: [TabButton] = []
    private var selectedIndex = -1
    private let reorder = Reorder()
    /// The parked bar (right side of the toolbar): tabs set aside; no +.
    let parked: Bool

    init(frame: NSRect = .zero, parked: Bool = false) {
        self.parked = parked
        super.init(frame: frame)
        glassEnd = plus.leadingAnchor.constraint(equalTo: glass.trailingAnchor, constant: parked ? 0 : 8)
        glassEnd.priority = .init(999)
        wantsLayer = true
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.alignment = .centerY
        stack.distribution = .fill
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)
        glass.cornerRadius = Self.height / 2
        indicator.wantsLayer = true
        indicator.layer?.cornerRadius = Self.pill / 2
        indicator.isHidden = true
        indicator.translatesAutoresizingMaskIntoConstraints = false
        for b in [plus, more] { b.setContentHuggingPriority(.required, for: .horizontal) }   // the glass takes the slack: it has no width of its own
        plus.target = self
        plus.action = #selector(newTapped)
        more.target = self
        more.action = #selector(moreTapped)
        more.isHidden = true
        plus.isHidden = parked
        for v in [glass, stack, more, plus] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
        }
        setContentHuggingPriority(.required, for: .horizontal)
        let inner = NSView()   // the scrolled content: selection pill under the tabs
        inner.translatesAutoresizingMaskIntoConstraints = false
        inner.addSubview(indicator)
        inner.addSubview(stack)
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.verticalScrollElasticity = .none
        scroll.documentView = inner
        glass.contentView = scroll
        addSubview(glass)
        addSubview(more)
        addSubview(plus)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            stack.leadingAnchor.constraint(equalTo: inner.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: inner.trailingAnchor),
            stack.topAnchor.constraint(equalTo: inner.topAnchor),
            stack.bottomAnchor.constraint(equalTo: inner.bottomAnchor),
            inner.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            inner.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            inner.heightAnchor.constraint(equalTo: scroll.contentView.heightAnchor),
            inner.widthAnchor.constraint(greaterThanOrEqualTo: scroll.contentView.widthAnchor),
            glassStart,
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glassEnd,
            plus.centerYAnchor.constraint(equalTo: centerYAnchor),
            plus.trailingAnchor.constraint(equalTo: trailingAnchor),
            more.centerYAnchor.constraint(equalTo: centerYAnchor),
            more.trailingAnchor.constraint(equalTo: plus.leadingAnchor, constant: -8),
        ])
        if parked { plus.widthAnchor.constraint(equalToConstant: 0).isActive = true }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    @objc private func newTapped() { onNew?() }
    @objc private func moreTapped() {
        let menu = NSMenu()
        let items = last?.items ?? [], extra = last?.extra ?? []
        for (i, item) in (items + extra).enumerated() {
            if i == items.count {
                if i > 0 { menu.addItem(.separator()) }
                menu.addItem(.sectionHeader(title: "Side Tabs"))
            }
            let m = NSMenuItem(title: item.title, action: #selector(menuSelect(_:)), keyEquivalent: "")
            m.target = self
            m.tag = i   // past the tabs: an extra, reported to onSelect at that position
            m.state = i == selectedIndex ? .on : .off
            menu.addItem(m)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: more.bounds.maxY + 4), in: more)
    }
    @objc private func menuSelect(_ m: NSMenuItem) { onSelect?(m.tag) }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async { [weak self] in self?.onWindowChange?() }   // after the toolbar has placed the slot
    }

    #if DEBUG
    func beginRename(_ i: Int) { buttons[i].beginRename() }
    var geometry: String { "glass=\(glass.frame.width) more=\(more.isHidden ? -1 : more.frame.minX) plus=\(plus.frame.minX) bar=\(frame.width) want=\(barWidth.constant)" }

    func tabCenter(_ i: Int) -> NSPoint? {
        buttons.indices.contains(i) ? buttons[i].convert(NSPoint(x: buttons[i].bounds.midX, y: buttons[i].bounds.midY), to: nil) : nil
    }
    #endif

    /// The bar's width: hugs the tabs (plus), up to `maxWidth`, past which the tabs scroll. Both a required constraint (the
    /// toolbar sizes a view item to its minimum) and the intrinsic size (whose invalidation makes the toolbar re-measure).
    override var intrinsicContentSize: NSSize { NSSize(width: barWidth.constant, height: Self.height) }

    /// The width these tabs want, unscrolled.
    func naturalWidth(titles: [String]) -> CGFloat { naturalWidth(titles.map(TabButton.width(for:))) }

    private func naturalWidth(_ widths: [CGFloat]) -> CGFloat {
        let tabs = widths.reduce(CGFloat(8)) { $0 + $1 + 2 } - (widths.isEmpty ? 0 : 2)
        return leadingInset + (widths.isEmpty ? 0 : tabs + 8) + (parked ? 0 : plus.fittingSize.width)
    }

    private func fit() {
        let plusWidth = parked ? 0 : plus.fittingSize.width
        let w = naturalWidth(buttons.map(\.preferredWidth))
        more.isHidden = (buttons.isEmpty || w <= maxWidth) && last?.extra.isEmpty != false
        let want = more.isHidden ? w : w + more.fittingSize.width + 8   // shown for the side tabs alone, it needs its own room
        let gap: CGFloat = parked ? 0 : 8
        glassEnd.constant = buttons.isEmpty ? 0 : more.isHidden ? gap : gap + more.fittingSize.width + 8
        let floor = leadingInset + plusWidth + (more.isHidden ? 0 : more.fittingSize.width + 8 + 60)   // overflowing: keep a sliver of the tabs beside the buttons
        barWidth.constant = max(min(want, maxWidth), floor)
        barWidth.isActive = true
        invalidateIntrinsicContentSize()
    }

    /// Pins the pill to the selected tab, so layout keeps it there; a selection change slides it.
    private func placeIndicator(animated: Bool) {
        NSLayoutConstraint.deactivate(indicatorPins)
        indicatorPins = []
        guard buttons.indices.contains(selectedIndex), !buttons[selectedIndex].lifted else { indicator.isHidden = true; return }
        let b = buttons[selectedIndex]
        indicatorPins = [indicator.leadingAnchor.constraint(equalTo: b.leadingAnchor),
                         indicator.trailingAnchor.constraint(equalTo: b.trailingAnchor),
                         indicator.topAnchor.constraint(equalTo: b.topAnchor),
                         indicator.bottomAnchor.constraint(equalTo: b.bottomAnchor)]
        NSLayoutConstraint.activate(indicatorPins)
        let slide = animated && !indicator.isHidden && !reduceMotion
        indicator.isHidden = false
        // Reveal after the slide starts: its layout pass would otherwise apply the new pins at once, and the pill jumps.
        defer { revealSelected() }
        guard slide, let inner = indicator.superview else { return }
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.28
            c.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0, 0.2, 1)
            c.allowsImplicitAnimation = true
            inner.layoutSubtreeIfNeeded()
        }
    }

    /// Scrolls the selected tab into view: on selection, and when the bar's width changes (the toolbar settles it late).
    private func revealSelected() {
        guard buttons.indices.contains(selectedIndex) else { return }
        layoutSubtreeIfNeeded()
        let b = buttons[selectedIndex]
        b.scrollToVisible(b.bounds.insetBy(dx: -4, dy: 0))
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize.width != frame.width
        super.setFrameSize(newSize)
        if changed { revealSelected() }
    }

    private func endLift() {
        guard buttons.contains(where: \.lifted) else { return }
        buttons.forEach { $0.lifted = false }
        placeIndicator(animated: false)
    }

    private func makeButton() -> TabButton {
        let b = TabButton(height: Self.pill)
        // Looked up at call time: dragging reorders the buttons.
        let index = { [unowned self, unowned b] in buttons.firstIndex { $0 === b } ?? 0 }
        b.onSelect = { [weak self] in self?.onSelect?(index()) }
        b.onClose = { [weak self] in self?.onClose?(index()) }
        b.onRename = { [weak self, unowned b] name in
            if let self, let i = buttons.firstIndex(where: { $0 === b }) { onRename?(i, name) }
        }
        b.onDrag = { [weak self, unowned b] dx, done in
            guard let self, let from = buttons.firstIndex(where: { $0 === b }) else { return }
            if !done, !b.lifted { b.lifted = true; placeIndicator(animated: false) }
            reorder.drag(buttons, from, by: dx, done: done) { [self] from, to in
                buttons.insert(buttons.remove(at: from), at: to)
                stack.insertArrangedSubview(b, at: to)
                stack.layoutSubtreeIfNeeded()
                onMove?(from, to)
            }
            if done { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.endLift() } }
        }
        return b
    }

    /// The tab under a window point, and its view (to pop a menu from).
    func tab(at windowPoint: NSPoint) -> (Int, NSView)? {
        guard window != nil, !isHiddenOrHasHiddenAncestor else { return nil }
        return buttons.enumerated().first { $1.bounds.contains($1.convert(windowPoint, from: nil)) }.map { ($0, $1) }
    }

    private var last: (items: [TabItem], extra: [TabItem], selected: Int, theme: String)?

    /// `extra`: tabs listed only in the All Tabs menu, under "Side Tabs" (the side group, when the window is too narrow
    /// for it); positions past `newItems` (onSelect, `selected`) are theirs.
    func update(items newItems: [TabItem], extra: [TabItem] = [], selected: Int, theme: Theme) {
        // Called on every title/status event of any pane; most change nothing visible here.
        let state = (newItems, extra, selected, theme.id)
        if let last, last == state { return }
        // An edit never outlives the tab it renames: a project switch, or a tab closing before it, would otherwise commit the name to
        // whatever tab now sits at that position.
        if let i = buttons.firstIndex(where: \.isRenaming), !(newItems.indices.contains(i) && newItems[i].id == buttons[i].renamingID) {
            InlineRename.cancelActive()
            buttons[i].renameCancelled()
        }
        let sameTabs = last?.items.map(\.title) == newItems.map(\.title)   // a project switch snaps, a tab click slides
        last = state
        // Add or drop only the difference: the remaining tabs keep their views, so nothing flashes.
        while buttons.count < newItems.count { let b = makeButton(); buttons.append(b); stack.addArrangedSubview(b) }
        while buttons.count > newItems.count { buttons.removeLast().removeFromSuperview() }
        glass.isHidden = buttons.isEmpty
        let moved = sameTabs && selected != selectedIndex
        selectedIndex = selected
        indicator.layer?.backgroundColor = theme.color("foreground").withAlphaComponent(0.15).cgColor
        for (i, b) in buttons.enumerated() { b.apply(item: newItems[i], selected: i == selected, theme: theme) }
        fit()
        placeIndicator(animated: moved)
    }
}

/// Status dot: hidden when idle, a slow breathing pulse while busy (solid under Reduce Motion), solid green when done,
/// amber when it needs you. The pulse is a Core Animation layer animation, so it runs in the render server without waking
/// the app; it is capped at 20 fps, as it runs for as long as an agent works.
@MainActor func styleStatusDot(_ dot: NSView, _ status: PaneStatus, theme: Theme) {
    dot.isHidden = status == .idle
    let key = switch status { case .idle, .busy: "primary"; case .done: "chart2"; case .attention: "chart3" }
    dot.layer?.backgroundColor = theme.color(key).cgColor
    guard let layer = dot.layer else { return }
    if status != .busy || reduceMotion {
        layer.removeAnimation(forKey: "pulse")
    } else if layer.animation(forKey: "pulse") == nil {
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = 1
        a.toValue = 0.2
        a.duration = 0.9
        a.autoreverses = true
        a.repeatCount = .infinity
        a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        a.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 30, preferred: 20)
        a.isRemovedOnCompletion = false
        layer.add(a, forKey: "pulse")
    }
}

#if DEBUG
extension InlineRename {
    /// Ends the edit in progress as Return would.
    static func commitActive() { active?.finish(active?.field.stringValue) }
}

@MainActor func tabBarSelfCheck() {
    let theme = Theme.all().first!
    let bar = TabBarView(frame: .zero)
    var renamed: [(Int, String?)] = []
    bar.onRename = { renamed.append(($0, $1)) }
    let a = UUID(), b = UUID(), c = UUID()
    func show(_ ids: [UUID]) { bar.update(items: ids.map { TabItem(title: "tab", status: .idle, id: $0) }, selected: 0, theme: theme) }
    show([a, b, c])
    bar.beginRename(2)
    assert(InlineRename.isEditing)
    show([a, b, c, UUID()])   // others come and go after it: still the same tab
    assert(InlineRename.isEditing)
    InlineRename.commitActive()
    assert(renamed.count == 1 && renamed[0].0 == 2 && renamed[0].1 == "tab")
    bar.beginRename(2)
    show([UUID(), UUID(), UUID()])   // another project's tabs
    assert(!InlineRename.isEditing && renamed.count == 1)
    show([a, b, c])
    bar.beginRename(2)
    show([a, b])   // its tab went away
    assert(!InlineRename.isEditing && renamed.count == 1)
    show([a, b, c])
    bar.beginRename(2)
    show([a, c])   // a tab before it closed: position 2 is gone
    assert(!InlineRename.isEditing)
    show([a, b, c])
    bar.beginRename(1)
    show([a, c, b])   // another tab now sits there
    assert(!InlineRename.isEditing && renamed.count == 1)
    InlineRename.commitActive()
    assert(renamed.count == 1)

    // Starting a second edit commits the first with its own text, not the new field's.
    let first = NSTextField(labelWithString: "one"), second = NSTextField(labelWithString: "two")
    var committed: [String?] = []
    InlineRename(first) { committed.append($0) }
    first.stringValue = "edited"
    InlineRename(second) { _ in }
    assert(committed == ["edited"])
    InlineRename.cancelActive()

    // A busy dot pulses at a capped frame rate, and not at all under Reduce Motion.
    let dot = NSView()
    dot.wantsLayer = true
    styleStatusDot(dot, .busy, theme: theme)
    if let pulse = dot.layer?.animation(forKey: "pulse") {
        assert(pulse.preferredFrameRateRange.maximum == 30 && pulse.preferredFrameRateRange.preferred == 20)
    } else {
        assert(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }
    styleStatusDot(dot, .done, theme: theme)
    assert(dot.layer?.animation(forKey: "pulse") == nil)
}
#endif
