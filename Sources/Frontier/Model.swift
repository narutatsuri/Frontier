import SwiftUI

/// What the window is looking at, and the few things it can do.
@MainActor
final class Model: ObservableObject {
    @Published var concepts: [Concept] = []
    @Published var selected: String?
    @Published var busy: String?
    /// Set when a background job says something worth reading — a count, or a
    /// reason it could not run.
    @Published var note: String?

    /// Stored, not computed. These walk the whole dependency graph (~9 ms at
    /// 275 concepts, measured with --bench), and as computed properties the
    /// sidebar recomputed them for every row of every body evaluation — a
    /// hundred milliseconds per click. Statuses only change through this
    /// class, so recomputing on load() is both cheaper and still correct.
    @Published private(set) var session: [Concept] = []
    @Published private(set) var ready: [Concept] = []
    /// Marked "still learning" and waiting for their next turn, soonest first.
    /// Shown in their own section: a concept that drops out of the running with
    /// nowhere to see it again reads as one the app lost.
    @Published private(set) var deferred: [Concept] = []

    func load() {
        Store.shared.bootstrap()
        concepts = Store.shared.concepts
        let now = Date()
        session = Frontier.session(concepts, now: now)
        // `ready` means actionable this morning, which is what the sidebar
        // section says it means; the scheduled ones are listed separately.
        let frontier = Frontier.ready(concepts, now: now)
        deferred = frontier.filter { $0.isDeferred(at: now) }
            .sorted { ($0.dueOn ?? .distantFuture) < ($1.dueOn ?? .distantFuture) }
        ready = frontier.filter { !$0.isDeferred(at: now) }
        if selected == nil { selected = session.first?.id }
    }

    var current: Concept? { selected.flatMap { id in concepts.first { $0.id == id } } }

    func mark(_ concept: Concept, _ status: Concept.Status) {
        // The button's copy may predate a job that has since finished.
        var c = Model.latest(concept) ?? concept
        c.status = status
        c.learnedOn = status == .known ? Date() : nil
        switch status {
        case .learning:
            // Reached only when something other than a test says "not yet" —
            // the CLI, or a concept with no test written. A middling score, so
            // the gap holds rather than growing on no evidence.
            record(score: 0.6, for: c)
            return
        case .known, .unread:
            // Learned, or reset: nothing is owed. The history stays as a record
            // of how many passes it took and how the last one went.
            c.dueOn = nil
        }
        Store.shared.save(c)
        load()
        // Learning something changes what is ready, so the next pick is
        // recomputed rather than left stale.
        if status == .known, selected == concept.id { selected = session.first?.id }
    }

    /// Files a test result, and schedules the concept from it.
    ///
    /// This is what the "Still learning" button used to do badly. Pressing a
    /// button is not evidence about what you know, so the gap grew whether or
    /// not you were learning; a score is evidence, so the gap now follows it.
    func record(score: Double, for concept: Concept) {
        var c = Model.latest(concept) ?? concept
        c.status = .learning
        c.lastScore = score
        let next = Frontier.nextDue(for: c, score: score)
        c.dueOn = next.due
        c.intervalDays = next.interval
        c.revisits += 1
        Store.shared.save(c)
        load()
    }

    /// Writes the entry for a concept. Off the main thread — the CLI takes
    /// minutes, and a frozen window is not a progress indicator.
    func write(_ concept: Concept) {
        guard busy == nil else { return }
        guard Tutor.isAvailable else {
            note = "The claude CLI was not found. Frontier writes entries by shelling out to it."
            return
        }
        busy = concept.id
        let context = concepts
        Task.detached {
            let result = Tutor.write(concept, context: context)
            let written = try? result.get()
            await MainActor.run {
                self.busy = nil
                guard let written else {
                    self.note = "No answer from the model — \(result.failureDetail ?? "no detail")"
                    return
                }
                Model.apply(written, to: concept)
                self.load()
            }
            // Link checking is slower than writing and matters less, so the
            // entry appears first and the ticks arrive after.
            let checked = written?.sources.map { s -> Concept.Source in
                var s = s; s.reachable = SourceCheck.reachable(s.url); return s
            } ?? []
            await MainActor.run {
                guard var c = Store.shared.concept(concept.id), !checked.isEmpty else { return }
                c.sources = checked
                Store.shared.save(c)
                self.load()
            }
        }
    }

