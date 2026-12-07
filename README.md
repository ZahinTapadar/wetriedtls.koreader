# WeTriedTLS KOReader Plugin (`wetriedtls.koplugin`)

Read and download web novels from [wetriedtls.com](https://wetriedtls.com/) directly inside KOReader, pre-configured with *The Forgotten Curse Knight*.

## Features

- **Pre-loaded Series**: Includes *The Forgotten Curse Knight* (`the-forgotten-curse-knight`), plus **+ Add Series by URL / Slug** to add any other `wetriedtls.com/series/...` novel.
- **Continue Reading**: Remembers your last opened chapter per series and pins a **Continue Reading** shortcut at the top of the chapter list.
- **Flexible Downloads**:
  - Tap any chapter to download and open it immediately in KOReader.
  - **Download Next 20 Missing Chapters** for quick offline batches.
  - **Download All Missing Chapters** for all public chapters.
  - **Download Entire Series as EPUB with Cover**: Fetches the series thumbnail from `api.wetriedtls.com` and compiles all public chapters into `/mnt/us/documents/WeTriedTLS/<Title>.epub` with an embedded cover and table of contents (`epub_builder.lua`).
- **Gesture Support**: Registered with KOReader's Dispatcher as **WeTriedTLS**.

## Usage

1. Open KOReader's **Search** menu → **WeTriedTLS**.
2. Select **The Forgotten Curse Knight** (or add another series by URL/slug).
3. Tap **Start Reading**, **Continue Reading**, **Download Next 20 Missing Chapters**, or **Download Entire Series as EPUB with Cover**.
