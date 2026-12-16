/// A fixed-capacity FIFO of bytes between a socket and an SSH channel, filled and drained in place by C calls.
struct ByteBuffer {
    private var storage: [UInt8]
    private var head = 0
    private var tail = 0

    init(capacity: Int) {
        storage = [UInt8](repeating: 0, count: capacity)
    }

    var count: Int { tail - head }
    var isEmpty: Bool { head == tail }
    var hasSpace: Bool { count < storage.count }

    /// Lets `body` write into the free space and appends what it reports (> 0). Returns `body`'s result unchanged,
    /// so C conventions (0 = EOF, < 0 = error) pass straight through.
    mutating func fill(_ body: (UnsafeMutableRawBufferPointer) -> Int) -> Int {
        if head > 0 {
            let used = count
            storage.withUnsafeMutableBytes { raw in
                if used > 0, let base = raw.baseAddress { base.copyMemory(from: base + head, byteCount: used) }
            }
            head = 0
            tail = used
        }
        let tail = self.tail
        let result = storage.withUnsafeMutableBytes { raw in
            body(UnsafeMutableRawBufferPointer(rebasing: raw[tail...]))
        }
        if result > 0 { self.tail += min(result, storage.count - tail) }
        return result
    }

    /// Lets `body` consume from the readable bytes and drops what it reports (> 0). Returns `body`'s result.
    mutating func drain(_ body: (UnsafeRawBufferPointer) -> Int) -> Int {
        let (head, tail) = (self.head, self.tail)
        let result = storage.withUnsafeBytes { raw in
            body(UnsafeRawBufferPointer(rebasing: raw[head..<tail]))
        }
        if result > 0 { self.head += min(result, tail - head) }
        if self.head == self.tail {
            self.head = 0
            self.tail = 0
        }
        return result
    }
}
