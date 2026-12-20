// Shared by Central writes and Peripheral notifications. Indices are relative
// to the live head. Only priority selection can remove a non-head packet.
struct BLEPacketBuffer<Element>: RandomAccessCollection, ExpressibleByArrayLiteral {
    private var storage: [Element?]
    private var head = 0

    init(_ elements: [Element]) { storage = elements.map(Optional.some) }
    init(arrayLiteral elements: Element...) { self.init(elements) }

    var startIndex: Int { 0 }
    var endIndex: Int { storage.count - head }
    subscript(index: Int) -> Element { storage[head + index]! }

    mutating func append(_ element: Element) { storage.append(element) }
    mutating func append(contentsOf elements: [Element]) {
        storage.append(contentsOf: elements.lazy.map(Optional.some))
    }

    mutating func moveToFront(at index: Int) {
        guard index != 0 else { return }
        let element = storage.remove(at: head + index)
        storage.insert(element, at: head)
    }

    @discardableResult
    mutating func remove(at index: Int) -> Element {
        if index != 0 { return storage.remove(at: head + index)! }
        let element = self[0]
        storage[head] = nil // Release the payload immediately, even under backpressure.
        head += 1
        if isEmpty {
            storage = []
            head = 0
        } else if head >= 64 && head >= count {
            storage = Array(storage[head...])
            head = 0
        }
        return element
    }

    mutating func removeAll(where shouldRemove: (Element) -> Bool) {
        self = Self(filter { !shouldRemove($0) })
    }
}
