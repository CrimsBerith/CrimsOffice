#!/usr/bin/env python3
"""Downloads and filters verified iOS & mobile game datasets into Data/raw/games/:
1. Live Apple App Store Charts (Top Free, Top Grossing, Top Paid across Games + subgenres),
   detailed iTunes Lookup metadata, and recent 5-star & 1-star player reviews.
2. HuggingFace Parquet open datasets filtered cleanly with PyArrow:
   - emin-alkan/appstore-2026 (iOS Games ranked by ratings & pricing)
   - appGoblin/play-and-apple-app-store-metrics (IAA/IAP monetization + category metrics)
   - HughXuechen/game-design-pattern-core-collection (296 canonical game design patterns)
   - theprint/gamedev-nocode (Monetization, economy, retention, core-loop Q&A)
   - mlfoundations-dev/stackexchange_gamedev (2D/3D math, physics, shaders, architecture Q&A)
   - marianna13/gamedev (Graphics, GPU, audio, mobile performance discussions)
"""

from __future__ import annotations

import concurrent.futures
import json
import sys
import time
from collections import Counter
from pathlib import Path
from typing import Any, Dict, List, Set

import httpx
import pyarrow.parquet as pq

DATA_ROOT = Path(__file__).resolve().parent
GAMES_RAW_DIR = DATA_ROOT / "raw" / "games"
PARQUET_CACHE_DIR = GAMES_RAW_DIR / "parquet_cache"

HF_PARQUETS: List[Dict[str, str]] = [
    {
        "slug": "game_design_patterns",
        "url": "https://huggingface.co/api/datasets/HughXuechen/game-design-pattern-core-collection/parquet/default/train/0.parquet",
    },
    {
        "slug": "gamedev_nocode",
        "url": "https://huggingface.co/api/datasets/theprint/gamedev-nocode/parquet/default/train/0.parquet",
    },
    {
        "slug": "marianna_gamedev",
        "url": "https://huggingface.co/api/datasets/marianna13/gamedev/parquet/default/train/0.parquet",
    },
    {
        "slug": "stackexchange_gamedev",
        "url": "https://huggingface.co/api/datasets/mlfoundations-dev/stackexchange_gamedev/parquet/default/train/0.parquet",
    },
    {
        "slug": "appgoblin_metrics",
        "url": "https://huggingface.co/api/datasets/appGoblin/play-and-apple-app-store-metrics/parquet/default/train/0.parquet",
    },
    {
        "slug": "appstore_2026",
        "url": "https://huggingface.co/api/datasets/emin-alkan/appstore-2026/parquet/default/train/0.parquet",
    },
]

APPLE_GAME_GENRES: Dict[str, str] = {
    "6014": "All Games",
    "7001": "Action",
    "7002": "Adventure",
    "7003": "Arcade",
    "7004": "Board",
    "7005": "Card",
    "7012": "Puzzle",
    "7014": "Role Playing",
    "7015": "Simulation",
    "7017": "Strategy",
    "7019": "Word",
}

UA_HEADERS = {"User-Agent": "CrimsOffice-GameCorpus/1.0 (+https://localhost)"}


def download_parquet(spec: Dict[str, str]) -> Path:
    PARQUET_CACHE_DIR.mkdir(parents=True, exist_ok=True)
    dest = PARQUET_CACHE_DIR / f"{spec['slug']}.parquet"
    if dest.exists() and dest.stat().st_size > 50_000:
        print(f"[cache] {dest.name} ({dest.stat().st_size / 1e6:.1f} MB)", flush=True)
        return dest

    tmp = dest.with_suffix(".parquet.part")
    print(f"[download] {spec['slug']} <- {spec['url']}", flush=True)
    with httpx.Client(timeout=300.0, follow_redirects=True) as client:
        with client.stream("GET", spec["url"], headers=UA_HEADERS) as resp:
            resp.raise_for_status()
            with tmp.open("wb") as fh:
                for chunk in resp.iter_bytes(chunk_size=1024 * 1024):
                    fh.write(chunk)
    tmp.replace(dest)
    print(f"[done] {dest.name} ({dest.stat().st_size / 1e6:.1f} MB)", flush=True)
    return dest


