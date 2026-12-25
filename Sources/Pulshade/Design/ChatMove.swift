import SwiftUI

extension Animation {
    /// The one movement a chat makes when a message is added: the list going up, the new bubble and the text box closing
    /// all share it, so they travel together.
    static let chatMove = Animation.smooth(duration: 0.3)
}
