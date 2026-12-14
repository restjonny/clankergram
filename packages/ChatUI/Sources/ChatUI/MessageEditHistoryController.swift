import Cocoa
import InputDataUI
import LoomCore
import Postbox
import TGUIKit
import TelegramContext
import TelegramCore
import TelegramUtils

public func MessageEditHistoryController(context: any AccountContextProtocol, message: Message) -> ModalViewController? {
    guard let environment = (context as? LoomUIContextProviding)?.loomUI else { return nil }

    var items: [Value] = []

    let editedDate = (message.attributes.first(where: { $0 is EditedMessageAttribute }) as? EditedMessageAttribute)?.date ?? message.timestamp
    items.append(.record(["title": .string("CURRENT · \(stringForFullDate(timestamp: editedDate))"), "text": .string(message.text.isEmpty ? "(empty)" : message.text)])) //TODOLANG

    if let history = message.attributes.first(where: { $0 is EditHistoryMessageAttribute }) as? EditHistoryMessageAttribute {
        for (i, version) in history.versions.enumerated().reversed() {
            let title = i == 0 ? "ORIGINAL" : "EDITED" //TODOLANG
            items.append(.record(["title": .string("\(title) · \(stringForFullDate(timestamp: version.date))"), "text": .string(version.text.isEmpty ? "(empty)" : version.text)])) //TODOLANG
        }
    }

    return LoomScreens.make(.bundled(id: "chat.edithistory", bundle: .module), environment: environment, account: context, title: "Edit History", state: ["items": .list(items)]) as? ModalViewController //TODOLANG
}
