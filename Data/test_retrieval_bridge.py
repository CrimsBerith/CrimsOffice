#!/usr/bin/env python3
"""Unit tests for Data/retrieval_bridge.py lazy loader and deterministic vectors."""

import sys
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import os  # noqa: E402
os.environ.setdefault("RETRIEVAL_FORCE_FALLBACK", "1")
import retrieval_bridge  # noqa: E402


class RetrievalBridgeTests(unittest.TestCase):
    def test_deterministic_turkish_vector_unit_norm(self) -> None:
        v1 = retrieval_bridge.deterministic_sparse_dense_vec("İstanbul Işık Swift Actor")
        v2 = retrieval_bridge.deterministic_sparse_dense_vec("istanbul ışık swift actor")
        self.assertEqual(len(v1), 384)
        self.assertEqual(v1, v2)
        norm_sq = sum(x * x for x in v1)
        self.assertAlmostEqual(norm_sq, 1.0, places=3)

    def test_lazy_engine_embed_rerank_and_idle_unload(self) -> None:
        engine = retrieval_bridge.LazyRetrievalEngine()
        emb = engine.embed(["Swift 6 concurrency actor", "SQLite FTS5 hybrid search"])
        self.assertEqual(len(emb["vectors"]), 2)
        self.assertEqual(len(emb["vectors"][0]), 384)

        rr = engine.rerank(
            "SQLite hybrid FTS5 search",
            ["unrelated CSS border radius", "SQLite FTS5 hybrid trigram search", "Swift UI button"],
            top_k=2,
        )
        self.assertEqual(len(rr["results"]), 2)
        self.assertEqual(rr["results"][0]["index"], 1)

        engine._embedder = object()
        engine._backend_mode = "qwen3-local"
        engine._last_used_at = time.time() - (retrieval_bridge.IDLE_UNLOAD_SECONDS + 5)
        self.assertTrue(engine.unload_if_idle())
        self.assertIsNone(engine._embedder)
        self.assertEqual(engine._backend_mode, "unloaded")

    def test_auth_and_health_contract(self) -> None:
        import os
        from starlette.testclient import TestClient  # type: ignore

        prev = os.environ.get("RETRIEVAL_AUTH_TOKEN")
        os.environ["RETRIEVAL_AUTH_TOKEN"] = "test-secret-xyz"
        try:
            client = TestClient(retrieval_bridge.build_app())
            h = client.get("/health")
            self.assertEqual(h.status_code, 200)
            body = h.json()
            self.assertIn(body["status"], ("warming", "ready"))
            self.assertIn("ram_mb", body)

            unauth = client.post("/embed", json={"texts": ["hello"]})
            self.assertEqual(unauth.status_code, 401)

            ok = client.post("/embed", json={"texts": ["hello"]}, headers={"X-Swarms-Auth": "test-secret-xyz"})
            self.assertEqual(ok.status_code, 200)
            self.assertEqual(len(ok.json()["vectors"][0]), 384)

            unauth_w = client.post("/warmup", json={})
            self.assertEqual(unauth_w.status_code, 401)
            ok_w = client.post("/warmup", json={}, headers={"X-Swarms-Auth": "test-secret-xyz"})
            self.assertEqual(ok_w.status_code, 200)
            self.assertEqual(ok_w.json()["status"], "ready")
            self.assertTrue(str(retrieval_bridge.MODELS_DIR).endswith("/Data/models"))
        finally:
            if prev is None:
                os.environ.pop("RETRIEVAL_AUTH_TOKEN", None)
            else:
                os.environ["RETRIEVAL_AUTH_TOKEN"] = prev

    def test_cross_site_browser_origin_is_rejected(self) -> None:
        from starlette.testclient import TestClient  # type: ignore

        self.assertTrue(retrieval_bridge._is_trusted_origin(None))
        self.assertTrue(retrieval_bridge._is_trusted_origin("http://127.0.0.1:8766"))
        self.assertFalse(retrieval_bridge._is_trusted_origin("https://evil.example"))
        self.assertFalse(retrieval_bridge._is_trusted_origin("null"))

        prev = os.environ.pop("RETRIEVAL_AUTH_TOKEN", None)
        prev_swarms = os.environ.pop("SWARMS_AUTH_TOKEN", None)
        try:
            client = TestClient(retrieval_bridge.build_app())
            ok = client.post("/embed", json={"texts": ["hello"]})
            self.assertEqual(ok.status_code, 200)
            evil = client.post(
                "/embed",
                content='{"texts": ["hello"]}',
                headers={"Origin": "https://evil.example", "Content-Type": "text/plain"},
            )
            self.assertEqual(evil.status_code, 401)
        finally:
            if prev is not None:
                os.environ["RETRIEVAL_AUTH_TOKEN"] = prev
            if prev_swarms is not None:
                os.environ["SWARMS_AUTH_TOKEN"] = prev_swarms

    def test_rerank_prioritizes_relevant_turkish_software_doc(self) -> None:
        engine = retrieval_bridge.LazyRetrievalEngine()
        rr = engine.rerank(
            "uygulamayı geliştirirken dosya silme koruması",
            [
                "hava durumu yarın İstanbul için güneşli",
                "uygulamayı geliştirirken mevcut dosyaları asla silme, cerrahi patch_file kullan",
                "SQLite FTS5 unicode61 remove_diacritics 2 Türkçe eşleşme",
            ],
            top_k=3,
        )
        self.assertEqual(rr["results"][0]["index"], 1)


if __name__ == "__main__":
    unittest.main()
