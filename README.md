<p align="center">
  <a href="https://macloving.app/apps/megadb"><img src="docs/icon.png" width="128" height="128" alt="MegaDB app icon"></a>
</p>

<h1 align="center">MegaDB for Mac</h1>

<p align="center"><strong>Open 50 GB CSVs, SQL dumps, SQLite, DuckDB, Parquet, JSON, and Excel files in a fast native table.</strong></p>

<p align="center">
  <img alt="macOS: 26+" src="https://img.shields.io/badge/macOS-26%2B-1f6feb">
  <img alt="Mac: Apple silicon" src="https://img.shields.io/badge/Mac-Apple%20silicon-444">
  <img alt="License: GPL-3.0" src="https://img.shields.io/badge/License-GPL--3.0-2ea043">
  <img alt="Price: Free" src="https://img.shields.io/badge/Price-Free-8957e5">
</p>

<p align="center">
  <a href="https://macloving.app/download/megadb"><strong>Download</strong></a> ·
  <a href="https://macloving.app/apps/megadb">Website</a> ·
  <a href="#features">Features</a> ·
  <a href="#questions">Questions</a> ·
  <a href="https://macloving.app/support">Support</a>
</p>

Native Mac table viewer, editor, and SQL explorer for massive CSV, SQLite, DuckDB, Parquet, JSON, and Excel files.

<!-- screenshot: docs/screenshot-light.png and docs/screenshot-dark.png go here once they exist -->

## What it does

MegaDB is a native Mac table viewer, editor, and SQL explorer built for massive CSV and database files. Sparse byte-offset indexing opens multi-gigabyte files immediately with low memory, while embedded DuckDB and SQLite let you query, inspect, filter, and export everything locally on your Mac.

Use it to:

- Open 50 GB CSV and JSONL files immediately with sparse byte-offset indexing and bounded memory.
- Browse tables, views, schemas, and worksheets across SQLite, DuckDB, Parquet, SQL dumps, and Excel.
- Run SQL queries directly on CSV, JSON, Parquet, SQLite, and DuckDB files and save reusable queries.
- Search across columns, combine filter conditions, sort columns, and jump directly to any row.
- Inspect pretty-printed JSON cells, full rows, table DDL, and column statistics.
- Edit cells inline in SQLite, DuckDB, and CSV, and stream exports to CSV, TSV, JSON, JSONL, SQL, or Parquet.

## Features

- **Built for 50 GB CSV & JSONL files:** Sparse byte-offset indexing opens huge delimited and JSON Lines files immediately with bounded memory.
- **SQLite, DuckDB, Parquet, SQL dumps & Excel:** Browse tables, views, schemas, and worksheets across common local database and spreadsheet formats.
- **Run SQL on any file:** Query CSV, JSON, Parquet, SQLite, and DuckDB directly from the built-in SQL console and save reusable queries.
- **Search, filter, sort & jump to any row:** Search across columns with ⌘F, combine filter conditions, sort columns, and jump to any row with ⌘G.
- **Cell, row, schema & stats inspector:** Pretty-print JSON cells, browse full rows vertically, inspect table DDL, and review column summaries.
- **Inline editing & streaming exports:** Edit cells in SQLite, DuckDB, and CSV, and stream exports to CSV, TSV, JSON, JSONL, SQL, or Parquet.

## Install

1. [Download MegaDB](https://macloving.app/download/megadb) from macloving.app.
2. Open the disk image and drag MegaDB to Applications.
3. Open it. MegaDB checks macloving.app for updates and installs them when you agree.

The download is signed and notarized by Apple. It's free, with no Macloving account.

## Requirements

- macOS 26 or later
- A Mac with Apple silicon

## Privacy

- **Network:** Network access is used only by MaclovingKit for Sparkle update checks and user-submitted problem reports.
- **Your data:** All files, indexes, and SQL queries stay locally on your Mac.
- **AI:** None

Read the full [privacy policy](https://macloving.app/privacy).

## Build from source

You need Xcode 27 or later.

```bash
git clone https://github.com/maclovingapp-org/MegaDB.git
cd MegaDB
open MegaDB.xcodeproj
```

Pick the **MegaDB** scheme, choose your own team under Signing & Capabilities, and press Run.

[docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) explains how the code is laid out and tested.

## Help and contributing

- Found a bug or have an idea? [Open an issue](https://github.com/maclovingapp-org/MegaDB/issues).
- Want to send a change? Read [CONTRIBUTING.md](CONTRIBUTING.md) first.
- Found a security problem? Please report it privately. [SECURITY.md](SECURITY.md) explains how.

## More free Mac apps from Macloving

- [Linkhound](https://github.com/maclovingapp-org/Linkhound): Crawl your website the way a search engine does and find broken links, redirects and weak pages.
- [PeekPack](https://github.com/maclovingapp-org/PeekPack): Press space in Finder and see code in colour, Markdown as a page, data as a tree and what is inside an archive.
- [RepliClaude](https://macloving.app/apps/repliclaude): Run several Claude Desktop environments side by side.

See [all apps](https://macloving.app/apps).

## License

MegaDB is released under the [GPL-3.0 license](LICENSE). Third-party parts keep their own licenses.

The Macloving and MegaDB names, logos and icons are not covered by that license. Please use your own if you publish a changed version.

© 2026 Macloving, a Space Cherries LLC product.
