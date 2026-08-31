# PRD: Visual AI Workflow and Prompt Designer

## Introduction / Overview

Build a **standalone, native, local-first macOS application** for visually designing structured AI prompts and multi-agent workflows as a block-based language — not as decorative flowcharts or template stitching. Users write real instructions (objectives, agent roles, tasks, constraints, outputs) inside blocks; the visual canvas expresses **how** those instructions relate (sequence, parallel, delegation, handoff, condition, review, retry, completion). The structured JSON representation is the source of truth. A dedicated **LLM compiler skill** (OpenRouter/Gemini, no deterministic fallback) converts that JSON semantically into a polished natural-language prompt, preserving every block/connection, reporting warnings, and providing a coverage map.

**Integration stance:** NOT browser-based and NOT tightly coupled to QuickAssist. Build as an independent native product that QuickAssist can later integrate with via shared JSON schema / file handoff / URL scheme (e.g., `quickassist://import?file=` or shared `~/.config/prompt-designer/`), without embedding.

**Problem solved:** Long monolithic prompts hide workflow structure (who does what, in what order, with what data, under what conditions, requiring what review). The product makes that structure explicit, verifiable, and compilable.

## Goals

- Provide a native macOS block canvas where workflows are understandable at a glance
- Support 15 block concepts with editable written instructions + structured properties
- Make connections carry workflow semantics (not just arrows)
- Make JSON the lossless source of truth (export/import round-trip identical)
- Compile via LLM skill that understands semantics, preserves boundaries, reports ambiguities, and produces prompt + warnings + coverage map
- Keep everything local-first: files on disk, no backend, no account, offline-capable except for LLM compile call
- Enable full editing experience: add/move/connect/edit/duplicate/delete/reuse patterns, validation, undo/redo, zoom/pan, preview, compare visual vs compiled
- Ship as a complete product (project management, file handling, validation feedback), not a demo

## User Stories

### US-001: Project model and local-first persistence
**Description:** As a user, I want workflows saved as local JSON files so I can work offline and own my data.
**Acceptance Criteria:**
- [ ] Workflows stored as `*.pwd.json` files in user-chosen folder (default `~/Documents/PromptDesigner/` and `~/.config/prompt-designer/workflows/`)
- [ ] File contains `version`, `metadata`, `blocks`, `connections` (see FR)
- [ ] Auto-save on edit (debounced 800ms) + explicit Save
- [ ] Recent files list
- [ ] Typecheck/lint passes

### US-002: Canvas foundation (native)
**Description:** As a user, I want a native canvas to place and organize blocks so I can design spatially.
**Acceptance Criteria:**
- [ ] SwiftUI/macOS native window (not WKWebView), min 1280x800, resizable
- [ ] Pan (drag background / two-finger), zoom (pinch / ⌘ +/−, 25–200%, reset), minimap toggle
- [ ] Grid + snap, canvas infinite with viewport culling
- [ ] Blocks are draggable NSViews/SwiftUI nodes with selection highlight
- [ ] Verify in app (screenshot)

### US-003: Block palette and block creation
**Description:** As a user, I want to add blocks from a palette so I can compose workflows quickly.
**Acceptance Criteria:**
- [ ] Palette lists 15 types: Objective, Context/Input, Main Agent, Subagent, Task, Skill, Sequence, Parallel, Condition/Decision, Delegation, Information Handoff, Review/Verification, Retry/Correction, Completion Criteria, Final Output
- [ ] Drag from palette or double-click to add at viewport center
- [ ] Each block gets unique `id` (`ultra` UUID), default title, position
- [ ] Verify in app

### US-004: Block editing (instructions + structured properties)
**Description:** As a user, I want to write instructions and set properties inside each block.
**Acceptance Criteria:**
- [ ] Inspector panel shows: title, role/instructions (multi-line), constraints, expected result, skills/context, plus type-specific fields (e.g., Agent: name/role/responsibility; Review: standards/approval required; Condition: expression)
- [ ] Markdown-lite in instructions (rendered preview)
- [ ] Changes persist to JSON and reflect on canvas label
- [ ] Verify in app

### US-005: Typed connections with semantics
**Description:** As a user, I want connections to mean something, not just look like arrows.
**Acceptance Criteria:**
- [ ] Connection types: `sequence` (after), `delegate` (delegate to agent), `handoff` (pass result as context), `parallel_branch` (fork), `review` (review source), `condition_true/false` (branch), `correction` (return for fix)
- [ ] Create via dragging from output port to input port; incompatible types show disabled state
- [ ] Edit semantics via inspector or right-click
- [ ] Execution order derived from graph, not canvas position
- [ ] Verify in app

