import Foundation

public enum QueueMode: Int, Codable, CaseIterable {
    case cycle = 0
    case single = 1
    case shuffle = 2
    case line = 3
    case infinity = 4

    public init?(name: String) {
        switch name {
        case "CYCLE": self = .cycle
        case "SINGLE": self = .single
        case "SHUFFLE": self = .shuffle
        case "LINE": self = .line
        case "INFINITY": self = .infinity
        default: return nil
        }
    }

    public var name: String {
        switch self {
        case .cycle: return "CYCLE"
        case .single: return "SINGLE"
        case .shuffle: return "SHUFFLE"
        case .line: return "LINE"
        case .infinity: return "INFINITY"
        }
    }
}

public struct QueueLogic<T> {
    public private(set) var queue: [T]
    public private(set) var currentIndex: Int
    public var mode: QueueMode {
        didSet {
            if mode == .shuffle {
                regenerateShuffle()
            }
        }
    }
    public private(set) var shuffledIndices: [Int]
    public private(set) var shuffledPosition: Int

    public let idOf: (T) -> Int64
    private let shuffler: (([Int]) -> [Int])?

    public init(
        queue: [T] = [],
        currentIndex: Int = -1,
        mode: QueueMode = .cycle,
        shuffledIndices: [Int]? = nil,
        shuffledPosition: Int = 0,
        shuffler: (([Int]) -> [Int])? = nil,
        idOf: @escaping (T) -> Int64
    ) {
        self.queue = queue
        self.currentIndex = currentIndex
        self.mode = mode
        self.shuffledIndices = shuffledIndices ?? []
        self.shuffledPosition = shuffledPosition
        self.shuffler = shuffler
        self.idOf = idOf

        if mode == .shuffle {
            if let supplied = shuffledIndices,
               supplied.count == queue.count,
               Set(supplied) == Set(queue.indices) {
                self.shuffledIndices = supplied
                if supplied.isEmpty {
                    self.shuffledPosition = 0
                } else {
                    self.shuffledPosition = min(max(shuffledPosition, 0), supplied.count - 1)
                }
            } else {
                regenerateShuffle()
            }
        }
    }

    public init(
        queue: [T] = [],
        currentIndex: Int = -1,
        mode: QueueMode = .cycle,
        shuffler: (([Int]) -> [Int])? = nil,
        idKey: KeyPath<T, Int64>
    ) {
        self.init(
            queue: queue,
            currentIndex: currentIndex,
            mode: mode,
            shuffler: shuffler,
            idOf: { $0[keyPath: idKey] }
        )
    }

    public var currentSong: T? {
        queue.indices.contains(currentIndex) ? queue[currentIndex] : nil
    }

    public var currentId: Int64? {
        currentSong.map(idOf)
    }

    public mutating func next(natural: Bool = false) -> T? {
        guard !queue.isEmpty, queue.indices.contains(currentIndex) else { return nil }

        switch mode {
        case .single:
            if natural { return queue[currentIndex] }
            let target = (currentIndex + 1) % queue.count
            currentIndex = target
            return queue[currentIndex]
        case .shuffle:
            if shuffledIndices.isEmpty || shuffledPosition >= shuffledIndices.count - 1 {
                return startNewShuffleRound()
            }
            let nextPos = shuffledPosition + 1
            guard shuffledIndices.indices.contains(nextPos),
                  queue.indices.contains(shuffledIndices[nextPos]) else {
                return startNewShuffleRound()
            }
            shuffledPosition = nextPos
            currentIndex = shuffledIndices[nextPos]
            return queue[currentIndex]
        case .line:
            guard currentIndex < queue.count - 1 else { return nil }
            currentIndex += 1
            return queue[currentIndex]
        case .infinity:
            guard currentIndex < queue.count - 1 else { return nil }
            currentIndex += 1
            return queue[currentIndex]
        case .cycle:
            currentIndex = currentIndex < queue.count - 1 ? currentIndex + 1 : 0
            return queue[currentIndex]
        }
    }

    public mutating func previous() -> T? {
        guard !queue.isEmpty, queue.indices.contains(currentIndex) else { return nil }
        if mode == .infinity { return nil }

        switch mode {
        case .single:
            return queue[currentIndex]
        case .shuffle:
            guard shuffledPosition > 0 else { return nil }
            let pos = shuffledPosition - 1
            guard shuffledIndices.indices.contains(pos),
                  queue.indices.contains(shuffledIndices[pos]) else {
                return nil
            }
            shuffledPosition = pos
            currentIndex = shuffledIndices[pos]
            return queue[currentIndex]
        default:
            currentIndex = currentIndex > 0 ? currentIndex - 1 : queue.count - 1
            return queue[currentIndex]
        }
    }

    public mutating func insertNext(_ item: T) {
        let itemId = idOf(item)
        let currentId = currentId
        if itemId == currentId { return }

        var filtered = queue.filter { idOf($0) != itemId }
        let newCurrentIndex: Int
        if let currentId {
            newCurrentIndex = max(filtered.firstIndex { idOf($0) == currentId } ?? -1, 0)
        } else {
            newCurrentIndex = -1
        }
        let insertPos = min(max(newCurrentIndex + 1, 0), filtered.count)
        filtered.insert(item, at: insertPos)
        queue = filtered
        currentIndex = newCurrentIndex < 0 ? 0 : newCurrentIndex
        regenerateShuffleIfNeeded()
    }

    public mutating func append(_ item: T) {
        let itemId = idOf(item)
        let currentId = currentId
        if itemId == currentId { return }

        let filtered = queue.filter { idOf($0) != itemId }
        queue = filtered + [item]
        if let currentId {
            currentIndex = max(queue.firstIndex { idOf($0) == currentId } ?? -1, 0)
        } else {
            currentIndex = 0
        }
        regenerateShuffleIfNeeded()
    }

