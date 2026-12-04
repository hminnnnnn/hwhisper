import Foundation
import HwhisperCore

/// `--refine-batch <in.json> <out.json> <model> <polish|structure>`: runs the
/// app's real refiner (same prompt, same request) over a JSON array of
/// `{"id","text"}` cases and writes `{"id","model","style","output","error",
/// "seconds"}` per case — for model A/B on real-shaped transcripts. Paced under
/// the free-tier RPM; a failed call is retried with backoff so a 429/503 isn't
/// mistaken for a quality result. Inputs/outputs stay in files the caller
/// controls (real dictations never belong in this repo).
func runRefineBatch(inPath: String, outPath: String, model: String, style: RefinementStyle) async {
    struct Case: Decodable { let id: String; let text: String }
    struct Result: Encodable { let id: String; let model: String; let style: String; let output: String?; let error: String?; let seconds: Double; let tries: Int }

    let credURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Hwhisper/credentials.json")
    guard let data = try? Data(contentsOf: credURL),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String],
          let key = obj["gemini"], !key.isEmpty else {
        print("credentials.json 에 gemini 키가 없습니다"); exit(2)
    }
    guard let inData = FileManager.default.contents(atPath: inPath),
          let cases = try? JSONDecoder().decode([Case].self, from: inData) else {
        print("입력 JSON을 읽을 수 없습니다: \(inPath)"); exit(2)
    }
    let refiner = OpenAICompatibleRefiner(config: .init(
        endpoint: URL(string: RefinerProvider.gemini.defaultEndpoint)!,
        model: model, apiKey: key, timeout: 60, style: style,
        dialect: RefinerProvider.gemini.requestDialect))

    var results: [Result] = []
    var lastCall = Date.distantPast
    for (i, c) in cases.enumerated() {
        var output: String?
        var lastError: String?
        var seconds = 0.0
        var tries = 0
        for backoff in [0.0, 15, 30, 45] {
            if backoff > 0 { try? await Task.sleep(nanoseconds: UInt64(backoff * 1e9)) }
            // ≤ 14 calls/minute.
            let wait = 60.0 / 14 - Date().timeIntervalSince(lastCall)
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
            lastCall = Date()
            tries += 1
            let start = Date()
            do {
                output = try await refiner.refine(c.text, context: .init())
                seconds = Date().timeIntervalSince(start)
                break
            } catch {
                seconds = Date().timeIntervalSince(start)
                lastError = "\(error)"
            }
        }
        results.append(Result(id: c.id, model: model, style: style.rawValue, output: output,
                              error: output == nil ? lastError : nil, seconds: seconds, tries: tries))
        print("[\(i + 1)/\(cases.count)] \(c.id) \(c.text.count)자 → \(output.map { "\($0.count)자" } ?? "실패 \(lastError ?? "")") \(String(format: "%.2f", seconds))s (시도 \(tries))")
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
    try? encoder.encode(results).write(to: URL(fileURLWithPath: outPath))
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outPath)
    exit(0)
}