### US-006: Visual semantics and routing
**Description:** As a user, I want to see at a glance what each connection means.
**Acceptance Criteria:**
- [ ] Each semantic has distinct arrow style/label (e.g., delegate = dashed + 👤, handoff = solid + 📦, review = eye icon, condition = diamond)
- [ ] Labels show condition text / handoff payload name
- [ ] Connections reroute with Bezier, avoid overlapping blocks
- [ ] Verify in app

### US-007: Sequence and parallel constructs
**Description:** As a user, I want to express sequential and parallel work explicitly.
**Acceptance Criteria:**
- [ ] Sequence: chain via `sequence` edges; parallel via `parallel_branch` from a Parallel block to N branches, joined at a subsequent block
- [ ] Validation warns if Parallel has <2 branches or no join
- [ ] Serial and parallel relationships compiled distinctly (see compiler)
- [ ] Verify in app

### US-008: Import / export (lossless JSON)
**Description:** As a user, I want to export and re-import without losing information.
**Acceptance Criteria:**
- [ ] Export current workflow to `*.pwd.json` (File → Export, ⌘E)
- [ ] Import via File → Open or drag-drop, round-trip byte-identical for blocks/connections/properties/positions
- [ ] Import validates version, migrates if needed
- [ ] Share via file handoff for future QuickAssist integration (`quickassist://import`)
- [ ] Verify in app

### US-009: Duplicate, delete, and reusable patterns
**Description:** As a user, I want to reuse structures to speed up design.
**Acceptance Criteria:**
- [ ] Duplicate (⌘D) clones block + internal properties, new id
- [ ] Delete (⌫) removes block and incident connections with undo
- [ ] Save selection as Pattern (template) to `~/Library/Application Support/PromptDesigner/Patterns/` and instantiate from palette
- [ ] Verify in app

### US-010: Undo / redo and history
**Description:** As a user, I want to safely experiment with undo/redo.
**Acceptance Criteria:**
- [ ] Undo (⌘Z) / Redo (⇧⌘Z) for all canvas edits (add/move/edit/connect/delete)
- [ ] History stack ≥100 steps, coalesces drag
- [ ] Verify in app

### US-011: Validation and diagnostics
**Description:** As a user, I want to know what is incomplete or contradictory before compiling.
**Acceptance Criteria:**
- [ ] Live diagnostics panel lists: disconnected blocks, missing required fields (e.g., Task without instructions, Agent without responsibility), cycles where not allowed, parallel without join, review without target, orphan conditions
- [ ] Warnings clickable → selects offending block/connection
- [ ] Blocks with issues show badge
- [ ] Verify in app

### US-012: Prompt compilation via LLM skill (OpenRouter only)
**Description:** As a user, I want to compile the visual workflow into a polished natural-language prompt via an LLM skill.
**Acceptance Criteria:**
- [ ] Compile button calls OpenRouter `POST /api/v1/chat/completions` with system skill prompt + workflow JSON (uses key from `~/.config/quickassist/config.json` or app-local `~/.config/prompt-designer/config.json`)
- [ ] Compiler preserves every block/connection, explains delegation/handoffs, sequential/parallel, conditions, review gates, completion criteria; does not invent blocks; adapts to target environment selector (Generic / Claude / OpenAI Agents / Gemini)
- [ ] Without key, shows actionable error (no local fallback per decision)
- [ ] Streaming or polling with progress
- [ ] Verify in app

### US-013: Compilation output — prompt + warnings + coverage map
**Description:** As a user, I want to see what was compiled, what was risky, and where each block went.
**Acceptance Criteria:**
- [ ] Output pane shows: (1) complete prompt (copy/save as .md/.txt), (2) warnings list (ambiguous/incomplete/contradictory, not invented), (3) coverage map (table: block id → quoted excerpt + char range)
- [ ] Clicking coverage row highlights block on canvas and scrolls prompt to excerpt
- [ ] Coverage asserts 100% of blocks with instructions are referenced
- [ ] Verify in app

### US-014: Compare visual vs compiled
**Description:** As a user, I want to verify nothing was lost.
**Acceptance Criteria:**
- [ ] Split view: canvas (read-only during compare) + prompt with coverage highlights
- [ ] Filter prompt to show only text derived from selected block(s)
- [ ] Verify in app

### US-015: Preview and inspector
**Description:** As a user, I want to inspect the workflow from multiple angles.
**Acceptance Criteria:**
- [ ] Preview mode: read-only rendered workflow outline (objective → agents → tasks → conditions → review → output) generated from JSON
- [ ] Inspector shows computed execution order (topological sort respecting semantics)
- [ ] Verify in app

### US-016: Project management
**Description:** As a user, I want to manage multiple workflows.
**Acceptance Criteria:**
- [ ] File browser sidebar (list, search, sort by modified), new/rename/duplicate project
- [ ] Window restores last open workflow on launch
- [ ] Verify in app

