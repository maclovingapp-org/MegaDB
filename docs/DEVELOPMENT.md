# Working on MegaDB

## Features

- **Built for 50 GB+ CSV & JSONL files:** Sparse byte-offset indexing (`pread` checkpoints + LRU page cache) opens multi-gigabyte files immediately while keeping memory low.
- **Native database browsing & editing:** Inspect and edit SQLite and DuckDB tables, browse views and table DDL, and open Excel (`.xlsx`) worksheets and `.sql` dumps (MySQL, PostgreSQL `COPY`, SQLite) with an accompanying Raw SQL viewer.
- **Built-in SQL Console:** Query SQLite, DuckDB, Parquet, CSV, TSV, JSON, and JSONL files directly using embedded DuckDB and `libsqlite3`, and save favorite queries in the sidebar.
- **Fast search, filtering & inspection:** Press `⌘F` to search across columns, combine multi-condition filters, jump straight to any row with `⌘G`, and inspect full cell values (including pretty-printed JSON), vertical row details, schemas, and column summaries.
- **Streaming export:** Export full tables, filtered views, or selected rows to CSV, TSV, JSON, JSONL, SQL, or Parquet.
- **Private & local:** Every file and query runs strictly on your Mac. Network access is used only for MaclovingKit software updates (Sparkle) and optional problem reports.

## Requirements

- macOS 26.0 or later
- Apple silicon Mac (`arm64`)

## License & Operator

5242 Elbetee Lane, Alexandria, VA 22312, USA
