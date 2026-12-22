import Foundation

/// Tako's own records under `cloud/`.
enum CloudFile {
    static let boxes = "boxes.json"
    static let usage = "usage.json"

    /// `empty` only when there is no such file. One that is there but can't be read or understood
    /// throws: taken for empty, it would say no box runs and nothing was spent.
    static func read<T: Decodable>(_ url: URL, empty: T) throws -> T {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return empty
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
