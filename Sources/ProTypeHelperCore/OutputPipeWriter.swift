import Darwin
import Foundation

/// Buffered non-blocking pipe writer using `DispatchSourceWrite`.
/// Guarantees that the underlying file descriptor is only closed inside the
/// dispatch source's cancel handler whenever a source is active, preventing
/// fd-reuse races across threads.
public final class OutputPipeWriter {
    private let queue: DispatchQueue
    private let bufferLimit: Int
    private let onFailure: (String) -> Void

    private var fileHandle: FileHandle?
    private var writeSource: DispatchSourceWrite?
    private var writeSourceCloser: CloseOnCancel?
    private var pendingOutput = Data()
    private var pendingOffset = 0

    private final class CloseOnCancel {
        var handle: FileHandle?
        var onClosed: (() -> Void)?
        func close() {
            let h = handle
            let callback = onClosed
            handle = nil
            onClosed = nil
            try? h?.close()
            callback?()
        }
    }

    public var isOpen: Bool { fileHandle != nil }
    public var hasPendingOutput: Bool { pendingOffset < pendingOutput.count }

    public init(
        fileHandle: FileHandle,
        queue: DispatchQueue = .main,
        bufferLimit: Int = 256 * 1024,
        onFailure: @escaping (String) -> Void
    ) {
        self.fileHandle = fileHandle
        self.queue = queue
        self.bufferLimit = bufferLimit
        self.onFailure = onFailure
    }

    public func write(_ line: String) {
        guard let input = fileHandle else { return }
        let bytes = Data((line + "\n").utf8)
        guard pendingOutput.count - pendingOffset + bytes.count <= bufferLimit else {
            onFailure("Virtual output buffer overflow")
            return
        }
        if pendingOffset > 0, pendingOutput.count + bytes.count > bufferLimit {
            pendingOutput.removeFirst(pendingOffset)
            pendingOffset = 0
        }
        pendingOutput.append(bytes)
        guard writeSource == nil else { return }
        let closer = CloseOnCancel()
        let source = DispatchSource.makeWriteSource(fileDescriptor: input.fileDescriptor, queue: queue)
        source.setEventHandler { [weak self, weak input] in
            guard let self, let input, self.fileHandle === input else { return }
            self.flush(to: input.fileDescriptor)
        }
        source.setCancelHandler { closer.close() }
        writeSource = source
        writeSourceCloser = closer
        source.activate()
    }

    public func close(onClosed: (() -> Void)? = nil) {
        let handle = fileHandle
        fileHandle = nil
        if let closer = writeSourceCloser, writeSource != nil {
            closer.handle = handle
            closer.onClosed = onClosed
            clearBuffer()
        } else {
            clearBuffer()
            try? handle?.close()
            onClosed?()
        }
    }

    private func flush(to fd: Int32) {
        while pendingOffset < pendingOutput.count {
            let written = pendingOutput.withUnsafeBytes { bytes in
                Darwin.write(fd, bytes.baseAddress!.advanced(by: pendingOffset), bytes.count - pendingOffset)
            }
            if written < 0 && errno == EINTR { continue }
            if written < 0 && errno == EAGAIN { return }
            guard written > 0 else {
                onFailure("Virtual output pipe closed")
                return
            }
            pendingOffset += written
        }
        clearBuffer()
    }

    private func clearBuffer() {
        writeSource?.cancel()
        writeSource = nil
        writeSourceCloser = nil
        pendingOutput.removeAll(keepingCapacity: true)
        pendingOffset = 0
    }
}
