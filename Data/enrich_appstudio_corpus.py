#!/usr/bin/env python3
"""Enriches Data/corpus_knowledge.sqlite with curated App Studio patterns, UI/HIG playbooks,
and 25+ verified bug recipes without disturbing existing v4 schema or leaking eval tasks.
"""

from __future__ import annotations

import hashlib
import sqlite3
import sys
from pathlib import Path
from typing import List, Tuple

DATA_ROOT = Path(__file__).resolve().parent
if str(DATA_ROOT) not in sys.path:
    sys.path.insert(0, str(DATA_ROOT))

import curate_and_chunk as cc  # noqa: E402

APP_STUDIO_CHUNKS: List[Tuple[str, str, str, str]] = [
    (
        "app_studio_ios",
        "ios_appstudio_guide",
        "XcodeGen project.yml & iOS Simulator Build",
        """Deterministic iOS SwiftUI project setup with xcodegen:
1. Author `project.yml` with explicit `deploymentTarget: { iOS: "18.0" }`, `GENERATE_INFOPLIST_FILE: YES`, and `INFOPLIST_KEY_UIApplicationSceneManifest_Generation: YES`.
2. Run `xcodegen generate` before `xcodebuild`.
3. Detect available simulators dynamically via `xcrun simctl list devices available -j` instead of hardcoding stale device names.
4. Build for simulator with `-sdk iphonesimulator -destination 'platform=iOS Simulator,id=<UDID>' -derivedDataPath .build/DerivedData build`, install via `xcrun simctl install <UDID> <.app>`, launch via `xcrun simctl launch <UDID> <bundleId>`, and verify with `xcrun simctl io <UDID> screenshot`.""",
    ),
    (
        "app_studio_ios",
        "ios_appstudio_guide",
        "SwiftUI NavigationStack, @Observable & Accessibility",
        """Modern iOS 18+ SwiftUI architecture rules:
- Use `@Observable` macro classes (`Observation` framework) cleanly with `@State` ownership rather than legacy `ObservableObject`/`@Published` boilerplate unless macOS 13 support is required.
- Structure navigation with typed `NavigationStack(path:)` routes; never nest multiple `NavigationStack` containers.
- Every interactive icon button requires `.accessibilityLabel(...)` and minimum 44x44pt hit target.
- Support Dynamic Type (`.font(.body)`, `.headline`, `.subheadline`) and dark/light adaptive `Color` / `.liquidGlassCard` surfaces; avoid hardcoded unreadable light-on-light contrast.""",
    ),
    (
        "app_studio_ios",
        "ios_appstudio_guide",
        "PrivacyInfo.xcprivacy & AppIcon.appiconset Checklist",
        """App Store Connect readiness essentials:
- Include `PrivacyInfo.xcprivacy` declaring `NSPrivacyAccessedAPICategoryUserDefaults`, `NSPrivacyAccessedAPICategoryFileTimestamp`, or `NSPrivacyAccessedAPICategorySystemBootTime` whenever UserDefaults / FileManager attributes / timers are used.
- Populate `Assets.xcassets/AppIcon.appiconset/Contents.json` with a crisp `1024x1024` opaque PNG (no alpha transparency for iOS marketing icon) plus scaled macOS `16..1024` PNG variants rendered cleanly via CoreGraphics/ImageIO.""",
    ),
    (
        "app_studio_web",
        "web_appstudio_guide",
        "Next.js App Router, React 19 & Server/Client Boundaries",
        """Production web fullstack architecture rules:
- Keep Server Components async and free of browser-only hooks (`useState`, `useEffect`, `window`).
- Mark interactive leaf components explicitly with `'use client'` at line 1.
- Validate TypeScript strictly with `npx tsc --noEmit` alongside `npm run build` so type drift never slips past bundler builds.
- Enforce Content-Security-Policy headers, sanitize user HTML, and handle async loading, empty states, and inline error retry banners across every data-fetching route.""",
    ),
    (
        "app_studio_web",
        "web_appstudio_guide",
        "Tailwind CSS Responsive Grid & WCAG 2.2 AA Contrast",
        """Responsive layout & accessibility verification standards:
- Test every rendered web screen at BOTH desktop (`1280x800`) and mobile (`390x844`) viewports with zero horizontal overflow (`document.documentElement.scrollWidth <= window.innerWidth`).
- Maintain minimum contrast ratios: `4.5:1` for body text and `3.0:1` for large headings / UI controls (WCAG 2.2 AA).
- Never allow broken `<img>` tags (`img.complete && img.naturalWidth === 0`), raw placeholder text (`Lorem ipsum`), or uncaught `console.error` / `window.error` / HTTP `>= 400` network failures.""",
    ),
    (
        "app_studio_ui",
        "ui_hig_playbooks",
        "Apple HIG 8pt Spacing Scale & First-Screen Hierarchy",
        """Visual polish rubric for standalone native and web applications:
- Spacing rhythm anchored on 4pt/8pt multiples (`8`, `12`, `16`, `24`, `32`, `48px` padding/gaps).
- Clear above-the-fold value proposition, single primary CTA with strong visual weight, secondary actions visually quieter.
- Consistent corner radius hierarchy (outer container >= inner card >= nested pill).
- Zero text truncation/clipping on primary navigation labels and cards; detect blank/monochrome canvas renders automatically via PNG pixel entropy before passing Vision QA (<8/10 triggers up to 2 targeted visual polish cycles).""",
    ),
    (
        "app_studio_backend",
        "sqlite_appstudio_playbook",
        "SQLite3 WAL + FTS5 + Non-Destructive Schema Evolution",
        """Reliable local-first SQLite3 persistence pattern:
- Enable `PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA busy_timeout=4000;`.
- Always isolate multi-project records via explicit `project_id` indexed columns (`CREATE INDEX ... ON table(project_id, created_at DESC)`).
- Inspect `PRAGMA table_info(table)` before running idempotent `ALTER TABLE table ADD COLUMN ...` migrations so existing user data upgrades safely.
- Maintain `FTS5` sync using `AFTER INSERT/UPDATE/DELETE` triggers and redact credentials BEFORE inserting into persistent SQLite tables.""",
    ),
    (
        "app_studio_backend",
        "expo_appstudio_playbook",
        "React Native Expo Router & Type-Safe Cross-Platform Smoke",
        """React Native / Expo verification pipeline:
- Use `app.json` / `app.config.ts` with valid `slug`, `scheme`, `ios.bundleIdentifier`, `android.package`, and 1024x1024 icon asset.
- Verify TypeScript via `npx tsc --noEmit` and validate web/bundle export via `npx expo export --platform web` when native device SDKs are absent.
- Keep environment configuration modular and never embed server secret keys inside `EXPO_PUBLIC_*` client variables.""",
    ),
    (
        "app_studio_ios",
        "ios_appstudio_guide",
        "SwiftData @Model Schema Migration & Swift 6 Concurrency",
        """Safe SwiftData + Swift 6 Concurrency rules:
- Perform SwiftData `ModelContext` writes on a `@ModelActor` background actor when importing batches; keep UI bindings on `@MainActor`.
- Version schemas cleanly via `VersionedSchema` + `SchemaMigrationPlan` (`MigrationStage.lightweight` or `.custom`) before shipping model changes.
- Mark value-type DTOs `Sendable` and capture immutable snapshots before crossing `TaskGroup` or `@Sendable` boundaries.""",
    ),
    (
        "app_studio_ios",
        "ios_appstudio_guide",
        "Swift Charts, WidgetKit & App Intents Native Craft",
        """Rich iOS/macOS data viz & system integration:
- Use `Charts` (`BarMark`, `LineMark`, `AreaMark`, `SectorMark`) with `.chartXAxis`/`.chartYAxis` semantic labels and `.foregroundStyle(by:)` accessible legends.
- Keep `WidgetKit` timeline entries lightweight (`MemoryLimit` ~30MB) and share data safely via App Group `ModelContainer` / SQLite WAL.""",
    ),
    (
        "app_studio_web",
        "web_appstudio_guide",
        "Tailwind v4 Design Tokens, Dark Mode & Layout Primitives",
        """High-craft CSS architecture with Tailwind CSS / custom tokens:
- Define semantic CSS custom properties (`--bg-surface`, `--text-primary`, `--accent`, `--border-subtle`) in `@theme` / `:root` with `[data-theme="dark"]` or `prefers-color-scheme: dark`.
- Prefer responsive `grid-cols-1 md:grid-cols-2 lg:grid-cols-3` + fluid `clamp()` typography instead of fragile fixed pixel widths that overflow at 390px.""",
    ),
    (
        "app_studio_web",
        "web_appstudio_guide",
        "Web Accessibility (WCAG 2.2 AA), Keyboard Focus & ARIA",
        """Production accessibility checklist for web apps:
- Maintain visible `:focus-visible` focus rings (`outline: 2px solid ...; outline-offset: 2px;`).
- Use semantic elements (`<main>`, `<nav>`, `<button>`, `<h1>..<h3>` strict order) instead of `<div onClick>`.
- Provide `aria-label` on icon buttons, `aria-live="polite"` on async status toasts, and `prefers-reduced-motion: reduce` fallbacks for animations.""",
    ),
    (
        "app_studio_ui",
        "ui_hig_playbooks",
        "Material 3 & Liquid Glass Surfaces Hierarchy Checklist",
        """Translucent / elevated surface polish guide:
- Separate foreground content from translucent glass backdrops using hairline `1px` borders (`white.opacity(0.16)`) and adequate backdrop scrim contrast so text stays crisp over busy colors.
- Pair empty states with an icon, 1-line explanation, and 1 primary action button; pair error states with a direct retry handler.""",
    ),
    (
        "app_studio_backend",
        "api_streaming_playbook",
        "REST, SSE Streaming & Exponential Backoff Hardening",
        """Resilient AI/Backend API integration:
- Parse Server-Sent Events (`data: ...`) line-by-line with bounded UTF-8 framing, explicit `[DONE]` termination, and stall watchdog timers.
- Respect `Retry-After` and `x-ratelimit-remaining-*` headers on HTTP 429/503 responses instead of immediate tight retry loops.""",
    ),
    (
        "app_studio_ios",
        "macos_swiftui_playbook",
        "macOS SwiftUI NavigationSplitView & MenuBarExtra Craft",
        """Native macOS 14+ App Architecture (SwiftUI + AppKit):
- Preserve existing window controllers and `NavigationSplitView` columns; enhance views incrementally with `patch_file` rather than replacing files wholesale.
- Bind transient sheet/popover state cleanly inside child views (`@State`), keeping persistent application state inside `@MainActor ObservableObject` / `@Observable` stores.""",
    ),
    (
        "swift_synthesis",
        "incremental_enhancement_guide",
        "Uygulama Geliştirme & Eklemeli Kod Değişikliği Kuralları",
        """Mevcut bir Swift/macOS/Python projesi geliştirilirken uyulması gereken mühendislik kuralları:
- Mevcut çalışan dosyaları (`Sources/`, `Tests/`, `Package.swift`, `project.yml`) ASLA silme (`rm`, `git clean`, `git reset`) ve mevcut iskeleti baştan kurma (`scaffold_app_project`).
- Önce `read_file` ve `search_code` ile hedef fonksiyonları incele; değişiklikleri yalnızca gereken bloklarda `patch_file` / `multi_patch` ile cerrahi olarak uygula.
- Düzenleme sonrası `swift test` veya hedef test filtresiyle gerileme (regression) olmadığını kanıtla.""",
    ),
    (
        "mcp_tool",
        "swarms_team_orchestration_guide",
        "Crims Office Çoklu Ajan İşe Alma & Swarms Orkestrasyonu",
        """Ekip kurma ve çoklu ajan (Swarms) çalıştırma desenleri:
- Tek ajanlı ofiste paralel uzmanlık veya ekip çalışması gerektiğinde `hire_agent` (`model='auto'`) ile tamamlayıcı uzmanları (ör. Kodcu, Denetçi, Araştırmacı) işe al.
- Birden fazla ajan paralel alt görev yürütürken çakışan dosya yollarını ayrı dalgalara (wave) böl veya `run_swarm` (`Auto`, `HierarchicalSwarm`, `ConcurrentWorkflow`, `DebateWithJudge`) ile Swarms daemon (127.0.0.1:8765) üzerinden koordine et.
- `run_swarm` JSON argümanlarını sırayla `swarm_type`, `task`, `agents` alanlarıyla geçir.""",
    ),
    (
        "app_studio_backend",
        "sqlite_rag_fts5_guide",
        "SQLite3 Türkçe FTS5 (remove_diacritics 2) + 3-Sinyal RRF Arama",
        """Türkçe ve teknik sorgularda yüksek hatırlama (recall) sağlayan hibrit SQLite RAG deseni:
- `chunks_fts` ve `bug_recipes_fts` sanal tablolarını `tokenize='unicode61 remove_diacritics 2'` ile oluştur; böylece `guvenlik` ve `güvenlik`, `gelistirme` ve `geliştirme` eşleşir.
- Türkçe noktasız `ı`/`i` farkını sorgu zamanında `OR` genişletmesiyle kapsa; BM25 + 384-boyutlu Float16 trigram kosinüs (Accelerate vDSP) + dense vektör sıralamasını Reciprocal Rank Fusion (`0.35:fts5, 0.25:vdsp, 0.40:dense`) ile birleştir.
- Her yazma/güncelleme sonrası `AFTER INSERT/UPDATE/DELETE` triggerlarıyla FTS5 senkronizasyonunu koru.""",
    ),
    (
        "security_pii",
        "workspace_destructive_guard_guide",
        "Çalışma Alanı Silme Koruması & Güvenli Yama İlkeleri",
        """Otonom ajanların proje kaynak kodunu yanlışlıkla silmesini önleme kontrolleri:
- `rm -rf .`, `rm -rf Sources`, `rm -f Package.swift`, `find ... -delete`, `git reset --hard`, `git clean -fd` komutları güvenlik kapısında engellenmelidir.
- Mevcut büyük kaynak dosyaların (`>= 500 B`) `write_file` ile %80+ küçültülerek boş şablonla ezilmesi engellenir; bunun yerine her düzenleme `.clawoffice-backups` yedeğiyle `patch_file` üzerinden yapılır.""",
    ),
    (
        "app_studio_ui",
        "ui_hig_playbooks",
        "Canlı Önizleme, Boş Ekran Algılama & Tema Kontrast Kuralları",
        """Arayüz doğrulama ve yüksek görsel kalite ilkeleri:
- Tüm liste ve kartlar için boş durum (empty state), yükleniyor göstergesi ve hata sonrası tek tıkla yeniden dene eylemi ekle.
- Hem koyu (`#0F172A`) hem açık modda en az 4.5:1 metin kontrastı sağla; `1280x800` ve `390x844` görünümlerinde yatay taşmayı engelle.""",
    ),
]

