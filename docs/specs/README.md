# Specifications by workstream — SpaceMatters

Each `SPEC-*.md` is a self-contained requirements document for one workstream, written before the work and kept afterwards as the record of its decisions: the status line at the top says how it ended, and the code wins wherever they disagree. The app was called MacDirStats when the first ones were written. Common format:

1. **Objective & findings covered** — the why. Codes such as J3.1 or A6 refer to early audits that were never published.
2. **Current state of the code (verified)** — what exists, cited `file:line`.
3. **Design axes & tradeoffs** — real options, with a justified recommendation.
4. **Implementation plan** — files, steps.
5. **Verification** — tests + live driving (the screenshot + coordinate-click method is established and works).
6. **Risks & assumptions (🔬)** — what remains to be proven.
7. **Effort & dependencies**.

Guiding principle (carried over from the plan): **integrity > performance > robustness > simplicity > maintainability**, long-term first.

All of them are implemented, up to what each status line leaves out.

| Spec | Workstream | Findings | Effort | Depends on |
|---|---|---|---|---|
| [SPEC-01](SPEC-01-keyboard-navigation.md) | Keyboard navigation & native list | J3.1, J4.2, J3.7 | 1–2 d | — |
| [SPEC-02](SPEC-02-invalidation-rescan.md) | Sub-tree invalidation & re-scan | B1(cure), A6, A7, J4.4, D1 | 1–2 d | — |
| [SPEC-03](SPEC-03-exact-vs-attribution.md) | Exact counting vs attribution + reconciliation | A3, A4, A10, J9 | 2–3 d | — |
| [SPEC-04](SPEC-04-fsevents-live.md) | FSEvents — live dashboard; the refresh itself is now SPEC-11's | S3, J5.2, J4.5, D1 | 1–2 d | SPEC-02 |
| [SPEC-05](SPEC-05-file-level-treemap.md) | File-level refinement **on zoom** (per-folder overview) | S5 | 2–3 d | — |
| [SPEC-06](SPEC-06-pluggable-backends.md) | Pluggable backends | S6 | ~1 d/backend | — |
| [SPEC-07](SPEC-07-distribution.md) | **Signed/notarized DMG distribution via GitHub** (v1) | J1.1–J1.5, D4 | 1–2 d | — |
| [SPEC-08](SPEC-08-accessibility.md) | Full accessibility & i18n | J10.1–J10.4, J9.5 | 1–2 d | SPEC-01 (partial) |
| [SPEC-09](SPEC-09-gpu-treemap-rendering.md) | **3D-native** GPU treemap rendering (Metal, ortho 2D projection) | perf-resize (PR #17) | 2–3 d | PR #17 (NSView seam, done) |
| [SPEC-10](SPEC-10-world-treemap.md) | Persistent **world** treemap: continuous camera, LOD, morph | perf-resize (PR #24) | 3–4 d | SPEC-09 |
| [SPEC-11](SPEC-11-incremental-refresh.md) | Incremental per-directory refresh — the living map | SPEC-02/04 follow-up | 2–3 d | SPEC-02, SPEC-04 |
| [SPEC-12](SPEC-12-auto-update.md) | Auto-updates (Sparkle 2) | J1.x, D4 | 1 d | SPEC-07 |
| [SPEC-13](SPEC-13-sunburst.md) | **Sunburst view** — polar projection of the world (same scan, no re-scan on switch) | feature request | 1–2 d | SPEC-09, SPEC-10 |
| [SPEC-14](SPEC-14-mcp-llm-analysis.md) | **LLM analysis** — token-budgeted digests, MCP server, verdicts painted back onto the map | feature request | 5–6 d (4 increments) | SPEC-09, SPEC-10, SPEC-13 (phase 3 only) |
| [SPEC-15](SPEC-15-terminal-ui.md) | **Terminal UI** — `--tui`: the app in a terminal — menu, live outline, queries, cleanup and deletion; no dependency — phase 1 | feature request | phase 1 done | — |
| [SPEC-16](SPEC-16-what-may-be-deleted.md) | **What may be deleted** — the rules every removal goes through | — | — | — |

**Order they were planned in**: SPEC-02 (unblocks SPEC-04 and closes A6/A7 cleanly) → SPEC-01 → SPEC-03 → SPEC-08 → SPEC-04 → SPEC-05/06/07 depending on product priorities.