    /// Files a freshly written entry.
    ///
    /// A reply that came without a TEST section keeps the test the concept
    /// already has: an entry rewritten without questions is still better
    /// tested by the old ones than by none.
    ///
    /// Applied to the concept as it is *now*, not to the copy taken when the
    /// job started: writing takes minutes, and anything that happened in them
    /// — "I know this", a test result, a new due date — must survive the
    /// entry arriving. Only the fields the job produced are changed.
    @discardableResult
    static func apply(_ written: Tutor.Written, to concept: Concept) -> Concept? {
        guard var c = latest(concept) else { return nil }
        c.body = written.body
        if !written.questions.isEmpty { c.questions = written.questions }
        c.sources = written.sources
        Store.shared.save(c)
        return c
    }

    /// Files a new test, on the concept as it is now.
    @discardableResult
    static func apply(questions: [Concept.Question], to concept: Concept) -> Concept? {
        guard !questions.isEmpty, var c = latest(concept) else { return nil }
        c.questions = questions
        Store.shared.save(c)
        return c
    }

    /// Files a walkthrough, on the concept as it is now.
    @discardableResult
    static func apply(walkthrough: String, to concept: Concept) -> Concept? {
        guard !walkthrough.isEmpty, var c = latest(concept) else { return nil }
        c.walkthrough = walkthrough
        Store.shared.save(c)
        return c
    }

    /// The concept as it is on disk now — re-read, because it may have been
    /// marked, graded or edited by hand since `concept` was copied. Nil if it
    /// has since been deleted, so a late job does not resurrect it.
    static func latest(_ concept: Concept) -> Concept? {
        Store.shared.reload()
        return Store.shared.concept(concept.id)
    }

    /// Writes a test for an entry that has none.
    ///
    /// New entries come with one — the same call that writes the entry writes
    /// the questions, so they are about what the page actually says. This is for
    /// the entries that predate that, and for when the questions have gone stale.
    func retest(_ concept: Concept) {
        guard busy == nil else { return }
        guard Tutor.isAvailable else { note = "The claude CLI was not found."; return }
        busy = concept.id
        Task.detached {
            let result = Tutor.retest(concept)
            await MainActor.run {
                self.busy = nil
                guard let questions = try? result.get(), !questions.isEmpty else {
                    self.note = "No test came back — \(result.failureDetail ?? "no detail")"
                    return
                }
                Model.apply(questions: questions, to: concept)
                self.load()
            }
        }
    }

    /// Generates the walked-through version.
    func explain(_ concept: Concept) {
        guard busy == nil else { return }
        guard Tutor.isAvailable else { note = "The claude CLI was not found."; return }
        busy = concept.id
        let context = concepts
        Task.detached {
            let result = Tutor.walkthrough(concept, context: context)
            await MainActor.run {
                self.busy = nil
                guard let text = try? result.get(), !text.isEmpty else {
                    self.note = "No answer — \(result.failureDetail ?? "no detail")"
                    return
                }
                Model.apply(walkthrough: text, to: concept)
                self.load()
            }
        }
    }

    /// One resource, covered end to end. What "Import" in the toolbar runs.
    @Published var importProgress: String?

