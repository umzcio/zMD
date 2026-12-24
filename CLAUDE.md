# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

zMD is a lightweight macOS markdown viewer built with SwiftUI. It provides a clean, Typora-inspired interface for viewing markdown files with tab support, an outline sidebar, and export capabilities.

**Key Features:**
- Multi-tab document management
- Real-time markdown rendering with Typora-style formatting
- Hierarchical outline sidebar for navigation
- Export to PDF, HTML, and RTF (Word-compatible)
- Native macOS integration with keyboard shortcuts

## Build Commands

### Development
```bash
# Open in Xcode
open zMD.xcodeproj

# Build and run (⌘R in Xcode)
# Or via command line:
xcodebuild -project zMD.xcodeproj -scheme zMD -configuration Debug

# Release build
xcodebuild -project zMD.xcodeproj -scheme zMD -configuration Release

# Build output location
# build/Release/zMD.app
```

### Distribution
```bash
# Create release build
xcodebuild -project zMD.xcodeproj -scheme zMD -configuration Release

# Copy to Applications
cp -r build/Release/zMD.app /Applications/
```

**Note:** First launch on unsigned builds requires right-click → Open to bypass macOS Gatekeeper.

### Release DMG

`scripts/build-dmg.sh` builds Release, renders the installer background with `scripts/render-dmg-background.swift` (720×440 points at 2×), packages with `create-dmg` (`brew install create-dmg`), then notarizes, staples the .app, re-packages, re-notarizes, and staples the DMG. The icon positions in the `create-dmg` call and the pill/arrow positions in the renderer are the same numbers used by zStats and zWhisper — change them together. The output path `build/zMD.dmg` is what `gh release create` uploads and what `UpdateManager` downloads, so keep the name.

## Architecture

### State Management Pattern

The app uses SwiftUI's `@StateObject` / `@EnvironmentObject` pattern for centralized state:

- **DocumentManager** (`DocumentManager.swift`): Central source of truth for all document state
  - Manages array of `MarkdownDocument` objects (each with UUID, URL, content)
  - Tracks `selectedDocumentId` for active tab
  - Handles file loading, tab switching, and document lifecycle
  - Injected into view hierarchy via `.environmentObject()` at app root

### View Hierarchy

```
zMDApp (App entry point)
└── ContentView (Main container)
    ├── TabBar (Tab interface + controls)
    │   └── TabItem[] (Individual tabs with context menus)
    └── HStack
        ├── OutlineView (Sidebar - conditional)
        └── HSplitView (view mode: preview / source / split)
            ├── SourceEditorView (Editable NSTextView — source/split modes)
            └── MarkdownTextView (Rendered content via NSTextView — preview/split modes)
```

### Markdown Rendering Architecture

**Two-layer rendering, one shared inline tokenizer:**
- `MarkdownParser.swift`: Single source of truth for *block*-level parsing (headings, paragraphs, lists, code blocks, tables, blockquotes, images, frontmatter).
- `InlineMarkdown.swift`: Shared *inline* tokenizer (bold/italic/code/strikethrough/links/images/math) consumed by all four rendering backends — `MarkdownParser` (HTML/PDF/RTF export), `MarkdownTextView` (preview), `ExportManager` (DOCX export), and `PrintManager` (print). This replaced four independently drifting inline-formatting implementations with a single one.
- `PreviewResources.swift` / `ImageQueue.swift`: what the preview loads and when it rebuilds for it (see "The preview asks once" below).
- `WebRenderer.swift`: formulas (KaTeX) and diagrams (Mermaid) as pictures, photographed off two hidden pages (see "Formulas and diagrams" below).
- `MarkdownTextView.swift` (NSViewRepresentable): Consumes `MarkdownParser`'s block-level `[Element]`s (and `InlineMarkdown` for inline formatting) to build NSAttributedString for NSTextView rendering. Handles headings, paragraphs, lists, code blocks (with syntax highlighting via SyntaxHighlighter), tables, blockquotes, images, frontmatter.
- `SourceEditorView.swift` (NSViewRepresentable): Editable NSTextView counterpart shown in Source and Split view modes, with its own markdown syntax highlighting for the raw source — separate from the preview/export pipeline above.

**Note:** `MarkdownView.swift` was removed as dead code. The active preview renderer is `MarkdownTextView.swift`; the active editor is `SourceEditorView.swift`.

### Formulas and diagrams