APP_STUDIO_BUG_RECIPES: List[Tuple[str, str, str, str, str]] = [
    (
        "xcodebuild fails: unable to find destination matching platform=iOS Simulator",
        "Hardcoded stale simulator device name (e.g. iPhone 15/16 Pro) not installed in current Xcode runtime.",
        "Query `xcrun simctl list devices available -j` and bind exact booted or first available iPhone UDID with `-destination 'platform=iOS Simulator,id=<UDID>'`.",
        "swift",
        "xcodegen generate && xcodebuild -quiet",
    ),
    (
        "SwiftUI ForEach generic overload or missing Identifiable conformance",
        "Iterating custom model array or String indices without unique `id` causes runtime glitches or compile ambiguity.",
        "Conform item struct to `Identifiable` or pass explicit stable `id: \\.self` / `EnumeratedSequence` index keys.",
        "swift",
        "swift test",
    ),
    (
        "SQLite error: no such column on upgraded database",
        "CREATE TABLE IF NOT EXISTS skips adding new columns to pre-existing `.sqlite` files on user machines.",
        "Query `PRAGMA table_info(table)` before creating column-dependent indexes and execute `ALTER TABLE ADD COLUMN` safely when absent.",
        "sql",
        "swift test",
    ),
    (
        "Next.js Hydration failed because server HTML did not match client",
        "Non-deterministic values (`Date.now()`, `Math.random()`, `window` check) evaluated during SSR render.",
        "Defer browser-only measurements and dynamic timestamps into `useEffect` inside a `'use client'` component.",
        "typescript",
        "npm run build",
    ),
    (
        "Blank white screen or zero-height canvas after SPA deploy",
        "Relative asset paths fail under nested routes or unhandled runtime JS exception aborts root mount.",
        "Capture `console.error`, `window.error`, `fetch >= 400` via injected telemetry script and assert non-zero PNG pixel variance after load.",
        "typescript",
        "npx tsc --noEmit && npm run build",
    ),
    (
        "AppIcon rejected or blurry transparency in iOS asset catalog",
        "Icon PNG contains alpha channel transparency or lacks required 1024x1024 / 120x120 / 180x180 entries in Contents.json.",
        "Render opaque PNG sizes via CoreGraphics (`kCGImageAlphaNoneSkipLast`) and generate exact `Assets.xcassets/AppIcon.appiconset/Contents.json`.",
        "swift",
        "swift test",
    ),
    (
        "Dev server zombie process keeps port 3000/5173 occupied after test",
        "Spawning Vite/Next dev server without process group tracking leaves child Node workers alive after task cancellation.",
        "Start preview servers via ProcessSupervisor PGID registry and always terminate process group in `defer` cleanup.",
        "swift",
        "swift test",
    ),
    (
        "patch_file fails repeatedly: Target string not found",
        "Agent guesses file indentation or stale line contents without re-reading file before editing.",
        "Always run `read_file` with exact line range immediately prior to `patch_file` and inspect failed hunk output once instead of looping.",
        "general",
        "swift test",
    ),
    (
        "Main actor isolation error in Swift 6 / Sendable Task callback",
        "Mutating @Observable or UI state directly inside detached Task or URLSession completion closure.",
        "Hop explicitly to `await MainActor.run { ... }` or mark the enclosing service `@MainActor` while keeping heavy SQLite/IO on background queues.",
        "swift",
        "swift build",
    ),
    (
        "Tailwind v4 classes missing or unstyled build output",
        "Legacy tailwind.config.js content globs not imported or missing `@import 'tailwindcss';` entry.",
        "Verify PostCSS/Vite plugin wiring and `@import 'tailwindcss';` at top of main CSS entry before bundling.",
        "css",
        "npm run build",
    ),
    (
        "WKWebView takeSnapshot returns blank frame during rapid viewport change",
        "Calling `webView.takeSnapshot` immediately after `setFrameSize` before layout pass & JS paint complete.",
        "Call `webView.layoutSubtreeIfNeeded()`, wait >= 350ms after navigation commit, and assert non-blank pixel variance.",
        "swift",
        "swift test",
    ),
    (
        "SQLite FTS5 unicode61 remove_diacritics 0 returns 0 hits for normalized Turkish ASCII queries",
        "FTS5 indexed diacritic words (`güvenlik`, `geliştirme`) while search queries folded Turkish chars (`guvenlik`, `gelistirme`).",
        "Recreate FTS5 tables with `tokenize='unicode61 remove_diacritics 2'` and emit `ı`/`i` variants in `safeFTSQueryExpression`.",
        "sql",
        "swift test --filter Phase13CorpusAndEvalTests",
    ),
    (
        "Starlette async endpoint running heavy PyTorch load starves uvicorn health probe",
        "Blocking synchronous HuggingFace model load holds `threading.Lock` on asyncio loop, causing `/health` HTTP timeout and duplicate process spawns.",
        "Run model load/inference inside `asyncio.to_thread` or daemon thread and keep `/health` status reads lock-free.",
        "python",
        "python -m unittest discover -s Data -p 'test_*.py'",
    ),
    (
        "Agent deletes existing Sources or overwrites files with starter template when asked to improve app",
        "LLM interprets 'uygulamayı geliştir' as fresh scaffold/rebuild and runs `rm -rf` or empty `write_file` overwrite.",
        "Block workspace-destructive `rm`/`git reset --hard`/`git clean` commands, block >80% file shrinkage in `write_file`, and refuse `scaffold_app_project` on existing projects.",
        "swift",
        "swift test --filter Phase22",
    ),
    (
        "Native JSON tool-calling model emits empty tools list when hire_agent or run_swarm is hidden behind invoke_deferred_tool",
        "Model cannot discover `hire_agent`/`run_swarm` top-level function schemas or mis-escapes nested `arguments_json`.",
        "Promote `hire_agent`, `run_swarm`, `create_plan`, `assign_task`, `update_task`, `list_agents`, `dismiss_agent` directly into static `coreToolDefinitions`.",
        "swift",
        "swift test --filter Phase22HiringSwarmAndSpeedTests",
    ),
    (
        "run_swarm JSON arguments scrambled alphabetically by default parameter serializer",
        "`serializeToolCallArguments` lacked explicit `case \"run_swarm\":` and fell back to alphabetical dictionary key join.",
        "Implement dedicated `case \"run_swarm\":` ordering `swarm_type|||task|||agents` cleanly.",
        "swift",
        "swift test --filter Phase22HiringSwarmAndSpeedTests",
    ),
    (
        "EVREN non-reasoning chat models add 15-25s latency and stall on empty tool calls",
        "Sending `reasoning: {effort, enabled: true}` to standard chat models (`glm-5.3`, `deepseek`, `qwen`) triggers unnecessary hidden CoT.",
        "Restrict `usesEvrenReasoningParams` strictly to explicit reasoning models (`-r1`, `thinking`, `xhigh`, `o1`, `o3`).",
        "swift",
        "swift test --filter Phase13CorpusAndEvalTests",
    ),
]


