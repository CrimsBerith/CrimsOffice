"""Unit tests for ClawOffice Swarms HTTP + MCP runtime bridge."""

from __future__ import annotations

import json
import time
import unittest
from unittest.mock import patch

from starlette.testclient import TestClient

import swarms_bridge as sb


class FakeLLM:
    def __init__(self, name: str) -> None:
        self.name = name
        self.usage = {
            "input_tokens": 2,
            "output_tokens": 3,
            "cached_tokens": 0,
            "reasoning_tokens": 0,
            "total_tokens": 5,
        }

    def run(self, task=None, messages=None, **kwargs):
        return f"[{self.name}] ok"

    def __call__(self, task=None, **kwargs):
        return self.run(task=task, **kwargs)


class SwarmsBridgeTests(unittest.TestCase):
    def setUp(self) -> None:
        self._env_patch = patch.dict(
            "os.environ",
            {"SWARMS_AUTH_TOKEN_FILE": "/tmp/clawoffice-nonexistent-auth-token-for-unit-tests"},
        )
        self._env_patch.start()
        self.client = TestClient(sb.app)

    def tearDown(self) -> None:
        self._env_patch.stop()

    def test_health_and_types(self) -> None:
        r = self.client.get("/health")
        self.assertEqual(r.status_code, 200)
        body = r.json()
        self.assertEqual(body["status"], "ok")
        self.assertEqual(body["service"], "clawoffice-swarms-daemon")
        self.assertEqual(body["bridge_version"], sb.BRIDGE_VERSION)
        self.assertIn("SequentialWorkflow", body["supported_swarm_types"])

        rt = self.client.get("/v1/swarm/types")
        self.assertEqual(rt.status_code, 200)
        self.assertGreaterEqual(len(rt.json()["swarm_types"]), 8)

    def test_mcp_initialize_list_and_status_call(self) -> None:
        init_res = self.client.post(
            "/mcp",
            json={"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}},
        )
        self.assertEqual(init_res.status_code, 200)
        self.assertEqual(init_res.json()["result"]["serverInfo"]["name"], "clawoffice-swarms-mcp")
        sid = init_res.headers.get("Mcp-Session-Id")
        self.assertTrue(sid)

        list_res = self.client.post(
            "/mcp",
            headers={"Mcp-Session-Id": sid},
            json={"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}},
        )
        self.assertEqual(list_res.status_code, 200)
        tools = [t["name"] for t in list_res.json()["result"]["tools"]]
        self.assertIn("swarm_run", tools)
        self.assertIn("swarm_status", tools)

        call_res = self.client.post(
            "/mcp",
            headers={"Mcp-Session-Id": sid},
            json={
                "jsonrpc": "2.0",
                "id": 3,
                "method": "tools/call",
                "params": {"name": "swarm_status", "arguments": {}},
            },
        )
        self.assertEqual(call_res.status_code, 200)
        txt = call_res.json()["result"]["content"][0]["text"]
        self.assertEqual(json.loads(txt)["status"], "ok")

    def test_secret_redaction_and_evren_headers(self) -> None:
        prov = sb.ProviderSpec(
            kind="evren",
            base_url="https://evren-llmapi.ssyz.org.tr/v1",
            api_key="evren_llm_super_secret_value_123",
            auth_style="bearerAndXApiKey",
        )
        headers = sb.build_extra_headers(prov)
        self.assertEqual(headers["X-API-Key"], "evren_llm_super_secret_value_123")
        self.assertEqual(headers["Authorization"], "Bearer evren_llm_super_secret_value_123")
        redacted = sb.redact_secrets(
            "failed with evren_llm_super_secret_value_123 and Bearer abcdefgh12345",
            [prov.api_key],
        )
        self.assertNotIn("evren_llm_super_secret_value_123", redacted)
        self.assertNotIn("abcdefgh12345", redacted)

    def test_swarm_run_executes_sequential_and_concurrent_with_swarms_router(self) -> None:
        def fake_build(spec: sb.AgentSpec, workspace_path=None, allow_local_edits=False, **kwargs):
            return sb.Agent(
                agent_name=spec.name,
                agent_description=spec.title,
                system_prompt=spec.system_prompt or "test",
                llm=FakeLLM(spec.name),
                model_name=spec.model_name,
                max_loops=1,
                tools=None,
                print_on=False,
                verbose=False,
                autosave=False,
                reasoning_prompt_on=False,
            )

        with patch.object(sb, "build_swarms_agent", side_effect=fake_build):
            for stype in ("SequentialWorkflow", "ConcurrentWorkflow", "MixtureOfAgents"):
                res = self.client.post(
                    "/v1/swarm/run",
                    json={
                        "task": "Mimari analiz yap",
                        "swarm_type": stype,
                        "max_loops": 1,
                        "agents": [
                            {"name": "Atlas", "title": "Mimar", "model_name": "m1"},
                            {"name": "Kodcu", "title": "Swift", "model_name": "m2"},
                        ],
                    },
                )
                self.assertEqual(res.status_code, 200, res.text)
                body = res.json()
                self.assertEqual(body["status"], "completed")
                self.assertEqual(body["swarm_type"], stype)
                self.assertGreaterEqual(len(body["steps"]), 1)
                self.assertIn("ok", body["final_output"])

    def test_choose_auto_swarm_type(self) -> None:
        self.assertEqual(sb.choose_auto_swarm_type("Tek ajan görevi", 1), "SequentialWorkflow")
        self.assertEqual(sb.choose_auto_swarm_type("Artı ve eksi yönleri tartış", 3), "DebateWithJudge")
        self.assertEqual(sb.choose_auto_swarm_type("Paralel sentez çıkar", 2), "MixtureOfAgents")
        self.assertEqual(sb.choose_auto_swarm_type("Mimari sprint planı yap", 3), "MixtureOfAgents")
        self.assertEqual(sb.choose_auto_swarm_type("Hiyerarşik görev dağıtımı yap", 3), "HierarchicalSwarm")
        self.assertEqual(sb.choose_auto_swarm_type("Modülü geliştir ve denetle", 3), "MixtureOfAgents")
        self.assertEqual(sb.choose_auto_swarm_type("Adım adım sırayla kur", 3), "SequentialWorkflow")

    def test_resilient_llm_cross_provider_failover_skips_auth_failed_provider(self) -> None:
        spec = sb.AgentSpec(
            name="DevOps",
            title="DevOps Engineer",
            model_name="kilo-auto/free",
            provider=sb.ProviderSpec(
                kind="kilo",
                name="Kilo Gateway",
                base_url="https://api.kilo.ai/api/gateway",
                api_key="bad-kilo-token",
                model_name="kilo-auto/free",
                fallback_models=["other-kilo-model"],
            ),
            fallback_provider=sb.ProviderSpec(
                kind="evren",
                name="EVREN",
                base_url="https://evren.example/v1",
                api_key="evren-key",
                auth_style="bearerAndXApiKey",
                model_name="deepseek-v4.1-flash",
                fallback_models=["qwen3.8-flash-next"],
            ),
        )
        llm = sb.ResilientSwarmsLLM(spec)
        calls = []

        def fake_http(self_llm, prov, model, task=None, messages=None):
            calls.append((prov.kind, model))
            if prov.kind == "kilo":
                raise RuntimeError("401 AuthenticationError: Your authentication token is invalid")
            return "EVREN failover ok"

        with patch.object(sb.ResilientSwarmsLLM, "_call_http_provider", fake_http):
            out = llm.run("test")

        self.assertEqual(out, "EVREN failover ok")
        # Must skip remaining Kilo models after 401 and fail over directly to EVREN
        self.assertEqual(calls, [("kilo", "kilo-auto/free"), ("evren", "deepseek-v4.1-flash")])
        self.assertEqual(llm.last_used_model, "deepseek-v4.1-flash")

    def test_resilient_llm_retries_on_empty_reasoning_only_output(self) -> None:
        spec = sb.AgentSpec(
            name="Mimar",
            title="Mimar",
            model_name="bad-reasoning-only",
            provider=sb.ProviderSpec(
                kind="openRouter",
                name="OpenRouter",
                base_url="https://openrouter.ai/api/v1",
                api_key="or-key",
                model_name="bad-reasoning-only",
                fallback_models=["good-model"],
            ),
        )
        llm = sb.ResilientSwarmsLLM(spec)

        class FakeMsg:
            def __init__(self, content):
                self.content = content

        class FakeChoice:
            def __init__(self, content):
                self.message = FakeMsg(content)

        class FakeResp:
            def __init__(self, content):
                self.choices = [FakeChoice(content)]
                self.usage = None

        seen = []

        def fake_completion(**kwargs):
            seen.append(kwargs["model"])
            if kwargs["model"] == "bad-reasoning-only":
                return FakeResp(None)
            return FakeResp("<think>internal</think>Final answer")

        import litellm
        with patch.object(litellm, "completion", side_effect=fake_completion):
            out = llm.run("ping")

        self.assertEqual(out, "Final answer")
        self.assertEqual(seen, ["bad-reasoning-only", "good-model"])

    def test_runtime_load_tracker_idle_busy_and_cooldowns(self) -> None:
        sb.RUNTIME_TRACKER.clear()
        try:
            evren = sb.ProviderSpec(
                kind="evren",
                name="EVREN",
                base_url="https://evren.example/v1",
                api_key="evren-key",
            )
            openrouter = sb.ProviderSpec(
                kind="openRouter",
                name="OpenRouter",
                base_url="https://openrouter.ai/api/v1",
                api_key="or-key",
            )
            kilo = sb.ProviderSpec(
                kind="kilo",
                name="Kilo",
                base_url="https://api.kilo.ai/api/gateway",
                api_key="kilo-key",
            )

            cand_busy = (evren, "model-busy")
            cand_idle = (evren, "model-idle")
            cand_cooled = (openrouter, "model-rate-limited")

            sb.RUNTIME_TRACKER.begin_in_flight(evren, "model-busy")
            sb.RUNTIME_TRACKER.mark_failure(openrouter, "model-rate-limited", RuntimeError("429 Too Many Requests"))

            ordered = sb.RUNTIME_TRACKER.order_candidates([cand_busy, cand_cooled, cand_idle])
            self.assertEqual(ordered, [cand_idle, cand_busy, cand_cooled])
            sb.RUNTIME_TRACKER.end_in_flight(evren, "model-busy")

            # 1 transient failure cools only that model; 2nd transient failure triggers provider-level cooldown
            fatal1 = sb.RUNTIME_TRACKER.mark_failure(kilo, "kilo-1", RuntimeError("502 Bad Gateway"))
            self.assertFalse(fatal1)
            self.assertTrue(sb.RUNTIME_TRACKER.is_cooled(kilo, "kilo-1"))
            self.assertFalse(sb.RUNTIME_TRACKER.is_cooled(kilo, "kilo-2"))

            fatal2 = sb.RUNTIME_TRACKER.mark_failure(kilo, "kilo-2", RuntimeError("504 Gateway Timeout"))
            self.assertFalse(fatal2)
            self.assertTrue(sb.RUNTIME_TRACKER.is_cooled(kilo, "kilo-3"))

            # Fatal error cools the whole provider immediately
            fatal3 = sb.RUNTIME_TRACKER.mark_failure(openrouter, "model-other", RuntimeError("401 Unauthorized"))
            self.assertTrue(fatal3)
            self.assertTrue(sb.RUNTIME_TRACKER.is_cooled(openrouter, "fresh-model"))
        finally:
            sb.RUNTIME_TRACKER.clear()

    def test_resilient_llm_multi_hop_fallback_providers_and_telemetry(self) -> None:
        sb.RUNTIME_TRACKER.clear()
        try:
            kilo = sb.ProviderSpec(
                kind="kilo",
                name="Kilo Gateway",
                base_url="https://api.kilo.ai/api/gateway",
                api_key="kilo-bad-token",
                model_name="bad-kilo",
            )
            openrouter = sb.ProviderSpec(
                kind="openRouter",
                name="OpenRouter",
                base_url="https://openrouter.ai/api/v1",
                api_key="or-token",
                model_name="or-rate-limited",
            )
            evren = sb.ProviderSpec(
                kind="evren",
                name="EVREN",
                base_url="https://evren.example/v1",
                api_key="evren-good-token",
                auth_style="bearerAndXApiKey",
                model_name="deepseek-v4.1-flash",
            )
            spec = sb.AgentSpec(
                name="DevOps",
                title="DevOps Engineer",
                model_name="bad-kilo",
                provider=kilo,
                fallback_provider=openrouter,
                fallback_providers=[openrouter, evren],
            )
            telemetry = sb.SwarmTelemetryCollector()
            llm = sb.ResilientSwarmsLLM(spec, telemetry=telemetry)
            calls = []

            def fake_http(self_llm, prov, model, task=None, messages=None):
                calls.append((prov.kind, model))
                if prov.kind == "kilo":
                    raise RuntimeError("401 AuthenticationError")
                if prov.kind == "openRouter":
                    raise RuntimeError("429 Too Many Requests")
                return "Multi-hop failover ok"

            with patch.object(sb.ResilientSwarmsLLM, "_call_http_provider", fake_http):
                out = llm.run("deploy check")

            self.assertEqual(out, "Multi-hop failover ok")
            self.assertEqual(
                calls,
                [("kilo", "bad-kilo"), ("openRouter", "or-rate-limited"), ("evren", "deepseek-v4.1-flash")],
            )
            tdict = telemetry.to_dict()
            self.assertEqual(len(tdict["failed_candidates"]), 2)
            self.assertTrue(tdict["failed_candidates"][0]["is_provider_fatal"])
            self.assertFalse(tdict["failed_candidates"][1]["is_provider_fatal"])
            self.assertEqual(tdict["used_routes"][0]["provider_kind"], "evren")
            self.assertTrue(tdict["used_routes"][0]["used_fallback"])
        finally:
            sb.RUNTIME_TRACKER.clear()

    def test_resilient_llm_cancellation_raises_immediately(self) -> None:
        sb.RUNTIME_TRACKER.clear()
        spec = sb.AgentSpec(
            name="Mimar",
            title="Mimar",
            model_name="deepseek-v4.1-flash",
            provider=sb.ProviderSpec(
                kind="evren",
                name="EVREN",
                base_url="https://evren.example/v1",
                api_key="evren-key",
                model_name="deepseek-v4.1-flash",
            ),
        )
        llm = sb.ResilientSwarmsLLM(spec, cancel_check=lambda: True)
        with patch.object(sb.ResilientSwarmsLLM, "_call_http_provider", side_effect=AssertionError("Should not invoke HTTP when cancelled")):
            with self.assertRaises(sb.SwarmCancelledError):
                llm.run("task")

    def test_topologies_route_internal_agents_through_resilient_llm_and_emit_telemetry(self) -> None:
        sb.RUNTIME_TRACKER.clear()
        try:
            import litellm

            evren = {
                "kind": "evren",
                "name": "EVREN",
                "base_url": "https://evren.example/v1",
                "api_key": "evren-key",
                "auth_style": "bearerAndXApiKey",
                "model_name": "deepseek-v4.1-flash",
                "fallback_models": ["qwen3.8-flash-next"],
            }
            agents = [
                {
                    "name": "Mimar",
                    "title": "Kıdemli Mimar",
                    "system_prompt": "Mimari analiz yap.",
                    "model_name": "deepseek-v4.1-flash",
                    "temperature": 0.2,
                    "role": "director",
                    "provider": evren,
                },
                {
                    "name": "Kodcu",
                    "title": "Swift Geliştirici",
                    "system_prompt": "Swift kodla.",
                    "model_name": "deepseek-v4.1-flash",
                    "temperature": 0.2,
                    "role": "developer",
                    "provider": evren,
                },
            ]

            def fake_http(self_llm, prov, model, task=None, messages=None):
                return f"[{self_llm.spec.name}] Ajan çıktısı tamamlandı."

            def fail_bare_litellm(**kwargs):
                raise AssertionError(f"Bare litellm.completion called bypassing ResilientSwarmsLLM: {kwargs.get('model')}")

            with patch.object(sb.ResilientSwarmsLLM, "_call_http_provider", fake_http), patch.object(
                litellm, "completion", side_effect=fail_bare_litellm
            ):
                for topo in ("MajorityVoting", "HierarchicalSwarm", "MultiAgentRouter", "PlannerWorkerSwarm", "GroupChat"):
                    res = self.client.post(
                        "/v1/swarm/run",
                        json={
                            "task": f"{topo} topolojisi için koordineli yanıt üret",
                            "swarm_type": topo,
                            "max_loops": 1,
                            "agents": agents,
                            "director": agents[0],
                        },
                    )
                    self.assertEqual(res.status_code, 200, f"{topo} failed: {res.text}")
                    body = res.json()
                    self.assertEqual(body["status"], "completed", f"{topo} status: {body}")
                    self.assertTrue(body["final_output"].strip(), f"{topo} empty final_output")
                    self.assertGreaterEqual(len(body["telemetry"]["used_routes"]), 1, f"{topo} missing telemetry")
        finally:
            sb.RUNTIME_TRACKER.clear()

    def test_evren_concurrency_cap_slot_wait_and_retry_telemetry(self) -> None:
        import threading

        sb.RUNTIME_TRACKER.clear()
        try:
            evren = sb.ProviderSpec(
                kind="evren",
                name="EVREN",
                base_url="https://evren.example/v1",
                api_key="evren-key",
            )
            openrouter = sb.ProviderSpec(
                kind="openRouter",
                name="OpenRouter",
                base_url="https://openrouter.ai/api/v1",
                api_key="or-key",
            )

            self.assertEqual(sb.RuntimeLoadTracker.provider_concurrency_limit(evren), 3)
            for m in ("m1", "m2", "m3"):
                self.assertTrue(sb.RUNTIME_TRACKER.acquire_provider_slot(evren, m, max_wait=0.2))
            self.assertEqual(sb.RUNTIME_TRACKER.provider_in_flight(evren), 3)

            # 4th EVREN call must respect the cap without starving an idle fallback provider
            ordered = sb.RUNTIME_TRACKER.order_candidates([(evren, "m4"), (openrouter, "or-model")])
            self.assertEqual(ordered[0], (openrouter, "or-model"))
            self.assertFalse(sb.RUNTIME_TRACKER.acquire_provider_slot(evren, "m4", max_wait=0.05))

            def release_one_soon() -> None:
                import time
                time.sleep(0.08)
                sb.RUNTIME_TRACKER.end_in_flight(evren, "m1")

            t = threading.Thread(target=release_one_soon, daemon=True)
            t.start()
            self.assertTrue(sb.RUNTIME_TRACKER.acquire_provider_slot(evren, "m4", max_wait=1.0))
            sb.RUNTIME_TRACKER.end_in_flight(evren, "m4")
            sb.RUNTIME_TRACKER.end_in_flight(evren, "m2")
            sb.RUNTIME_TRACKER.end_in_flight(evren, "m3")
            t.join(timeout=1.0)

            # Retry policy + telemetry.log_event must handle snake_case max_retries without AttributeError
            telemetry = sb.SwarmTelemetryCollector()
            spec = sb.AgentSpec(
                name="Tamirci",
                title="Tamirci",
                model_name="m-retry",
                provider=evren.model_copy(update={"model_name": "m-retry"}),
                retry_policy={"max_retries": 2, "initial_delay": 0.01, "multiplier": 1.0},
            )
            llm = sb.ResilientSwarmsLLM(spec, telemetry=telemetry, retry_policy=spec.retry_policy)
            attempts = []

            def flaky_http(self_llm, prov, model, task=None, messages=None):
                attempts.append((prov.kind, model))
                if len(attempts) == 1:
                    raise RuntimeError("503 Service Unavailable")
                return "Recovered on retry"

            with patch.object(sb.ResilientSwarmsLLM, "_call_http_provider", flaky_http):
                out = llm.run("retry check")

            self.assertEqual(out, "Recovered on retry")
            self.assertEqual(len(attempts), 2)
            self.assertEqual(len(telemetry.events), 1)
        finally:
            sb.RUNTIME_TRACKER.clear()

    def test_auth_enforced_on_runs_cancel_and_mcp_notifications(self) -> None:
        sb.RUNTIME_TRACKER.clear()
        try:
            with patch.dict("os.environ", {"SWARMS_AUTH_TOKEN": "top-secret-token"}):
                unauth_runs = self.client.get("/v1/swarm/runs")
                self.assertEqual(unauth_runs.status_code, 401)
                unauth_cancel = self.client.post("/v1/swarm/cancel/does-not-exist")
                self.assertEqual(unauth_cancel.status_code, 401)
                auth_runs = self.client.get(
                    "/v1/swarm/runs",
                    headers={"Authorization": "Bearer top-secret-token"},
                )
                self.assertEqual(auth_runs.status_code, 200)

            notif = self.client.post(
                "/mcp",
                json={"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {}},
            )
            self.assertEqual(notif.status_code, 202)
            bad_swarm_call = self.client.post(
                "/mcp",
                json={
                    "jsonrpc": "2.0",
                    "id": 9,
                    "method": "tools/call",
                    "params": {"name": "swarm_run", "arguments": {"task": "hello", "max_loops": "not-an-int"}},
                },
            )
            self.assertEqual(bad_swarm_call.status_code, 200)
            self.assertEqual(bad_swarm_call.json()["error"]["code"], -32602)
        finally:
            sb.RUNTIME_TRACKER.clear()

    def test_antigravity_cli_llm_parses_usage_and_rejects_error_or_empty_json(self) -> None:
        cli = sb.AntigravityCLILLM(model_name="gemini-4-hydrogen-xhigh", bin_hint="/usr/bin/true")

        class FakeProc:
            def __init__(self, rc: int, out: str, err: str = "") -> None:
                self.returncode = rc
                self._out = out
                self._err = err
            def poll(self):
                return self.returncode
            def communicate(self):
                return (self._out, self._err)

        ok_json = '{"conversation_id":"c1","status":"SUCCESS","response":"Tamamlandı","usage":{"input_tokens":120,"output_tokens":35,"cache_read_tokens":10,"thinking_tokens":15}}'
        with patch.object(sb, "resolve_agy_binary", return_value="/usr/bin/true"), patch.object(
            sb.subprocess, "Popen", return_value=FakeProc(0, ok_json)
        ):
            out = cli.run("check")
        self.assertEqual(out, "Tamamlandı")
        self.assertEqual(cli.usage["input_tokens"], 120)
        self.assertEqual(cli.usage["output_tokens"], 35)
        self.assertEqual(cli.usage["cached_tokens"], 10)
        self.assertEqual(cli.usage["reasoning_tokens"], 15)
        self.assertEqual(cli.usage["total_tokens"], 155)

        err_json = '{"status":"ERROR","error":"quota exceeded"}'
        with patch.object(sb, "resolve_agy_binary", return_value="/usr/bin/true"), patch.object(
            sb.subprocess, "Popen", return_value=FakeProc(0, err_json)
        ):
            with self.assertRaises(RuntimeError):
                cli.run("check")

        empty_json = '{"status":"SUCCESS","response":"   "}'
        with patch.object(sb, "resolve_agy_binary", return_value="/usr/bin/true"), patch.object(
            sb.subprocess, "Popen", return_value=FakeProc(0, empty_json)
        ):
            with self.assertRaises(RuntimeError):
                cli.run("check")

    def test_resilient_llm_fast_fails_over_on_quota_and_429_without_retry_sleep(self) -> None:
        sb.RUNTIME_TRACKER.clear()
        try:
            import time

            telemetry = sb.SwarmTelemetryCollector()
            spec = sb.AgentSpec(
                name="KodAnalist",
                title="Analist",
                model_name="gemini-quota-hit",
                provider=sb.ProviderSpec(
                    kind="evren",
                    name="EVREN",
                    base_url="https://evren.example/v1",
                    api_key="evren-key",
                    model_name="gemini-quota-hit",
                    fallback_models=["deepseek-v4.1-flash"],
                ),
                retry_policy={"max_retries": 3, "initial_delay": 2.0, "multiplier": 2.0},
            )
            llm = sb.ResilientSwarmsLLM(spec, telemetry=telemetry, retry_policy=spec.retry_policy)
            calls = []

            def quota_then_ok(self_llm, prov, model, task=None, messages=None):
                calls.append(model)
                if model == "gemini-quota-hit":
                    raise RuntimeError("429 RESOURCE_EXHAUSTED: Individual quota reached")
                return "Failover succeeded immediately"

            t0 = time.monotonic()
            with patch.object(sb.ResilientSwarmsLLM, "_call_http_provider", quota_then_ok):
                out = llm.run("hello")
            elapsed = time.monotonic() - t0

            self.assertEqual(out, "Failover succeeded immediately")
            self.assertEqual(calls, ["gemini-quota-hit", "deepseek-v4.1-flash"])
            self.assertLess(elapsed, 0.5)
            self.assertEqual(len(telemetry.events), 0)
        finally:
            sb.RUNTIME_TRACKER.clear()

    def test_bridge_local_tools_anthropic_adapter_artifacts_and_stderr(self) -> None:
        from pathlib import Path
        import tempfile

        sb.RUNTIME_TRACKER.clear()
        try:
            with tempfile.TemporaryDirectory() as td:
                ws = Path(td)
                (ws / "sample.py").write_text("VALUE = 1\n", encoding="utf-8")

                # 1. Read-only blocks writes cleanly
                blocked = sb._execute_bridge_local_tool("write_file", "new.txt|||hello", str(ws), False, None)
                self.assertIn("Güvenlik engeli", blocked)

                # 2. Traversal outside workspace rejected
                escaped = sb._execute_bridge_local_tool("write_file", "../outside.txt|||bad", str(ws), True, None)
                self.assertIn("Güvenlik engeli", escaped)

                # 3. Tool ReAct loop executes patch_file, records edited_files & extracts Mermaid artifact
                telemetry = sb.SwarmTelemetryCollector()
                spec = sb.AgentSpec(
                    name="Kod",
                    title="Developer",
                    model_name="claude-sonnet-4-6",
                    provider=sb.ProviderSpec(
                        kind="custom",
                        name="Anthropic",
                        base_url="https://api.anthropic.com/v1",
                        api_key="test-key",
                        auth_style="xApiKey",
                        model_name="claude-sonnet-4-6",
                    ),
                )
                self.assertTrue(sb._is_anthropic_provider(spec.provider))

                llm = sb.ResilientSwarmsLLM(
                    spec,
                    workspace_path=str(ws),
                    allow_local_edits=True,
                    telemetry=telemetry,
                )
                turns = []

                def scripted_http(self_llm, prov, model, task=None, messages=None):
                    turns.append(len(turns))
                    if len(turns) == 1:
                        return '<tool name="patch_file">sample.py|||VALUE = 1|||VALUE = 99</tool>'
                    return "Güncellendi.\n\n```mermaid\nflowchart LR\nA[Patch] --> B[Verified]\n```"

                with patch.object(sb.ResilientSwarmsLLM, "_call_http_provider", scripted_http):
                    out = llm.run("patch sample.py")

                self.assertEqual((ws / "sample.py").read_text(encoding="utf-8"), "VALUE = 99\n")
                self.assertEqual(telemetry.edited_files, ["sample.py"])
                artifacts = sb._extract_bridge_artifacts([{"agent_name": "Kod", "output": out}], out)
                self.assertEqual(len(artifacts), 1)
                self.assertEqual(artifacts[0]["kind"], "mermaid")

                # 4. AntigravityCLILLM stderr real pipe handles failure without AttributeError
                cli = sb.AntigravityCLILLM(model_name="gemini", bin_hint="/usr/bin/false")
                out_proc = __import__("io").StringIO("")
                err_proc = __import__("io").StringIO("custom cli stderr msg")

                class PipeProc:
                    returncode = 1
                    stdout = out_proc
                    stderr = err_proc
                    def poll(self):
                        return 1
                    def wait(self, timeout=None):
                        return 1

                with patch.object(sb, "resolve_agy_binary", return_value="/usr/bin/false"), patch.object(
                    sb.subprocess, "Popen", return_value=PipeProc()
                ):
                    with self.assertRaises(RuntimeError) as ctx:
                        cli.run("fail test")
                self.assertIn("custom cli stderr msg", str(ctx.exception))
        finally:
            sb.RUNTIME_TRACKER.clear()

    def test_cloud_adapters_lock_mode_and_usage_usd(self) -> None:
        p_claude = sb.ProviderSpec(kind="claude", name="Claude", base_url="https://api.anthropic.com/v1", api_key="sk-ant-x", model_name="claude-sonnet-4-6")
        p_openai = sb.ProviderSpec(kind="openai", name="OpenAI", base_url="https://api.openai.com/v1", api_key="sk-x", model_name="gpt-5.4")
        p_gemini = sb.ProviderSpec(kind="gemini", name="Gemini", base_url="https://generativelanguage.googleapis.com/v1beta", api_key="AIza-x", model_name="gemini-2.5-flash")
        self.assertTrue(sb._is_anthropic_provider(p_claude))
        self.assertTrue(sb._is_openai_responses_provider(p_openai))
        self.assertTrue(sb._is_gemini_provider(p_gemini))

        locked_spec = sb.AgentSpec(
            name="Atlas",
            model_name="claude-sonnet-4-6",
            model_selection_mode="locked",
            provider=p_claude,
            fallback_provider=p_openai,
            fallback_providers=[p_gemini],
        )
        cands = sb._provider_candidates_for_spec(locked_spec)
        self.assertEqual(len(cands), 1)
        self.assertEqual(cands[0][1], "claude-sonnet-4-6")

        # Cost estimator applies cached token discount and returns $0 for EVREN
        self.assertEqual(sb.estimate_usage_usd("evren", "deepseek-v4.1-flash", 50000, 10000, 0), 0.0)
        sonnet_usd = sb.estimate_usage_usd("claude", "claude-sonnet-4-6", 1_000_000, 0, 500_000)
        self.assertAlmostEqual(sonnet_usd, 1.65, places=2)

    def test_v8_ipc_contract_blackboard_rag_zdr_and_version(self) -> None:
        self.assertEqual(sb.BRIDGE_VERSION, "2026.12.07.1")
        p_or = sb.ProviderSpec(
            kind="openRouter",
            name="OpenRouter",
            base_url="https://openrouter.ai/api/v1",
            api_key="sk-or-test",
            model_name="qwen/qwen3-coder",
        )
        req = sb.SwarmRunRequest(
            task="Mimariyi özetle",
            swarm_type="SequentialWorkflow",
            max_loops=1,
            blackboard_summary="Karar: JWT yerine kısa ömürlü token",
            rag_snippets=["[corpus] SQLite WAL eşzamanlı okuma sağlar."],
            budget_max_usd=1.25,
            enable_zdr=True,
            agents=[
                sb.AgentSpec(
                    name="Mimar",
                    title="Yazılım Mimarı",
                    model_name="qwen/qwen3-coder",
                    provider=p_or,
                )
            ],
        )
        self.assertEqual(req.budget_max_usd, 1.25)
        self.assertTrue(req.enable_zdr)

        captured: dict = {}

        class FakeMsg:
            def __init__(self, content: str):
                self.content = content

        class FakeChoice:
            def __init__(self, content: str):
                self.message = FakeMsg(content)

        class FakeUsage:
            prompt_tokens = 120
            completion_tokens = 45
            cached_tokens = 20

        class FakeResp:
            choices = [FakeChoice("Özet tamamlandı.")]
            usage = FakeUsage()

        def fake_completion(**kwargs):
            captured["kwargs"] = kwargs
            return FakeResp()

        import litellm

        sb.RUNTIME_TRACKER.clear()
        try:
            run_state = sb.RunState(
                run_id="r-v8-ipc",
                swarm_type=req.swarm_type,
                task_preview=req.task,
                agent_names=["Mimar"],
            )
            with patch.object(litellm, "completion", side_effect=fake_completion):
                used_type, final_out, steps = sb.run_swarm_sync(req, run_state)

            self.assertEqual(used_type, "SequentialWorkflow")
            self.assertIn("Özet tamamlandı.", final_out)
            self.assertGreaterEqual(len(steps), 1)

            msgs = captured["kwargs"].get("messages") or []
            user_text = "\n".join(str(m.get("content", "")) for m in msgs)
            self.assertIn("Karar: JWT yerine kısa ömürlü token", user_text)
            self.assertIn("[KÜRASYONLU BİLGİ & RAG]:", user_text)
            self.assertIn("SQLite WAL eşzamanlı okuma sağlar.", user_text)
            self.assertIn("[GÖREV]:", user_text)
            self.assertEqual(
                captured["kwargs"].get("extra_body"),
                {"provider": {"data_collection": "deny"}},
            )
        finally:
            sb.RUNTIME_TRACKER.clear()

    def test_budget_max_usd_halts_excessive_swarm_and_zdr_propagates_to_directors(self) -> None:
        p_claude = sb.ProviderSpec(
            kind="claude",
            name="Claude",
            base_url="https://api.anthropic.com/v1",
            api_key="sk-ant-budget-test",
            model_name="claude-sonnet-4-6",
        )
        telemetry = sb.SwarmTelemetryCollector(budget_max_usd=0.05, enable_zdr=True)
        spec = sb.AgentSpec(
            name="Kodcu",
            title="Yazılımcı",
            model_name="claude-sonnet-4-6",
            provider=p_claude,
        )
        director_agent = sb.build_swarms_agent(spec, telemetry=telemetry)
        self.assertTrue(getattr(director_agent.llm, "enable_zdr", False))

        # 20k input ($0.06) exceeds budget_max_usd=0.05 and aborts the next Swarm call cleanly
        telemetry.record_usage("claude", "claude-sonnet-4-6", input_tok=20_000, output_tok=500, cached_tok=0)
        self.assertTrue(telemetry.is_budget_exceeded())
        with self.assertRaises(sb.SwarmCancelledError) as ctx:
            director_agent.llm.run("Devam et")
        self.assertIn("BudgetGuard", str(ctx.exception))

    def test_order_candidates_respects_primary_for_locked_with_fallback(self) -> None:
        sb.RUNTIME_TRACKER.clear()
        try:
            evren = sb.ProviderSpec(
                kind="evren",
                name="EVREN",
                base_url="https://evren.example/v1",
                api_key="evren-key",
            )
            openrouter = sb.ProviderSpec(
                kind="openRouter",
                name="OpenRouter",
                base_url="https://openrouter.ai/api/v1",
                api_key="or-key",
            )
            primary_busy = (evren, "deepseek-v4.1-flash")
            backup_idle = (openrouter, "qwen/qwen3-coder")
            sb.RUNTIME_TRACKER.begin_in_flight(evren, "deepseek-v4.1-flash")

            # LockedWithFallback keeps busy healthy primary FIRST (no unnecessary model hijacking)
            ordered_sticky = sb.RUNTIME_TRACKER.order_candidates(
                [primary_busy, backup_idle], respect_primary_order=True
            )
            self.assertEqual(ordered_sticky, [primary_busy, backup_idle])

            # Only when primary actually fails / enters cooldown does backup take over
            sb.RUNTIME_TRACKER.end_in_flight(evren, "deepseek-v4.1-flash")
            sb.RUNTIME_TRACKER.mark_failure(evren, "deepseek-v4.1-flash", RuntimeError("503 Service Unavailable"))
            ordered_after_err = sb.RUNTIME_TRACKER.order_candidates(
                [primary_busy, backup_idle], respect_primary_order=True
            )
            self.assertEqual(ordered_after_err, [backup_idle, primary_busy])
        finally:
            sb.RUNTIME_TRACKER.clear()

    def test_cloud_provider_high_concurrency_and_parallel_readonly_tools(self) -> None:
        import tempfile, time
        from pathlib import Path

        openrouter = sb.ProviderSpec(
            kind="openRouter",
            name="OpenRouter",
            base_url="https://openrouter.ai/api/v1",
            api_key="or-key",
        )
        kilo = sb.ProviderSpec(
            kind="kilo",
            name="Kilo Gateway",
            base_url="https://api.kilo.ai/api/gateway",
            api_key="kilo-key",
        )
        evren = sb.ProviderSpec(
            kind="evren",
            name="EVREN",
            base_url="https://evren.example/v1",
            api_key="evren-key",
        )
        cli = sb.ProviderSpec(
            kind="antigravityCLI",
            name="Antigravity CLI",
            base_url="agy",
        )
        zai = sb.ProviderSpec(kind="zai", name="Z.ai", base_url="https://api.z.ai/api/paas/v4", api_key="z-key")
        nvidia = sb.ProviderSpec(kind="nvidia", name="NVIDIA", base_url="https://integrate.api.nvidia.com/v1", api_key="n-key")
        cerebras = sb.ProviderSpec(kind="cerebras", name="Cerebras", base_url="https://api.cerebras.ai/v1", api_key="c-key")
        gemini_native = sb.ProviderSpec(kind="gemini", name="Gemini", base_url="https://generativelanguage.googleapis.com/v1beta", api_key="g-key")
        gemini_oai = sb.ProviderSpec(kind="gemini", name="Gemini OAI", base_url="https://generativelanguage.googleapis.com/v1beta/openai/", api_key="g-key")

        self.assertEqual(sb.RuntimeLoadTracker.provider_concurrency_limit(zai), 1)
        self.assertEqual(sb.RuntimeLoadTracker.provider_concurrency_limit(nvidia), 12)
        self.assertEqual(sb.RuntimeLoadTracker.provider_concurrency_limit(cerebras), 10)
        self.assertGreaterEqual(sb.RuntimeLoadTracker.provider_concurrency_limit(openrouter), 4)
        self.assertGreaterEqual(sb.RuntimeLoadTracker.provider_concurrency_limit(kilo), 8)
        self.assertEqual(sb.RuntimeLoadTracker.provider_concurrency_limit(cli), 3)
        self.assertEqual(sb.RuntimeLoadTracker.provider_concurrency_limit(evren), 3)
        self.assertTrue(sb._is_gemini_provider(gemini_native))
        self.assertFalse(sb._is_gemini_provider(gemini_oai))

        # Verify parallel read-only bridge local tools run concurrently instead of serial sum
        with tempfile.TemporaryDirectory() as ws:
            for i in range(4):
                Path(ws, f"f{i}.txt").write_text(f"hello {i}\n", encoding="utf-8")
            calls_seen = 0
            orig_exec = sb._execute_bridge_local_tool
            orig_call_http = sb.ResilientSwarmsLLM._call_http_provider

            def slow_read(name, argument, workspace_path, allow_local_edits, telemetry):
                if name == "read_file":
                    time.sleep(0.18)
                return orig_exec(name, argument, workspace_path, allow_local_edits, telemetry)

            def fake_http(self_llm, prov, model, task=None, messages=None):
                nonlocal calls_seen
                calls_seen += 1
                if calls_seen == 1:
                    return "\n".join(f'<tool name="read_file">f{i}.txt</tool>' for i in range(4))
                return "parallel reads done"

            sb._execute_bridge_local_tool = slow_read
            sb.ResilientSwarmsLLM._call_http_provider = fake_http
            try:
                spec = sb.AgentSpec(
                    name="Reader",
                    title="Araştırmacı",
                    model_name="or-model",
                    provider=openrouter,
                    enable_local_tools=True,
                )
                llm = sb.ResilientSwarmsLLM(spec, workspace_path=ws)
                t0 = time.monotonic()
                out = llm._call_http_with_workspace_tools(openrouter, "or-model", task="read", messages=[])
                elapsed = time.monotonic() - t0
                self.assertEqual(out, "parallel reads done")
                # 4 x 0.18s in parallel should complete well under 0.50s (serial would be >= 0.72s)
                self.assertLess(elapsed, 0.55)
            finally:
                sb._execute_bridge_local_tool = orig_exec
                sb.ResilientSwarmsLLM._call_http_provider = orig_call_http

    def test_streaming_cancel_aborts_immediately_and_agy_sets_xdg_cache_home(self) -> None:
        prov = sb.ProviderSpec(
            kind="evren",
            name="EVREN",
            base_url="https://evren-llmapi.ssyz.org.tr/v1",
            api_key="evren-test-key",
            model_name="deepseek-v4.1-flash",
        )
        spec = sb.AgentSpec(name="StreamTest", title="Dev", model_name="deepseek-v4.1-flash", provider=prov)
        cancel_flag = False
        closed = False

        class FakeDelta:
            def __init__(self, content: str):
                self.content = content

        class FakeChoice:
            def __init__(self, content: str):
                self.delta = FakeDelta(content)

        class FakeChunk:
            def __init__(self, content: str, usage=None):
                self.choices = [FakeChoice(content)]
                self.usage = usage

        class CancelableStream:
            def __iter__(self):
                nonlocal cancel_flag
                yield FakeChunk("part1 ")
                cancel_flag = True
                yield FakeChunk("part2")

            def close(self):
                nonlocal closed
                closed = True

        llm = sb.ResilientSwarmsLLM(spec, cancel_check=lambda: cancel_flag)
        import litellm
        with patch.object(litellm, "completion", return_value=CancelableStream()):
            with self.assertRaises(sb.SwarmCancelledError):
                llm._call_http_provider(prov, "deepseek-v4.1-flash", task="hi", messages=[])
        self.assertTrue(closed, "Cancelled stream must close response cleanly")

        # Non-cancelled stream accumulates content & usage
        cancel_flag = False
        closed = False
        usage_chunk = {"prompt_tokens": 10, "completion_tokens": 5, "prompt_tokens_details": {"cached_tokens": 3}}
        chunks = [FakeChunk("<think>x</think>Selam "), FakeChunk("Dünya", usage=usage_chunk)]
        with patch.object(litellm, "completion", return_value=iter(chunks)):
            out = llm._call_http_provider(prov, "deepseek-v4.1-flash", task="hi", messages=[])
        self.assertEqual(out, "Selam Dünya")
        self.assertEqual(llm.usage["input_tokens"], 10)
        self.assertEqual(llm.usage["cached_tokens"], 3)

        # AntigravityCLILLM sets XDG_CACHE_HOME automatically when absent
        captured_env = {}

        class FakeProc:
            returncode = 0
            stdout = None
            stderr = None
            def poll(self):
                return 0
            def communicate(self):
                return (json.dumps({"status": "SUCCESS", "response": "AGY_OK"}), "")

        def fake_popen(args, **kwargs):
            captured_env.update(kwargs.get("env") or {})
            return FakeProc()

        with patch.object(sb, "resolve_agy_binary", return_value="/usr/bin/true"), \
             patch.dict("os.environ", {"XDG_CACHE_HOME": ""}, clear=False), \
             patch.object(sb.subprocess, "Popen", side_effect=fake_popen):
            cli = sb.AntigravityCLILLM(model_name="gemini-4-hydrogen-medium")
            self.assertEqual(cli.run(task="test"), "AGY_OK")
        self.assertTrue(captured_env.get("XDG_CACHE_HOME", "").endswith("/.cache"))

        # Interruptible HTTP wrapper aborts blocked call fast and run_swarm_sync skips fallback on cancelled AgentLLMError
        import threading
        cancelled_run = False

        def slow_blocking_completion(**kwargs):
            time.sleep(3.0)
            return None

        def trigger_cancel():
            nonlocal cancelled_run
            time.sleep(0.2)
            cancelled_run = True

        llm_blocked = sb.ResilientSwarmsLLM(spec, cancel_check=lambda: cancelled_run)
        t_bg = threading.Thread(target=trigger_cancel, daemon=True)
        t_bg.start()
        t_start = time.monotonic()
        with patch.object(litellm, "completion", side_effect=slow_blocking_completion):
            with self.assertRaises(sb.SwarmCancelledError):
                llm_blocked._call_http_provider(prov, "deepseek-v4.1-flash", task="slow", messages=[])
        abort_elapsed = time.monotonic() - t_start
        self.assertLess(abort_elapsed, 1.2, f"Blocked HTTP call should abort promptly on cancel, took {abort_elapsed:.2f}s")

        # Cancelled AgentLLMError must raise SwarmCancelledError cleanly instead of falling back to RoundRobin
        req = sb.SwarmRunRequest(
            task="Test cancel bypass",
            swarm_type="SequentialWorkflow",
            max_loops=1,
            agents=[spec],
        )
        run_state = sb.RunState(run_id="r-cancel-fast", swarm_type="SequentialWorkflow", task_preview="Test", agent_names=["StreamTest"], cancelled=True)
        calls = 0

        def fake_router_cancel(*args, **kwargs):
            nonlocal calls
            calls += 1
            raise RuntimeError("Agent 'StreamTest': failed: Swarm görevi kullanıcı tarafından iptal edildi.")

        with patch.object(sb, "SwarmRouter") as mock_router:
            mock_router.return_value.run.side_effect = fake_router_cancel
            with self.assertRaises(sb.SwarmCancelledError):
                sb.run_swarm_sync(req, run_state)
        self.assertEqual(calls, 1, "Cancelled run must never trigger RoundRobin fallback retry")

    def test_bridge_path_hardening_and_new_free_providers(self) -> None:
        import tempfile
        from pathlib import Path

        with tempfile.TemporaryDirectory() as ws:
            (Path(ws) / ".git" / "hooks").mkdir(parents=True, exist_ok=True)
            (Path(ws) / ".git" / "config").write_text("[core]\n", encoding="utf-8")
            (Path(ws) / ".secrets.key").write_text("secret", encoding="utf-8")
            (Path(ws) / ".auth-token").write_text("tok", encoding="utf-8")
            (Path(ws) / "Sources").mkdir(exist_ok=True)
            (Path(ws) / "Sources" / "app.py").write_text("print(1)\n", encoding="utf-8")

            self.assertIsNone(sb._safe_resolve_workspace_path(ws, ".git/config"))
            self.assertIsNone(sb._safe_resolve_workspace_path(ws, ".git/hooks/pre-commit"))
            self.assertIsNone(sb._safe_resolve_workspace_path(ws, ".secrets.key"))
            self.assertIsNone(sb._safe_resolve_workspace_path(ws, ".auth-token"))
            self.assertIsNone(sb._safe_resolve_workspace_path(ws, "../outside.txt"))
            self.assertIsNotNone(sb._safe_resolve_workspace_path(ws, "Sources/app.py"))

            out = sb._execute_bridge_local_tool("write_file", ".git/hooks/pre-commit|||#!/bin/sh\n", ws, True, None)
            self.assertIn("Güvenlik engeli", out)

        for kind, model in [
            ("opencodeZen", "deepseek-v4.1-flash-free"),
            ("opencodeZen", "big-pickle"),
            ("routeway", "gemma-4-26b-a4b-it-chimerax:free"),
            ("pollinations", "openai-fast"),
            ("ovhcloud", "Mistral-Small-3.2-24B-Instruct-2506"),
        ]:
            prov = sb.ProviderSpec(kind=kind, name=kind, base_url="https://example.test/v1")
            self.assertGreaterEqual(sb.RuntimeLoadTracker.provider_concurrency_limit(prov), 4)
            self.assertEqual(sb.estimate_usage_usd(kind, model, 10000, 5000), 0.0)


    def test_cycle8_slot_lease_held_until_abandoned_http_finishes(self) -> None:
        import threading
        sb.RUNTIME_TRACKER.clear()
        prov = sb.ProviderSpec(kind="zai", name="Z.ai", base_url="https://zai.example/v1", api_key="zai-key-123456", model_name="glm")
        spec = sb.AgentSpec(name="Kodcu", title="Dev", model_name="glm", provider=prov)
        cancel = {"v": False}
        release = threading.Event()
        started = threading.Event()

        def slow_sync(self_llm, p, m, task=None, messages=None):
            started.set()
            release.wait(5)
            return "late"

        llm = sb.ResilientSwarmsLLM(spec, cancel_check=lambda: cancel["v"])
        with patch.object(sb.ResilientSwarmsLLM, "_call_http_provider_sync", slow_sync):
            err = {}
            def go():
                try:
                    llm.run("task")
                except BaseException as exc:  # noqa: BLE001
                    err["e"] = exc
            th = threading.Thread(target=go)
            th.start()
            self.assertTrue(started.wait(2))
            cancel["v"] = True
            th.join(3)
            self.assertIsInstance(err.get("e"), sb.SwarmCancelledError)
            # Orphaned HTTP call still running -> Z.ai slot (limit 1) must stay occupied
            self.assertEqual(sb.RUNTIME_TRACKER.provider_in_flight(prov), 1)
            release.set()
            for _ in range(40):
                if sb.RUNTIME_TRACKER.provider_in_flight(prov) == 0:
                    break
                time.sleep(0.05)
            self.assertEqual(sb.RUNTIME_TRACKER.provider_in_flight(prov), 0)
        sb.RUNTIME_TRACKER.clear()

    def test_cycle8_native_topologies_director_dedupe_and_client_run_id(self) -> None:
        sb.RUNTIME_TRACKER.clear()
        evren = {"kind": "evren", "name": "EVREN", "base_url": "https://evren.example/v1", "api_key": "evren-key-xyz", "model_name": "m"}
        agents = [
            {"name": "Kodcu", "title": "Swift Geliştirici", "role": "developer", "provider": evren},
            {"name": "Mimar", "title": "Kıdemli Mimar", "role": "architect", "provider": evren},
            {"name": "Testci", "title": "QA", "role": "qa", "provider": evren},
        ]
        calls = []

        def fake_http(self_llm, prov, model, task=None, messages=None):
            name = self_llm.spec.name
            calls.append(name)
            text = (messages or [{}])[-1].get("content", "") if messages else (task or "")
            if "YALNIZCA JSON dizi" in text:
                return '[{"agent": "Kodcu", "task": "kodla"}, {"agent": "Testci", "task": "test et"}]'
            if "YALNIZCA JSON döndür" in text:
                return '{"agent": "Testci", "reason": "test"}'
            return f"[{name}] tamam"

        with patch.object(sb.ResilientSwarmsLLM, "_call_http_provider", fake_http):
            for topo in ("HierarchicalSwarm", "PlannerWorkerSwarm", "MultiAgentRouter", "GroupChat"):
                calls.clear()
                res = self.client.post("/v1/swarm/run", json={
                    "task": "Uygulama yap", "swarm_type": topo, "agents": agents,
                    "director": agents[0], "run_id": "client-run-abc123",
                })
                body = res.json()
                self.assertEqual(res.status_code, 200, body)
                self.assertNotIn("Fallback", body["swarm_type"], f"{topo} fell back: {body['swarm_type']}")
                self.assertEqual(body["run_id"], "client-run-abc123")
                self.assertTrue(body["final_output"].strip())
                if topo in ("HierarchicalSwarm", "PlannerWorkerSwarm"):
                    # Legacy director=agents[0] duplicate is ignored; architect coordinates and is not a worker
                    self.assertEqual(calls[0], "Mimar")
                    self.assertIn("Kodcu", calls)
                if topo == "MultiAgentRouter":
                    self.assertEqual(body["steps"][-1]["agent_name"], "Testci")
            bad = self.client.post("/v1/swarm/run", json={"task": "x", "swarm_type": "SequentialWorkflow", "agents": agents[:1], "run_id": "../evil"})
            self.assertEqual(bad.status_code, 200, bad.text)
            self.assertNotEqual(bad.json().get("run_id"), "../evil")
        sb.RUNTIME_TRACKER.clear()

    def test_cycle8_director_fallback_secret_redacted_and_role_word_boundary(self) -> None:
        prov = sb.ProviderSpec(kind="custom", base_url="https://x/v1", api_key="primary-secret-1")
        fb = sb.ProviderSpec(kind="custom", base_url="https://y/v1", api_key="director-fallback-secret")
        director = sb.AgentSpec(name="D", provider=prov, fallback_provider=fb)
        req = sb.SwarmRunRequest(task="t", agents=[sb.AgentSpec(name="A", provider=prov)], director=director)
        self.assertIn("director-fallback-secret", sb._collect_secrets(req))
        self.assertEqual(sb.map_role("Build Engineer", ""), "developer")
        self.assertEqual(sb.map_role("UI Tasarımcı", ""), "designer")
        self.assertFalse(sb._is_non_retryable_model_error(RuntimeError("context was 14004 tokens")))
        self.assertTrue(sb._is_non_retryable_model_error(RuntimeError("HTTP Error 429: Too Many Requests")))


if __name__ == "__main__":
    unittest.main()
