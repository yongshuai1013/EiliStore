import Foundation
import IDevice

/// Swift 包裝：RustPair 靜態庫（eiliash v0.3.11 pair 的移植）的 C FFI。
/// 只負責參數傳遞與狀態行回收；配對協議、憑證生成與裝置錯誤語義都在
/// Rust 側，裝置拒絕訊息逐字回傳，不在此重寫。
final class RustPairClient {
    struct GenerationFailure: Error {
        /// eiliash pair 的結束碼（2…6）或 FFI 層負數碼。
        let code: Int32
        /// Rust 側的原始訊息（裝置 Error 逐字）。
        let message: String
    }

    fileprivate final class StatusSink {
        private let lock = NSLock()
        private var lines: [String] = []
        private let onLine: (String) -> Void

        init(onLine: @escaping (String) -> Void) { self.onLine = onLine }

        func append(_ line: String) {
            lock.lock()
            lines.append(line)
            lock.unlock()
            onLine(line)
        }

        var all: [String] {
            lock.lock()
            defer { lock.unlock() }
            return lines
        }
    }

    /// 在 App 既有 lockdown 通道（host:62078）上生成一份全新配對紀錄。
    /// - Parameters:
    ///   - host: 與其他 Rust 客戶端相同的有效網關地址。
    ///   - basePairingData: 現行 Lockdown 配對檔的原始 bytes（bootstrap
    ///     取鑰 rung 3 與 SystemBUID／WiFiMACAddress／UDID 沿用值的來源）；
    ///     無現行檔案時傳 nil，走無 base 的組裝路徑。
    ///   - onStatus: 每收到一行 Rust 狀態文字就回呼（在背景執行緒）。
    /// - Returns: 新配對紀錄的 XML plist bytes。存檔由呼叫端負責。
    func generate(host: String, basePairingData: Data?,
                  onStatus: @escaping (String) -> Void) async -> Result<Data, GenerationFailure> {
        let sink = StatusSink(onLine: onStatus)
        return await Task.detached(priority: .userInitiated) {
            var outBuffer = rust_pair_buffer(data: nil, len: 0)
            var outError: UnsafeMutablePointer<CChar>?
            let code: Int32 = sink.withContext { context in
                host.withCString { hostPtr in
                    if let basePairingData {
                        return basePairingData.withUnsafeBytes { raw in
                            rust_pair_generate(
                                hostPtr, 62078,
                                raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                raw.count,
                                rustPairStatusCallback, context,
                                &outBuffer, &outError
                            )
                        }
                    }
                    return rust_pair_generate(
                        hostPtr, 62078,
                        nil, 0,
                        rustPairStatusCallback, context,
                        &outBuffer, &outError
                    )
                }
            }
            defer { rust_pair_free_buffer(&outBuffer) }
            if code == 0, let data = outBuffer.data, outBuffer.len > 0 {
                return .success(Data(bytes: data, count: outBuffer.len))
            }
            let message: String
            if let outError {
                message = String(cString: outError)
                rust_pair_free_string(outError)
            } else {
                message = "rust_pair_generate failed with code \(code) and no message"
            }
            return .failure(GenerationFailure(code: code, message: message))
        }.value
    }
}

/// 以一份尚未被選用的配對紀錄試開一次 lockdown session，走的是 App
/// 既有的 provider 連線路徑與 StartSession（即連線檢查的判別槍同一套）。
/// 只回報結果分類與 FFI 原始碼，不修飾裝置回覆。
enum PairingSessionVerifier {
    enum Outcome {
        case sessionOpened
        case startSessionFailed(code: Int32, subCode: Int32)
        case connectFailed(code: Int)
    }

    static func verify(host: String, pairingData: Data) async -> Outcome {
        await Task.detached(priority: .userInitiated) {
            let transport = RustDeviceTransport()
            defer { transport.disconnect() }
            let client: OpaquePointer
            do {
                client = try transport.connectLockdown(pairingData: pairingData, host: host)
            } catch {
                return .connectFailed(code: (error as NSError).code)
            }
            defer { lockdownd_client_free(client) }
            if let failure = transport.attemptStartSession(client: client, pairingData: pairingData) {
                return .startSessionFailed(code: failure.code, subCode: failure.subCode)
            }
            return .sessionOpened
        }.value
    }
}

private func rustPairStatusCallback(_ line: UnsafePointer<CChar>?, _ context: UnsafeMutableRawPointer?) {
    guard let line, let context else { return }
    let sink = Unmanaged<RustPairClient.StatusSink>.fromOpaque(context).takeUnretainedValue()
    sink.append(String(cString: line))
}

fileprivate extension RustPairClient.StatusSink {
    func withContext<T>(_ body: (UnsafeMutableRawPointer) -> T) -> T {
        body(Unmanaged.passUnretained(self).toOpaque())
    }
}
