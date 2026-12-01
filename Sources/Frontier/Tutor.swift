import Foundation

/// The `claude` CLI, used to grow the curriculum and to write it.
///
/// The app has no model inside it, but the CLI is on this machine and already
/// authenticated, so it is shelled out to the way `git` is.
///
/// Everything here is written against one worry: a fluent, confident, wrong
/// sentence about warp scheduling is worse than no sentence, because there is
/// nothing in it that looks wrong. So the prompts do not ask for an explanation;
/// they ask for claims with sources attached, and require anything the model is
/// not sure of to be marked rather than smoothed over. The reader then has
/// somewhere to go when a line smells off.
enum Tutor {
    static var cliPath: String? {
        // A stand-in executable, for --selftest: it exercises the subprocess
        // handling with scripted replies and never reaches the real model.
        if let fake = ProcessInfo.processInfo.environment["FRONTIER_CLAUDE"], !fake.isEmpty {
            return FileManager.default.isExecutableFile(atPath: fake) ? fake : nil
        }
        let candidates = [
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".local/bin/claude").path,
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var isAvailable: Bool { cliPath != nil }

    /// Why a call produced nothing, because a silent nil after four minutes is
    /// indistinguishable from a broken CLI.
    ///
    /// Returned with each call rather than kept in a shared static: calls run
    /// on background tasks, several at once (a grade while an entry is being
    /// written), and a shared "last error" was both a data race and liable to
    /// report one call's failure under another's.
    struct Failure: Error, CustomStringConvertible {
        var detail: String
        var description: String { detail }
    }

    typealias Reply<T> = Result<T, Failure>

    static func ask(_ prompt: String, timeout: TimeInterval = 600) -> Reply<String> {
        let started = Date()
        guard let cli = cliPath else { return .failure(Failure(detail: "the claude CLI was not found")) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cli)
        // Tools off, explicitly.
        //
        // Left on, the CLI decides it wants to read a file or run a command to
        // check something, and in a nested session those calls never return —
        // the same prompt hung for twenty minutes and then answered in seventy
        // seconds with this flag. Nothing here needs a tool: the model is being
        // asked what it knows, and the app checks the links itself afterwards.
        p.arguments = ["-p", "--disallowedTools",
                       "WebSearch,WebFetch,Bash,Read,Write,Edit,Glob,Grep,Task,NotebookEdit"]

        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = stderr
        do { try p.run() } catch { return .failure(Failure(detail: "could not launch \(cli)")) }

        // Both pipes are drained, each on its own queue.
        //
        // A pipe nobody reads holds 64 KB and then blocks the writer forever.
        // Draining stdout alone is not enough: this hung for the full ten-minute
        // timeout on longer prompts while a one-line prompt returned in three
        // seconds, because the difference was how much the CLI had written to
        // *stderr* before it blocked.
        var output = Data(), errors = Data()
        let lock = NSLock()
        let group = DispatchGroup()
        DispatchQueue(label: "tutor.out").async(group: group) {
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            lock.lock(); output = data; lock.unlock()
        }
        DispatchQueue(label: "tutor.err").async(group: group) {
            let data = stderr.fileHandleForReading.readDataToEndOfFile()
            lock.lock(); errors = data; lock.unlock()
        }
        // The prompt goes in on its own queue, after the drains have started and
        // inside the timeout below. Written inline it blocked for ever on a CLI
        // that never read it, and a CLI that exited first raised SIGPIPE, which
        // killed the app. SIGPIPE is ignored at launch (FrontierApp.init), so
        // that case arrives here as a thrown EPIPE.
        var sendError: String?
        let sent = DispatchSemaphore(value: 0)
        DispatchQueue(label: "tutor.in").async {
            let handle = stdin.fileHandleForWriting
            do {
                try handle.write(contentsOf: Data(prompt.utf8))
            } catch {
                lock.lock(); sendError = "it stopped reading its input"; lock.unlock()
            }
            try? handle.close()
            sent.signal()
        }
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning, Date() < deadline { usleep(100_000) }
        if p.isRunning {
            p.terminate()
            return .failure(Failure(detail: "timed out after \(Int(timeout))s"))
        }
        p.waitUntilExit()
        // Wait for the readers rather than sleeping and hoping.
        _ = group.wait(timeout: .now() + 10)
        _ = sent.wait(timeout: .now() + 2)
        lock.lock(); let data = output; let errorData = errors; let unsent = sendError; lock.unlock()
        let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let seconds = Int(Date().timeIntervalSince(started))
        // A failing CLI often says why on stdout — "Credit balance is too
        // low", "Invalid API key · Please run /login" — and that text used to
        // be saved as the entry. A non-zero exit is a failure whatever it printed.
        // An answer to half a prompt is not an answer to the prompt.
        if let unsent {
            return .failure(Failure(detail: "could not send the prompt (\(unsent)); "
                + "claude exited with status \(p.terminationStatus)"))
        }
        if p.terminationStatus != 0 {
            let err = String(data: errorData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let said = [text ?? "", err].filter { !$0.isEmpty }.joined(separator: " / ")
            return .failure(Failure(detail: "claude exited with status \(p.terminationStatus)"
                + (said.isEmpty ? "" : " — \(said.prefix(200))")))
        }
        if text?.isEmpty ?? true {
            let err = String(data: errorData, encoding: .utf8) ?? ""
            return .failure(Failure(detail: "empty reply after \(seconds)s"
                + (err.isEmpty ? "" : " — \(err.prefix(200))")))
        }
        return .success(text ?? "")
    }

    /// Who this is for. Prepended to every prompt, because "explain paged
    /// attention" to a first-year and to someone who works on LLM safety are
    /// different requests, and the second one is the only one worth writing.
    static let reader = """
        The reader is a computer science PhD student working on empirical LLM \
        safety — reasoning-model robustness, misalignment, self-improvement, \
        chain-of-thought monitorability. Strong maths and theory background. \
        They train and serve models and want to understand the systems and \
        hardware underneath rigorously, not by analogy. Assume they know \
        transformers, attention, standard optimisation, and PyTorch. Do not \
        explain those. Assume they do not know internals they have never had to \
        implement — GPU memory hierarchy, kernel scheduling, collective \
        communication, serving internals — unless the graph says otherwise.
        """

    // MARK: - Growing the graph

    /// Proposes concepts to add, each with what it rests on.
    ///
    /// Asked for prerequisites *by id* so the result is a graph rather than a
    /// list; a curriculum without edges cannot tell you what to read first.
    static func expand(seeds: [String], existing: [Concept], count: Int = 12) -> Reply<[Concept]> {
        let known = existing.map { "\($0.id) — \($0.title) [\($0.status.rawValue)]" }
            .joined(separator: "\n")
        let prompt = """
            \(reader)

            You are building a dependency graph of concepts they should master \
            to be genuinely well-rounded — not only the areas they already work \
            in. Hardware and systems are a known gap and deserve weight, but so \
            do training at scale, architectures, evaluation, and the theory they \
            will need to read others' work.

            Concepts already in the graph (do not repeat these ids):
            \(known.isEmpty ? "(none yet)" : known)

            Seeds the reader wrote down as things they do not understand:
            \(seeds.isEmpty ? "(none)" : seeds.map { "- \($0)" }.joined(separator: "\n"))

            Propose \(count) concepts. Cover the seeds first, then whatever the \
            graph most obviously lacks. Include prerequisites even if they are \
            elementary — a graph with holes teaches in the wrong order.

            Output one concept per block, exactly this format, nothing else:

            ID: kebab-case-id
            TITLE: Human readable title
            AREA: one of hardware, systems, training, architecture, theory, safety, evaluation, tooling
            REQUIRES: comma-separated ids, or none
            RELEVANCE: one sentence on why this specific reader should know it. Concrete. Not "it is fundamental". LaTeX for any mathematics, as $…$.
            ---
            """
        return ask(prompt).map(parse)
    }

    static func parse(_ reply: String) -> [Concept] {
        var out: [Concept] = []
        // Ids within one reply are unique: a block repeated verbatim is
        // dropped, and two titles whose truncated slugs meet get a suffix.
        var titles: [String: String] = [:]
        for block in reply.components(separatedBy: "---") {
            var fields: [String: String] = [:]
            for line in block.components(separatedBy: "\n") {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces).uppercased()
                let value = String(line[line.index(after: colon)...])
                    .trimmingCharacters(in: .whitespaces)
                if ["ID", "TITLE", "AREA", "REQUIRES", "RELEVANCE", "COURSES"].contains(key) {
                    fields[key] = value
                }
            }
            guard let rawID = fields["ID"], !rawID.isEmpty, let title = fields["TITLE"],
                  !title.isEmpty else { continue }
            var c = Concept(id: Concept.slug(rawID), title: title)
            guard !c.id.isEmpty else { continue }
            if let seen = titles[c.id] {
                guard Concept.slug(seen, words: .max) != Concept.slug(title, words: .max) else { continue }
                c.id = Concept.uniqueID(c.id, taken: Set(titles.keys))
            }
            titles[c.id] = title
            c.area = Concept.Area(rawValue: (fields["AREA"] ?? "").lowercased()) ?? .systems
            let requires = (fields["REQUIRES"] ?? "").lowercased()
            if requires != "none" {
                c.requires = requires.components(separatedBy: ",")
                    .map { Concept.slug($0.trimmingCharacters(in: .whitespaces)) }
                    .filter { !$0.isEmpty }
            }
            c.relevance = fields["RELEVANCE"] ?? ""
            let courses = fields["COURSES"] ?? ""
            if courses.lowercased() != "none" {
                c.courses = courses.components(separatedBy: ";")
                    .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            }
            out.append(c)
        }
        return out
    }

    /// Builds the curriculum out of what several courses actually teach.
    ///
    /// Not one syllabus copied. Each course is shaped by its department — CS149
    /// and 15-418 are for people about to write CUDA, 6.5940 is for people
    /// shrinking models, CS336 is for building an LM end to end — and the union,
    /// ordered by dependency rather than by semester, is the thing none of them
    /// is. Where several courses teach the same idea, that is a signal it is
    /// canonical rather than one department's taste, so the overlap is recorded.
    static func synthesise(courses: [(name: String, topics: [String])],
                           existing: [Concept], count: Int = 24) -> Reply<[Concept]> {
        let known = existing.map { "\($0.id) — \($0.title)" }.joined(separator: "\n")
        let syllabi = courses.map { course in
            "## \(course.name)\n" + course.topics.prefix(90).joined(separator: "\n")
        }.joined(separator: "\n\n")

        let prompt = """
            \(reader)

            Below are the syllabus pages of several courses that teach this
            material. They are scraped, so they contain navigation text and
            noise; read past it.

            \(syllabi)

            Already in the graph (do not repeat these ids):
            \(known.isEmpty ? "(none yet)" : known)

            Synthesise these into ONE curriculum — not a copy of any single
            course. Where several courses teach the same idea, treat it as
            canonical and place it early. Where only one does, keep it if it
            matters for this reader and drop it if it is that department's local
            taste. Add anything the courses assume and never teach.

            Propose \(count) concepts, ordered so prerequisites come first.

            Output one block each, exactly this, nothing else:

            ID: kebab-case-id
            TITLE: Human readable title
            AREA: one of hardware, systems, training, architecture, theory, safety, evaluation, tooling
            REQUIRES: comma-separated ids, or none
            RELEVANCE: one concrete sentence for this reader. LaTeX for any maths, as $…$.
            COURSES: semicolon-separated course names that cover it, or none
            ---
            """
        return ask(prompt, timeout: 900).map(parse)
    }

    /// Rewrites Unicode mathematics as LaTeX.
    ///
    /// The first concepts were generated before the prompt asked for LaTeX, so
    /// they carry things like "L(θ+Δ) ≈ L + gᵀΔ + ½ΔᵀHΔ" — which reads fine as
    /// text and is invisible to KaTeX, so it sits on screen unset while
    /// everything around it is typeset. Converting it by regular expression
    /// means deciding where a formula starts and ends inside prose, which is
    /// the hard part and the part that goes wrong; the model already knows.
    ///
    /// One call for the whole library rather than one per concept: this is a
    /// mechanical rewrite, and thirty-one round trips would take half an hour.
    static func latexify(_ concepts: [Concept]) -> Reply<[String: (title: String, relevance: String)]> {
        let listing = concepts.map { c in
            "ID: \(c.id)\nTITLE: \(c.title)\nRELEVANCE: \(c.relevance)"
        }.joined(separator: "\n---\n")

        let prompt = """
            Below are entries from a study app. Some contain mathematics written \
            in Unicode — Greek letters, ᵀ, ½, ≈, subscripts — which the app \
            cannot typeset.

            Rewrite each so that every mathematical expression is LaTeX inside \
            $…$ delimiters. "L(θ+Δ) ≈ L + gᵀΔ + ½ΔᵀHΔ" becomes \
            "$L(\\theta + \\Delta) \\approx L + g^\\top \\Delta + \\tfrac12 \
            \\Delta^\\top H \\Delta$".

            Rules:
            - Change nothing but the mathematics. Same claims, same wording, \
            same order. This is a transcription, not an edit.
            - Prose stays prose. A stray "2x faster" or a version number is not \
            mathematics; do not wrap it.
            - Return every entry, including ones that needed no change.

            \(listing)

            Output exactly this per entry, nothing else:

            ID: the-same-id
            TITLE: the title, with LaTeX where there is mathematics
            RELEVANCE: the relevance line, with LaTeX where there is mathematics
            ---
            """
        let reply: String
        switch ask(prompt, timeout: 900) {
        case .success(let text): reply = text
        case .failure(let failure): return .failure(failure)
        }

        var out: [String: (title: String, relevance: String)] = [:]
        for block in reply.components(separatedBy: "---") {
            var fields: [String: String] = [:]
            for line in block.components(separatedBy: "\n") {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces).uppercased()
                guard ["ID", "TITLE", "RELEVANCE"].contains(key) else { continue }
                fields[key] = String(line[line.index(after: colon)...])
                    .trimmingCharacters(in: .whitespaces)
            }
            guard let id = fields["ID"], let title = fields["TITLE"],
                  let relevance = fields["RELEVANCE"], !title.isEmpty else { continue }
            out[id] = (title, relevance)
        }
        return .success(out)
    }

