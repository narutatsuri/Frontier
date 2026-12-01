# Frontier

A macOS app that keeps a curriculum as a dependency graph — currently ML
systems: GPUs, serving, training at scale, and the theory underneath. Each
concept says what it rests on, so the app can tell you what you are ready to
learn next: a short daily session drawn from the concepts whose prerequisites
you already know, with spaced revisits driven by test scores.

Entries, walkthroughs and tests are written by shelling out to the `claude`
CLI (`claude -p`, tools disabled); it must be installed and logged in for
those features. Everything else — the graph, the session, the reading pane
(a WKWebView with bundled KaTeX and marked) — works offline.

## Build

No Xcode needed: a Swift package (swift-tools 5.9, macOS 14+) plus a
hand-assembled app bundle.

```sh
./build.sh
```

compiles a release build, assembles and signs `Frontier.app`, installs it to
`/Applications` (replacing and quitting any running copy) and launches it.

## Data

Concepts are plain markdown files with YAML-style frontmatter, one per
concept, in

```
~/Library/Application Support/Frontier/concepts/
```

They can be read, edited or diffed in any editor. Nothing is stored in the
repo or inside the app bundle.

## Command line

Run the installed binary, `/Applications/Frontier.app/Contents/MacOS/Frontier`,
with one of:

| Flag | What it does |
| --- | --- |
| `--selftest` | Runs the self-checks against a temporary store and a scripted stand-in for `claude`; prints `ALL PASS` |
| `--status` | Summary of the graph: counts, loose ends, cycles |
| `--next` | Today's session |
| `--test <id>` | Prints a concept's stored test |
| `--render <id\|all>` | Renders a concept through the bundled KaTeX renderer and checks the maths typesets |
| `--bench` | Times the graph maths on the real store |
| `--relink [--apply]` | Lists prerequisites that point a few words wide of a real concept; `--apply` rewrites them |
| `--verify` | Checks every cited source URL and records which resolve |
| `--courses [--raw]` | Shows what each built-in course syllabus yields |
| `--page <url>` | Prints the text a web view extracts from a page |
| `--seed <file> [count]` | Builds a first graph from a scratch list of terms (calls `claude`) |
| `--grow [n]` | Adds `n` concepts (default 12) following the course syllabi (calls `claude`) |
| `--syllabus` | Synthesises a curriculum from the built-in courses (calls `claude`) |
| `--import <pdf-or-url> [--name "…"] [--plan]` | Turns a whole book, course PDF or long post into chained concepts; `--plan` only shows the sections and call count (calls `claude`) |
| `--write <id>` | Writes a concept's entry, sources and test (calls `claude`) |
| `--walk <id>` | Writes the from-scratch walkthrough (calls `claude`) |
| `--retest <id>` | Writes a fresh test for an existing entry (calls `claude`) |
| `--latexify` | Rewrites Unicode maths in titles and relevance lines as LaTeX (calls `claude`) |
| `--mark <id> known\|learning\|unread [score]` | Marks a concept, optionally with a 0–1 score |

Environment overrides, used by the self-test: `FRONTIER_ROOT` replaces
`~/Library/Application Support/Frontier`, and `FRONTIER_CLAUDE` replaces the
path to the `claude` executable.

See `CHANGELOG.md` for releases and `AGENTS.md` for how changes are made and
shipped.
