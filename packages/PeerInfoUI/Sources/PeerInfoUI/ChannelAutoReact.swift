import Foundation
import SwiftSignalKit
import TelegramCore
import Postbox

struct ChannelAutoReactEntry: Codable, Equatable {
    var peerId: Int64
    var reaction: MessageReaction.Reaction
    var minMessageId: Int32
    var since: Int32
}

struct ChannelAutoReactSettings: Codable, Equatable {
    var entries: [ChannelAutoReactEntry]

    static let defaultValue = ChannelAutoReactSettings(entries: [])

    func entry(_ peerId: PeerId) -> ChannelAutoReactEntry? {
        return entries.first(where: { $0.peerId == peerId.toInt64() })
    }
}

private let channelAutoReactKey = applicationSpecificPreferencesKey(7701)

private let channelAutoReactHistoryCount = 20
private let channelAutoReactDelay: Double = 1.5

func channelAutoReactSettings(postbox: Postbox) -> Signal<ChannelAutoReactSettings, NoError> {
    return postbox.preferencesView(keys: [channelAutoReactKey])
    |> map { view -> ChannelAutoReactSettings in
        return view.values[channelAutoReactKey]?.get(ChannelAutoReactSettings.self) ?? .defaultValue
    }
    |> distinctUntilChanged
}

func updateChannelAutoReact(postbox: Postbox, peerId: PeerId, reaction: MessageReaction.Reaction?, timestamp: Int32) -> Signal<Void, NoError> {
    return postbox.transaction { transaction -> Void in
        let topId = transaction.getTopPeerMessageId(peerId: peerId, namespace: Namespaces.Message.Cloud)?.id ?? 0
        transaction.updatePreferencesEntry(key: channelAutoReactKey, { entry in
            var settings = entry?.get(ChannelAutoReactSettings.self) ?? .defaultValue
            let index = settings.entries.firstIndex(where: { $0.peerId == peerId.toInt64() })
            if let reaction = reaction {
                if let index = index {
                    settings.entries[index].reaction = reaction
                } else {
                    settings.entries.append(ChannelAutoReactEntry(peerId: peerId.toInt64(), reaction: reaction, minMessageId: topId, since: timestamp))
                }
            } else if let index = index {
                settings.entries.remove(at: index)
            }
            return PreferencesEntry(settings)
        })
    }
}

private func advanceChannelAutoReactWatermark(postbox: Postbox, peerId: PeerId, messageId: Int32) -> Signal<Never, NoError> {
    return postbox.transaction { transaction -> Void in
        transaction.updatePreferencesEntry(key: channelAutoReactKey, { entry in
            var settings = entry?.get(ChannelAutoReactSettings.self) ?? .defaultValue
            if let index = settings.entries.firstIndex(where: { $0.peerId == peerId.toInt64() }) {
                settings.entries[index].minMessageId = max(settings.entries[index].minMessageId, messageId)
            }
            return PreferencesEntry(settings)
        })
    }
    |> ignoreValues
}

private func hasSelectedReaction(_ message: Message) -> Bool {
    return mergedMessageReactions(attributes: message.attributes, isTags: false)?.reactions.contains(where: { $0.isSelected }) ?? false
}

private func isReactionAllowed(_ reaction: MessageReaction.Reaction, allowed: PeerAllowedReactions?) -> Bool {
    guard let allowed = allowed else {
        return true
    }
    switch allowed {
    case .all:
        return true
    case let .limited(list):
        return list.contains(reaction)
    case .empty:
        return false
    }
}

private final class ChannelAutoReactContext {
    private struct ReactionTask {
        let messageId: MessageId
        let maxId: Int32
        let reaction: MessageReaction.Reaction
        let react: Bool
    }

    private struct Observer {
        var entry: ChannelAutoReactEntry
        let disposable: Disposable
    }

