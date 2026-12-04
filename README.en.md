<p align="center">
  <img src="assets/app-icon-v1.png" width="128" height="128" alt="AgentShelf app icon">
</p>

<h1 align="center">AgentShelf</h1>

<p align="center">Edit your website in place. Hand the draft to your agent.</p>
<p align="center"><strong>0.1.10 · macOS 14+ · GPL-3.0-only</strong></p>
<p align="center"><a href="README.md">简体中文</a> · English</p>

AgentShelf is a native Mac editor for website copy. Connect a GitHub repository and branch, or open a local website folder, edit text on the page, and save a local draft. Review and write the changes back yourself, or hand them to an agent for committing and publishing. A menu bar entry and a Q&A archive are also included. The current interface is in Simplified Chinese.

**0.1.10 revision**: insert text boxes by clicking on a page, enter multiline copy, and adjust typography, position and width. Inserted text supports deletion, undo, drafts and production publication.

## Features

- **Edit on the page**: double-click visible website text, or click mapped fields in compatible templates, while preserving the original page structure; switch between editing and preview modes.
- **Two sources**: select a GitHub account, accessible repository and branch, or open a local project root or `public` folder.
- **Typography**: select system, sans-serif, serif or monospace fonts; adjust 8–200px size, color, weight and alignment for the selected text's element, with undo / redo.
- **Replace images**: click a normal page image to select a file. Private originals are deduplicated by digest; drafts hold references. Existing dimensions and layout settings remain; intrinsically sized images may change size after replacement and can be adjusted with the width control. Static PNG/JPEG/WebP only, up to 5 MiB, 8192 pixels per edge / 16 megapixels. CSS backgrounds, Canvas and inline SVG graphics need future adapters.
- **Move and resize**: drag a selected independent text block or adjust its width while retaining the original DOM and flow. Wide-screen positions fall back to the original layout on narrow screens unless a separate narrow-screen position exists. Fixed positioning, existing translation and complex transforms report a clear limitation.
- **Insert text**: click **插入文字** (Insert text) at the top left of the page, then click a content area. Enter plain text and reuse the typography, movement and width controls. Delete or undo text boxes; narrow screens use document flow by default. Insertion adds a page element; CSS depending on child order may need a project adapter.
- **Local drafts**: automatic and manual saving, before/after comparisons, and version conflict checks; saving a draft is separate from updating the source.
- **Full-screen website view**: hide sidebars and app toolbars while keeping floating edit, save and exit controls.
- **Agent CLI**: read the same drafts, inspect their sources and changes, submit copy, and check publishing status.
- **Q&A archive**: paste into the collection directory, read with optional plain-text mode, search, copy, edit, append follow-ups, and export Markdown context. The CLI also saves notes from files or standard input and supports recent GitHub commits and specific SHAs.

## Build from source

Requires macOS 14 or later and Xcode with the macOS SDK, Swift and command-line tools. This is a Swift Package Manager project; `Package.swift` requires Swift tools 5.10 or newer.

```sh
git clone https://github.com/dev-zy23/AgentShelf.git
cd AgentShelf
./scripts/build-app.sh --zip
open outputs/AgentShelf.app
```

The script builds for the current Mac's architecture and writes these artifacts to `outputs/`:

| Artifact | Purpose |
| --- | --- |
| `AgentShelf.app` | Native app, including `Contents/Helpers/agentshelf` |
| `agentshelf` | Standalone CLI for terminals, scripts and agents |
| `AgentShelf_AgentShelfWebsite.bundle` | Website resources for the standalone CLI; keep beside the CLI when moving it |
| `AgentShelf-0.1.10-macOS-<architecture>.zip` | App archive generated with `--zip` |

Local build artifacts use ad-hoc signing. The script does not perform Developer ID signing or Apple notarization.

## Use

1. Open **网站编辑** (Website editor), then choose **GitHub 仓库** (GitHub repository) or **本地文件夹** (Local folder).
2. For GitHub, connect an account and choose from its accessible repositories and branches. For a local source, select the website's project root or its `public` folder.
3. Click **开始加载** (Start loading), then select a website page after loading completes. Starting the app or switching sections only restores the previous source candidates without starting a load. Selecting a repository, branch or local folder does not open the website automatically; the right pane stays blank without a placeholder icon or message until loading starts.
4. Double-click text on an ordinary website to open the editor, or click a dashed text outline in a compatible template. Use **预览模式** (Preview mode) to view the page and **保存草稿** (Save draft) to save locally.
5. Under **下一步** (Next step), review the changes and submit them, or choose **保存并复制给 Agent** (Save and copy for agent) and paste the handoff into your agent chat.
6. Use **重新读取仓库 / 文件夹** (Reload repository / folder) for current code and resources. Drafts are preserved and conflicting baselines block submission.

