# Development

The public repository is `dev-zy23/AgentShelf`. The first public release is `0.1.0`. Unless the user explicitly specifies otherwise, every update increments only the patch version, including feature and interaction changes. An earlier `0.2.0` was corrected to `0.1.2`. The user explicitly assigned `0.2.0` to the new shared creative workspace on 2026-12-06; subsequent unspecified updates use `0.2.1`, `0.2.2`, and so on. Do not infer a minor or major bump from scope.

Follow `docs/architecture.md` for ordinary changes. New projects and architecture-wide redesigns use `architecture-kickoff` first. Product name, version, and Bundle ID are defined by `ProductInfo`.

Work directly on `main`. Do not create branches, tags, or GitHub Releases. Each completed small feature gets its own patch version and ordinary tested commit, then syncs to GitHub.

After each completed change, run the relevant checks and commit the tested result on `main`. Sync completed application changes to the existing GitHub repository; do not leave finished work uncommitted.

Commit subjects use English `type: summary` or `type(scope): summary`, with lowercase type/scope, an active concise summary, and no trailing period.

Do not commit user data, databases, drafts, caches, credentials, `work/`, `outputs/`, build products, private research materials, or rejected design variants. Public documentation describes the current release and its verified boundaries rather than private development history. The project is licensed under GPL-3.0; check provenance before adding third-party code or redistributable assets.

## Website handoff

Use the installed `agentshelf` CLI, the app's `Contents/Helpers/agentshelf`, or `outputs/agentshelf` during local development. Inspect `website drafts --json` and `website show ID --json`, identify the source, and review the text changes and base revision before `website submit ID --json`.

Never replace a draft's base revision with a fresh one to bypass a conflict. Use `website status ID --json` to check the corresponding publication; a GitHub commit alone is not deployment success. For a local folder, submission only saves the content file. Inspect that project's instructions and Git/deployment configuration before continuing with its commit and publishing.

Only perform remote writes when explicitly requested or through the app's submit action. Preserve pending edits and uncertain-write receipts; do not retry writes blindly.

## Open-source dependencies

Use third-party packages, code, redistributable models and assets only with explicit licenses compatible with GPL-3.0-only. Preserve required notices and record provenance. Do not treat a public download or GitHub repository as a license. System frameworks are platform requirements rather than bundled third-party packages; model weights require a separate license check from their inference engine.

## Creative Agent handoff

Read `docs/agent-interfaces.md` and `agentshelf agent list-tools --json` for the current contract. Use `agent call TOOL --file request.json --json` or the local stdio MCP (`agentshelf mcp`) to share the GUI business rules and aggregate usage accounting. Resolve projects by title search, then write by stable ID and exact object revision. Preserve idempotency keys and partial-failure receipts; read back before retrying uncertain writes. Source asset paths are for reading; return new files with `add_artifact`. Exporting a material package does not publish it.

`agent usage --json` reports local interface counts, outcomes and durations without parameters or content. Inspect a meaningful observation period before proposing removal of an unused tool. Do not delete interfaces or user data automatically from usage counts.

## Layout contracts

Use `StudioWorkspaceFrame` and `StudioAdaptiveToolbar` for creation workspaces. Keep headers at the top leading edge and allocate the remaining area to every content state, including empty/new projects. Do not rely on the default centering of an expanded frame or ViewThatFits. Verify actual header/control geometry across empty, single-media, mixed-media and resized windows; containment alone does not prove correct placement. Keep the phone preview at its fixed iPhone portrait canvas ratio and scale the complete canvas uniformly; never mount native controls with a zero scale.
