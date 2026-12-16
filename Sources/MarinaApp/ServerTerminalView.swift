import AppKit
import SwiftTerm

/// A terminal that never grows by exactly one column.
///
/// SwiftTerm can write past the end of a line when it rewraps the scrollback for
/// one more column, depending on what the server printed. From two columns up it
/// cannot, so a one-column step goes through a wider size first.
final class ServerTerminalView: TerminalView {
    /// `setFrameSize` can run before SwiftTerm has created its terminal.
    private var isReady = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isReady = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        isReady = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        if isReady {
            let terminal = getTerminal()
            // `columns(forWidth:)` can be one too many, hence the second value.
            if [1, 2].contains(columns(forWidth: newSize.width) - terminal.cols) {
                // On the terminal, not the view: the server is only told the final size.
                terminal.resize(cols: terminal.cols + 4, rows: terminal.rows)
            }
        }
        super.setFrameSize(newSize)
    }

    /// The columns SwiftTerm will pick for a width, or one more when the width
    /// falls right on a cell boundary.
    func columns(forWidth width: CGFloat) -> Int {
        let scrollerIsHidden = subviews.contains { $0 is NSScroller && $0.isHidden }
        let scrollerWidth = scrollerIsHidden
            ? 0 : NSScroller.scrollerWidth(for: .regular, scrollerStyle: scrollerStyle)
        let cellWidth = (getOptimalFrameSize().width - scrollerWidth) / CGFloat(getTerminal().cols)
        return Int(max(0, width - scrollerWidth) / cellWidth + 0.000_001)
    }
}