    private let queue: Queue
    private let engine: TelegramEngine
    private let sessionStart: Int32
    private let settingsDisposable = MetaDisposable()
    private let processDisposable = MetaDisposable()
    private var observers: [PeerId: Observer] = [:]
    private var tasks: [ReactionTask] = []
    private var scheduled = Set<MessageId>()
    private var scheduledGroups: [PeerId: Set<Int64>] = [:]
    private var isProcessing = false
    private var isStopped = false

    init(queue: Queue, engine: TelegramEngine, sessionStart: Int32) {
        self.queue = queue
        self.engine = engine
        self.sessionStart = sessionStart
    }

    func start() {
        let signal = channelAutoReactSettings(postbox: engine.account.postbox) |> deliverOn(queue)
        settingsDisposable.set(signal.start(next: { [weak self] settings in
            self?.apply(settings)
        }))
    }

    func stop() {
        isStopped = true
        settingsDisposable.dispose()
        processDisposable.dispose()
        for (_, observer) in observers {
            observer.disposable.dispose()
        }
        observers.removeAll()
        tasks.removeAll()
    }

    private func apply(_ settings: ChannelAutoReactSettings) {
        if isStopped {
            return
        }
        var updated: [PeerId: ChannelAutoReactEntry] = [:]
        for entry in settings.entries {
            updated[PeerId(entry.peerId)] = entry
        }
        for (peerId, observer) in observers {
            if let entry = updated[peerId], entry.reaction == observer.entry.reaction, entry.since == observer.entry.since {
                observers[peerId]?.entry = entry
            } else {
                observer.disposable.dispose()
                observers.removeValue(forKey: peerId)
                tasks.removeAll(where: { $0.messageId.peerId == peerId })
            }
        }
        for (peerId, entry) in updated where observers[peerId] == nil {
            observe(peerId: peerId, entry: entry)
        }
    }

    private func observe(peerId: PeerId, entry: ChannelAutoReactEntry) {
        let viewTracker = engine.account.viewTracker!
        let history = viewTracker.aroundMessageHistoryViewForLocation(.peer(peerId: peerId, threadId: nil), index: .upperBound, anchorIndex: .upperBound, count: channelAutoReactHistoryCount, fixedCombinedReadStates: nil)
        let reactionSettings = engine.data.subscribe(TelegramEngine.EngineData.Item.Peer.ReactionSettings(id: peerId))
        let isMember = engine.data.subscribe(TelegramEngine.EngineData.Item.Peer.Peer(id: peerId))
        |> map { peer -> Bool in
            if case let .some(.channel(channel)) = peer {
                return channel.participationStatus == .member
            }
            return false
        }
        |> distinctUntilChanged

        let updates = isMember
        |> mapToSignal { isMember -> Signal<(MessageHistoryView, PeerAllowedReactions?), NoError> in
            if !isMember {
                return .never()
            }
            return combineLatest(history, reactionSettings)
            |> map { view, reactionSettings in
                return (view.0, reactionSettings.knownValue?.allowedReactions)
            }
        }

        let polling = isMember
        |> mapToSignal { isMember -> Signal<Void, NoError> in
            if !isMember {
                return .never()
            }
            return viewTracker.polledChannel(peerId: peerId)
        }

        let disposable = DisposableSet()
        disposable.add((updates |> deliverOn(queue)).start(next: { [weak self] view, allowed in
            self?.scan(peerId: peerId, view: view, allowed: allowed)
        }))
        disposable.add(polling.start())

        observers[peerId] = Observer(entry: entry, disposable: disposable)
    }

