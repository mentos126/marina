/// Removes the control strings that make SwiftTerm decode an image: DCS (sixel)
/// and APC (Kitty graphics). Their sizes come from the output itself, so a few
/// bytes could stall the main queue or exhaust memory.
///
/// Feed every slice of one process through the same value: a sequence can be
/// split anywhere. OSC 1337 images are disabled on the terminal itself.
struct TerminalImageFilter {
    private enum State { case ground, escape, csi, osc, drop }
    private var state = State.ground

    mutating func filter(_ input: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        var out: [UInt8] = []
        out.reserveCapacity(input.count + 1)
        for byte in input {
            switch state {
            case .drop:
                switch byte {
                case 0x1B: out.append(byte); state = .escape
                case 0x07, 0x18, 0x1A, 0x9C: state = .ground
                default: break
                }
                continue
            case .osc:
                // SwiftTerm reads SUB and the C1 bytes as text or as controls
                // depending on where the slice starts. Without them, only ESC,
                // BEL and CAN end the string, for this filter and for SwiftTerm.
                switch byte {
                case 0x1A, 0x80...0x9F: continue
                case 0x1B: state = .escape
                case 0x07, 0x18: state = .ground
                default: break
                }
                out.append(byte)
                continue
            case .ground, .escape, .csi:
                break
            }

            // SwiftTerm accepts the 8-bit introducers everywhere except in plain
            // text, where the same bytes belong to UTF-8 characters. SOS and PM
            // strings go too: 0x90 and 0x9F also work inside them.
            let opensString = (state == .escape && [0x50, 0x58, 0x5E, 0x5F].contains(byte))
                || (state != .ground && [0x90, 0x98, 0x9E, 0x9F].contains(byte))
            if opensString {
                out += [0x1B, 0x5C]  // ESC \ brings SwiftTerm's parser back to plain text
                state = .drop
                continue
            }

            out.append(byte)
            switch (state, byte) {
            case (_, 0x1B): state = .escape
            case (.escape, 0x5B), (.escape, 0x9B), (.csi, 0x9B): state = .csi
            case (.escape, 0x5D), (.escape, 0x9D), (.csi, 0x9D): state = .osc
            case (.escape, 0x30...0x7E), (.csi, 0x40...0x7E): state = .ground
            default: break
            }
        }
        return out[...]
    }
}
