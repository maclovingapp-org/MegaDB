# Changelog

All notable releases of MegaDB are recorded here.

## 1.1.03 (2026-12-24)

- Important fix: some rows of CSV, JSON Lines and SQLite files could be missing or shown wrong, also in exports. Please update.
- A failed export no longer destroys the file it was replacing.
- Edits always land on the row you changed.
- MegaDB asks before you close with unsaved edits, and "Confirm before deleting" works.
- Opening JSON Lines files and sorting large CSV files is much faster.

## 1.1.02 (2026-12-23)

- Row numbers over a million are no longer cut off. The column widens to fit the last row, at any text size.

## 1.1.01 (2026-12-19)

- Saving an edited CSV changes only the rows you edited, even with a search or sort active.
- Everything else in the file stays exactly as it was, including line endings and uneven rows.
- MegaDB won't save over a CSV that another app has changed since you opened it.

## 1.1.00 (2026-12-02)

- **Off-actor SIMD CSV indexing & faster filtering:** Background indexing and search now run off-actor with ARM64 16-byte SIMD scanning and a fast ASCII byte pre-filter so scrolling multi-gigabyte CSVs stays smooth from the first frame.
- **Instant SQLite open & O(log N) deep scrolling:** Large SQLite tables open immediately with instant row estimates, keyset `_rowid_` pagination instead of slow `OFFSET` scans, 256 MB memory-mapped I/O, and true `sqlite3_interrupt` cancellation for counts, stats, and SQL queries.
- **100K-row virtual table windowing:** Very large datasets (millions of rows) automatically paginate into 100,000-row virtual windows with status-bar paging and full-range Go to Row (`⌘G`), preventing AppKit scroll precision loss and flicker.
- **Faster `.sql` dumps & non-blocking stats:** Batched `.sql` dump ingestion and sampled column statistics on tables over 200K rows (with an on-demand Compute Exact button), plus Cancel buttons for long-running queries.
- **UI & table polish:** Aligned custom table headers, subtle inset rounded zebra striping, consistent accent row selection with cell-click inspector sync, crisp light/dark toolbar capsules and search icon, resizable right inspector (`260–460 pt`), and sidebar table filtering.

## 1.0.00 (2026-12-02)

- Initial release of MegaDB for Apple silicon Macs (macOS 26+).
- Open CSV and JSONL files up to 50 GB+ immediately with sparse byte-offset indexing.
- Browse and edit SQLite and DuckDB databases, plus open Parquet, SQL dumps, JSON, and Excel (.xlsx) files.
- Built-in SQL console powered by DuckDB and SQLite with saved queries.
- Search, multi-condition filtering, Go to Row, cell/row/schema/stats inspector, and streaming export to CSV, TSV, JSON, SQL, and Parquet.