    private func scan(peerId: PeerId, view: MessageHistoryView, allowed: PeerAllowedReactions?) {
        guard !isStopped, let entry = observers[peerId]?.entry else {
            return
        }
        guard isReactionAllowed(entry.reaction, allowed: allowed) else {
            return
        }

        var groups: [Int64: [Message]] = [:]
        for item in view.entries {
            if let groupingKey = item.message.groupingKey {
                groups[groupingKey, default: []].append(item.message)
            }
        }

        let minTimestamp = max(entry.since, sessionStart)
        var handledGroups = Set<Int64>()
        for item in view.entries {
            let message = item.message
            guard message.id.namespace == Namespaces.Message.Cloud, message.id.id > entry.minMessageId else {
                continue
            }
            let isRecent = message.timestamp >= minTimestamp
            if isRecent {
                guard message.flags.contains(.Incoming), !message.media.contains(where: { $0 is TelegramMediaAction }) else {
                    continue
                }
            }
            var target = message
            var maxId = message.id.id
            var react = isRecent
            if let groupingKey = message.groupingKey {
                if handledGroups.contains(groupingKey) {
                    continue
                }
                handledGroups.insert(groupingKey)
                let members = groups[groupingKey] ?? [message]
                guard members.contains(where: { !scheduled.contains($0.id) }) else {
                    continue
                }
                target = members.min(by: { $0.id < $1.id }) ?? message
                maxId = members.map { $0.id.id }.max() ?? maxId
                for member in members {
                    scheduled.insert(member.id)
                }
                if !scheduledGroups[peerId, default: []].insert(groupingKey).inserted {
                    react = false
                }
            } else {
                if scheduled.contains(target.id) {
                    continue
                }
                scheduled.insert(target.id)
            }
            tasks.append(ReactionTask(messageId: target.id, maxId: maxId, reaction: entry.reaction, react: react))
        }
        processNext()
    }

    private func processNext() {
        guard !isStopped, !isProcessing, !tasks.isEmpty else {
            return
        }
        let task = tasks.removeFirst()
        guard observers[task.messageId.peerId]?.entry.reaction == task.reaction else {
            processNext()
            return
        }

        let update: UpdateMessageReaction
        switch task.reaction {
        case let .builtin(value):
            update = .builtin(value)
        case let .custom(fileId):
            update = .custom(fileId: fileId, file: nil)
        case .stars:
            processNext()
            return
        }

        isProcessing = true

        let account = engine.account
        let messageId = task.messageId
        let peerId = messageId.peerId

        let canReact: Signal<Bool, NoError>
        if task.react {
            canReact = account.postbox.transaction { transaction -> Bool in
                guard let message = transaction.getMessage(messageId), !message.attributes.contains(where: { $0 is RemoteDeletedMessageAttribute }) else {
                    return false
                }
                return !hasSelectedReaction(message)
            }
        } else {
            canReact = .single(false)
        }

        let reacted = Atomic<Bool>(value: false)

        let signal: Signal<Never, NoError> = canReact
        |> mapToSignal { canReact -> Signal<Never, NoError> in
            _ = reacted.swap(canReact)
            let watermark = advanceChannelAutoReactWatermark(postbox: account.postbox, peerId: peerId, messageId: task.maxId)
            if canReact {
                return updateMessageReactionsInteractively(account: account, messageIds: [messageId], reactions: [update], isLarge: false, storeAsRecentlyUsed: false)
                |> then(watermark)
            } else {
                return watermark
            }
        }

        processDisposable.set((signal |> deliverOn(queue)).start(completed: { [weak self] in
            guard let self = self else {
                return
            }
            self.queue.after(reacted.with { $0 } ? channelAutoReactDelay : 0.0, { [weak self] in
                guard let self = self else {
                    return
                }
                self.isProcessing = false
                self.processNext()
            })
        }))
    }
}

public enum ChannelAutoReact {
    public static func start(engine: TelegramEngine, sessionStart: Int32) -> Disposable {
        let queue = Queue(name: "ChannelAutoReact")
        let context = QueueLocalObject(queue: queue, generate: {
            return ChannelAutoReactContext(queue: queue, engine: engine, sessionStart: sessionStart)
        })
        context.with { context in
            context.start()
        }
        return ActionDisposable {
            context.with { context in
                context.stop()
            }
        }
    }
}