### US-017: Three reference scenarios as templates
**Description:** As a new user, I want starter templates for the three scenarios in the spec.
**Acceptance Criteria:**
- [ ] Templates: (1) Single task, (2) Main + subagents, (3) Multi-stage pipeline with research → review → correction
- [ ] Accessible via File → New from Template, importable as patterns
- [ ] Each validates cleanly and compiles to expected prompt
- [ ] Verify in app

### US-018: QuickAssist future integration hook
**Description:** As a QuickAssist user, I want to hand off compiled prompts.
**Acceptance Criteria:**
- [ ] Exported JSON + compiled prompt can be opened via `quickassist://open?file=` or shared file in `~/.config/prompt-designer/`
- [ ] QuickAssist can (future) read the JSON/prompt without coupling — no code dependency now
- [ ] Documented integration contract in `docs/integration.md`
- [ ] Verify via file handoff manual test

### US-019: Packaging and distribution
**Description:** As a user, I want to install and update the app locally.
**Acceptance Criteria:**
- [ ] Built as native `.app` via `xcodebuild` / SwiftPM, signed (ad-hoc or Developer ID), `build.sh` produces `PromptDesigner.app`
- [ ] Runs on macOS 13+, Apple Silicon + Intel
- [ ] No browser dependency, no server required (except LLM compile)
- [ ] Verify launch

### US-020: Example end-to-end (dogfooding)
**Description:** As a stakeholder, I want a complex workflow compiled end-to-end to prove no loss.
**Acceptance Criteria:**
- [ ] Create a workflow with ≥10 blocks, ≥2 parallel branches, ≥1 condition, ≥1 review gate, ≥1 retry loop
- [ ] Export JSON, re-import, compile, verify coverage map shows every block, warnings emitted for intentional ambiguity, prompt contains all delegation/handoff language
- [ ] Checked in as `examples/complex-workflow.pwd.json` + compiled `.md`
- [ ] Verify in app

## Functional Requirements

- FR-1: Native macOS app (SwiftUI/AppKit, not browser-embedded), local-first, standalone
- FR-2: Canvas with pan/zoom (25–200%), grid, minimap, selection, drag, viewport culling
- FR-3: 15 block types (see US-003) each with editable `instructions` + type-specific structured properties
- FR-4: Typed connections (7 semantics: sequence, delegate, handoff, parallel_branch, review, condition_true, condition_false, correction) with distinct visuals and editable semantics; execution order from graph
- FR-5: Structured JSON source of truth: `{version, metadata:{name,objective,createdAt,updatedAt}, blocks:[{id,type,title,instructions,properties:{...},position:{x,y},size?}], connections:[{id,from,to,semantics,label,condition}]}` — lossless export/import
- FR-6: File persistence: auto-save, explicit save, recent files, `*.pwd.json` in user-chosen folder + default `~/Documents/PromptDesigner/`
- FR-7: Editing: add, move, connect, edit, duplicate, delete, save as pattern, instantiate pattern
- FR-8: Undo/redo (≥100 steps, coalesced), copy/paste
- FR-9: Validation: disconnected, missing fields, cycles, parallel/condition/review/correction misconfigurations; diagnostics panel with jump-to-block
- FR-10: Import/export drag-drop + menu, versioned migration
- FR-11: LLM compiler only (OpenRouter `https://openrouter.ai/api/v1/chat/completions`, streaming if available) using dedicated skill system prompt; adapts to target env (Generic/Claude/OpenAI/Gemini); no deterministic fallback; requires API key from QuickAssist config or local config
- FR-12: Compiler must preserve all blocks/connections, boundaries, sequential/parallel, delegation/handoffs, conditions, review gates, completion criteria; must not invent; must report ambiguities
- FR-13: Compilation result: prompt (markdown), warnings[], coverageMap[] (`{blockId, excerpt, start, end}`); coverage map verifies 100% of instructional blocks
- FR-14: Preview: rendered outline + computed execution order + compare visual vs compiled with highlight filtering
- FR-15: Project management: sidebar file browser, new/rename/duplicate, restore last session
- FR-16: Templates for 3 reference scenarios
- FR-17: Packaging: `build.sh` → `PromptDesigner.app`, macOS 13+, signed, no server dependency
- FR-18: Future QuickAssist integration via file/URL handoff documented, no runtime coupling

## Non-Goals (Out of Scope for v1)

- NOT a browser-based web app (standalone native required)
- NOT tightly coupled to QuickAssist runtime (handoff only, no shared process)
- No agent execution engine / runner (design + compile only; execution is future)
- No cloud backend, accounts, collaboration, or real-time sync (local-first only)
- No automatic workflow execution or tool-calling integration
- No browser extension
- No deterministic/template compiler fallback (LLM-only per decision)
- No Windows/Linux port (macOS v1 only)

