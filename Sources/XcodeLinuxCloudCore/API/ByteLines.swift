/// A line of an answer was longer than the reader allows.
package struct LineTooLong: Error {
  package init() {}
}

extension AsyncSequence where Self: Sendable, Element: Sequence<UInt8> & Sendable {
  /// The lines of a streamed answer as they arrive, without empty ones.
  package func byteLines(upTo limit: Int) -> AsyncThrowingStream<String, any Error> {
    AsyncThrowingStream { continuation in
      let task = Task {
        var line: [UInt8] = []
        do {
          for try await part in self {
            for byte in part {
              if byte != UInt8(ascii: "\n") {
                guard line.count < limit else { throw LineTooLong() }
                line.append(byte)
              } else if !line.isEmpty {
                continuation.yield(String(decoding: line, as: UTF8.self))
                line.removeAll(keepingCapacity: true)
              }
            }
          }
          continuation.finish()
        } catch { continuation.finish(throwing: error) }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }
}