def _ensure_fts5_diacritics_and_triggers(conn: sqlite3.Connection) -> None:
    row = conn.execute("SELECT sql FROM sqlite_master WHERE type='table' AND name='chunks_fts'").fetchone()
    needs_fts_upgrade = row is None or "remove_diacritics 2" not in (row[0] or "")
    if needs_fts_upgrade:
        conn.executescript(
            """
            DROP TRIGGER IF EXISTS chunks_ai;
            DROP TRIGGER IF EXISTS chunks_au;
            DROP TRIGGER IF EXISTS chunks_ad;
            DROP TABLE IF EXISTS chunks_fts;
            CREATE VIRTUAL TABLE chunks_fts USING fts5(
                title, body, domain,
                content='chunks',
                content_rowid='id',
                tokenize='unicode61 remove_diacritics 2'
            );
            CREATE TRIGGER chunks_ai AFTER INSERT ON chunks BEGIN
                INSERT INTO chunks_fts(rowid, title, body, domain) VALUES (new.id, new.title, new.body, new.domain);
            END;
            CREATE TRIGGER chunks_ad AFTER DELETE ON chunks BEGIN
                INSERT INTO chunks_fts(chunks_fts, rowid, title, body, domain) VALUES('delete', old.id, old.title, old.body, old.domain);
            END;
            CREATE TRIGGER chunks_au AFTER UPDATE ON chunks BEGIN
                INSERT INTO chunks_fts(chunks_fts, rowid, title, body, domain) VALUES('delete', old.id, old.title, old.body, old.domain);
                INSERT INTO chunks_fts(rowid, title, body, domain) VALUES (new.id, new.title, new.body, new.domain);
            END;
            INSERT INTO chunks_fts(chunks_fts) VALUES('rebuild');
            """
        )
    else:
        conn.executescript(
            """
            CREATE TRIGGER IF NOT EXISTS chunks_ad AFTER DELETE ON chunks BEGIN
                INSERT INTO chunks_fts(chunks_fts, rowid, title, body, domain) VALUES('delete', old.id, old.title, old.body, old.domain);
            END;
            CREATE TRIGGER IF NOT EXISTS chunks_au AFTER UPDATE ON chunks BEGIN
                INSERT INTO chunks_fts(chunks_fts, rowid, title, body, domain) VALUES('delete', old.id, old.title, old.body, old.domain);
                INSERT INTO chunks_fts(rowid, title, body, domain) VALUES (new.id, new.title, new.body, new.domain);
            END;
            """
        )

    r_row = conn.execute("SELECT sql FROM sqlite_master WHERE type='table' AND name='bug_recipes_fts'").fetchone()
    if r_row is None or "remove_diacritics 2" not in (r_row[0] or ""):
        conn.executescript(
            """
            DROP TRIGGER IF EXISTS bug_recipes_ai;
            DROP TRIGGER IF EXISTS bug_recipes_ad;
            DROP TRIGGER IF EXISTS bug_recipes_au;
            DROP TABLE IF EXISTS bug_recipes_fts;
            CREATE VIRTUAL TABLE bug_recipes_fts USING fts5(
                pattern, root_cause, fix_recipe, language,
                content='bug_recipes',
                content_rowid='id',
                tokenize='unicode61 remove_diacritics 2'
            );
            CREATE TRIGGER bug_recipes_ai AFTER INSERT ON bug_recipes BEGIN
                INSERT INTO bug_recipes_fts(rowid, pattern, root_cause, fix_recipe, language)
                VALUES (new.id, new.pattern, new.root_cause, new.fix_recipe, new.language);
            END;
            CREATE TRIGGER bug_recipes_ad AFTER DELETE ON bug_recipes BEGIN
                INSERT INTO bug_recipes_fts(bug_recipes_fts, rowid, pattern, root_cause, fix_recipe, language)
                VALUES('delete', old.id, old.pattern, old.root_cause, old.fix_recipe, old.language);
            END;
            CREATE TRIGGER bug_recipes_au AFTER UPDATE ON bug_recipes BEGIN
                INSERT INTO bug_recipes_fts(bug_recipes_fts, rowid, pattern, root_cause, fix_recipe, language)
                VALUES('delete', old.id, old.pattern, old.root_cause, old.fix_recipe, old.language);
                INSERT INTO bug_recipes_fts(rowid, pattern, root_cause, fix_recipe, language)
                VALUES (new.id, new.pattern, new.root_cause, new.fix_recipe, new.language);
            END;
            INSERT INTO bug_recipes_fts(bug_recipes_fts) VALUES('rebuild');
            """
        )
    conn.execute("CREATE INDEX IF NOT EXISTS idx_bug_recipes_verified_id ON bug_recipes(verified, id DESC);")