def fetch_apple_live_charts_and_reviews() -> Dict[str, Any]:
    out_charts = GAMES_RAW_DIR / "apple_top_games.jsonl"
    out_reviews = GAMES_RAW_DIR / "apple_game_reviews.jsonl"
    out_stats = GAMES_RAW_DIR / "apple_live_summary.json"

    chart_types = ["topfreeapplications", "topgrossingapplications", "toppaidapplications"]
    seen_ids: Dict[str, Dict[str, Any]] = {}

    with httpx.Client(timeout=15.0, follow_redirects=True, headers=UA_HEADERS) as client:
        for genre_id, genre_name in APPLE_GAME_GENRES.items():
            limit = 100 if genre_id == "6014" else 35
            for ctype in chart_types:
                url = f"https://itunes.apple.com/us/rss/{ctype}/limit={limit}/genre={genre_id}/json"
                try:
                    r = client.get(url)
                    if r.status_code != 200:
                        continue
                    entries = (r.json().get("feed") or {}).get("entry") or []
                    if isinstance(entries, dict):
                        entries = [entries]
                    for rank, entry in enumerate(entries, start=1):
                        app_id = str(((entry.get("id") or {}).get("attributes") or {}).get("im:id") or "")
                        if not app_id:
                            continue
                        rec = seen_ids.setdefault(
                            app_id,
                            {
                                "app_id": app_id,
                                "name": str((entry.get("im:name") or {}).get("label") or ""),
                                "charts": [],
                            },
                        )
                        rec["charts"].append(f"{ctype}:{genre_name}:#{rank}")
                except Exception:
                    continue

        # Enrich with full iTunes Lookup batches (up to 100 IDs per request)
        all_ids = list(seen_ids.keys())
        lookup_by_id: Dict[str, Dict[str, Any]] = {}
        for i in range(0, len(all_ids), 100):
            batch_ids = ",".join(all_ids[i : i + 100])
            try:
                r = client.get("https://itunes.apple.com/lookup", params={"id": batch_ids, "country": "us"})
                if r.status_code == 200:
                    for item in r.json().get("results") or []:
                        tid = str(item.get("trackId") or "")
                        if tid:
                            lookup_by_id[tid] = item
            except Exception:
                continue

        games_rows: List[Dict[str, Any]] = []
        for aid, base in seen_ids.items():
            meta = lookup_by_id.get(aid) or {}
            if not meta:
                continue
            row = {
                "trackId": aid,
                "trackName": meta.get("trackName") or base["name"],
                "bundleId": meta.get("bundleId") or "",
                "sellerName": meta.get("sellerName") or "",
                "primaryGenreName": meta.get("primaryGenreName") or "Games",
                "genres": meta.get("genres") or [],
                "price": meta.get("price") or 0.0,
                "formattedPrice": meta.get("formattedPrice") or "Free",
                "averageUserRating": meta.get("averageUserRating") or 0.0,
                "userRatingCount": meta.get("userRatingCount") or 0,
                "isGameCenterEnabled": bool(meta.get("isGameCenterEnabled")),
                "minimumOsVersion": meta.get("minimumOsVersion") or "",
                "fileSizeBytes": int(meta.get("fileSizeBytes") or 0),
                "description": str(meta.get("description") or "")[:1400],
                "charts": base["charts"][:8],
            }
            games_rows.append(row)

        # Pick top grossing + top free flagship games to fetch real player reviews (5-star praise & 1-star complaints)
        ranked_for_reviews = sorted(
            games_rows,
            key=lambda x: (
                sum(1 for ch in x["charts"] if "topgrossing" in ch),
                int(x.get("userRatingCount") or 0),
            ),
            reverse=True,
        )[:45]

        reviews_rows: List[Dict[str, Any]] = []
        for g in ranked_for_reviews:
            aid = g["trackId"]
            gname = g["trackName"]
            subgenres = [x for x in (g.get("genres") or []) if x != "Games"]
            for page in (1, 2):
                url = f"https://itunes.apple.com/us/rss/customerreviews/page={page}/id={aid}/sortby=mostrecent/json"
                try:
                    r = client.get(url)
                    if r.status_code != 200:
                        continue
                    entries = (r.json().get("feed") or {}).get("entry") or []
                    if isinstance(entries, dict):
                        entries = [entries]
                    for ent in entries:
                        rating_raw = (ent.get("im:rating") or {}).get("label")
                        if not rating_raw:
                            continue
                        rating = int(rating_raw)
                        if rating not in (1, 2, 5):
                            continue
                        title = str((ent.get("title") or {}).get("label") or "").strip()
                        body = str((ent.get("content") or {}).get("label") or "").strip()
                        if len(body) < 35:
                            continue
                        reviews_rows.append(
                            {
                                "app_id": aid,
                                "app_name": gname,
                                "subgenres": subgenres,
                                "rating": rating,
                                "title": title,
                                "content": body[:600],
                            }
                        )
                except Exception:
                    continue
                time.sleep(0.08)

    with out_charts.open("w", encoding="utf-8") as fh:
        for row in games_rows:
            fh.write(json.dumps(row, ensure_ascii=False) + "\n")

    with out_reviews.open("w", encoding="utf-8") as fh:
        for row in reviews_rows:
            fh.write(json.dumps(row, ensure_ascii=False) + "\n")

    subgenre_counts = Counter()
    free_count = 0
    gamecenter_count = 0
    for g in games_rows:
        if float(g.get("price") or 0) == 0.0:
            free_count += 1
        if g.get("isGameCenterEnabled"):
            gamecenter_count += 1
        for sg in g.get("genres") or []:
            if sg != "Games":
                subgenre_counts[sg] += 1

    summary = {
        "unique_top_games": len(games_rows),
        "free_ratio": round(free_count / max(1, len(games_rows)), 3),
        "gamecenter_enabled_ratio": round(gamecenter_count / max(1, len(games_rows)), 3),
        "reviews_collected": len(reviews_rows),
        "top_subgenres": subgenre_counts.most_common(12),
    }
    out_stats.write_text(json.dumps(summary, ensure_ascii=False, indent=2), encoding="utf-8")
    print(f"[apple_live] games={len(games_rows)} reviews={len(reviews_rows)}", flush=True)
    return summary