`WebRenderer` lays each one out in a hidden `WKWebView` and photographs it (`photograph(_:of:)`). `WebRendererTests` runs the real pages with stand-ins for KaTeX and Mermaid, which need no network. What to keep in mind:

- **No canvas.** WebKit does not let a page read a canvas back after HTML was drawn on it, and the labels of flowcharts, class, state and most other diagrams are HTML. That is why only sequence diagrams and a few others used to render. Turning HTML labels off (`htmlLabels: false`) is no way out: some diagrams ignore it, and `<b>` in a label shows as text.
- **The view grows, the layout does not.** A photo holds only what lies inside the view, so the view is made as large as the content. The content has a fixed width in CSS (`pageSize`), or one large diagram would change the layout of the next. The pages have no scroll bars (`overflow: hidden`): on a Mac with a mouse, and on the CI machine, those take up room and covered the edge of the photo.
- **Fonts first.** A photo is kept, so a glyph whose font had not arrived would be missing for good. The KaTeX page waits for each font once, for at most `fontPatience`.
- **Hidden pages sleep.** WebKit suspends a page that is in no window after about three seconds, timers included. `inactiveSchedulingPolicy = .none` prevents it (macOS 14 and later).
- **Transparent, and drawn for one appearance.** `isDark` is part of the key of every formula and diagram. The preview takes it from `NSApp.effectiveAppearance`, and so do code blocks and raw HTML; therefore `SettingsManager` sets `NSApp.appearance` (`preferredColorScheme` alone changes only the window), and `styleKey` contains the appearance, so that a switch rebuilds. Exports ask for dark glyphs and put white behind them. A diagram that chooses a theme of the opposite kind is given the background of that theme.

### Export System

**ExportManager** (`ExportManager.swift`) handles PDF, HTML, RTF, and DOCX exports:

1. **PDF Export**: Markdown → HTML (via MarkdownParser) → NSAttributedString → CGContext rendering with pagination
2. **HTML Export**: Markdown → HTML (via MarkdownParser) with optional CSS styling
3. **RTF Export**: Markdown → HTML → NSAttributedString → RTF data
4. **DOCX Export**: Custom XML generation with inline formatting, tables, lists, and hyperlinks

All exports ask through `ExportManager.chooseDestination` (`AlertManager.runSavePanel`, which tests replace) and write through `FileDestination`. HTML conversion routes through `MarkdownParser.shared.toHTML()` for consistent, safe output.

### Email (.eml / .msg) Viewing

`EmailMessage.swift` (Foundation-only; member of the app, the Quick Look extension, and the tests) parses RFC 5322 / MIME and renders an email to markdown that the normal pipeline displays and exports. `OutlookMessage.swift` (same membership) reads Outlook `.msg` files — an OLE2 compound file (`CompoundFile`) of MAPI property streams (`MAPIPropertySet`) — into the same `EmailMessage` model: bodies come from PR_HTML, else compressed RTF (`CompressedRTF`, LZFu per MS-OXRTFCP) which is de-encapsulated to HTML when it is `\fromhtml1` or flattened to text otherwise (`RTFDocument`). The LZFu initial dictionary was reconstructed byte-for-byte from real Outlook output — do not "correct" it from memory; the widely copied 314-byte string is wrong. Key rules:

