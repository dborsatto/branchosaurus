// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import BranchosaurusCore

/// The commit summary, after a bar in its lane's color. The first commit of each time group
/// ("yesterday", "3 days ago") shows the group's age on the right. The row of uncommitted changes
/// shows the message being written and how many files changed.
final class DescriptionCellView: NSTableCellView {
    private static let barWidth: CGFloat = 3

    private let summary = NSTextField(labelWithString: "")
    private let age = NSTextField(labelWithString: "")
    private var color: NSColor = .clear
    private var summaryToAge: NSLayoutConstraint!
    private var summaryToEdge: NSLayoutConstraint!

    override init(frame: NSRect) {
        super.init(frame: frame)
        summary.lineBreakMode = .byTruncatingTail
        summary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textField = summary
        age.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        age.textColor = .secondaryLabelColor
        age.setContentCompressionResistancePriority(.required, for: .horizontal)
        age.setContentHuggingPriority(.required, for: .horizontal)
        for field in [summary, age] {
            field.translatesAutoresizingMaskIntoConstraints = false
            addSubview(field)
        }
        summaryToAge = summary.trailingAnchor.constraint(lessThanOrEqualTo: age.leadingAnchor, constant: -8)
        summaryToEdge = summary.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8)
        NSLayoutConstraint.activate([
            summary.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.barWidth + 9),
            summary.centerYAnchor.constraint(equalTo: centerYAnchor),
            age.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            age.centerYAnchor.constraint(equalTo: centerYAnchor),
            summaryToEdge,
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("not used from nibs")
    }

    override var isFlipped: Bool { true }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            age.textColor =
                backgroundStyle == .emphasized
                ? .alternateSelectedControlTextColor.withAlphaComponent(0.8) : .secondaryLabelColor
            needsDisplay = true
        }
    }

    /// `groupAge` is set on the first commit of a time group.
    func configure(summary text: String, color: NSColor, groupAge: String?) {
        summary.stringValue = text
        summary.font = .systemFont(ofSize: NSFont.systemFontSize)
        summary.textColor = .labelColor
        showTrailing(groupAge.map(NSAttributedString.init(string:)))
        self.color = color
        needsDisplay = true
    }

    func configure(workingCopy row: WorkingCopyRow, color: NSColor) {
        summary.stringValue = row.draft ?? "Uncommitted changes"
        let size = NSFont.systemFontSize
        summary.font =
            row.draft == nil
            ? NSFontManager.shared.convert(.systemFont(ofSize: size), toHaveTrait: .italicFontMask)
            : .systemFont(ofSize: size)
        summary.textColor = row.draft == nil ? .secondaryLabelColor : .labelColor
        showTrailing(Self.counts(row))
        self.color = color
        needsDisplay = true
    }

    private func showTrailing(_ text: NSAttributedString?) {
        if let text {
            age.attributedStringValue = text
            age.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        }
        age.isHidden = text == nil
        summaryToAge.isActive = text != nil
        summaryToEdge.isActive = text == nil
    }

    /// "✎ 3   + 1   − 2", with symbols in the colors of the change kinds.
    private static func counts(_ row: WorkingCopyRow) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let number: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        for (symbol, count, color) in [
            ("pencil", row.modified, NSColor.systemOrange), ("plus", row.added, .systemGreen),
            ("minus", row.deleted, .systemRed), ("exclamationmark.triangle", row.conflicted, .systemYellow),
        ] where count > 0 {
            if result.length > 0 {
                result.append(NSAttributedString(string: "   ", attributes: number))
            }
            let attachment = NSTextAttachment()
            attachment.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(
                    NSImage.SymbolConfiguration(pointSize: 10, weight: .bold)
                        .applying(NSImage.SymbolConfiguration(paletteColors: [color])))
            result.append(NSAttributedString(attachment: attachment))
            result.append(NSAttributedString(string: " \(count)", attributes: number))
        }
        return result
    }

    override func draw(_ dirtyRect: NSRect) {
        let height = GraphCellView.avatarDiameter - 4
        (backgroundStyle == .emphasized ? NSColor.white.withAlphaComponent(0.8) : color).setFill()
        NSRect(x: 0, y: (bounds.height - height) / 2, width: Self.barWidth, height: height).fill()
    }
}

/// A commit-list row. The first row of each time group starts with a separator line.
final class HistoryRowView: NSTableRowView {
    var startsGroup = false {
        didSet {
            if startsGroup != oldValue { needsDisplay = true }
        }
    }

    /// Cells draw differently when selected (no band), also when the window isn't key.
    override var isSelected: Bool {
        didSet {
            guard isSelected != oldValue else { return }
            subviews.forEach { $0.needsDisplay = true }
        }
    }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        guard startsGroup else { return }
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }
}

/// What the row of uncommitted changes shows: the commit message being written, if any, and how
/// many files changed, by kind.
struct WorkingCopyRow: Equatable {
    var draft: String?
    var modified = 0
    var added = 0
    var deleted = 0
    var conflicted = 0

    init(draft: String?, status: WorkingCopyStatus) {
        self.draft = draft
        // A file both staged and changed again counts once.
        var kinds: [Data: ChangeKind] = [:]
        for entry in status.staged + status.unstaged where kinds[entry.id] == nil {
            kinds[entry.id] = entry.kind
        }
        for kind in kinds.values {
            switch kind {
            case .added, .untracked: added += 1
            case .deleted: deleted += 1
            case .modified, .renamed, .copied, .typeChanged: modified += 1
            }
        }
        conflicted = status.conflicted.count
    }
}