    /// The next concepts these courses actually teach.
    ///
    /// Different from `synthesise`, which builds the union and is run once. This
    /// walks the same syllabi and takes what the graph has not covered yet,
    /// keeping each course's own topics and its own order — so extending the
    /// graph continues CS336 or 15-418 rather than inventing a plausible next
    /// step. The courses are the curriculum; the graph is how far through it you
    /// are.
    static func next(from courses: [(name: String, topics: [String])],
                     existing: [Concept], count: Int = 12) -> Reply<[Concept]> {
        let covered = existing.map { c in
            c.courses.isEmpty ? c.title : "\(c.title) [\(c.courses.joined(separator: "; "))]"
        }.joined(separator: "\n")
        let syllabi = courses.map { course in
            "## \(course.name)\n" + course.topics.prefix(90).joined(separator: "\n")
        }.joined(separator: "\n\n")

        let prompt = """
            \(reader)

            These are the syllabus pages of the courses this curriculum follows. \
            They are scraped, so read past the navigation noise.

            \(syllabi)

            The graph already covers:
            \(covered.isEmpty ? "(nothing yet)" : covered)

            Add the next \(count) concepts **that these courses actually teach** \
            and the graph does not have yet. Follow their syllabi: take their \
            topics, in their order, at their granularity — one concept per \
            lecture or lecture group. Do not invent topics the courses do not \
            cover, and do not skip ahead past material they teach first.

            Where a course's lecture is too coarse to be a single sitting, split \
            it, and say so in RELEVANCE. Where two courses teach the same \
            lecture, make one concept and list both.

            Output one block each, exactly this, nothing else:

            ID: kebab-case-id
            TITLE: Human readable title
            AREA: one of hardware, systems, training, architecture, theory, safety, evaluation, tooling
            REQUIRES: comma-separated ids already in the graph or proposed above, or none
            RELEVANCE: one concrete sentence for this reader. LaTeX for any maths, as $…$.
            COURSES: semicolon-separated course names whose syllabus covers it
            ---
            """
        return ask(prompt, timeout: 900).map(parse)
    }