- **Read-only.** `MarkdownDocument.kind == .email` ⇒ `isReadOnly`. `content` is a *rendering* of the file; `updateContent` refuses edits and `saveDocument` is a no-op, so the `.eml` on disk can never be overwritten with markdown. `DocumentViewModeContent` always shows the preview for read-only documents regardless of view mode.
- **Privacy.** `EmailHTMLSanitizer` is an allowlist: `HTMLTokenizer` splits the HTML into tags/text and the output is rebuilt from allowed elements and attributes only, so it cannot reference the network (AppKit's importer would fetch anything left). Only `<a href>` may carry a URL (http/https/mailto); `<img>` keeps only raster images from `data:` URLs and `cid:` parts, judged by their bytes (`ImageLimits`), not by their declared type. CSS goes through `CSSText`, a string- and comment-aware scanner: fetching functions become `none`, `@import` rules are removed, and the exact emitted text is checked again (per scalar, no `<`, no `\`). Anything it cannot judge (unterminated strings, unclosed functions) drops the CSS. Images of both kinds share a byte budget (`defaultInlineImageBudget`; Quick Look passes `maxInlineImageBytes`), and open tags are capped at `maxOpenElements`. Numeric attributes are bounded (`boundedAttributeValue`: spans 1–`maxSpan`, sizes as plain numbers or percentages) and each message's tables share a cell budget (`maxTableCells`), because WebKit allocates a grid from declared spans, one for each row group with every row its rowspans reach; the budget counts the same way. The budget is only sound because the output has no table structure a parser would infer: `Builder.placeInTable` writes every cell in an explicit row of the innermost table (closing an open cell or row, or opening the implied row, explicitly), unwraps tables and other elements placed directly in table context, and end tags never close past their scope (a table, or for ordinary elements a cell or caption). CSS `display` values outside `CSSText.allowedDisplayValues` (table types, `contents`, `inherit`, `var()`) become `block` and the `all` shorthand keeps only `initial`/`unset`/`revert`, so `div`s cannot form a table and table parts cannot dissolve into a neighbour. `restrictingDisplay` treats a declaration as starting at the beginning or after `{`, `;` or `}`, and drops a stylesheet whose display value runs into `{`; a `style` attribute with braces or `@` is dropped. Quotes in text are escaped too. Do not go back to regex removal: the old denylist had many bypasses. The preview also skips remote images for email documents (`MarkdownTextView.allowsRemoteContent`).
- **Body is one block.** `markdownRepresentation` puts `RawHTMLMarker.toEndOfDocument` before the body, and `MarkdownParser` makes everything after that line a single HTML block. Tag balancing must never decide where an email body ends: a stray `</div>` used to let the rest of the body be parsed as markdown.
- **Limits.** MIME nesting stops at `MIMEEntity.maxNestingDepth` (deeper parts become opaque leaves), and part bodies are slices of the original buffer. `CompoundFile` rejects a FAT count larger than the file, stops any chain that revisits a sector, gives every directory entry one parent, walks only as many sectors as a stream's size needs, and charges every byte walked to `readBudget`. A multipart boundary with CR/LF or over `maxBoundaryLength` is not used (the entity stays a leaf). Compressed RTF stops at `CompressedRTF.maxDecompressedBytes` (and 8× the payload) whatever `rawSize` says, and `RTFDocument` tracks at most `maxGroupDepth` groups and renders at most `maxRenderedBytes`. Quick Look cuts email markdown at `QuickLookHTML.maxRenderedMarkdownBytes`.
- Add new email extensions to `DocumentManager.emailExtensions`; every entry point (open panel, drag-drop, Finder open, folder sidebar, Quick Look's `QLSupportedContentTypes`) keys off it or the matching UTI (`com.apple.mail.email`).
- `.msg` limits: embedded-message attachments (`PR_ATTACH_METHOD` 5) are listed but not rendered; Bcc is dropped; the Quick Look path reads the whole file (a compound file cannot be truncated). Folder content search skips both email kinds.

### Security Invariants

Each of these closed a Claude Security finding (November–December 2026) and has a regression test in `SecurityFindingTests`, `SecurityFindingRound3Tests`, `EmailSecurityTests` / `EmailSecurityRound3Tests`, `ComponentSecurityTests`, `InputLimitTests`, `FileDestinationTests`, `ImageLimitTests`, `PreviewLoadingTests` / `ImageQueueTests` or `UpdateInstallerTests`:

- **Escaping is per scalar.** Never call `replacingOccurrences(of:with:)` without `options:`. The default search compares grapheme clusters, so a `"` followed by a combining mark is not replaced. Use `.literal`. `testNoSourceFileUsesOptionlessReplacingOccurrences` fails the build on a new one. `sanitizeURLScheme` finds the scheme colon per scalar for the same reason.
- **JavaScript gets data, not code.** `WebRenderer` passes document text as `javaScriptStringLiteral` (JSON). Do not hand-escape text into a JS string or template literal.
- **Link clicks always return `true`.** In `textView(_:clickedOnLink:at:)`, returning `false` means "not handled", and AppKit then opens the URL with NSWorkspace. `PreviewLinkPolicy` decides what a click does: http/https/mailto go to the browser, in-folder `.md` opens as a tab, and everything else does nothing.
- **Updates must be notarized zMD releases.** `UpdateManager.verifySignature` checks `updateRequirement`: Apple anchor, Developer ID, team `5JJ6G6A84S`, identifier `com.zmd.app`, notarized. `verifyBundleIdentity` reads the downloaded bundle's own identifier and version. Release builds pass. Development builds fail by design, so auto-update cannot be tested from Xcode. If the bundle ID or team ever changes, this requirement changes with it.
- **Export HTML is generated, never rewritten.** `ExportManager.exportHTML` decides math and images while `MarkdownParser.toHTML` writes the HTML (`MarkdownParser.HTMLRendering`): math is exactly the parser's `.math` tokens and `.displayMath` blocks, rendered to `<img>` or escaped LaTeX; for the attributed-string importer (PDF, RTF) scripts are left out, remote images dropped and local ones resolved. Never add a regex pass over the markdown before parsing or over the finished HTML: such passes deleted the email html-to-end marker, ended a math `<script>` early, and turned attribute text into live attributes. DOCX writes frontmatter and raw HTML blocks (the email body) as plain text runs, never through the inline tokenizer.
- **Escapes agree.** `$` and `=` are escapable in `InlineMarkdown` because they are delimiters there, and the preview's inline math comes from `.math` tokens, not a regex over rendered text. `escapeMarkdownInline` puts U+2060 before an inserted backslash when the previous scalar would fuse with it (Prepend), so every escape is its own `Character`.
- **The updater installs what it verified, and nothing else of the image.** `UpdateInstaller` writes the bundle anew in a fresh private folder: names, contents and link targets come from the DMG; permissions (0755 throughout), flags, ACLs and attributes never do. The `.app` must be a real directory (not a symlink) of bounded size. The staged copy is verified again and then exchanged with the installed app in one step (`RENAME_SWAP`), so there is a complete app at every moment. Attributes are not copied, so a release must not contain code whose signature lives in extended attributes (signed scripts).
- **`hdiutil` is not trusted to finish.** Its output is read while it runs, and both output and time are limited; an image with a long licence used to fill the pipe and hang the update sheet. Whatever happened, everything attached for our image path is detached, and the sheet ends at a stage with a working button.
- **One image resolver.** `MarkdownParser.resolveLocalImage` is the only path → file rule. The preview, raw HTML blocks (`PreviewHTMLBlock`), PDF/RTF (`attributedStringImageSource`) and DOCX all use it, so an export can never embed a file the preview did not show. Frontmatter values export as plain text.
- **Raw HTML in the preview is sanitized.** A markdown HTML block reaches AppKit's importer only through `PreviewHTMLBlock.prepare`: `EmailHTMLSanitizer`, with checked local images read and inlined as `data:`. All blocks of one build share one `ImageBudget`; past it, images show as placeholders. The importer runs synchronously on the main thread and would otherwise fetch remote, `file:` and device URLs. Email bodies are already sanitizer output and go to the importer unchanged; never post-process them. The importer ignores the size an `<img>` asks for, so `ImportedPictures` sets it on the imported attachments and only reads the HTML.
- **Only regular files.** Every open and read of a user's file goes through `RegularFile`: a non-blocking open, the type checked on the descriptor, and the bytes read from that same descriptor, up to a limit. A FIFO named `*.md` blocked `open(2)` forever, and a check by path can be raced. This includes `FileWatcher` and Quick Look.
- **One way to write.** Every write to a path the user or a document names goes through `FileDestination`: the finished file takes the place of the directory entry, and a symbolic link is replaced, never followed. An open document remembers the file its path led to when it was loaded; if the path leads elsewhere later, a save asks and names the real target, and auto-save writes nothing.
- **Every image passes `DocumentImage`.** It reads only headers and refuses any frame, page or embedded SVG picture past `ImageLimits` before something decodes it: a few KB can declare gigapixels. Preview, exports and downloads share it, and the sanitizer uses `ImageLimits` directly. Do not call `NSImage(contentsOf:)` or `NSImage(data:)` on anything from a document.
- **The preview asks once.** `PreviewResources` lives as long as a document is shown and remembers the outcome of every download, diagram, expression and local file, failures included. The caches behind it (`ImageQueue`) evict, so a missing cache entry must never start work: documents with more images or math than the caches hold used to reload and rebuild for ever. `ImageQueue` does one job per key however many ask, and drops jobs nobody wants. An arrival re-renders only the elements that waited for it (`RenderedElement.uses`), and `RebuildPacer` spaces the rebuilds by what they cost. Never clear `elementCache` because something arrived.
- **Downloads are bounded.** `BoundedFetcher` limits size after decompression, total time and concurrency. Remote images and the update check use it; `ReleaseInfo` parses the response off the main thread and cuts release notes before any clean-up.
- **Document numbers do not overflow.** An ordered-list number has at most nine digits (`MarkdownParser.maxListNumber`); a longer one is text. Counting goes through `listNumber(after:start:)`, which saturates. `FuzzyMatcher` compares and indexes the original characters, never offsets from a `lowercased()` copy.
- **No quadratic parsing.** HTML-block balance uses the incremental `HTMLBalanceScanner`. The inline tokenizer's bracket searches are memoized (`ForwardFinder`), and a failed closer search is remembered per delimiter (`DelimiterMemo`). The editor's link regex excludes its own openers and newlines. Syntax highlighting skips lines over `SyntaxHighlighter.maxHighlightedLineLength`. Quick Look rewrites display-math carriers in one forward pass and falls back to plain source past `maxPostProcessedHTMLBytes`.
- **Bounded rendering.** Tables past `TableLimits` (in `MarkdownParser.swift`) become plain rows in every grid renderer: the preview, DOCX, and the HTML that PDF/RTF import. KaTeX runs with `maxSize`/`maxExpand`, and `RenderBounds` caps the pictures of formulas and diagrams (a larger diagram is scaled down) and decoded bitmaps. Every image cached by `ImageQueue` carries `RenderBounds.byteCost`, so the byte limits evict, and `PreviewResources.maxBytes` caps what one document keeps. Each `WebRenderer` request has an id the page echoes; a result for any other id is dropped, and the completion slot is cleared before the completion runs.

### Quick Look Extension

`zMDQuickLook/` is a separate app-extension target (`zMDQuickLook.appex`, bundle id `com.zmd.app.QuickLook`) embedded in `zMD.app/Contents/PlugIns`. It previews `net.daringfireball.markdown` files in Finder (Space) as HTML.

- `PreviewProvider.swift`: `QLPreviewProvider` principal class (data-based preview). Reads ≤2 MB, decodes, calls `MarkdownParser.shared.toHTML`, post-processes, returns `QLPreviewReply` HTML.
- `QuickLookHTML.swift`: pure Foundation helpers — bounded read, decoding (UTF-8 → BOM UTF-16 → CP1252), and `makeOfflineSafe` (strips `<script>`/`<link>`, keeps display-math source visible, injects CSP + dark-mode CSS). Also compiled into `zMDTests` (`QuickLookHTMLTests.swift`).
- Shared with the app by target membership (not copies): `MarkdownParser.swift`, `InlineMarkdown.swift`, `SharedConstants.swift` (the `CDN` enum), `EmailMessage.swift`, `OutlookMessage.swift`, `RegularFile.swift`, `ImageLimits.swift`. Anything `MarkdownParser`/`InlineMarkdown` reference must stay Foundation-only and live in a file that is a member of both targets, or the extension stops compiling.
- The extension **is sandboxed** (`zMDQuickLook.entitlements`; required for app extensions) even though the app is not. No network, and it can only read the previewed file — so Mermaid/KaTeX render as source text and relative images do not load.
- `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` are set on the extension target too — bump them together with the app's.
- Building registers the appex with PlugInKit via LaunchServices. To clean up a dev build: `pluginkit -r <path to .appex>`; list with `pluginkit -m -A -D -v -i com.zmd.app.QuickLook`.

### Menu Commands & Shortcuts

Defined in `zMDApp.swift` using SwiftUI's `.commands` modifier:

- File menu: Open (⌘O)
- Export submenu: PDF, HTML (with/without styles), Word/RTF
- Tab menu: Close Tab (⌘W; closes the window on the welcome screen), Next (⌃Tab), Previous (⌃⇧Tab)
- File → Close Window (⇧⌘W), File → Close, and the red close button all go through `WindowCloseDelegate.windowShouldClose`: unsaved-changes prompts for every tab, close all tabs, then the window is *hidden* (`orderOut`) rather than destroyed, so the Dock icon (`applicationShouldHandleReopen`), ⌘N, or opening a file can bring the same window back. Never veto the close again (GitHub issue #5).
- Right-click context menu: Close Tab, Close Other Tabs

## File Organization

```
zMD/
├── zMDApp.swift           # App entry point, menu commands, keyboard shortcuts
├── ContentView.swift      # Main view container and layout
├── DocumentManager.swift    # Document state management (@ObservableObject)
├── MarkdownTextView.swift   # NSTextView-based markdown renderer (active)
├── MarkdownParser.swift     # Shared markdown parser for exports
├── TabBar.swift             # Tab bar UI and tab items
├── OutlineView.swift        # Hierarchical outline sidebar (cached headings)
├── ExportManager.swift      # PDF/HTML/RTF/DOCX export functionality
├── SyntaxHighlighter.swift  # Code block syntax highlighting
├── AlertManager.swift       # Centralized alert/error management
├── FileWatcher.swift        # File change monitoring
├── RegularFile.swift        # The only way to open or read a user's file
├── FileDestination.swift    # The only way to write to a path the user chose
├── ImageLimits.swift        # Header-only image checks (also in Quick Look)
├── DocumentImage.swift      # An image file that passed them, for preview and exports
├── PreviewResources.swift   # What the shown document loaded; when to rebuild for it
├── ImageQueue.swift         # Downloads, diagrams and math: one job per key
├── WebRenderer.swift        # KaTeX and Mermaid: formulas and diagrams as pictures
├── BoundedFetcher.swift     # Downloads with size, time and concurrency limits
├── ReleaseInfo.swift        # Parses the GitHub release for the update check
├── UpdateInstaller.swift    # Disk image → verified copy → /Applications
├── QuickOpenView.swift      # Quick open dialog
├── Assets.xcassets/         # App icon and resources
└── zMD.entitlements         # Sandbox disabled; see Sandboxing Considerations below
```

## Development Notes

### Adding New Markdown Elements

To add support for new markdown syntax:

1. Add rendering logic in `MarkdownTextView.swift`'s `buildAttributedString()` method
2. Add a new case to `MarkdownParser.Element` enum in `MarkdownParser.swift`
3. Add parsing logic in `MarkdownParser.parse()` and HTML conversion in `elementToHTML()`
4. This ensures rendering and export stay in sync

### Working with Document State

Always access/modify documents through `DocumentManager` methods, never manipulate `openDocuments` array directly:
- Use `loadDocument(from:)` to open files
- Use `closeDocument(_:)` to close tabs
- Use `selectedDocumentId` binding for active document

### Sandboxing Considerations

The app currently ships **un-sandboxed** (direct `.dmg` distribution, not Mac App Store). See `zMD.entitlements` — `com.apple.security.app-sandbox` is `false`. The `com.apple.security.files.user-selected.read-write` and `com.apple.security.network.client` keys are present but inert outside the sandbox.

- `UpdateManager` writes the new .app bundle to `/Applications` directly — this only works outside the sandbox.
- The security-scoped bookmark calls (`startAccessingSecurityScopedResource`, `.withSecurityScope` bookmark data) are still present in DocumentManager/FolderManager but are no-ops at runtime in the un-sandboxed configuration. They stay in place so a future sandbox re-enable is a smaller change.
- If you ever set `app-sandbox=true`, re-test: save, rename, move, Open Recent, folder sidebar restore, drag-drop of .md files onto the window, and the auto-updater (which will break — sandbox cannot write `/Applications` or invoke `hdiutil`).

### Known Limitations

- Quick Look previews (sandboxed, no network): Mermaid/KaTeX show as source text; relative and remote images do not load
- Email viewing: remote images are blocked with no "load remote content" action yet; attachments are listed but cannot be saved; nested `.msg` attachments are not rendered
- RTF export leaves out pictures and formulas: AppKit writes no attachments to plain RTF
- Raw HTML blocks in markdown are sanitized like email: remote images, scripts, forms and non-web links (e.g. `<a href="other.md">`) inside raw HTML do not render or click; local images do
- Very long code lines (over 2,000 characters) and very large tables (over 64 columns or 20,000 cells) render plain
- Images/diagrams are sized once at build time, so one wider than a very narrow pane still overflows (text reflows; attachments don't)
- Text selection implementation is incomplete (partially works)
- Table rendering may overflow on very wide tables
- Markdown parser is simplified (doesn't support all CommonMark features)
- Images over 8,194 pixels on a side or about 33.5 megapixels show as a placeholder and are left out of exports; remote images also fail past 50 MB or 60 seconds
- A document with more than 256 MB of remote images, diagrams or math (each counted separately) shows placeholders or source for the rest
- Files over 256 MB are not opened
