# Changelog

All releases of Frontier. Versions follow semver; each is a git tag and a GitHub release.

## 1.1.1 — 2026-12-01

- Pressing "I know this", or getting a test marked, while an entry, test or walkthrough is being written is no longer undone when the job finishes.
- When the claude CLI fails (logged out, out of credit), its error message is no longer saved as the entry, and an existing test is never wiped by a reply that came without one.
- A claude CLI that exits early or never reads its prompt can no longer crash or hang the app; the timeout now covers sending the prompt.
- Concepts with the same id — two long titles that shorten to the same id, a repeated block in a reply, a copied file — no longer crash the app; distinct concepts get a numbered id instead of being dropped.
- A concept can no longer be saved requiring itself or completing a loop of prerequisites, which hid it from every session.
- An import whose sections fail retries each failed batch once, and the final message names any sections that still failed instead of reporting success.
- Importing a PDF whose outline is not in page order no longer crashes.
- Long PDF chapters are split into model-sized pieces even when they have no blank lines.
- Concept files saved with Windows (CRLF) line endings, or with a trailing space after the closing `---`, load instead of disappearing.
- Each claude call reports its own failure reason, so one call's error is never shown for another.

## 1.1.0 — 2026-09-23

- Frontier: blank pane fixed, score-driven revisits, page tests, syllabus scraping

## 1.0.0 — 2026-08-11

- Add Frontier
- Frontier: make title-bar double-click zoom the window
- Frontier: import a whole resource — a book, a course PDF, a long post — end to end
- Frontier: graph scales to 275 concepts — cache the maths, render level-of-detail
- Frontier: tabs no longer zoom the window; imported courses get a sidebar path
- Frontier: build the window in AppKit; probes for the blank reading pane
