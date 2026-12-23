import MaclovingOnboarding
import SwiftUI

/// First-run onboarding pages using the shared MaclovingOnboarding template.
/// Plain, specific copy with no hype and no em dashes.
enum MegaDBOnboarding {
    @OnboardingBuilder
    static func pages() -> [OnboardingPage] {
        OnboardingPage.welcome(
            title: "Welcome to MegaDB",
            message: "Open massive CSVs, SQL dumps, SQLite, DuckDB, Parquet, JSON, and Excel files in a fast native table.",
            items: [
                OnboardingItem(
                    symbol: "bolt.horizontal.circle",
                    title: "Built for 50 GB files",
                    detail: "Sparse indexing opens huge CSV and JSONL files immediately."
                ),
                OnboardingItem(
                    symbol: "cylinder.split.1x2",
                    title: "Browse and edit databases",
                    detail: "Inspect tables, schemas, and stats across SQLite, DuckDB, and Excel."
                ),
                OnboardingItem(
                    symbol: "terminal",
                    title: "Run SQL on any file",
                    detail: "Query CSV, JSON, Parquet, SQLite, and DuckDB directly in the console."
                )
            ]
        )

        OnboardingPage.features(
            id: "workflow",
            title: "Inspect, filter, and export",
            message: "Everything stays local on your Mac.",
            symbol: OnboardingSymbol("tablecells"),
            items: [
                OnboardingItem(
                    symbol: "line.3.horizontal.decrease.circle",
                    title: "Fast search and filtering",
                    detail: "Press ⌘F to search across columns, combine filter rules, or press ⌘G to jump straight to any row."
                ),
                OnboardingItem(
                    symbol: "sidebar.right",
                    title: "Inspect full cells and stats",
                    detail: "Format JSON payloads, browse vertical row details, check table DDL, and review column summaries."
                ),
                OnboardingItem(
                    symbol: "square.and.arrow.up",
                    title: "Stream clean exports",
                    detail: "Export full tables, filtered views, or selected rows to CSV, TSV, JSON, SQL, or Parquet."
                )
            ]
        )

        OnboardingPage.done(
            title: "Ready to open data",
            message: "Drop any supported file onto the window, press ⌘O to browse, or start with the built-in sample database.",
            items: [
                OnboardingItem(
                    symbol: "questionmark.circle",
                    title: "Reopen anytime",
                    detail: "Find this guide again in Help or Settings."
                )
            ],
            finishTitle: "Open MegaDB"
        )
    }
}