## Design Considerations

- **Visual language:** Block-based, not flowchart-only. Each block contains real writing. Connections carry semantics. Inspired by block programming (Scratch) + workflow (n8n/Langflow) but for prompt structure.
- **UX principles:** Immediate structure comprehension; answer the 11 questions from spec at a glance (objective, main agent, subagents, responsibilities, sequential/parallel, data flow, conditions, review gates, pre-completion requirements, output format).
- **Canvas:** SwiftUI `Canvas` + `Gesture` for pan/zoom; blocks as `RoundedRectangle` with type color/icon; ports on edges; Bezier connections with semantic icons; selection ring; minimap via scaled overlay.
- **Inspector:** Right pane, form per block type, live binding to model.
- **Diagnostics:** Bottom pane, filterable, badges on canvas.
- **Compile pane:** Right-bottom or sheet: prompt + warnings + coverage table.
- **Reuse inspiration:** QuickAssist patterns (single-file Swift, `build.sh`, menu bar) but as full app with SwiftPM/Xcode project, not single file.
- **Accessibility:** Keyboard navigation, VoiceOver labels, Dynamic Type.

## Technical Considerations

- **Stack:** Swift 5.9+, SwiftUI, AppKit for file dialogs/menu, `Combine`/`Observation` for state, `SwiftData` or plain JSON files for persistence (prefer plain files for portability per FR-5), `URLSession` for OpenRouter streaming, `swift-syntax` not needed. Build with `xcodebuild` or `swiftc` + `Info.plist`. Sign with `codesign`.
- **Storage:** `FileManager` to `~/Documents/PromptDesigner/` and `~/.config/prompt-designer/`; patterns in `~/Library/Application Support/PromptDesigner/Patterns/`; cache in `~/Library/Caches/`.
- **JSON schema:** Versioned (`1.0`), `Codable` structs, positions as `CGPoint` serialized. Migration function for future versions.
- **Graph:** Directed graph with semantic edges; topological sort for execution order; cycle detection (DFS) for validation.
- **Compiler skill:** System prompt file `Resources/compiler-skill.md` (~800 lines) instructing LLM to parse JSON semantically, preserve all, explain handoffs, handle parallel vs sequence, preserve conditions/review, adapt tone per target, emit JSON with `prompt`, `warnings`, `coverageMap`, then client validates coverage.
- **API:** Reuse QuickAssist key discovery: `~/.config/quickassist/config.json` `providers[openrouter].api_key` or local `~/.config/prompt-designer/config.json` `openrouter_key`. Header `Authorization: Bearer <key>`.
- **Performance:** 200 blocks/300 connections at 60fps; debounced auto-save; streaming compile avoids UI freeze.
- **Integration hook:** Document `docs/integration.md` with JSON schema, handoff paths, and `quickassist://` URL example. No import of QuickAssist code.

## Success Metrics

- A new user can create Scenario 1 (single task) and compile in <2 minutes
- Scenario 3 (multi-stage pipeline) validates cleanly and coverage map shows 100% blocks referenced in first compile
- Export → import round-trip is byte-identical for blocks/connections/properties (positions may normalize but semantically identical)
- Pan/zoom/selection remains >55fps with 100 blocks
- Compile with valid key returns prompt + warnings + coverage in <15s for 20-block workflow (network-dependent)
- App launches offline and all editing/validation/file ops work without network

## Open Questions

- Q1: Should patterns be versioned and shareable as standalone `.pwdp.json` files, or just local templates?
- Q2: Target environment adaptation granularity — should compiler support custom system prompts per provider?
- Q3: Should coverage map use character offsets vs line numbers for more stable highlighting across prompt reflows?
- Q4: For future QuickAssist integration, should handoff be file-only or also via `NSDistributedNotification` / URL scheme for live import?
- Q5: Should validation be blocking (prevent compile) or advisory (warn but allow)? Current spec: advisory with warnings.

## Implementation Phases (for Ralph)

- Phase 1: Project scaffolding + canvas + block model (US-001, US-002, US-003)
- Phase 2: Editing + typed connections (US-004, US-005, US-006, US-007)
- Phase 3: Persistence + import/export + duplicate/patterns + undo/redo (US-008, US-009, US-010)
- Phase 4: Validation + diagnostics + preview + compare (US-011, US-014, US-015)
- Phase 5: LLM compiler + warnings/coverage (US-012, US-013)
- Phase 6: Project management + templates + integration hook + packaging + dogfooding (US-016, US-017, US-018, US-019, US-020)