def filter_and_export_parquets() -> Dict[str, int]:
    counts: Dict[str, int] = {}

    # 1. Game design patterns (all ~296 MIT canonical patterns)
    dp_path = PARQUET_CACHE_DIR / "game_design_patterns.parquet"
    if dp_path.exists():
        rows = pq.read_table(dp_path).to_pylist()
        with (GAMES_RAW_DIR / "hf_game_design_patterns.jsonl").open("w", encoding="utf-8") as fh:
            for r in rows:
                fh.write(json.dumps(r, ensure_ascii=False, default=str) + "\n")
        counts["hf_game_design_patterns"] = len(rows)

    # 2. gamedev-nocode (filter high-confidence game design / monetization / loop / retention / progression / feel Q&A, cap ~5500)
    nocode_path = PARQUET_CACHE_DIR / "gamedev_nocode.parquet"
    if nocode_path.exists():
        pf = pq.ParquetFile(nocode_path)
        design_kws = (
            "monetiz", "retention", "player", "loop", "progression", "difficulty",
            "balance", "economy", "iap", "ads", "ad ", "reward", "onboarding",
            "tutorial", "mobile", "casual", "puzzle", "level", "combat", "ui",
            "ux", "feel", "feedback", "churn", "engagement", "iap", "store",
        )
        kept = []
        for batch in pf.iter_batches(batch_size=4096):
            for row in batch.to_pylist():
                q = str(row.get("question") or "").lower()
                kw = str(row.get("keywords") or "").lower()
                conf = float(row.get("confidence") or 0.0)
                if conf >= 0.40 or any(k in q or k in kw for k in design_kws):
                    kept.append(row)
        kept.sort(key=lambda x: float(x.get("confidence") or 0.0), reverse=True)
        kept = kept[:5500]
        with (GAMES_RAW_DIR / "hf_gamedev_nocode.jsonl").open("w", encoding="utf-8") as fh:
            for r in kept:
                fh.write(json.dumps(r, ensure_ascii=False, default=str) + "\n")
        counts["hf_gamedev_nocode"] = len(kept)

    # 3. marianna13/gamedev + stackexchange_gamedev (filter Graphics/Physics/Sprite/Shader/Mobile/Audio/AI/Gameplay, cap ~3500 each)
    tech_kws = (
        "sprite", "2d", "3d", "shader", "metal", "opengl", "timestep", "delta time",
        "collision", "physics", "ecs", "entity component", "particle", "atlas",
        "texture", "fps", "frame rate", "audio", "haptic", "touch", "mobile",
        "ios", "swift", "state machine", "pathfinding", "a*", "quadtree", "spatial",
        "pool", "tilemap", "camera", "lerp", "tween", "shader", "lighting", "mesh",
    )
    se_path = PARQUET_CACHE_DIR / "stackexchange_gamedev.parquet"
    if se_path.exists():
        pf = pq.ParquetFile(se_path)
        kept = []
        for batch in pf.iter_batches(batch_size=4096):
            for row in batch.to_pylist():
                txt = (str(row.get("instruction") or "") + " " + str(row.get("completion") or "")[:300]).lower()
                if any(k in txt for k in tech_kws):
                    kept.append(row)
                    if len(kept) >= 4000:
                        break
            if len(kept) >= 4000:
                break
        with (GAMES_RAW_DIR / "hf_stackexchange_gamedev.jsonl").open("w", encoding="utf-8") as fh:
            for r in kept:
                fh.write(json.dumps(r, ensure_ascii=False, default=str) + "\n")
        counts["hf_stackexchange_gamedev"] = len(kept)

    mg_path = PARQUET_CACHE_DIR / "marianna_gamedev.parquet"
    if mg_path.exists():
        pf = pq.ParquetFile(mg_path)
        kept = []
        for batch in pf.iter_batches(batch_size=4096):
            for row in batch.to_pylist():
                cat = str(row.get("CATEGORIES") or "").lower()
                txt = (str(row.get("TOPIC_TITLE") or "") + " " + str(row.get("POST") or "")[:250]).lower()
                if any(x in cat for x in ("graphics", "design", "mobile", "audio", "math", "physics", "ai")) or any(k in txt for k in tech_kws):
                    if len(str(row.get("ANSWERS") or "")) >= 120:
                        kept.append(row)
                        if len(kept) >= 3000:
                            break
            if len(kept) >= 3000:
                break
        with (GAMES_RAW_DIR / "hf_marianna_gamedev.jsonl").open("w", encoding="utf-8") as fh:
            for r in kept:
                fh.write(json.dumps(r, ensure_ascii=False, default=str) + "\n")
        counts["hf_marianna_gamedev"] = len(kept)

    # 4. appstore_2026: filter primaryGenreName == "Games", keep top ~4500 hit games + ~500 cautionary low-rated games
    as_path = PARQUET_CACHE_DIR / "appstore_2026.parquet"
    if as_path.exists():
        pf = pq.ParquetFile(as_path)
        games: List[Dict[str, Any]] = []
        genre_stats = Counter()
        price_stats = {"free": 0, "paid": 0}
        cols = [
            "trackId", "trackName", "bundleId", "description", "primaryGenreName",
            "genres", "averageUserRating", "userRatingCount", "price", "currency",
        ]
        avail_cols = [c for c in cols if c in pf.schema_arrow.names]
        for batch in pf.iter_batches(batch_size=8192, columns=avail_cols):
            for row in batch.to_pylist():
                pg = str(row.get("primaryGenreName") or "")
                genres = row.get("genres") or []
                is_game = (pg == "Games") or (isinstance(genres, list) and "Games" in genres)
                if not is_game:
                    continue
                rc = int(row.get("userRatingCount") or 0)
                if rc < 25:
                    continue
                price = float(row.get("price") or 0.0)
                if price == 0.0:
                    price_stats["free"] += 1
                else:
                    price_stats["paid"] += 1
                if isinstance(genres, list):
                    for g in genres:
                        if g != "Games":
                            genre_stats[str(g)] += 1
                desc = str(row.get("description") or "").strip()
                if len(desc) >= 60:
                    games.append({
                        "trackId": str(row.get("trackId") or ""),
                        "trackName": str(row.get("trackName") or ""),
                        "genres": [str(g) for g in genres] if isinstance(genres, list) else [pg],
                        "averageUserRating": float(row.get("averageUserRating") or 0.0),
                        "userRatingCount": rc,
                        "price": price,
                        "currency": str(row.get("currency") or "USD"),
                        "description": desc[:900],
                    })
        games.sort(key=lambda x: (int(x["userRatingCount"]), float(x["averageUserRating"])), reverse=True)
        top_games = games[:4500]
        # Low-rated cautionary examples with substantial review volume (>= 100 reviews, < 2.8 stars)
        low_games = [g for g in games[4500:] if g["userRatingCount"] >= 100 and 0 < g["averageUserRating"] < 2.8][:500]
        selected_games = top_games + low_games
        with (GAMES_RAW_DIR / "hf_appstore_2026_games.jsonl").open("w", encoding="utf-8") as fh:
            for r in selected_games:
                fh.write(json.dumps(r, ensure_ascii=False) + "\n")
        (GAMES_RAW_DIR / "hf_appstore_2026_summary.json").write_text(
            json.dumps({
                "total_qualifying_games": len(games),
                "exported_games": len(selected_games),
                "price_split": price_stats,
                "top_subgenres": genre_stats.most_common(20),
            }, ensure_ascii=False, indent=2),
            encoding="utf-8",
        )
        counts["hf_appstore_2026_games"] = len(selected_games)

    # 5. appgoblin_metrics: filter store == Apple or game categories with IAP/ad flags & compute market telemetry summary
    ag_path = PARQUET_CACHE_DIR / "appgoblin_metrics.parquet"
    if ag_path.exists():
        pf = pq.ParquetFile(ag_path)
        apple_games: List[Dict[str, Any]] = []
        monetization_agg: Dict[str, Dict[str, Any]] = {}
        game_cats_kw = ("game", "action", "arcade", "puzzle", "board", "card", "casual", "strategy", "simulation", "racing", "rpg", "role", "adventure", "sports", "trivia", "word")
        for batch in pf.iter_batches(batch_size=8192):
            for row in batch.to_pylist():
                store = str(row.get("store") or "")
                cat = str(row.get("app_category") or "").lower()
                if not any(k in cat for k in game_cats_kw):
                    continue
                is_apple = "apple" in store.lower() or "ios" in store.lower()
                has_ad = bool(row.get("ad_supported"))
                has_iap = bool(row.get("in_app_purchases"))
                price = float(row.get("price") or 0.0)
                ratings = int(row.get("total_ratings") or 0)
                installs = int(row.get("total_installs") or 0)
                mode = "hybrid_iaa_iap" if (has_ad and has_iap) else ("iaa_only" if has_ad else ("iap_only" if has_iap else ("paid" if price > 0 else "free_no_mon")))
                agg_key = f"{store}|{cat}|{mode}"
                b = monetization_agg.setdefault(agg_key, {"count": 0, "sum_ratings": 0, "sum_installs": 0})
                b["count"] += 1
                b["sum_ratings"] += ratings
                b["sum_installs"] += installs
                if is_apple and ratings >= 50:
                    apple_games.append({
                        "store": store,
                        "store_id": str(row.get("store_id") or ""),
                        "app_name": str(row.get("app_name") or ""),
                        "app_category": cat,
                        "developer_id": str(row.get("developer_id") or ""),
                        "price": price,
                        "ad_supported": has_ad,
                        "in_app_purchases": has_iap,
                        "monetization_mode": mode,
                        "total_ratings": ratings,
                    })
        apple_games.sort(key=lambda x: x["total_ratings"], reverse=True)
        apple_games = apple_games[:3500]
        with (GAMES_RAW_DIR / "hf_appgoblin_apple_games.jsonl").open("w", encoding="utf-8") as fh:
            for r in apple_games:
                fh.write(json.dumps(r, ensure_ascii=False) + "\n")
        (GAMES_RAW_DIR / "hf_appgoblin_monetization_summary.json").write_text(
            json.dumps(
                sorted(
                    [{"bucket": k, **v} for k, v in monetization_agg.items()],
                    key=lambda x: x["count"],
                    reverse=True,
                )[:80],
                ensure_ascii=False,
                indent=2,
            ),
            encoding="utf-8",
        )
        counts["hf_appgoblin_apple_games"] = len(apple_games)

    return counts


def main() -> None:
    GAMES_RAW_DIR.mkdir(parents=True, exist_ok=True)
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        dl_futs = [pool.submit(download_parquet, spec) for spec in HF_PARQUETS]
        apple_fut = pool.submit(fetch_apple_live_charts_and_reviews)
        for f in dl_futs:
            f.result()
        apple_summary = apple_fut.result()

    counts = filter_and_export_parquets()
    manifest = {"apple_live": apple_summary, "parquet_filtered_counts": counts}
    (GAMES_RAW_DIR / "manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")
    print(json.dumps(manifest, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