    public mutating func playSong(_ item: T) {
        let itemId = idOf(item)
        let isQueued = !queue.isEmpty && queue.indices.contains(currentIndex)
        if !isQueued {
            queue = [item]
            currentIndex = 0
            regenerateShuffleIfNeeded()
            playFrom(0)
            return
        }

        let currentId = currentId
        if itemId != currentId {
            var filtered = queue.filter { idOf($0) != itemId }
            let newCurrentIndex: Int
            if let currentId {
                newCurrentIndex = max(filtered.firstIndex { idOf($0) == currentId } ?? -1, 0)
            } else {
                newCurrentIndex = -1
            }
            let insertPos = min(max(newCurrentIndex + 1, 0), filtered.count)
            filtered.insert(item, at: insertPos)
            queue = filtered
            currentIndex = newCurrentIndex < 0 ? 0 : newCurrentIndex
            regenerateShuffleIfNeeded()
        }

        if let idx = queue.firstIndex(where: { idOf($0) == itemId }) {
            playFrom(idx)
        }
    }

    public mutating func insertAllNext(_ items: [T]) {
        if items.isEmpty { return }
        if currentIndex < 0 {
            replace(items)
            return
        }
        let currentId = currentId
        let toInsert: [T]
        if let currentId {
            toInsert = items.filter { idOf($0) != currentId }
        } else {
            toInsert = items
        }
        if toInsert.isEmpty { return }

        let ids = Set(toInsert.map { idOf($0) })
        var filtered = queue.filter { !ids.contains(idOf($0)) }
        let newCurrentIndex: Int
        if let currentId {
            newCurrentIndex = max(filtered.firstIndex { idOf($0) == currentId } ?? -1, 0)
        } else {
            newCurrentIndex = 0
        }
        let insertPos = min(max(newCurrentIndex + 1, 0), filtered.count)
        filtered.insert(contentsOf: toInsert, at: insertPos)
        queue = filtered
        currentIndex = newCurrentIndex
        regenerateShuffleIfNeeded()
    }

    public mutating func appendAll(_ items: [T]) {
        if items.isEmpty { return }
        if currentIndex < 0 {
            replace(items)
            return
        }
        let existingIds = Set(queue.map { idOf($0) })
        let newItems = items.filter { !existingIds.contains(idOf($0)) }
        if newItems.isEmpty { return }

        queue = queue + newItems
        regenerateShuffleIfNeeded()
    }

    public mutating func remove(at index: Int) {
        guard queue.indices.contains(index) else { return }
        let currentId = currentId
        let previousCurrentIndex = currentIndex

        queue.remove(at: index)
        if queue.isEmpty {
            currentIndex = -1
        } else if previousCurrentIndex < 0 {
            currentIndex = -1
        } else {
            let relocated = currentId.flatMap { cid in queue.firstIndex { idOf($0) == cid } } ?? -1
            currentIndex = relocated >= 0 ? relocated : min(previousCurrentIndex, queue.count - 1)
        }
        regenerateShuffleIfNeeded()
    }

    public mutating func move(from: Int, to: Int) {
        guard queue.indices.contains(from), queue.indices.contains(to), from != to else { return }
        let item = queue.remove(at: from)
        queue.insert(item, at: to)

        if from == currentIndex {
            currentIndex = to
        } else if from < currentIndex && to >= currentIndex {
            currentIndex -= 1
        } else if from > currentIndex && to <= currentIndex {
            currentIndex += 1
        }
        regenerateShuffleIfNeeded()
    }

    public mutating func playFrom(_ index: Int) {
        guard queue.indices.contains(index) else { return }
        currentIndex = index
    }

    public mutating func playFromQueue(_ index: Int) {
        playFrom(index)
    }

    public mutating func replace(_ items: [T]) {
        guard !items.isEmpty else { return }
        queue = items
        currentIndex = 0
        regenerateShuffleIfNeeded()
    }

    public mutating func replaceQueueAndPlay(_ items: [T]) {
        replace(items)
    }

    private mutating func regenerateShuffleIfNeeded() {
        if mode == .shuffle {
            regenerateShuffle()
        }
    }

    private mutating func regenerateShuffle() {
        guard !queue.isEmpty else {
            shuffledIndices = []
            shuffledPosition = 0
            return
        }
        let current = min(max(currentIndex, 0), queue.count - 1)
        let others = queue.indices.filter { $0 != current }
        let orderedOthers = shuffler?(others) ?? others.shuffled()
        shuffledIndices = [current] + orderedOthers
        shuffledPosition = 0
    }

    private mutating func startNewShuffleRound() -> T? {
        let all = Array(queue.indices)
        var round = shuffler?(all) ?? all.shuffled()
        guard !round.isEmpty else { return nil }
        if round.count > 1 && round[0] == currentIndex {
            round.swapAt(0, 1)
        }
        shuffledIndices = round
        shuffledPosition = 0
        guard let first = round.first, queue.indices.contains(first) else { return nil }
        currentIndex = first
        return queue[currentIndex]
    }
}

extension QueueLogic where T == Int64 {
    public init(
        queue: [Int64] = [],
        currentIndex: Int = -1,
        mode: QueueMode = .cycle,
        shuffler: (([Int]) -> [Int])? = nil
    ) {
        self.init(
            queue: queue,
            currentIndex: currentIndex,
            mode: mode,
            shuffler: shuffler,
            idOf: { $0 }
        )
    }
}
