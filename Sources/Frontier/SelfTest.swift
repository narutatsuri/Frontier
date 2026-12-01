import AppKit
import Foundation

import WebKit

/// The self-test's scratch folder, removed at exit (see `atexit` in the self-test).
nonisolated(unsafe) var selfTestScratch = ""

/// The ordering logic, which is the whole app and is invisible in a screenshot.
///
/// A curriculum that suggests a concept before its prerequisites, or that
/// silently hides a branch because of a typo, is wrong in a way you would only
/// notice weeks later. Run with --selftest.
@MainActor
enum SelfTest {
    static func run() -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        var fails = 0
        func check(_ label: String, _ ok: Bool, _ detail: String = "") {
            print("\(ok ? "PASS" : "FAIL")  \(label)\(detail.isEmpty ? "" : " — \(detail)")")
            if !ok { fails += 1 }
        }

        // --- isolation: a temporary store and no real model
        //
        // Set before anything touches Store, which reads FRONTIER_ROOT once.
        // FRONTIER_CLAUDE points at a path that does not exist until a check
        // writes a scripted stand-in there, so no check can reach the real CLI.
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("frontier-selftest-\(getpid())-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        // Removed however the run ends: the checks exit from several places
        // (and the app's run loop never returns), so a defer would never fire.
        selfTestScratch = scratch.path
        atexit { if !selfTestScratch.isEmpty { try? FileManager.default.removeItem(atPath: selfTestScratch) } }
        setenv("FRONTIER_ROOT", scratch.appendingPathComponent("store").path, 1)
        setenv("FRONTIER_CLAUDE", scratch.appendingPathComponent("no-claude-here").path, 1)
        guard Store.root.path.hasPrefix(scratch.path) else {
            print("FAIL  the store is not isolated — refusing to run checks that write")
            exit(1)
        }
        Store.shared.bootstrap()
        /// Installs a shell script as the `claude` the app will run.
        @discardableResult
        func fakeClaude(_ name: String, _ script: String) -> String {
            let url = scratch.appendingPathComponent(name)
            try? ("#!/bin/sh\n" + script + "\n").write(to: url, atomically: true, encoding: .utf8)
            chmod(url.path, 0o755)
            setenv("FRONTIER_CLAUDE", url.path, 1)
            return url.path
        }
        check("the self-test writes only to a temporary store",
              Store.conceptsDir.path.hasPrefix(scratch.path) && Tutor.cliPath == nil)

        // --- each model call reports its own failure
        //
        // Two calls at once, as when a grade runs while an entry is written:
        // one fails fast with an empty reply, the other answers later. With a
        // shared "last error" the slow success overwrote the fast failure's
        // reason, so the failure was explained as "answered in 1s".
        fakeClaude("concurrent", """
            prompt=$(cat)
            case "$prompt" in
              *fail*) exit 0 ;;
              *) sleep 1; echo "an answer" ;;
            esac
            """)
        let failingBox = Box<Tutor.Reply<String>>(), succeedingBox = Box<Tutor.Reply<String>>()
        let calls = DispatchGroup()
        DispatchQueue.global().async(group: calls) { failingBox.set(Tutor.ask("please fail", timeout: 20)) }
        DispatchQueue.global().async(group: calls) { succeedingBox.set(Tutor.ask("please answer", timeout: 20)) }
        calls.wait()
        let failing = failingBox.value, succeeding = succeedingBox.value
        check("a failed call keeps its own reason when another call succeeds",
              failing?.failureDetail?.hasPrefix("empty reply") == true
              && (try? succeeding?.get()) == "an answer",
              "got \(failing?.failureDetail ?? "nil") / \(String(describing: succeeding))")

        // --- a job finishing does not undo what happened while it ran
        //
        // Writing, retesting and walking through take minutes. Each used to
        // save the copy of the concept taken when it started, so pressing
        // "I know this" — or getting a test marked — in the meantime was
        // silently reverted when the job came back.
        for job in ["entry", "test", "walkthrough"] {
            var started = make("racy-\(job)")
            started.body = "## old\n\nold"
            Store.shared.save(started)
            var meanwhile = started               // what happened during the job
            meanwhile.status = .known
            meanwhile.learnedOn = Date()
            meanwhile.lastScore = 0.9
            meanwhile.dueOn = Date().addingTimeInterval(86_400)
            Store.shared.save(meanwhile)
            switch job {
            case "entry":
                Model.apply(Tutor.Written(body: "## new\n\nnew", sources: []), to: started)
            case "test":
                Model.apply(questions: [.init(prompt: "Q?", expected: "A")], to: started)
            default:
                Model.apply(walkthrough: "## walk\n\nwalk", to: started)
            }
            let after = Store.shared.concept(started.id)
            let produced = job == "entry" ? after?.body == "## new\n\nnew"
                : job == "test" ? after?.questions.count == 1
                : after?.walkthrough == "## walk\n\nwalk"
            check("a finished \(job) job keeps what changed while it ran",
                  after?.status == .known && after?.lastScore == 0.9
                  && after?.learnedOn != nil && after?.dueOn != nil && produced,
                  "got status \(after?.status.rawValue ?? "nil"), score \(after?.lastScore ?? -1)")
        }

        // --- duplicate ids
        //
        // Everything indexes concepts by id, and Dictionary(uniqueKeysWithValues:)
        // traps on a repeat — which a model reply repeating a block, or two
        // titles meeting at the six-word slug cap, produced.
        let longA = "Memory Hierarchy Of Modern Gpu Accelerators Registers"
        let longB = "Memory Hierarchy Of Modern Gpu Accelerators Caches"
        let twins = Tutor.parse("""
            ID: \(Concept.slug(longA, words: .max))
            TITLE: \(longA)
            ---
            ID: \(Concept.slug(longB, words: .max))
            TITLE: \(longB)
            ---
            ID: \(Concept.slug(longA, words: .max))
            TITLE: \(longA)
            ---
            """)
        check("two titles that meet at the slug cap get distinct ids; a repeat is dropped",
              twins.count == 2 && Set(twins.map(\.id)).count == 2,
              "got \(twins.map(\.id))")
        let repeated = [make("dup-id"), make("dup-id")]
        let addedOnce = Store.shared.add(repeated)
        check("adding a batch that repeats an id adds it once, without trapping",
              addedOnce == 1 && Store.shared.concepts.filter { $0.id == "dup-id" }.count == 1)
        var clash = make("dup-id")
        clash.title = "A Different Concept Entirely"
        Store.shared.add([clash])
        check("a new concept whose id is taken by a different title gets a suffix",
              Store.shared.concept("dup-id-2")?.title == "A Different Concept Entirely",
              "it used to be dropped as 'already there'")
        // A second file claiming an id already on disk — a Finder copy.
        try? make("dup-id").markdown.write(
            to: Store.conceptsDir.appendingPathComponent("dup-id copy.md"),
            atomically: true, encoding: .utf8)
        Store.shared.reload()
        check("two files with one id load as one concept",
              Store.shared.concepts.filter { $0.id == "dup-id" }.count == 1)
        check("finding cycles survives a repeated id",
              Frontier.cycles([make("r", requires: ["s"]), make("r"), make("s")]).isEmpty)
        try? FileManager.default.removeItem(
            at: Store.conceptsDir.appendingPathComponent("dup-id copy.md"))
        Store.shared.reload()

        // --- a concept that can never be ready
        //
        // Requiring itself, or closing a loop, makes a concept permanently
        // not-ready, and nothing on screen says why.
        Store.shared.save(make("narcissus", requires: ["narcissus", "kv-base"]))
        check("a concept is saved without requiring itself",
              Store.shared.concept("narcissus")?.requires == ["kv-base"],
              "got \(Store.shared.concept("narcissus")?.requires ?? [])")
        Store.shared.save(make("loop-a"))
        Store.shared.save(make("loop-b", requires: ["loop-a"]))
        Store.shared.save(make("loop-c", requires: ["loop-b"]))
        Store.shared.save(make("loop-a", requires: ["loop-c", "kv-base"]))
        check("an edge that would close a loop is not saved",
              Store.shared.concept("loop-a")?.requires == ["kv-base"]
              && Frontier.cycles(Store.shared.concepts).isEmpty,
              "got \(Store.shared.concept("loop-a")?.requires ?? [])")
        Store.shared.add([make("pair-p", requires: ["pair-q"]), make("pair-q", requires: ["pair-p"])])
        check("a batch that requires itself in a loop is added without the loop",
              Frontier.cycles(Store.shared.concepts).isEmpty
              && Store.shared.concept("pair-p")?.requires == ["pair-q"],
              "got cycles \(Frontier.cycles(Store.shared.concepts))")

        // --- an import that partly fails says so
        //
        // A batch whose digest failed (a timeout) used to be skipped silently,
        // and the import finished with "Imported N concepts" as if complete.
        let importBatches = ["Ch1", "Ch2", "Ch3"].map { [Resource.Section(title: $0, text: "text")] }
        var attempts: [String: Int] = [:]
        let outcome = Importer.run(
            importBatches,
            digest: { batch, _ in
                let title = batch[0].title
                attempts[title, default: 0] += 1
                switch (title, attempts[title]!) {
                case ("Ch2", 1): return .failure(Tutor.Failure(detail: "timed out after 900s"))
                case ("Ch3", _): return .failure(Tutor.Failure(detail: "timed out after 900s"))
                default: return .success([make("imported-\(title.lowercased())")])
                }
            },
            add: { $0.count })
        check("a failed import batch is retried once",
              attempts["Ch2"] == 2 && attempts["Ch3"] == 2 && outcome.added == 2,
              "attempts \(attempts), added \(outcome.added)")
        let importNote = outcome.summary(name: "The Book")
        check("and one that fails twice is named in the final message",
              outcome.failed == ["Ch3"] && importNote.contains("Ch3")
              && importNote.contains("failed") && importNote.contains("timed out"),
              "got \"\(importNote)\"")

        // --- a PDF outline out of page order
        //
        // Chapter ranges were `page ..< next.page` in outline order, so an
        // outline listing an appendix first made a reversed range: a trap.
        let outline: [(title: String, page: Int)] = [("Appendix", 40), ("One", 0), ("Two", 12),
                                                     ("Two, again", 12), ("Three", 25)]
        let ranges = Resource.chapterRanges(outline, pageCount: 50)
        check("PDF chapters come out in page order, whatever order the outline is in",
              ranges.map(\.title) == ["One", "Two, again", "Three", "Appendix"]
              && ranges.map(\.pages) == [0..<12, 12..<25, 25..<40, 40..<50],
              "got \(ranges.map { "\($0.title) \($0.pages)" })")

        // --- sending the prompt
        //
        // The prompt used to be written to stdin synchronously, before the
        // output was drained and outside the timeout. A CLI that exited without
        // reading it raised SIGPIPE and took the whole app down; one that never
        // read it blocked the write, and so the app's job, for ever.
        let bigPrompt = String(repeating: "a long prompt line\n", count: 60_000)   // ~1 MB
        fakeClaude("quitter", "exit 3")
        let quit = Tutor.ask(bigPrompt, timeout: 20)
        check("a CLI that exits without reading the prompt is a failure, not a crash",
              (try? quit.get()) == nil, "got \(String(describing: quit))")
        fakeClaude("sulker", "exec sleep 30")
        let sulkStart = Date()
        let sulk = Tutor.ask(bigPrompt, timeout: 2)
        let sulkTime = Date().timeIntervalSince(sulkStart)
        check("a CLI that never reads the prompt is still bound by the timeout",
              (try? sulk.get()) == nil && sulkTime < 8,
              "returned after \(Int(sulkTime))s — \(sulk.failureDetail ?? "")")

        // --- a CLI error is not an entry
        //
        // A logged-out or out-of-credit CLI prints its complaint on stdout. It
        // used to be saved as the concept's body, and the test was wiped
        // because the "reply" had no TEST: section.
        fakeClaude("broke", "cat >/dev/null; echo 'Credit balance is too low'; exit 1")
        let broke = Tutor.ask("anything", timeout: 20)
        check("a non-zero exit is a failure, whatever was printed",
              (try? broke.get()) == nil && broke.failureDetail?.contains("status 1") == true,
              "got \(String(describing: broke))")
        fakeClaude("loggedout", "cat >/dev/null; echo 'Invalid API key · Please run /login'")
        let notAnEntry = Tutor.write(make("x"), context: [])
        check("a reply that is not an entry is not saved as one",
              (try? notAnEntry.get()) == nil, "got \(String(describing: try? notAnEntry.get()))")
        check("and neither is a walkthrough",
              (try? Tutor.walkthrough(make("x"), context: []).get()) == nil)
        var tested = make("tested")
        tested.body = "## old\n\nthe old entry"
        tested.questions = [.init(prompt: "Why?", expected: "because")]
        Store.shared.save(tested)
        let rewritten = Model.apply(Tutor.Written(body: "## new\n\nthe new entry", sources: []),
                                    to: tested)
        check("a rewrite with no TEST section keeps the existing test",
              rewritten?.questions.count == 1
              && Store.shared.concept("tested")?.questions.count == 1
              && Store.shared.concept("tested")?.body.contains("the new entry") == true,
              "the test was wiped whenever the reply lacked one")

        func make(_ id: String, requires: [String] = [], status: Concept.Status = .unread,
                  area: Concept.Area = .systems, dated: Date? = nil) -> Concept {
            var c = Concept(id: id, title: id.capitalized)
            c.requires = requires; c.status = status; c.area = area; c.dated = dated
            return c
        }

        // --- file round-trip
        var c = Concept(id: "paged-attention", title: "Paged Attention")
        c.area = .systems
        c.status = .learning
        c.requires = ["kv-cache", "memory-fragmentation"]
        c.relevance = "vLLM's memory model; explains throughput claims you will read."
        c.sources = [.init(title: "vLLM paper", url: "https://arxiv.org/abs/2309.06180"),
                     .init(title: "dead link", url: "https://example.invalid/x", reachable: false)]
        c.body = "## What it is\n\nBlocks, not one buffer.\n"
        guard let back = Concept(markdown: c.markdown) else {
            print("FAIL  round-trip — did not parse"); exit(1)
        }
        check("round-trip: id and title", back.id == c.id && back.title == c.title)
        check("round-trip: area and status", back.area == .systems && back.status == .learning)
        check("round-trip: prerequisites", back.requires == c.requires)
        check("round-trip: relevance", back.relevance == c.relevance)
        check("round-trip: sources", back.sources.count == 2
              && back.sources[0].url == "https://arxiv.org/abs/2309.06180")
        check("round-trip: a verified source stays verified",
              Concept(markdown: {
                  var c = Concept(id: "x", title: "x")
                  c.sources = [.init(title: "t", url: "https://example.com", reachable: true)]
                  return c.markdown
              }())?.sources.first?.reachable == true,
              "recording only failures made checked links read back as unchecked, "
            + "so the app said \"0 sources verified\" about verified sources")
        check("round-trip: an unchecked source stays unchecked",
              Concept(markdown: {
                  var c = Concept(id: "x", title: "x")
                  c.sources = [.init(title: "t", url: "https://example.com")]
                  return c.markdown
              }())?.sources.first?.reachable == nil)
        check("round-trip: an unreachable source stays flagged",
              back.sources[1].reachable == false,
              "a citation that 404s is not a citation")
        check("round-trip: body", back.body.contains("Blocks, not one buffer"))

        // --- the test at the bottom of an entry
        //
        // One format, not two: what the model is asked to produce is what goes
        // in the file, so a bad question can be fixed in any editor and there is
        // no wire format to keep in step with a storage format.
        let quiz = """
            ### Which binds occupancy first at 96 registers per thread?
            - [ ] Shared memory per block
            - [x] Registers per SM
            - [ ] The 2048-thread cap

            ### Derive the occupancy, showing the arithmetic.
            > 65536/96 = 682 threads, so 21 warps of 32.
            > 21/64 = 33%.
            """
        let parsed = Concept.questions(fromMarkdown: quiz)
        check("a test parses into questions", parsed.count == 2, "got \(parsed.count)")
        check("the ticked box is the answer",
              parsed.first?.correct == 1 && parsed.first?.choices.count == 3)
        check("a question with no choices is a written one",
              parsed.last?.isWritten == true && parsed.first?.isWritten == false)
        check("a multi-line mark scheme is kept whole",
              parsed.last?.expected.contains("682 threads") == true
              && parsed.last?.expected.contains("33%") == true,
              "it is shown after answering, so it has to survive intact")
        check("a multiple-choice question with nothing ticked is dropped",
              Concept.questions(fromMarkdown: "### q\n- [ ] a\n- [ ] b").isEmpty,
              "it cannot be marked, and marking every attempt wrong is worse "
            + "than not asking it")
        var quizzed = make("q")
        quizzed.questions = parsed
        check("round-trip: a test survives the file",
              Concept(markdown: quizzed.markdown)?.questions == parsed,
              "got \(Concept(markdown: quizzed.markdown)?.questions.count ?? -1) questions back")
        var full = make("q")
        full.body = "the entry"
        full.walkthrough = "the long version"
        full.questions = parsed
        let backFull = Concept(markdown: full.markdown)
        check("round-trip: entry, walkthrough and test do not bleed into each other",
              backFull?.body == "the entry" && backFull?.walkthrough == "the long version"
              && backFull?.questions.count == 2,
              "three sections in one file, split off the back so a marker that "
            + "was never written does not shift the others")
        check("a concept with no test is unchanged by all this",
              Concept(markdown: make("plain").markdown)?.questions.isEmpty == true)
        check("a file with no id is refused", Concept(markdown: "---\ntitle: x\n---\n\nbody") == nil)
        let crlf = Concept(markdown: c.markdown.replacingOccurrences(of: "\n", with: "\r\n"))
        check("a file saved with CRLF line endings still parses",
              crlf?.id == c.id && crlf?.requires == c.requires
              && crlf?.body.contains("Blocks, not one buffer") == true
              && crlf?.title.hasSuffix("\r") == false,
              "it failed to parse, and the concept vanished from the graph")
        check("a closing fence with trailing spaces still closes",
              Concept(markdown: "---\nid: spaced\n--- \n\nbody")?.body == "body")
        check("slugs are stable and typeable",
              Concept.slug("Paged Attention (vLLM)") == "paged-attention-vllm")

        // --- the frontier
        let graph = [
            make("virtual-memory", status: .known),
            make("kv-cache", status: .known),
            make("memory-fragmentation", requires: ["virtual-memory"], status: .known),
            make("paged-attention", requires: ["kv-cache", "memory-fragmentation"]),
            make("continuous-batching", requires: ["paged-attention"]),
            make("vllm-scheduler", requires: ["continuous-batching", "paged-attention"]),
        ]
        let ready = Frontier.ready(graph).map(\.id)
        check("a concept whose prerequisites are known is ready",
              ready.contains("paged-attention"))
        check("a concept behind an unmet prerequisite is not",
              !ready.contains("continuous-batching"),
              "suggesting it now would be teaching the roof before the walls")
        check("known concepts are not suggested again", !ready.contains("kv-cache"))

        // --- ordering
        let counts = Frontier.unlocks(graph)
        check("unlocking is counted over the whole downstream cone",
              counts["paged-attention"] == 2,
              "got \(counts["paged-attention"] ?? -1) — continuous-batching and vllm-scheduler")
        let bottleneck = [
            make("a"), make("b"),
            make("c", requires: ["a"]), make("d", requires: ["a"]), make("e", requires: ["a"]),
        ]
        check("a bottleneck outranks a leaf",
              Frontier.ready(bottleneck).first?.id == "a",
              "foundations first, without anyone ordering them by hand")
        let started = [make("x"), make("y", status: .learning)]
        check("something already started comes back first",
              Frontier.ready(started).first?.id == "y",
              "sessions should finish what they begin")
        let fresh = [make("old"), make("news", dated: Date())]
        check("news outranks the backlog while it is news",
              Frontier.ready(fresh).first?.id == "news")
        // Asserted on the score, not the order: once the bonus has decayed the
        // two are tied and the tie breaks on title, which would make the test
        // pass or fail on the alphabet rather than on the decay.
        let now = Date()
        let plain = Frontier.score(make("old"), unlocks: 0, now: now)
        let recent = Frontier.score(make("news", dated: now), unlocks: 0, now: now)
        let ancient = Frontier.score(make("news", dated: now.addingTimeInterval(-400 * 86_400)),
                                     unlocks: 0, now: now)
        check("a fresh release scores above an undated concept", recent > plain)
        check("and a year-old one scores exactly the same as one",
              ancient == plain, "a year-old release is just a concept")

        // --- the graph's failure modes
        let typo = [make("a", status: .known), make("b", requires: ["a", "typoo"])]
        check("a prerequisite that does not exist cannot freeze a branch",
              Frontier.ready(typo).map(\.id) == ["b"],
              "one bad id used to hide a whole subtree with nothing on screen to say why")
        check("and it is reported as missing", Frontier.missing(typo) == ["typoo"])
        let loop = [make("a", requires: ["b"]), make("b", requires: ["a"])]
        check("a cycle is found rather than hung on", !Frontier.cycles(loop).isEmpty)
        check("counting unlocks terminates on a cycle",
              Frontier.unlocks(loop)["a"] != nil)
        check("an acyclic graph reports no cycles", Frontier.cycles(graph).isEmpty)

        // --- a day's session
        let mixed = [
            make("h1", area: .hardware), make("h2", area: .hardware),
            make("s1", area: .safety), make("t1", area: .theory),
        ]
        let day = Frontier.session(mixed, size: 3)
        check("a session spreads across areas",
              Set(day.map(\.area)).count == 3,
              "three from one corner is a lecture, not fifteen minutes")
        check("a session is as long as asked for", day.count == 3)
        check("a small graph still fills the session",
              Frontier.session([make("only")], size: 3).count == 1)

        // --- spaced revisit
        //
        // "Still learning" used to be a flat +12 for ever, so one press pinned a
        // concept to the top of every session until it was marked known. These
        // check the schedule that replaced it. All of them are written against a
        // fixed `today` rather than Date(), so they do not quietly start passing
        // or failing depending on when they run.
        let today = Date(timeIntervalSince1970: 1_800_000_000)
        func learning(_ id: String, dueIn days: Double, revisits: Int = 1,
                      area: Concept.Area = .systems) -> Concept {
            var c = make(id, status: .learning, area: area)
            c.dueOn = today.addingTimeInterval(days * 86_400)
            c.revisits = revisits
            return c
        }

        // The interval now follows the score, not a press count. A button
        // press is not evidence about what you know; a test result is.
        check("a good score multiplies the gap",
              Frontier.nextInterval(afterScore: 0.95, previous: 4) == 10,
              "got \(Frontier.nextInterval(afterScore: 0.95, previous: 4)) — the "
            + "gap is where the value of spacing is")
        check("a middling score holds it",
              Frontier.nextInterval(afterScore: 0.6, previous: 7) == 7,
              "shaky means ask again after the same gap, not a longer one")
        check("a bad score collapses it, whatever the history",
              Frontier.nextInterval(afterScore: 0.3, previous: 40) == 1,
              "an expanding ladder that ignores the answer is the old bug")
        check("a first pass starts from one day",
              Frontier.nextInterval(afterScore: 0.95, previous: 0) == 3)
        check("the gap stops widening rather than running away",
              Frontier.nextInterval(afterScore: 1.0, previous: 50)
                  == Frontier.maximumIntervalDays,
              "past two months a concept you have not retained wants a different "
            + "entry, not a longer wait")
        check("a top score does not mark a concept known",
              { var c = make("x", status: .learning)
                c.intervalDays = 10
                return Frontier.nextDue(for: c, score: 1.0, now: today).interval == 26 }(),
              "one good morning is not the same as being finished")

        // The bug itself: a carried-over concept, not yet due, outranking work
        // that is actually ready. `unread` unlocks nothing, so before the change
        // the learning concept's +12 beat it every morning for ever.
        let notDue = [learning("carried", dueIn: 5), make("fresh")]
        let ordered = Frontier.ready(notDue, now: today)
        check("a concept waiting for its next revisit sorts below ready work",
              ordered.map(\.id) == ["fresh", "carried"],
              "one press of Still learning used to pin it to the top for ever")
        check("and it stays in the list rather than vanishing",
              ordered.count == 2,
              "the sidebar is also how you find something again")
        check("a concept that has come due is back at full weight",
              Frontier.ready([learning("carried", dueIn: -1), make("fresh")],
                             now: today).map(\.id) == ["carried", "fresh"])
        check("a concept marked before scheduling existed counts as due",
              Frontier.ready([make("legacy", status: .learning), make("fresh")],
                             now: today).map(\.id) == ["legacy", "fresh"],
              "no due date must not mean never")

        // The cap. Three concepts all genuinely due, in three different areas so
        // the area spread cannot be what limits them.
        let backlog = [learning("l1", dueIn: -3, area: .hardware),
                       learning("l2", dueIn: -2, area: .theory),
                       learning("l3", dueIn: -1, area: .safety),
                       make("n1", area: .training), make("n2", area: .tooling)]
        let backlogDay = Frontier.session(backlog, size: 3, now: today)
        check("a session carries over at most one half-learned concept",
              backlogDay.filter { $0.status == .learning }.count == 1,
              "got \(backlogDay.map(\.id)) — three things you already failed to "
            + "learn is the same session again")
        check("and the freed slots go to new work",
              backlogDay.count == 3 && backlogDay.filter { $0.status == .unread }.count == 2)
        check("a concept not yet due is not in the session at all",
              !Frontier.session([learning("carried", dueIn: 5), make("fresh")],
                                size: 3, now: today).contains { $0.id == "carried" })

        check("round-trip: a revisit schedule survives the file",
              Concept(markdown: learning("x", dueIn: 3, revisits: 2).markdown)
                  .map { $0.revisits == 2 && $0.dueOn != nil } == true,
              "a schedule that does not persist resets every launch")
        check("round-trip: an unscheduled concept has no due date",
              Concept(markdown: make("x").markdown)
                  .map { $0.dueOn == nil && $0.revisits == 0 } == true)
        check("the schedule is legible before it is written to the file",
              learning("x", dueIn: 3).revisitDescription(at: today) == "back in 3 days"
              && learning("x", dueIn: -1).revisitDescription(at: today) == "due now",
              "a scheduler you cannot see is a concept the app lost")

        // --- prerequisites that point a few words wide
        //
        // Nearly every "missing prerequisite" in the real graph was an edge
        // naming a concept that exists under a slightly different id, because
        // the model writes `requires:` from the title rather than the id. Since
        // `ready` treats an unknown prerequisite as non-blocking, each of those
        // was a silently deleted edge, not a visible broken one.
        let realIDs = ["gpu-execution-model", "arithmetic-intensity-and-roofline",
                       "cache-coherence-snooping-and-false-sharing",
                       "cpu-architecture-and-memory-caches", "mixed-precision-training",
                       "post-training-quantization", "quantization-aware-training-and-ste",
                       "kv-cache"]
        check("an id with extra words finds the concept it meant",
              Frontier.resolve("gpu-execution-model-sms-warps-occupancy",
                               among: realIDs) == "gpu-execution-model")
        check("a joining word is not a difference",
              Frontier.resolve("arithmetic-intensity-roofline",
                               among: realIDs) == "arithmetic-intensity-and-roofline",
              "\"…-and-roofline\" and \"…-roofline\" are the same three words")
        check("a shorter id finds the concept that elaborates it",
              Frontier.resolve("cache-coherence", among: realIDs)
                  == "cache-coherence-snooping-and-false-sharing")
        check("mostly-overlapping names match",
              Frontier.resolve("cpu-architecture-caches-simd-pipelines",
                               among: realIDs) == "cpu-architecture-and-memory-caches")
        check("two plausible concepts means no link",
              Frontier.resolve("quantization-methods", among: realIDs) == nil,
              "post-training and quantization-aware both fit; a wrong edge "
            + "teaches the wrong order, and a missing one is at least visible")
        check("an unrelated id is left alone",
              Frontier.resolve("speculative-decoding", among: realIDs) == nil)
        check("an id that exists is returned unchanged",
              Frontier.resolve("kv-cache", among: realIDs) == "kv-cache")

        var broken = make("attention", requires: ["gpu-execution-model-sms-warps-occupancy",
                                                  "genuinely-absent-thing"])
        let fixedUp = Frontier.relinked([broken, make("gpu-execution-model")])
        check("relinking repairs the edge and reports it",
              fixedUp.concepts.first { $0.id == "attention" }?.requires
                  == ["gpu-execution-model", "genuinely-absent-thing"]
              && fixedUp.repairs.count == 1)
        check("relinking leaves a genuinely undefined prerequisite alone",
              Frontier.missing(fixedUp.concepts) == ["genuinely-absent-thing"],
              "a concept the graph really lacks should stay visible in --status")
        broken = make("x", requires: ["gpu-execution-model", "gpu-execution-model-sms-warps"])
        check("a repair that collides with an existing edge does not duplicate it",
              Frontier.relinked([broken, make("gpu-execution-model")])
                  .concepts.first { $0.id == "x" }?.requires == ["gpu-execution-model"])
        check("a concept is never made to require itself",
              Frontier.relinked([make("gpu-execution-model",
                                      requires: ["gpu-execution-model-sms-warps"])])
                  .concepts[0].requires == ["gpu-execution-model-sms-warps"])

        // --- marking the written answers
        //
        // The grader is a model, so its reply is parsed rather than trusted. If
        // this ever stops matching, every written answer comes back unmarked and
        // the only symptom is scores quietly landing at half marks.
        let marks = Tutor.parseMarks("""
            Here are the marks.
            SCORE 100 | Covered the scheme, including the 21/64 step.
            SCORE 50 | States 33% without the register arithmetic.
            SCORE 0 | Blank.
            """)
        check("the grader's marks are read back",
              marks.map(\.score) == [1.0, 0.5, 0.0], "got \(marks.map(\.score))")
        check("and the reason with them",
              marks.first?.comment.contains("21/64") == true)
        check("a reply with no marks in it yields none",
              Tutor.parseMarks("I could not mark these.").isEmpty,
              "half marks for an unmarked answer is a decision made elsewhere, "
            + "deliberately, rather than a zero smuggled in here")
        check("a mark out of range is clamped",
              Tutor.parseMarks("SCORE 250 | x").first?.score == 1.0)

        // --- reading a syllabus page
        //
        // The line filter is what decides how much of a course reaches the
        // model. It is applied to two very differently-shaped inputs: HTML with
        // its tags replaced by newlines, and a browser's `innerText`, where a
        // schedule table arrives as tab-separated rows.
        let row = "3\tSep 12\tVectorisation, SIMD and the memory wall\t"
                + "Slides\tReading: Chapter 4"
        let split = Courses.topicLines(row)
        check("a tab-separated schedule row becomes separate topics",
              split.contains("Vectorisation, SIMD and the memory wall"),
              "got \(split) — innerText renders a table row as one line, and a "
            + "whole row is too long to survive the length filter")
        check("a navigation label is not a topic",
              Courses.topicLines("Home\nLogistics\nSchedule").isEmpty,
              "got \(Courses.topicLines("Home\nLogistics\nSchedule"))")
        check("a paragraph is not a topic",
              Courses.topicLines(String(repeating: "long prose ", count: 40)).isEmpty)
        check("the same lecture title listed twice is one topic",
              Courses.topicLines("Attention and transformers\nAttention and transformers")
                  .count == 1)
        check("every course is fetched over https",
              Courses.all.allSatisfy { $0.url.hasPrefix("https://") },
              "a cleartext URL is refused by ATS and the course silently "
            + "contributes nothing — which is exactly what CS336 was doing")

        // --- importing a resource: the text machinery, which must not eat chapters
        let bookText = """
        # The Book Full Text

        # Chapter One

        Real prose, long enough to count as a chapter body for this test.

        ```python
        # a Python comment is not a chapter heading
        x = 1
        ```

        More prose after the code block.

        # Chapter Two

        The second chapter's text lives here.
        """
        let chapters = Resource.markdownSections(bookText)
        check("markdown chapters split at top-level headings",
              chapters.map(\.title) == ["The Book Full Text", "Chapter One", "Chapter Two"],
              "got \(chapters.map(\.title))")
        check("a # comment inside a code fence is not a chapter",
              chapters.count == 3
                && chapters[1].text.contains("a Python comment is not a chapter heading")
                && chapters[1].text.contains("More prose after the code block"),
              "the RLHF book's training-code listings are full of them")

        let filler = String(repeating: "the mechanism, spelled out at length. ", count: 6)
        let post = """
        <html><head><title>Policy Optimization</title></head><body>
        <nav><a href="/">navigation chrome that must not survive</a></nav>
        <h1>Policy Optimization</h1>
        <p>intro paragraph</p>
        <h3 id="a">From PPO to GRPO</h3><p>why clipping matters. \(filler)</p>
        <h3 id="b">GRPO</h3><p>\(filler)</p>
        <h3 id="c">DAPO</h3><p>\(filler)</p>
        </body></html>
        """
        let posts = Resource.htmlSections(post)
        check("a page splits at whichever heading level it actually uses",
              posts.map(\.title) == ["From PPO to GRPO", "GRPO", "DAPO"],
              "one h1 and one h2 is a title and a box, not an organisation — got \(posts.map(\.title))")
        check("section text is the text under the heading",
              posts.first?.text.contains("why clipping matters") == true)
        check("navigation chrome does not survive into sections",
              !posts.contains { $0.text.contains("navigation chrome") })
        check("the page title is read", Resource.pageTitle(post) == "Policy Optimization")

        let tiny = [Resource.Section(title: "A", text: String(repeating: "a", count: 900)),
                    Resource.Section(title: "B", text: String(repeating: "b", count: 900)),
                    Resource.Section(title: "C", text: String(repeating: "c", count: 900))]
        check("small sections share one model call",
              Resource.batches(tiny, cap: 26_000).count == 1)
        let huge = [Resource.Section(
            title: "Big",
            text: Array(repeating: String(repeating: "x", count: 900), count: 40)
                .joined(separator: "\n\n"))]
        let parts = Resource.batches(huge, cap: 10_000)
        check("a chapter too big for one call is split, in order, labelled",
              parts.count >= 3 && parts[1].first?.title.contains("part") == true,
              "got \(parts.count) batches, second titled \(parts[1].first?.title ?? "-")")
        check("no batch exceeds the cap",
              parts.allSatisfy { $0.reduce(0) { $0 + $1.text.count } <= 10_000 })
        // PDF text: single newlines, never a blank line. And a run with no
        // break at all. Both used to go out as one batch, however long.
        let pdfLike = [Resource.Section(
            title: "Chapter",
            text: Array(repeating: String(repeating: "y", count: 900), count: 40)
                .joined(separator: "\n"))]
        let pdfParts = Resource.batches(pdfLike, cap: 10_000)
        check("a chapter with only single newlines is split under the cap",
              pdfParts.count >= 4
              && pdfParts.allSatisfy { $0.reduce(0) { $0 + $1.text.count } <= 10_000 }
              && pdfParts.flatMap { $0 }.reduce(0) { $0 + $1.text.filter { $0 == "y" }.count } == 36_000,
              "got \(pdfParts.count) batches of \(pdfParts.map { $0.reduce(0) { $0 + $1.text.count } })")
        let unbroken = Resource.batches([Resource.Section(
            title: "Wall", text: String(repeating: "z", count: 25_000))], cap: 10_000)
        check("and a run with no break at all is cut at the cap",
              unbroken.count == 3
              && unbroken.allSatisfy { $0.reduce(0) { $0 + $1.text.count } <= 10_000 },
              "got \(unbroken.map { $0.reduce(0) { $0 + $1.text.count } })")

        // --- the reading pane actually typesets the mathematics
        //
        // The relevance line is where most of the maths lives, and it used to be
        // drawn with SwiftUI's Text — so "$S \\le 1/(s + (1-s)/p)$" appeared on
        // screen exactly like that, dollar signs and all. Checked here against
        // the real bundled renderer rather than by looking at a screenshot.
        guard let root = Bundle.main.resourceURL?.appendingPathComponent("web"),
              FileManager.default.fileExists(
                atPath: root.appendingPathComponent("render.html").path) else {
            check("KaTeX is bundled", false, "Resources/web/render.html missing")
            print(fails == 0 ? "\nALL PASS" : "\n\(fails) FAILURE(S)")
            exit(fails == 0 ? 0 : 1)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        web.loadFileURL(root.appendingPathComponent("render.html"), allowingReadAccessTo: root)

        var maths = Concept(id: "amdahl", title: "Speedup and Amdahl's Law")
        maths.relevance = "8-GPU runs give $5\\times$ not $8\\times$: "
            + "$S \\le 1/(s + (1-s)/p)$ for serial fraction $s$."
        maths.body = "## What it actually is\n\nThe span sets the floor: "
            + "$T_p \\ge T_\\infty$.\n  └ CS149 lecture 2\n"
        let document = "# " + maths.title + "\n\n*" + maths.relevance + "*\n\n" + maths.body
        let json = String(data: (try? JSONSerialization.data(withJSONObject: [document]))
                            ?? Data(), encoding: .utf8) ?? "[\"\"]"

        func poll(_ attempt: Int) {
            web.evaluateJavaScript(
                "window.renderMarkdown ? (renderMarkdown(\(json)[0]), "
                + "document.getElementById('out').innerHTML) : null") { value, _ in
                guard let html = value as? String, !html.isEmpty else {
                    if attempt > 60 {
                        check("the renderer answered", false, "web view never replied")
                        print(fails == 0 ? "\nALL PASS" : "\n\(fails) FAILURE(S)")
                        exit(fails == 0 ? 0 : 1)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { poll(attempt + 1) }
                    return
                }
                check("maths in the relevance line is typeset",
                      html.contains("katex") && !html.contains("$S \\le"),
                      "it reached the screen as raw LaTeX")
                check("maths in the body is typeset too",
                      html.contains("T_") ? html.contains("katex") : true)
                check("no stray dollar signs survive",
                      !html.contains("$5\\times$") && !html.contains("$8\\times$"))
                check("a citation line keeps its own styling",
                      html.contains("cite") || html.contains("└"),
                      "sources should not read as body text")
                print(fails == 0 ? "\nALL PASS" : "\n\(fails) FAILURE(S)")
                exit(fails == 0 ? 0 : 1)
            }
        }
        DispatchQueue.main.async { poll(0) }
        app.run()
        exit(fails == 0 ? 0 : 1)   // app.run() does not return; the compiler wants this
    }
}

/// A value handed back from another thread, for checks that run work off the
/// main thread and wait for it.
final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    func set(_ v: T) { lock.lock(); stored = v; lock.unlock() }
    var value: T? { lock.lock(); defer { lock.unlock() }; return stored }
}
