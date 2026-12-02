import AppKit

/// A row of choices on a capsule of glass, the selected one on a capsule of its own, like the control groups
/// of macOS 26 apps. Picks one of a commit's pull requests or the commit itself.
@MainActor
final class DetailPicker: NSView {
    struct Item {
        let title: NSAttributedString
        let toolTip: String?
    }

    var items: [Item] = [] { didSet { rebuild() } }
    /// The chosen item, or nil when a file is shown instead. Setting it doesn't call `onSelect`.
    var selectedIndex: Int? { didSet { updateSelection() } }
    var onSelect: ((Int) -> Void)?

    private let glass = NSGlassEffectView()
    private let stack = NSStackView()
    private var buttons: [PillButton] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 3, left: 3, bottom: 3, right: 3)
        stack.translatesAutoresizingMaskIntoConstraints = false
        // Below the buttons' compression resistance, so they keep their full width while it fits.
        stack.setHuggingPriority(.init(100), for: .horizontal)
        glass.contentView = stack
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
            stack.topAnchor.constraint(equalTo: glass.topAnchor),
            stack.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        glass.cornerRadius = glass.bounds.height / 2
    }

    private func rebuild() {
        for button in buttons { button.removeFromSuperview() }
        buttons = items.enumerated().map { index, item in
            let button = PillButton(title: item.title, target: self, action: #selector(clicked(_:)))
            button.tag = index
            button.toolTip = item.toolTip
            // When the choices don't fit, the earlier ones (pull requests) shrink and truncate first, so every
            // choice stays on screen and clickable, the last (the commit) whole as long as possible.
            let last = index == items.count - 1
            button.setContentCompressionResistancePriority(last ? .init(600) : .init(500), for: .horizontal)
            let minimum = button.widthAnchor.constraint(greaterThanOrEqualToConstant: 24)
            minimum.priority = .init(700)
            minimum.isActive = true
            stack.addArrangedSubview(button)
            return button
        }
        updateSelection()
    }

    private func updateSelection() {
        for button in buttons { button.isChosen = button.tag == selectedIndex }
    }

    @objc private func clicked(_ sender: NSButton) {
        selectedIndex = sender.tag
        onSelect?(sender.tag)
    }
}

/// A borderless button drawn on a capsule while it's the chosen one.
@MainActor
private final class PillButton: NSButton {
    var isChosen = false {
        didSet {
            needsDisplay = true
            setAccessibilityValue(isChosen ? "1" : "0")
        }
    }

    init(title: NSAttributedString, target: AnyObject, action: Selector) {
        super.init(frame: .zero)
        isBordered = false
        setButtonType(.momentaryChange)
        let truncating = NSMutableAttributedString(attributedString: title)
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        para.alignment = .center
        truncating.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: truncating.length))
        attributedTitle = truncating
        self.target = target
        self.action = action
        setAccessibilityRole(.radioButton)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        let size = attributedTitle.size()
        return NSSize(width: ceil(size.width) + 20, height: ceil(size.height) + 6)
    }

    override func draw(_ dirtyRect: NSRect) {
        if isChosen {
            NSColor.labelColor.withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        }
        super.draw(dirtyRect)
    }
}