Writing to GitHub creates one commit on the selected branch. Generic changes include the design manifest, runtime and managed HTML references; local saves update the same managed files. Deployment is handled by the project's existing workflow; the app reports submission and publishing status separately.

Press **⇧⌘F** for a full-screen website preview. Floating controls let you continue editing and saving. Press **Esc** or click **退出全屏** (Exit full screen) to restore the columns. If the window was already in macOS native full screen, that full-screen Space is preserved.

### Connect GitHub

AgentShelf accesses the GitHub API through [GitHub CLI](https://cli.github.com/). It can reuse an existing `gh` login, or display a device code and open GitHub's official authorization page.

If `gh` is missing, the app asks before installing it. After confirmation, it downloads the official release, verifies its SHA256 checksum, and installs it in the app's own tools directory. No administrator access or global `PATH` change is required. Credentials remain managed by `gh`; disconnecting the app does not log out of `gh`. A Git SSH key alone does not provide API authentication.

The 0.1.1 network fix is included: read-only GET requests retry at most once after a transient network or GitHub service failure within the original total deadline. Writes are never retried automatically, and generic request failures no longer suggest that authentication has expired.

### Q&A collection

1. Use the standard **⌘C** to copy an agent answer, code or website text, open **问答记录** (Q&A archive), and click **粘贴收藏** (Paste into collection) at the top of the middle directory. In the app's main collection reading interface, **⌘V** also opens a new capture panel when an editable input is not focused. Search covers titles, original text and follow-ups; the directory menu can create a blank note or import a file.
2. Selecting a note opens its reading view on the right. The original text and all follow-ups share one scrolling area. The top actions are **复制内容** (Copy content), which copies the raw original and all follow-ups without adding titles, timestamps or agent instructions, **追加内容** (Append content), and **编辑** (Edit).
3. The reading view's **更多** (More) menu contains only Markdown export, **显示纯文本原文** (Show plain-text original) and deletion. In a directory record or the reading area, the context menu's **粘贴** (Paste) submenu lets you explicitly choose **新收藏…** (New collection) or **追加到这条收藏…** (Append to this collection). Context menus also provide copy, edit and delete actions.
4. While editing, use **⌘V** or the native context menu to paste; select text and press **Delete** to remove it. With unsaved changes, the append action becomes **保存并追加…** (Save and append), saving successfully before opening the append panel.
5. In the capture panel, use native **⌘V** or **粘贴到正文末尾** (Paste at the end); pasting scrolls to the bottom of the text. Choose **保存并关闭 / 保存并继续** (Save and close / Save and continue), or **追加并关闭 / 追加并继续** (Append and close / Append and continue). Continue clears the panel for the next paste while keeping the current append destination. After an append is saved, the reading area scrolls to the new content.

The app registers no global hotkeys and does not intercept **⌘V** in other apps. Search, title and source fields and the capture body retain native **⌘C / ⌘V** text actions; the menu bar and macOS Services entries remain available. While reading, select text and press **⌘C** to copy that selection, or click blank space to clear it. Metadata, explanations and input placeholders use black text; error and success states retain their semantic colors.

Titles and source URLs can be added later. The source field is collapsed by default and optional. Saving a note does not locate its original agent chat automatically or require a conversation link. Q&A action notices occupy a fixed area below the directory search field and disappear after about four seconds without covering the text.

Reading supports a Markdown subset: headings, lists, inline styles and HTTP(S) links, and backtick or tilde code fences. Full Markdown rendering is not guaranteed. Code blocks preserve newlines and indentation and include a copy action; switch to plain text for a literal reading view. Rendering never rewrites stored text. Editing, copying and exporting continue to use the original text.

## Supported websites

Ordinary websites load `index.html` from the project root, `public`, `dist`, `build` or `out`, together with local HTML, CSS, JavaScript/ES modules, JSON, images and fonts. Double-click visible DOM text to edit plain text. Framework rerenders are matched again; missing or ambiguous targets are never guessed. Ordinary text in a rendered dropdown can also be edited.

Generic changes use `agentshelf.design.json`. Submission adds `agentshelf-runtime.js` and managed HTML references without serializing the live page over framework source. Existing schema 1 `content.json` templates retain their precise field mappings, with an optional `_agentshelf` design field. Visiting a route alone creates no change. Use **⌘Z / ⇧⌘Z** inside the editor for undo / redo.

The floating editor includes **Undo / Redo** buttons. **⌘Z / ⇧⌘Z** also work while the page or editor is focused, covering text, styles and images. Original website input fields and compatible template text areas retain their native undo behavior.

TSX, Vue single-file components, SSR and projects requiring build tools need runnable static output first. The app does not execute npm, build or server commands. Preview uses a same-origin local snapshot; external CDNs, APIs, iframes and cross-site navigation are blocked. Production CSP remains controlled by the project and is not relaxed for publication. Shadow DOM, Canvas text, cross-origin content and complex runtime structures are not guaranteed; adapters can be added later.

## Agent handoff

The app's handoff text includes the draft ID, source and bundled CLI path. You can also use the standalone CLI after building:

```sh
./outputs/agentshelf website drafts --json
./outputs/agentshelf website show DRAFT_ID --json
./outputs/agentshelf website context DRAFT_ID
./outputs/agentshelf website submit DRAFT_ID --message 'docs: update website copy' --json
./outputs/agentshelf website status DRAFT_ID --json
```

`drafts` lists pending drafts by default; `--all` includes records already written back. `show` exposes the original text and changes, while `context` creates a handoff summary. `submit` checks the base revision and preserves the draft on conflicts or uncertain results. `status` distinguishes unsubmitted changes from the publishing status of the corresponding commit. Review the source, diff and intended action before running `submit`.

Q&A and commit examples:

```sh
printf '%s\n' 'Save this Q&A text' | ./outputs/agentshelf add --stdin --title 'Q&A note'
./outputs/agentshelf list --search 'Q&A' --json
./outputs/agentshelf export RECORD_ID --output context.md
./outputs/agentshelf github list --repo OWNER/REPO --branch main --json
./outputs/agentshelf --help
```

## Data and accounts

| Data | Default location |
| --- | --- |
| Website drafts and write results | `~/Library/Application Support/AgentShelf/WebsiteDrafts/` |
| Imported website assets | `~/Library/Application Support/AgentShelf/WebsiteAssets/` |
| Q&A database | `~/Library/Application Support/AgentShelf/notes.sqlite3` |
| App-managed GitHub CLI | `~/Library/Application Support/AgentShelf/Tools/gh/bin/gh` |
| Rebuildable caches | `~/Library/Caches/AgentShelf/` |

Website drafts are isolated by source and contain the original text, current copy and base revision. They stay on this Mac; saving a draft does not modify its source. The app reads clipboard contents or text only when requested and does not monitor the clipboard automatically.

To back up data, close the app and CLI, then copy the `AgentShelf` directory under Application Support. Account bindings and other preferences use macOS UserDefaults. GitHub credentials remain managed by `gh`.

For development, `AGENTSHELF_DATA_DIRECTORY` overrides the draft and database directory, and `AGENTSHELF_CACHE_DIRECTORY` overrides the cache directory. These variables do not replace macOS preference storage.

## Scope and limits

- Content JSON: **1 MiB** maximum. Preview resources: **5 MiB** per file, up to **32 MiB / 128 resources** in total.
- Repository and branch catalog requests each have a **20-second** budget. A website read has a **60-second** total budget, followed by a **12-second** rendering budget. Progress shows actual stages and completed resources, without promising a network ETA.
- Q&A imports: **10 MiB** per input, encoded as UTF-8 text.
- A local save still needs an agent or project tool to perform Git commits and deployment. A successful GitHub commit does not by itself mean the website is live.

## Development

```sh
swift build
swift test
```

The app and CLI share their business modules: `AgentShelfCore` handles Q&A and SQLite; `AgentShelfWebsite` handles copy, drafts, local sources and preview adaptation; `AgentShelfGitHub` handles authentication, GitHub sources and publishing queries. The interface uses SwiftUI, AppKit and WKWebView.

The app icon master is [`assets/app-icon-v1.png`](assets/app-icon-v1.png). Packaging uses `scripts/make-icon.swift` to generate standard sizes and ICNS. Run relevant tests before submitting changes, and keep personal data, credentials, caches and build artifacts out of version control.

## License

The code in this project is distributed under the **GNU General Public License v3.0 only (GPL-3.0-only)**. See [LICENSE](LICENSE).

Links to GitHub use an official GitHub graphic bundled with the app, without fetching the icon online. GitHub graphics and trademarks belong to GitHub, Inc. and are not covered by this project's GPL code license. They are subject to the [GitHub Logo Policy](https://docs.github.com/en/site-policy/other-site-policies/github-logo-policy) and [official brand guidelines](https://brand.github.com/foundations/logo). See [GitHubMarkNotice.txt](Sources/AgentShelfApp/Resources/GitHubMarkNotice.txt) for the source and notice.

Copyright (C) 2026 dev-zy23.