    /// Turns one batch of a resource's sections into concepts that cover it.
    ///
    /// Different from `synthesise`, which unions six syllabi into one taste-free
    /// curriculum, and from `next`, which continues those courses. This walks a
    /// single resource the reader has chosen — a book, a course PDF, a long post
    /// — and covers *all of it, in its own order*: the point of importing the
    /// RLHF book is to come out the other side having read the RLHF book, not a
    /// judged selection of it. Depth of coverage is the model's call per
    /// section; what is not negotiable is that nothing is skipped.
    static func digest(resource: String, sections: [(title: String, text: String)],
                       existing: [Concept], proposed: [Concept]) -> Reply<[Concept]> {
        let known = (existing.map { "\($0.id) — \($0.title)" }
                     + proposed.map { "\($0.id) — \($0.title) (from this resource, earlier sections)" })
            .joined(separator: "\n")
        let material = sections.map { "### SECTION: \($0.title)\n\($0.text)" }
            .joined(separator: "\n\n")

        let prompt = """
            \(reader)

            They are working through "\(resource)" end to end, in order. Below \
            \(sections.count == 1 ? "is one section" : "are consecutive sections") \
            of it, as extracted text — read past any extraction noise.

            Already in their graph (do not repeat these ids):
            \(known.isEmpty ? "(nothing yet)" : known)

            Turn this material into concepts, covering ALL of it — every method, \
            derivation and mechanism these sections actually teach. One concept \
            is one sitting of fifteen to forty minutes. A dense section becomes \
            several concepts; a thin one becomes one; a section that only \
            restates what the graph already has becomes none, with its content \
            noted in REQUIRES of what follows. Do not summarise the resource \
            into highlights — the reader chose to learn the whole thing.

            REQUIRES must chain the resource's own reading order: a concept \
            rests on the concepts from earlier in the resource it builds on, \
            plus any graph ids it genuinely needs. That chain is what lets the \
            app walk them through the resource front to back.

            RELEVANCE names where in the resource this is taught (section or \
            chapter), then why it matters for this reader.

            Output one block per concept, exactly this format, nothing else:

            ID: kebab-case-id
            TITLE: Human readable title
            AREA: one of hardware, systems, training, architecture, theory, safety, evaluation, tooling
            REQUIRES: comma-separated ids, or none
            RELEVANCE: "\(resource)", the section, then one concrete sentence. LaTeX for any maths, as $…$.
            ---

            \(material)
            """
        return ask(prompt, timeout: 900).map { reply in
            var out = parse(reply)
            // Provenance is recorded by the app, not trusted to the model: every
            // imported concept says what it was imported from.
            for i in out.indices where !out[i].courses.contains(resource) {
                out[i].courses.append(resource)
            }
            return out
        }
    }