    func importResource(_ spec: String) {
        guard busy == nil else { return }
        guard Tutor.isAvailable else { note = "The claude CLI was not found."; return }
        busy = "import"
        importProgress = "Reading it…"
        let existing = concepts
        Task.detached {
            guard let loaded = Resource.load(spec.trimmingCharacters(in: .whitespaces)) else {
                await MainActor.run {
                    self.busy = nil; self.importProgress = nil
                    self.note = "Could not read that — give a PDF path or an http(s) URL."
                }
                return
            }
            let batches = Resource.batches(loaded.sections)
            let name = loaded.name
            let outcome = Importer.run(
                batches,
                digest: { batch, proposed in
                    Tutor.digest(resource: name, sections: batch.map { ($0.title, $0.text) },
                                 existing: existing, proposed: proposed)
                },
                // Saved as they arrive, so a failure halfway keeps the chapters
                // already digested rather than discarding twenty minutes.
                add: { concepts in
                    DispatchQueue.main.sync {
                        MainActor.assumeIsolated {
                            let added = Store.shared.add(concepts)
                            self.load()
                            return added
                        }
                    }
                },
                progress: { i in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self.importProgress = "\(name) — section \(i + 1) of \(batches.count)…"
                        }
                    }
                })
            await MainActor.run {
                self.busy = nil; self.importProgress = nil
                self.note = outcome.summary(name: name)
                self.load()
            }
        }
    }

    /// Extends the graph, filling its own holes first.
    func grow(_ count: Int = 12) {
        guard busy == nil else { return }
        guard Tutor.isAvailable else {
            note = "The claude CLI was not found."
            return
        }
        busy = "grow"
        let existing = concepts
        Task.detached {
            // From the courses, not from thin air: extending the graph should
            // continue the syllabi it was built from.
            let fetched = Courses.all.compactMap { course -> (name: String, topics: [String])? in
                let topics = Courses.topics(of: course)
                return topics.isEmpty ? nil : (course.name, topics)
            }
            let result = fetched.isEmpty
                ? Tutor.expand(seeds: Frontier.missing(existing), existing: existing, count: count)
                : Tutor.next(from: fetched, existing: existing, count: count)
            let proposed = (try? result.get()) ?? []
            await MainActor.run {
                let added = Store.shared.add(proposed)
                self.busy = nil
                self.note = added == 0
                    ? "Nothing new came back" + (result.failureDetail.map { " — \($0)" } ?? ".")
                    : "Added \(added) concepts."
                self.load()
            }
        }
    }
}

/// Walks an import's batches through the model.
///
/// Split out of Model so the loop can be checked with a scripted digest. A
/// batch that fails (a timeout, an error from the CLI) is retried once; one
/// that fails twice is recorded, and the final message names it — it used to
/// be skipped silently and the import reported as a success.
enum Importer {
    struct Outcome {
        var added = 0
        var batches = 0
        /// The sections of each batch that failed twice, in order.
        var failed: [String] = []
        var lastFailure: String?

        func summary(name: String) -> String {
            if failed.isEmpty {
                return added == 0
                    ? "Nothing new came back from \(name)."
                    : "Imported \(added) concepts from \(name). The daily session now walks through it in order."
            }
            let which = failed.prefix(4).joined(separator: "; ")
                + (failed.count > 4 ? "; and \(failed.count - 4) more" : "")
            return "Imported \(added) concepts from \(name), but \(failed.count) of \(batches) "
                + "section batches failed, even after a retry: \(which) — \(lastFailure ?? "no detail"). "
                + "Importing it again fills in what is missing and keeps what is there."
        }
    }

    static func run(_ batches: [[Resource.Section]],
                    digest: ([Resource.Section], [Concept]) -> Tutor.Reply<[Concept]>,
                    add: ([Concept]) -> Int,
                    progress: (Int) -> Void = { _ in }) -> Outcome {
        var outcome = Outcome(batches: batches.count)
        var proposed: [Concept] = []
        for (i, batch) in batches.enumerated() {
            progress(i)
            var result = digest(batch, proposed)
            if case .failure = result { result = digest(batch, proposed) }   // once more
            switch result {
            case .failure(let failure):
                outcome.failed.append(batch.map(\.title).joined(separator: ", "))
                outcome.lastFailure = failure.detail
            case .success(let concepts):
                proposed += concepts
                outcome.added += add(concepts)
            }
        }
        return outcome
    }
}