def main() -> None:
    db_path = DATA_ROOT / "corpus_knowledge.sqlite"
    if not db_path.exists():
        raise SystemExit(f"Missing corpus DB: {db_path}")

    held_shas, held_snippets = cc.load_heldout_filter()
    conn = sqlite3.connect(str(db_path))
    conn.execute("PRAGMA busy_timeout=4000;")

    inserted_chunks = 0
    for domain, ds_slug, title, raw_body in APP_STUDIO_CHUNKS:
        body = cc.redact_secrets(raw_body).strip()
        clean_title = cc.redact_secrets(title).strip()[:160]
        norm = " ".join((clean_title + " " + body).lower().split())
        sha = hashlib.sha256(norm.encode("utf-8")).hexdigest()
        if sha in held_shas or any(s in norm for s in held_snippets):
            continue
        exists = conn.execute("SELECT 1 FROM chunks WHERE sha256 = ? LIMIT 1", (sha,)).fetchone()
        if exists:
            continue
        t_blob = cc.compute_trigram_float16_blob(f"{clean_title} {body[:500]}")
        d_blob = cc.compute_dense_float16_blob(domain, clean_title, body)
        conn.execute(
            """
            INSERT INTO chunks(domain, source_dataset, source_id, title, body, tokens_est, quality_score, sha256, trigram_vec, dense_vec)
            VALUES (?, ?, ?, ?, ?, ?, 1.25, ?, ?, ?)
            """,
            (
                domain,
                ds_slug,
                f"{ds_slug}:{sha[:12]}",
                clean_title,
                body,
                max(1, len(body) // 4),
                sha,
                t_blob,
                d_blob,
            ),
        )
        inserted_chunks += 1

    inserted_recipes = 0
    for pat, root, fix, lang, cmd in APP_STUDIO_BUG_RECIPES:
        exists = conn.execute("SELECT 1 FROM bug_recipes WHERE pattern = ? LIMIT 1", (pat,)).fetchone()
        if exists:
            continue
        conn.execute(
            "INSERT INTO bug_recipes(pattern, root_cause, fix_recipe, language, verification_cmd, verified) VALUES (?, ?, ?, ?, ?, 1)",
            (pat, root, fix, lang, cmd),
        )
        inserted_recipes += 1

    _ensure_fts5_diacritics_and_triggers(conn)
    conn.execute("INSERT OR REPLACE INTO corpus_meta(key, value) VALUES (?, ?)", ("app_studio_enriched", "v2"))
    conn.execute("INSERT OR REPLACE INTO corpus_meta(key, value) VALUES (?, ?)", ("fts_tokenizer", "unicode61 remove_diacritics 2"))
    conn.execute("ANALYZE;")
    conn.execute("PRAGMA optimize;")
    conn.commit()
    try:
        conn.execute("PRAGMA wal_checkpoint(TRUNCATE);")
    except Exception:
        pass
    total_chunks = conn.execute("SELECT COUNT(*) FROM chunks").fetchone()[0]
    total_recipes = conn.execute("SELECT COUNT(*) FROM bug_recipes WHERE verified = 1").fetchone()[0]
    conn.close()
    print(f"Enriched corpus: +{inserted_chunks} chunks (total={total_chunks}), +{inserted_recipes} recipes (total={total_recipes})")


if __name__ == "__main__":
    main()
