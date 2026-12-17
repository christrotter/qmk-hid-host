import AppKit

// Keyboard navigation on the boards (DeviceBoardView: the keyboard's keys, dpads and encoders, the pedals): Tab reaches the
// board, Tab and ⇧Tab step through its controls in order and leave it at either end, the arrow keys move to the nearest
// control that way, and Return or Space opens the one with the focus, as a click does.

enum BoardMove { case next, previous, left, right, up, down, open, none }

extension BoardMove {
    init(_ event: NSEvent) {
        let shift = event.modifierFlags.contains(.shift)
        let others = event.modifierFlags.intersection([.command, .option, .control])
        guard others.isEmpty else { self = .none; return }
        switch event.keyCode {
        case 48: self = shift ? .previous : .next // Tab
        case 123: self = .left
        case 124: self = .right
        case 125: self = .down
        case 126: self = .up
        case 36, 76, 49: self = .open // Return, Enter, Space
        default: self = .none
        }
    }
}

/// The index, in centres, of the nearest control from `from` in an arrow's direction (in a flipped view), or nil.
/// Only controls within about 50° of the direction count, so a move doesn't wander off sideways; of those, along the
/// way counts once and across it twice, so a control straight ahead beats a nearer one off to the side.
func nearestControl(from: Int, _ move: BoardMove, centres: [NSPoint]) -> Int? {
    let (dx, dy): (CGFloat, CGFloat)
    switch move {
    case .left: (dx, dy) = (-1, 0)
    case .right: (dx, dy) = (1, 0)
    case .up: (dx, dy) = (0, -1)
    case .down: (dx, dy) = (0, 1)
    default: return nil
    }
    let c = centres[from]
    return centres.indices.filter { $0 != from }.compactMap { i -> (Int, CGFloat)? in
        let vx = centres[i].x - c.x, vy = centres[i].y - c.y
        let along = vx * dx + vy * dy, across = abs(vx * dy - vy * dx)
        guard along > 1, across <= along * 1.2 else { return nil }
        return (i, along + 2 * across)
    }.min { $0.1 < $1.1 }?.0
}