    // MARK: - Writing one concept

    /// The same concept, taught from nothing.
    ///
    /// Not a simpler version — a longer one. The entry is dense because it is a
    /// reference; this is the walk through it, where every term is introduced
    /// the first time it appears and every number is arrived at rather than
    /// stated. Written from the entry so the two cannot disagree about facts,
    /// and carrying the same citations so it is no less checkable for being
    /// gentler.
    static func walkthrough(_ concept: Concept, context: [Concept]) -> Reply<String> {
        let prereqs = concept.requires
            .compactMap { id in context.first { $0.id == id }?.title }
            .joined(separator: ", ")
        let prompt = """
            You are teaching one concept to a strong reader who has no background \
            in this particular area. They are a computer science PhD student — \
            they are not slow, and they will notice if you wave your hands. They \
            simply have not worked on this, and every unexplained term is a wall.

            Concept: \(concept.title)
            \(concept.relevance.isEmpty ? "" : "Why it is on their list: \(concept.relevance)")
            \(prereqs.isEmpty ? "" : "Related things they may have met: \(prereqs)")

            Here is the reference entry for it. Your job is to unfold this, not to \
            replace it or summarise it:

            \(concept.body.isEmpty ? "(none yet — write the walkthrough from scratch)" : concept.body)

            Rules:

            1. Every term is introduced the first time it is used, in the sentence \
            that uses it. "A kernel — the function you launch on the GPU — …". \
            Never use a word from this area before defining it. This is the whole \
            point; the entry failed exactly here.
            2. Keep every number, mechanism and comparison from the entry. This is \
            the same content with the steps put back in, not a gentler claim. If \
            the entry says 132 SMs and 65536 registers, so does this, and the \
            arithmetic is *shown*: where 25% occupancy comes from, step by step.
            3. Keep the source lines. Same "  └ source" format, under the claim \
            they support.
            4. Build in an order someone could follow with no prior context: what \
            problem exists → what the hardware or system does about it → what that \
            forces to be true → why anyone should care. Never forward-reference.
            5. An analogy may come *after* a mechanism to settle it. It may never \
            stand in for one. If you catch yourself writing "think of it like", \
            check that the real mechanism is already on the page.
            6. Say plainly when something is genuinely subtle rather than \
            pretending it is obvious. "This is the part that takes a while" is \
            more useful than false ease.
            7. 700–1200 words. Long is fine. Skipping a step is not.

            Structure it with ## headings that follow the argument. End with a \
            "## The one thing to remember" section of two or three sentences.

            Mathematics in LaTeX, inline as $…$ and displayed as $$…$$.
            """
        return ask(prompt, timeout: 900).flatMap { reply in
            hasHeading(reply) ? .success(reply)
                : .failure(Failure(detail: "the reply was not a walkthrough: \(reply.prefix(160))"))
        }
    }

