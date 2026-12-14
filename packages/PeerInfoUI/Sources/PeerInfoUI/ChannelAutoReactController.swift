import Cocoa
import TGUIKit
import SwiftSignalKit
import TelegramCore
import Postbox
import TelegramContext
import InputDataUI
import LoomCore

private struct ReactionItem {
    let value: MessageReaction.Reaction
    let title: String
}

private func autoReactItems(available: AvailableReactions?, allowed: PeerAllowedReactions?, isPremium: Bool) -> [ReactionItem] {
    guard let available = available else {
        return []
    }
    let list = available.reactions.filter { reaction in
        guard reaction.isEnabled, isPremium || !reaction.isPremium else {
            return false
        }
        switch allowed {
        case let .some(.limited(values)):
            return values.contains(reaction.value)
        case .some(.empty):
            return false
        default:
            return true
        }
    }
    return list.compactMap { reaction in
        if case let .builtin(emoji) = reaction.value {
            return ReactionItem(value: reaction.value, title: "\(emoji)  \(reaction.title)")
        }
        return nil
    }
}

func showChannelAutoReact(context: any AccountContextProtocol, peerId: PeerId) {
    guard let environment = (context as? LoomUIContextProviding)?.loomUI else { return }
    let postbox = context.account.postbox

    let data = combineLatest(
        channelAutoReactSettings(postbox: postbox),
        context.engine.stickers.availableReactions(),
        context.engine.data.subscribe(TelegramEngine.EngineData.Item.Peer.ReactionSettings(id: peerId))
    ) |> take(1) |> deliverOnMainQueue

    _ = data.startStandalone(next: { settings, available, reactionSettings in
        let allowed = reactionSettings.knownValue?.allowedReactions
        let items = autoReactItems(available: available, allowed: allowed, isPremium: context.isPremium)
        let current = settings.entry(peerId)?.reaction
        let info: String
        if case .some(.empty) = allowed {
            info = "Reactions are disabled in this channel." //TODOLANG
        } else {
            info = "Every new post in this channel will get the selected reaction automatically. Older posts are not affected." //TODOLANG
        }
        let titles = ["Off"] + items.map(\.title) //TODOLANG
        let selected = current.flatMap { value in items.firstIndex(where: { $0.value == value }).map { $0 + 1 } } ?? 0
        let state: [String: Value] = [
            "items": .list(titles.map { .record(["title": .string($0)]) }),
            "selected": .int(selected),
            "info": .string(info)
        ]
        let controller = LoomScreens.make(.bundled(id: "peerinfo.autoreact", bundle: .module), environment: environment, account: context, title: "Auto-react", state: state, onResult: { value in //TODOLANG
            guard let index = value.asInt, index >= 0, index <= items.count else { return }
            let reaction: MessageReaction.Reaction? = index == 0 ? nil : items[index - 1].value
            _ = updateChannelAutoReact(postbox: postbox, peerId: peerId, reaction: reaction, timestamp: context.timestamp).startStandalone()
        })
        if let controller = controller as? ModalViewController {
            showModal(with: controller, for: context.window)
        }
    })
}
