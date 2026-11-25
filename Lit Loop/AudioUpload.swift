import Foundation

/// Decode the small set of multipart fields accepted by the transcription service.
/// Uploaded filenames are never interpreted as filesystem paths.
struct AudioUpload {
    let bytes: Data
    let model: String?
    let language: String?

    init(contentType: String, body: Data) throws {
        let parameters = contentType.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parameters.first?.lowercased() == "multipart/form-data",
              let parameter = parameters.dropFirst().first(where: { $0.lowercased().hasPrefix("boundary=") }) else {
            throw LoopError("Send multipart/form-data with an audio file.")
        }
        let boundary = String(parameter.dropFirst(9)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        guard !boundary.isEmpty, boundary.utf8.count <= 70, !boundary.contains(where: { $0.isNewline }) else {
            throw LoopError("Invalid multipart boundary.")
        }
        let start = Data(("--" + boundary).utf8), delimiter = Data(("\r\n--" + boundary).utf8)
        let separator = Data("\r\n\r\n".utf8)
        guard body.starts(with: start) else { throw LoopError("Missing multipart boundary.") }
        var cursor = start.count
        var file: Data?
        var model: String?
        var language: String?
        while !body[cursor...].starts(with: Data("--".utf8)) {
            guard body[cursor...].starts(with: Data("\r\n".utf8)) else { throw LoopError("Malformed multipart upload.") }
            cursor += 2
            guard let headersEnd = body.range(of: separator, in: cursor..<min(cursor + 8192, body.endIndex)),
                  let headers = String(data: body[cursor..<headersEnd.lowerBound], encoding: .utf8),
                  let end = body.range(of: delimiter, in: headersEnd.upperBound..<body.endIndex) else {
                throw LoopError("Incomplete multipart upload.")
            }
            let disposition = headers.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-disposition:") }
            let fields = disposition?.components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespaces) } ?? []
            let value = body[headersEnd.upperBound..<end.lowerBound]
            if fields.contains("name=\"file\"") {
                guard file == nil, !value.isEmpty else { throw LoopError("Send one nonempty audio file.") }
                file = Data(value)
            } else if fields.contains("name=\"model\"") { model = String(data: value, encoding: .utf8) }
            else if fields.contains("name=\"language\"") {
                guard (2...3).contains(value.count), value.allSatisfy({ (97...122).contains($0) }),
                      let code = String(data: value, encoding: .ascii) else { throw LoopError("Use a lowercase ISO language code.") }
                language = code
            }
            cursor = end.upperBound
        }
        guard let file else { throw LoopError("Missing audio file field.") }
        self.bytes = file
        self.model = model
        self.language = language
    }
}
