// djehuty-apple: bridge to the Apple on-device model.
// Reads one JSON request per line on stdin.
// Writes one JSON event per line on stdout.
//
// Requests:
//   {"op":"status"}
//   {"op":"generate","id":1,"system":"...","prompt":"...","max_tokens":200,"temperature":0.2}
//   {"op":"cancel","id":1}
// Events:
//   {"status":"available"} or {"status":"unavailable","reason":"..."}
//   {"id":1,"delta":"text"}   many times
//   {"id":1,"done":true}      once
//   {"id":1,"error":"..."}    instead of done

import Foundation
import FoundationModels

struct Request: Decodable {
    var op: String
    var id: Int?
    var system: String?
    var prompt: String?
    var max_tokens: Int?
    var temperature: Double?
}

// One lock for stdout, so lines never mix.
let outLock = NSLock()

func emit(_ obj: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
    outLock.lock()
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data([0x0A]))
    outLock.unlock()
}

func availability() -> (ok: Bool, reason: String) {
    switch SystemLanguageModel.default.availability {
    case .available:
        return (true, "")
    case .unavailable(let reason):
        switch reason {
        case .deviceNotEligible:
            return (false, "this Mac does not support Apple Intelligence")
        case .appleIntelligenceNotEnabled:
            return (false, "Apple Intelligence is turned off in System Settings")
        case .modelNotReady:
            return (false, "the model is still downloading")
        @unknown default:
            return (false, "the model is not available")
        }
    }
}

// Running jobs, so "cancel" can stop them.
// A lock and not an actor.
// "cancel" can come right after "generate" and must find the job.
final class Jobs: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [Int: Task<Void, Never>] = [:]

    // Start a job and remember it, in one step.
    func start(_ id: Int, _ work: @escaping @Sendable () async -> Void) {
        lock.withLock {
            tasks[id] = Task {
                await work()
                // This waits for the lock, so the job is in the list by now.
                self.remove(id)
            }
        }
    }

    func remove(_ id: Int) {
        lock.withLock { tasks[id] = nil }
    }

    func cancel(_ id: Int) {
        let task = lock.withLock { tasks[id] }
        task?.cancel()
    }
}

let jobs = Jobs()

func generate(_ req: Request) async {
    let id = req.id ?? 0
    let state = availability()
    if !state.ok {
        emit(["id": id, "error": state.reason])
        return
    }
    do {
        let session = LanguageModelSession(instructions: req.system ?? "")
        var options = GenerationOptions()
        if let t = req.temperature { options.temperature = t }
        if let m = req.max_tokens { options.maximumResponseTokens = m }

        // The stream gives the full text so far each time.
        // We send only the new part.
        var sent = ""
        for try await partial in session.streamResponse(to: req.prompt ?? "", options: options) {
            if Task.isCancelled { break }
            let full = partial.content
            if full.hasPrefix(sent) {
                let delta = String(full.dropFirst(sent.count))
                if !delta.isEmpty { emit(["id": id, "delta": delta]) }
            }
            sent = full
        }
        emit(["id": id, "done": true])
    } catch is CancellationError {
        emit(["id": id, "done": true])
    } catch {
        emit(["id": id, "error": error.localizedDescription])
    }
}

let decoder = JSONDecoder()

while let line = readLine(strippingNewline: true) {
    guard let data = line.data(using: .utf8),
          let req = try? decoder.decode(Request.self, from: data) else {
        emit(["error": "bad request"])
        continue
    }
    switch req.op {
    case "status":
        let state = availability()
        if state.ok {
            emit(["status": "available"])
        } else {
            emit(["status": "unavailable", "reason": state.reason])
        }
    case "generate":
        jobs.start(req.id ?? 0) { await generate(req) }
    case "cancel":
        if let id = req.id { jobs.cancel(id) }
    default:
        emit(["error": "unknown op"])
    }
}