    /// Both the entry and the walkthrough are asked for under `##` headings, so
    /// a reply with none is not one of them — it is the CLI saying something
    /// about itself (logged out, out of credit) with a zero exit status, and
    /// saving it would replace a real entry with an error message.
    static func hasHeading(_ text: String) -> Bool {
        text.components(separatedBy: "\n").contains {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("## ")
        }
    }

    struct Written {
        var body: String
        var sources: [Concept.Source]
        var questions: [Concept.Question] = []
    }

    /// The explanation, with every claim attached to something checkable.
    static func write(_ concept: Concept, context: [Concept]) -> Reply<Written> {
        let prereqs = concept.requires
            .compactMap { id in context.first { $0.id == id }?.title }
            .joined(separator: ", ")
        let prompt = """
            \(reader)

            Write the entry for: \(concept.title)
            \(concept.relevance.isEmpty ? "" : "Why it is on their list: \(concept.relevance)")
            \(prereqs.isEmpty ? "" : "They already know: \(prereqs). Build on it, do not re-explain it.")

            Rules, in order of importance:

            1. Every factual claim — a number, a mechanism, a comparison, a date, \
            a hardware detail — is followed by an indented line naming where it \
            comes from: a paper and section, official documentation, a spec sheet. \
            Format: "  └ vLLM paper §4.1 · Kwon et al. 2023".
            2. Anything you are not confident is correct and sourceable goes under \
            a final "## Not verified" heading, written as the claim plus what \
            would settle it. Do not quietly drop it and do not state it as fact. \
            An honest gap is useful; a smooth paragraph hiding one is not.
            3. No analogies as explanation. An analogy may follow a mechanism, \
            never replace it.
            3a. Mathematics in LaTeX, always: $\\eta$, not η; $L(\\theta + \\Delta) \\approx \
            L + g^\\top \\Delta + \\tfrac12 \\Delta^\\top H \\Delta$, not a line of \
            Unicode. Inline as $…$, displayed as $$…$$. The app typesets it.
            4. Roughly 250-400 words. This is fifteen minutes, not a lecture.

            Structure:

            ## What it actually is
            (the mechanism, concretely)

            ## Why it matters for your work
            (specific to LLM safety research — how it changes what they can measure, \
            train, or trust. Say plainly if the honest answer is "mostly it does not, \
            but you will hit it when...")

            ## Not verified
            (anything from rule 2, or "nothing" if everything above is sourced)

            Then, after a line containing only SOURCES:, list every source used, \
            one per line, as: Title | https://url
            Only URLs you are confident exist. A guessed URL is worse than none.

            Then, after a line containing only TEST:, write the test for this \
            entry. \(testFormat)
            """
        return ask(prompt).flatMap { reply in
            let written = parseEntry(reply)
            return hasHeading(written.body) ? .success(written)
                : .failure(Failure(detail: "the reply was not an entry: \(reply.prefix(160))"))
        }
    }

