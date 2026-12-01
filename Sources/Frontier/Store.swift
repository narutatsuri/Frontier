import Foundation

/// The curriculum on disk.
///
/// `~/Library/Application Support/Frontier/concepts/`, one markdown file per
/// concept — where macOS keeps an app's data, and plain enough that the graph
/// can be read, edited or diffed without this app existing.
@MainActor
final class Store {
    static let shared = Store()

    /// `FRONTIER_ROOT` overrides it, read once on first use. That is how
    /// `--selftest` exercises saving and loading against a temporary directory
    /// instead of the real curriculum.
    static let root: URL = {
        if let override = ProcessInfo.processInfo.environment["FRONTIER_ROOT"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Frontier")
    }()
    static var conceptsDir: URL { root.appendingPathComponent("concepts") }

    private(set) var concepts: [Concept] = []
    private init() {}

    func bootstrap() {
        try? FileManager.default.createDirectory(at: Self.conceptsDir,
                                                 withIntermediateDirectories: true)
        reload()
    }

    func reload() {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: Self.conceptsDir, includingPropertiesForKeys: nil)) ?? []
        let parsed = files
            .filter { $0.pathExtension == "md" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { url -> (file: String, concept: Concept)? in
                (try? String(contentsOf: url, encoding: .utf8))
                    .flatMap(Concept.init(markdown:))
                    .map { (url.lastPathComponent, $0) }
            }
        // One concept per id. Two files can claim the same id — a copy made in
        // Finder, a hand edit — and everything downstream indexes by id, so a
        // duplicate used to trap the app on launch. The file named after the id
        // wins; otherwise the first by filename.
        var byID: [String: Concept] = [:]
        for (file, c) in parsed {
            if byID[c.id] == nil || file == c.filename { byID[c.id] = c }
        }
        concepts = byID.values.sorted { $0.id < $1.id }
    }

    func concept(_ id: String) -> Concept? { concepts.first { $0.id == id } }

    @discardableResult
    func save(_ concept: Concept) -> URL {
        try? FileManager.default.createDirectory(at: Self.conceptsDir,
                                                 withIntermediateDirectories: true)
        // Every write path comes through here — adding, relinking, editing — so
        // this is where a concept is stopped from requiring itself or closing a
        // loop. Either makes it (and the rest of the loop) never ready.
        var concept = concept
        concept.requires = Frontier.acyclicRequires(of: concept, in: concepts)
        let url = Self.conceptsDir.appendingPathComponent(concept.filename)
        try? concept.markdown.write(to: url, atomically: true, encoding: .utf8)
        reload()
        return url
    }

    /// Adds only what is not already there, so re-running an import or an
    /// expansion cannot overwrite a concept you have since read and marked.
    @discardableResult
    func add(_ concepts: [Concept]) -> Int {
        // Same id and same title is the same concept proposed again — skipped,
        // so re-running an import cannot overwrite one you have since read and
        // marked. Same id and a *different* title is a collision (ids are
        // truncated slugs, so two distinct titles can meet) and gets a suffix
        // rather than being silently dropped. A batch that repeats an id
        // counts once.
        var titles: [String: String] = Dictionary(
            self.concepts.map { ($0.id, $0.title) }, uniquingKeysWith: { a, _ in a })
        var incoming: [Concept] = []
        for var c in concepts {
            if let title = titles[c.id] {
                guard Concept.slug(title, words: .max) != Concept.slug(c.title, words: .max) else { continue }
                c.id = Concept.uniqueID(c.id, taken: Set(titles.keys))
            }
            titles[c.id] = c.title
            incoming.append(c)
        }
        // Prerequisites are repaired on the way in, against the graph as it will
        // be. The model writes `requires:` by inventing an id from a title, so
        // left alone every expansion adds a fresh crop of edges that point at
        // nothing — and an edge pointing at nothing is silently no edge at all
        // (see Frontier.resolve). Repairing here is what stops the loose ends
        // accumulating faster than --grow can fill them.
        let (repaired, _) = Frontier.relinked(self.concepts + incoming)
        let byID = Dictionary(repaired.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var added = 0
        for c in incoming {
            save(byID[c.id] ?? c)
            added += 1
        }
        return added
    }
}