    /// The entry, its sources and its test, out of a reply.
    static func parseEntry(_ reply: String) -> Written {
        // TEST: is split off first, so a URL or a question containing the word
        // SOURCES cannot cut the reply in the wrong place.
        let afterTest = reply.components(separatedBy: "\nTEST:")
        let questions = afterTest.count > 1
            ? Concept.questions(fromMarkdown: afterTest[1]) : []
        let parts = afterTest[0].components(separatedBy: "\nSOURCES:")
        let body = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        var sources: [Concept.Source] = []
        if parts.count > 1 {
            for line in parts[1].components(separatedBy: "\n") {
                let bits = line.components(separatedBy: "|").map {
                    $0.trimmingCharacters(in: .whitespaces)
                }
                guard bits.count >= 2, bits[1].hasPrefix("http") else { continue }
                sources.append(.init(title: bits[0], url: bits[1]))
            }
        }
        return Written(body: body, sources: sources, questions: questions)
    }

    // MARK: - The test

    /// How the test is to be written. Shared by the entry prompt and by
    /// `retest`, so there is one description of the format and one place it can
    /// drift from the parser.
    ///
    /// The format is the file format: what comes back is written into the note
    /// verbatim, so a bad question can be fixed in any editor.
    static let testFormat = """
        Six questions. Four multiple-choice, then two written. Hard ones: \
        someone who has read the entry once and understood the words but not the \
        mechanism should score badly. Test what follows from what — a number \
        arrived at, a consequence, a case where the obvious answer is wrong — \
        never which word means what.

        Exact format, and nothing else after TEST::

        ### <question>
        - [ ] <wrong but tempting>
        - [x] <right>
        - [ ] <wrong but tempting>
        - [ ] <wrong but tempting>

        ### <written question>
        > <what a full-marks answer contains, including the arithmetic>

        Rules:
        - Exactly one ticked box per multiple-choice question.
        - Distractors have to be *plausible*: the answer someone gets by \
        applying the right idea in the wrong place, or by remembering the \
        headline number and not the constraint. Never filler.
        - The two written questions ask for a derivation or a judgement, not a \
        definition. Their blockquote is the mark scheme and will be shown after \
        answering, so write it to be read.
        - Mathematics in LaTeX, inline $…$, exactly as in the entry.
        - Every answer must be decidable from the entry above.
        """

    /// A fresh test for a concept that already has an entry — for when the
    /// questions are stale, or were written before this existed.
    static func retest(_ concept: Concept) -> Reply<[Concept.Question]> {
        let prompt = """
            \(reader)

            Here is an entry they have read. Write a test on it.

            # \(concept.title)

            \(concept.walkthrough.isEmpty ? concept.body : concept.walkthrough)

            \(testFormat)
            """
        return ask(prompt, timeout: 900).flatMap { reply in
            // Tolerate a preamble: the questions start at the first ###.
            let body = reply.components(separatedBy: "\nTEST:").last ?? reply
            let questions = Concept.questions(fromMarkdown: body)
            return questions.isEmpty
                ? .failure(Failure(detail: "the reply held no questions: \(reply.prefix(160))"))
                : .success(questions)
        }
    }

    /// What the written answers were worth, 0…1 each, and why.
    ///
    /// One call for both, because two calls is twice the wait for no more
    /// information. The model is told to mark against the mark scheme rather
    /// than its own opinion, which is the difference between grading and
    /// arguing.
    struct Marked {
        var score: Double
        var comment: String
    }

    static func grade(_ answers: [(question: Concept.Question, answer: String)]) -> Reply<[Marked]> {
        guard !answers.isEmpty else { return .success([]) }
        let items = answers.enumerated().map { i, pair in
            """
            ---
            Question \(i + 1): \(pair.question.prompt)
            Mark scheme: \(pair.question.expected)
            Their answer: \(pair.answer.isEmpty ? "(blank)" : pair.answer)
            """
        }.joined(separator: "\n")
        let prompt = """
            Mark these answers against their mark schemes. You are marking, not \
            teaching: the question is how much of the scheme the answer contains, \
            not whether you would have said it differently.

            \(items)

            For each question, one line, in order, exactly:

            SCORE <n> | <what was missing, or what was right, in one sentence>

            where <n> is 0, 25, 50, 75 or 100. Be strict. A blank answer is 0. \
            An answer that states the conclusion without the reasoning the scheme \
            asks for is at most 50. Full marks means the scheme is covered.
            """
        return ask(prompt, timeout: 600).map(parseMarks)
    }

    /// The marks out of a reply. Split out so it can be checked without a model
    /// call: a grader whose output stops being parsed marks every written answer
    /// as unmarked, and nothing on screen would say why.
    static func parseMarks(_ reply: String) -> [Marked] {
        var out: [Marked] = []
        for line in reply.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.uppercased().hasPrefix("SCORE") else { continue }
            let rest = String(t.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            let bits = rest.components(separatedBy: "|")
            guard let n = Double(bits[0].trimmingCharacters(in: .whitespaces)) else { continue }
            out.append(Marked(score: min(1, max(0, n / 100)),
                              comment: bits.count > 1
                                  ? bits[1].trimmingCharacters(in: .whitespaces) : ""))
        }
        return out
    }
}

extension Result where Failure == Tutor.Failure {
    /// The reason a call came back empty, or nil if it succeeded.
    var failureDetail: String? {
        if case .failure(let f) = self { return f.detail }
        return nil
    }
}
