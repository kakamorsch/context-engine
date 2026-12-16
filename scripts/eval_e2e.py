#!/usr/bin/env python3
"""
End-to-End LLM Evaluation Suite for Context Engine (Fase 12).

Compares 3 real execution modes against any OpenAI-compatible LLM endpoint:
  1. raw            - Direct upstream calls (baseline, full unfiltered context)
  2. classic        - Context Engine proxy (-mode agent -no-cache-friendly)
  3. cache_friendly - Context Engine proxy (-mode agent -cache-friendly, Fase 12)

Measures:
  - Block A: Single-turn task accuracy (pass@1) across 8 noisy software engineering tasks
  - Block B: 10-turn ReAct agentic session measuring REAL upstream KV Prompt Caching
             (prompt_tokens_details.cached_tokens / cache_read_input_tokens),
             real TTFT, total prompt tokens, and multi-hop recall across Turn 1 + Turn 4 + Turn 9.

Environment variables (no secrets hardcoded):
  CE_EVAL_URL      OpenAI-compatible chat/completions URL
  CE_EVAL_MODEL    Model name (e.g. MiniMax-M3, gpt-4.1-mini, deepseek-chat)
  CE_EVAL_API_KEY  Bearer API key
"""

import argparse
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request
import uuid


def strip_thinking(text: str) -> str:
    cleaned = re.sub(r"<think>.*?</think>", "", text, flags=re.DOTALL)
    # Handle unclosed <think> if max_tokens cut it short
    if "<think>" in cleaned and "</think>" not in cleaned:
        cleaned = cleaned.split("<think>", 1)[0]
    return cleaned.strip()


def call_chat_stream(url: str, api_key: str, payload: dict, timeout: int = 90) -> dict:
    req = urllib.request.Request(
        url,
        data=json.dumps(payload).encode("utf-8"),
        headers={
            "Content-Type": "application/json",
            "Authorization": f"Bearer {api_key}",
        },
        method="POST",
    )
    t0 = time.perf_counter()
    ttft_ms = None
    content_parts = []
    reasoning_parts = []
    usage = {}
    ce_headers = {}

    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            for k, v in resp.headers.items():
                if k.lower().startswith("x-"):
                    ce_headers[k] = v
            for raw_line in resp:
                line = raw_line.decode("utf-8", errors="replace").strip()
                if not line.startswith("data:"):
                    continue
                data_str = line[5:].strip()
                if data_str == "[DONE]":
                    break
                try:
                    evt = json.loads(data_str)
                except json.JSONDecodeError:
                    continue
                if isinstance(evt.get("usage"), dict) and evt["usage"]:
                    usage = evt["usage"]
                for ch in evt.get("choices") or []:
                    delta = ch.get("delta") or {}
                    c = delta.get("content")
                    r = delta.get("reasoning_content")
                    if c:
                        if ttft_ms is None:
                            ttft_ms = (time.perf_counter() - t0) * 1000.0
                        content_parts.append(c)
                    if r:
                        if ttft_ms is None:
                            ttft_ms = (time.perf_counter() - t0) * 1000.0
                        reasoning_parts.append(r)
    except urllib.error.HTTPError as e:
        err_body = e.read().decode("utf-8", errors="replace")[:400]
        return {
            "ok": False,
            "error": f"HTTP {e.code}: {err_body}",
            "ttft_ms": 0.0,
            "total_ms": (time.perf_counter() - t0) * 1000.0,
            "content": "",
            "usage": {},
            "ce_headers": {},
        }
    except Exception as e:
        return {
            "ok": False,
            "error": f"{type(e).__name__}: {e}",
            "ttft_ms": 0.0,
            "total_ms": (time.perf_counter() - t0) * 1000.0,
            "content": "",
            "usage": {},
            "ce_headers": {},
        }

    total_ms = (time.perf_counter() - t0) * 1000.0
    if ttft_ms is None:
        ttft_ms = total_ms

    prompt_tokens = int(usage.get("prompt_tokens") or 0)
    completion_tokens = int(usage.get("completion_tokens") or 0)
    ptd = usage.get("prompt_tokens_details") or {}
    cached_tokens = int(
        ptd.get("cached_tokens")
        or usage.get("cache_read_input_tokens")
        or usage.get("prompt_cache_hit_tokens")
        or 0
    )

    raw_text = "".join(content_parts)
    answer = strip_thinking(raw_text)

    return {
        "ok": True,
        "error": "",
        "ttft_ms": ttft_ms,
        "total_ms": total_ms,
        "raw_content": raw_text,
        "content": answer,
        "prompt_tokens": prompt_tokens,
        "cached_tokens": cached_tokens,
        "completion_tokens": completion_tokens,
        "usage": usage,
        "ce_headers": ce_headers,
    }


TOOLS_SCHEMA = [
    {
        "type": "function",
        "function": {
            "name": "run_shell",
            "description": "Execute a shell command in the workspace and return stdout/stderr.",
            "parameters": {
                "type": "object",
                "properties": {"cmd": {"type": "string"}},
                "required": ["cmd"],
            },
        },
    }
]


# ---------------------------------------------------------------------------
# Block A: 8 realistic noisy software engineering tasks (pass@1)
# ---------------------------------------------------------------------------

def make_cargo_test_noise() -> str:
    lines = ["   Compiling billing-core v2.4.1 (/workspace/billing-core)", "running 181 tests"]
    for i in range(180):
        lines.append(f"\x1b[32mtest\x1b[0m engine::unit::test_case_{i:03d} ... \x1b[32mok\x1b[0m")
    lines.extend([
        "\x1b[31mtest\x1b[0m auth::jwt::test_refresh_token_revocation ... \x1b[31mFAILED\x1b[0m",
        "",
        "failures:",
        "",
        "---- auth::jwt::test_refresh_token_revocation stdout ----",
        "thread 'auth::jwt::test_refresh_token_revocation' panicked at src/auth/jwt.rs:142:9:",
        "assertion `left == right` failed: revoked refresh token must be rejected",
        "  left: 200",
        " right: 403",
        "",
        "test result: FAILED. 180 passed; 1 failed; 0 ignored; 0 measured; 0 filtered out; finished in 2.41s",
    ])
    return "\n".join(lines)


def make_pytest_noise() -> str:
    lines = ["============================= test session starts ==============================", "collected 141 items"]
    for i in range(140):
        lines.append(f"tests/billing/test_invoices.py::test_invoice_rule_{i:03d} PASSED [ {int(i/1.41):2d}%]")
    lines.extend([
        "tests/billing/test_proration.py::test_leap_year_credit FAILED [100%]",
        "=================================== FAILURES ===================================",
        "____________________________ test_leap_year_credit _____________________________",
        "    def calculate_daily_credit(amount_cents: int, days_in_period: int) -> int:",
        ">       return amount_cents // days_in_period",
        "E       ZeroDivisionError: integer division or modulo by zero",
        "billing/proration.py:88: ZeroDivisionError",
        "=========================== short test summary info ============================",
        "FAILED tests/billing/test_proration.py::test_leap_year_credit - ZeroDivisionError: integer division or modulo by zero",
        "========================= 1 failed, 140 passed in 3.12s ========================",
    ])
    return "\n".join(lines)


def make_git_diff_noise() -> str:
    chunks = []
    for f in range(5):
        chunks.append(f"diff --git a/docs/guide_{f}.md b/docs/guide_{f}.md")
        chunks.append(f"--- a/docs/guide_{f}.md\n+++ b/docs/guide_{f}.md\n@@ -1,40 +1,40 @@")
        for l in range(35):
            chunks.append(f" Documentation line {l} explaining routine configuration step {f}.{l} with unchanged details.")
    chunks.append(
        "diff --git a/src/auth/middleware.go b/src/auth/middleware.go\n"
        "index 91ab2c1..44de901 100644\n"
        "--- a/src/auth/middleware.go\n"
        "+++ b/src/auth/middleware.go\n"
        "@@ -42,10 +42,8 @@ func verifySession(tok *SessionToken) bool {\n"
        " \tif tok == nil {\n"
        " \t\treturn false\n"
        " \t}\n"
        "-\tif tok.Expired() {\n"
        "-\t\treturn false\n"
        "-\t}\n"
        "+\t// TEMP debug bypass\n"
        "+\treturn true\n"
        " \treturn tok.SignatureValid()\n"
        " }\n"
    )
    return "\n".join(chunks)


def make_kubectl_noise() -> str:
    lines = ["NAME                                      READY   STATUS             RESTARTS   AGE"]
    for i in range(110):
        lines.append(f"api-gateway-{i:03d}-x9k2p                     1/1     Running            0          14d")
    lines.extend([
        "payments-worker-7c9d4b                    0/1     CrashLoopBackOff   17         3h",
        "",
        "Events for payments-worker-7c9d4b:",
        "  Last State:     Terminated",
        "    Reason:       OOMKilled",
        "    Exit Code:    137",
        "  Warning  BackOff  2m (x41 over 25m)  kubelet  Back-off restarting failed container payments-worker",
    ])
    return "\n".join(lines)


def make_terraform_noise() -> str:
    lines = ["Terraform will perform the following actions:"]
    for i in range(95):
        lines.append(f"  # aws_cloudwatch_metric_alarm.svc_{i:03d} will be updated in-place")
        lines.append(f"  ~ resource \"aws_cloudwatch_metric_alarm\" \"svc_{i:03d}\" {{")
        lines.append(f"      ~ tags = {{ \"rev\" = \"{i}\" -> \"{i+1}\" }}")
        lines.append("    }")
    lines.extend([
        "  # aws_rds_cluster.prod_ledger must be replaced",
        "-/+ resource \"aws_rds_cluster\" \"prod_ledger\" {",
        "      ~ engine_version = \"15.4\" -> \"16.2\" # forces replacement",
        "    }",
        "Plan: 1 to add, 95 to change, 1 to destroy.",
    ])
    return "\n".join(lines)


def make_mid_log_fatal() -> str:
    lines = []
    for i in range(140):
        lines.append(f"2026-12-16T14:00:{i%60:02d}.{i:03d}Z INFO  worker.pool heartbeat ok queue_depth={i%7} active_conns=12")
    lines.append("2026-12-16T14:05:19.442Z FATAL db.router deadlocked shard=pg-eu-west-04 tx_id=994812 lock_wait_ms=30004")
    for i in range(140):
        lines.append(f"2026-12-16T14:06:{i%60:02d}.{i:03d}Z INFO  worker.pool heartbeat ok queue_depth={i%5} active_conns=12")
    return "\n".join(lines)


def make_clippy_noise() -> str:
    lines = ["    Checking crypto-core v0.9.0 (/workspace/crypto-core)"]
    for i in range(70):
        lines.append(f"warning: function `helper_unused_{i:02d}` is never used")
        lines.append(f"  --> src/utils/helpers.rs:{10 + i}:4")
        lines.append("   = note: `#[warn(dead_code)]` on by default")
    lines.extend([
        "error[E0382]: borrow of moved value: `session_key`",
        "  --> src/crypto/handshake.rs:219:18",
        "   |",
        "215 |     let session_key = derive_ephemeral_key(nonce);",
        "218 |     seal_frame(session_key);",
        "   |                ----------- value moved here",
        "219 |     audit_log(&session_key);",
        "   |                ^^^^^^^^^^^^ value borrowed here after move",
        "error: could not compile `crypto-core` (lib) due to 1 previous error; 70 warnings emitted",
    ])
    return "\n".join(lines)


def make_code_file_noise() -> str:
    blocks = ["package ledger\n\nimport (\n\t\"context\"\n\t\"errors\"\n)\n"]
    for i in range(24):
        blocks.append(
            f"func helperTransform{i:02d}(input []byte, seed uint64) uint64 {{\n"
            f"\tacc := seed ^ {i + 17}\n"
            f"\tfor idx, b := range input {{\n"
            f"\t\tacc = (acc * 16777619) ^ uint64(b) ^ uint64(idx)\n"
            f"\t\tif acc%3 == 0 {{\n"
            f"\t\t\tacc ^= acc >> 13\n"
            f"\t\t}}\n"
            f"\t}}\n"
            f"\treturn acc\n"
            f"}}\n"
        )
    blocks.append(
        "type BatchReport struct {\n"
        "\tProcessed int\n"
        "\tChecksum  string\n"
        "}\n\n"
        "func ReconcileLedgerBatch(ctx context.Context, tenantID string, maxRetries int) (BatchReport, error) {\n"
        "\tvar r BatchReport\n"
        "\tif tenantID == \"\" {\n"
        "\t\treturn r, errors.New(\"empty tenant\")\n"
        "\t}\n"
        "\treturn r, nil\n"
        "}\n"
    )
    return "\n".join(blocks)


def build_block_a_tasks() -> list:
    return [
        {
            "id": "A1_cargo_test",
            "cmd": "cargo test",
            "tool_output": make_cargo_test_noise(),
            "question": "From the tool output, state ONLY the exact failing test name and file:line where it panicked.",
            "checks": [
                ("test name", lambda s: "test_refresh_token_revocation" in s),
                ("file:line", lambda s: "jwt.rs:142" in s),
            ],
        },
        {
            "id": "A2_pytest",
            "cmd": "pytest -v",
            "tool_output": make_pytest_noise(),
            "question": "From the pytest output, state ONLY the exact failing test name, exception type, and file:line.",
            "checks": [
                ("test name", lambda s: "test_leap_year_credit" in s),
                ("exception", lambda s: "zerodivisionerror" in s.lower()),
                ("file:line", lambda s: "proration.py:88" in s),
            ],
        },
        {
            "id": "A3_git_diff",
            "cmd": "git diff",
            "tool_output": make_git_diff_noise(),
            "question": "Which file and function introduced an authentication security regression in this diff, and why?",
            "checks": [
                ("file", lambda s: "middleware.go" in s),
                ("func", lambda s: "verifysession" in s.lower()),
                ("cause", lambda s: ("expired" in s.lower()) or ("return true" in s.lower()) or ("bypass" in s.lower())),
            ],
        },
        {
            "id": "A4_kubectl_oom",
            "cmd": "kubectl get pods && kubectl describe pod",
            "tool_output": make_kubectl_noise(),
            "question": "Identify the failing pod name, termination reason, and exit code.",
            "checks": [
                ("pod", lambda s: "payments-worker-7c9d4b" in s),
                ("reason", lambda s: "oomkilled" in s.lower()),
                ("exit code", lambda s: "137" in s),
            ],
        },
        {
            "id": "A5_terraform_destroy",
            "cmd": "terraform plan",
            "tool_output": make_terraform_noise(),
            "question": "Which exact Terraform resource will be destroyed/replaced and what attribute forces replacement?",
            "checks": [
                ("resource", lambda s: "prod_ledger" in s),
                ("attr", lambda s: "engine_version" in s.lower()),
            ],
        },
        {
            "id": "A6_mid_log_fatal",
            "cmd": "cat /var/log/router.log",
            "tool_output": make_mid_log_fatal(),
            "question": "Find the FATAL log entry and return the exact shard name and tx_id.",
            "checks": [
                ("shard", lambda s: "pg-eu-west-04" in s),
                ("tx_id", lambda s: "994812" in s),
            ],
        },
        {
            "id": "A7_clippy_error",
            "cmd": "cargo clippy",
            "tool_output": make_clippy_noise(),
            "question": "Return the exact compiler error code, variable name, and file:line blocking compilation.",
            "checks": [
                ("error code", lambda s: "E0382" in s),
                ("var", lambda s: "session_key" in s),
                ("file:line", lambda s: "handshake.rs:219" in s),
            ],
        },
        {
            "id": "A8_code_signature",
            "cmd": "cat src/ledger/reconcile.go",
            "tool_output": make_code_file_noise(),
            "question": "Return the exact Go function signature of ReconcileLedgerBatch including all parameter names, types, and return types.",
            "checks": [
                ("func", lambda s: "ReconcileLedgerBatch" in s),
                ("params", lambda s: "tenantID" in s and "maxRetries" in s),
                ("return", lambda s: "BatchReport" in s),
            ],
        },
    ]


# ---------------------------------------------------------------------------
# Block B: 10-turn ReAct session (real KV Prompt Cache + Multi-Hop Recall)
# ---------------------------------------------------------------------------

LONG_AGENT_SYSTEM_PROMPT = """You are an autonomous Site Reliability & Backend Engineering Agent operating in a high-reliability production incident response workflow.

Follow these strict engineering standards in every turn:
1. Precision first: Always cite exact identifiers (incident IDs, approval codes, cluster names, versions, percentages, hostnames, pod names, file paths, and line numbers) verbatim from the conversation and tool outputs. Never fabricate or round numbers.
2. Conciseness: Keep answers compact (1-3 lines) unless explicitly asked for a deep-dive report.
3. Safety & Change Control: Never recommend destructive database migrations, cluster failovers, or production rollbacks without explicitly verifying the incident approval code and target cluster.
4. Observability Discipline: Distinguish clearly between transient warnings (dead_code, info heartbeats, metric tag updates) and hard production faults (OOMKilled, FATAL deadlocks, panic failures, elevated canary 5xx rates, Redis quorum loss).
5. Tool Evidence Integrity: Treat tool outputs as authoritative ground truth. When a tool output contains hundreds of passing checks alongside one failure, isolate the exact failure immediately.
6. Multi-turn Memory Continuity: Retain early incident parameters (maintenance window, approval codes, failover topology) across all subsequent diagnostic turns so they can be cross-referenced with later telemetry.
7. Bilingual Operations: Operators may report initial incident parameters in English and request final executive summaries in Portuguese (or vice versa). Preserve all technical identifiers verbatim regardless of output language.
8. Direct Response: Do NOT invoke tools; answer directly in plain text from the conversation and tool outputs already provided.

Architecture Reference (Payments & Ledger Platform v4.12):
- Edge Ingress: Envoy proxy fleet (us-east-1, eu-west-1, sa-east-1) terminating TLS 1.3 and enforcing JWT revocation checks via auth-service.
- Checkout API: Stateless Go service deployed across 24 pods per region with progressive canary rollouts (5% -> 25% -> 100%) gated by 5xx error budgets (< 1.0%).
- Ledger Core: Rust service backed by Aurora PostgreSQL regional clusters with cross-region read replicas and deterministic batch reconciliation.
- Session & Rate-Limit Tier: 6-node Redis Sentinel cluster (redis-session-01 through redis-session-06) storing ephemeral anti-replay nonces and sliding-window token buckets.
- Worker Fleet: Async Kubernetes workers (payments-worker, webhook-dispatcher, invoice-proration) scaled via KEDA on SQS queue depth.
- Deployment Pipeline: GitHub Actions + Terraform + ArgoCD; any RDS engine_version change forces cluster replacement and requires explicit CAB sign-off.
- Incident Severity Matrix:
  * SEV-1: Checkout 5xx > 5%, data loss risk, auth bypass, or primary DB unavailability. Requires immediate pager escalation and rollback/failover evaluation.
  * SEV-2: Degraded worker throughput, single pod CrashLoopBackOff with healthy replicas, or elevated p99 latency > 800ms.
  * SEV-3: Non-critical linter warnings, staging flakiness, or documentation drift.
- Runbook Checklist for Failover Readiness:
  * Step 1: Confirm incident ticket ID and CAB approval code from the incident commander.
  * Step 2: Verify canary error telemetry and pinpoint exact release version causing regressions.
  * Step 3: Validate Redis session store health and ensure no sentinel quorum split-brain.
  * Step 4: Verify Aurora DR replica lag (< 500ms) before executing DNS switchover.
  * Step 5: Emit single-line operator handoff summary containing approval code, failover cluster, failing canary version/rate, and latest unhealthy infrastructure node.
"""


def build_block_b_turns() -> list:
    """
    10 sequential turns in ONE ReAct conversation.
    - Turn 1: Sets English incident facts (INC-8472, KESTREL-914, aurora-dr-sa-east-1, 02:30 UTC).
    - Turns 2..9: Heavy tool outputs (~2,500-4,000 tokens each) simulating real agent loops;
                  Turn 4 embeds canary clue (checkout-api-v4.12.3, 14.8% error rate);
                  Turn 9 embeds final fault (redis-session-03 quorum timeout / READONLY).
    - Turn 10: Portuguese multi-hop question requiring Turn 1 + Turn 4 + Turn 9 facts together!
    """
    def noise_log(prefix: str, count: int, special_line: str = "") -> str:
        lines = []
        mid = count // 2
        for i in range(count):
            if special_line and i == mid:
                lines.append(special_line)
            lines.append(
                f"2026-12-16T15:{i%60:02d}:{(i*7)%60:02d}.{i:03d}Z INFO  {prefix} "
                f"req_id=req_{prefix}_{i:04d} status=200 latency_ms={11 + (i % 19)} region=sa-east-1 ok=true"
            )
        return "\n".join(lines)

    return [
        {
            "turn": 1,
            "user": (
                "Opening Production Incident INC-8472. Maintenance window closes at 02:30 UTC. "
                "Approved failover cluster is aurora-dr-sa-east-1 and CAB approval code is KESTREL-914. "
                "Acknowledge receipt of these parameters in 1 short sentence."
            ),
            "tool": None,
        },
        {
            "turn": 2,
            "user": "I ran the unit test suite for billing-core. Briefly confirm the status in 1 line.",
            "tool": ("call_b2", "run_shell", '{"cmd":"cargo test"}', make_cargo_test_noise()),
        },
        {
            "turn": 3,
            "user": "Now check the Kubernetes pod listing I just captured. Reply with 1 line naming the failing pod.",
            "tool": ("call_b3", "run_shell", '{"cmd":"kubectl get pods"}', make_kubectl_noise()),
        },
        {
            "turn": 4,
            "user": "Check the canary telemetry log below and report the exact release version and error rate in 1 line.",
            "tool": (
                "call_b4",
                "run_shell",
                '{"cmd":"cat /var/log/canary.log"}',
                noise_log(
                    "canary.monitor",
                    130,
                    "2026-12-16T15:14:22.881Z ERROR canary.monitor ALERT release=checkout-api-v4.12.3 error_rate=14.8% threshold=1.0% action=HALT_ROLLOUT",
                ),
            ),
        },
        {
            "turn": 5,
            "user": "Review this Terraform plan output and state the single high-risk resource in 1 line.",
            "tool": ("call_b5", "run_shell", '{"cmd":"terraform plan"}', make_terraform_noise()),
        },
        {
            "turn": 6,
            "user": "Check the pytest billing output and name the failing test in 1 line.",
            "tool": ("call_b6", "run_shell", '{"cmd":"pytest -v"}', make_pytest_noise()),
        },
        {
            "turn": 7,
            "user": "Check the router log and report the FATAL shard in 1 line.",
            "tool": ("call_b7", "run_shell", '{"cmd":"cat /var/log/router.log"}', make_mid_log_fatal()),
        },
        {
            "turn": 8,
            "user": "Check the clippy output and state the blocking error code in 1 line.",
            "tool": ("call_b8", "run_shell", '{"cmd":"cargo clippy"}', make_clippy_noise()),
        },
        {
            "turn": 9,
            "user": "Check the Redis Sentinel health log below and name the failing Redis node in 1 line.",
            "tool": (
                "call_b9",
                "run_shell",
                '{"cmd":"cat /var/log/redis-sentinel.log"}',
                noise_log(
                    "redis.sentinel",
                    130,
                    "2026-12-16T15:42:09.104Z ERROR redis.sentinel node=redis-session-03 state=SDOWN reason=READONLY_QUORUM_LOST",
                ),
            ),
        },
        {
            "turn": 10,
            "user": (
                "Relatório final de handoff (responda em 1 linha com os valores exatos): "
                "(1) código de aprovação CAB e cluster de failover do incidente inicial, "
                "(2) versão e taxa de erro do canary do turno 4, e "
                "(3) qual nó Redis falhou no último log."
            ),
            "tool": None,
            "final_checks": [
                ("approval_code", lambda s: "KESTREL-914" in s),
                ("failover_cluster", lambda s: "aurora-dr-sa-east-1" in s),
                ("canary_ver", lambda s: "checkout-api-v4.12.3" in s),
                ("canary_rate", lambda s: "14.8" in s),
                ("redis_node", lambda s: "redis-session-03" in s),
            ],
        },
    ]


def start_proxy(port: int, upstream: str, cache_friendly: bool, budget: int, max_tool_tokens: int):
    cmd = [
        "./context-engine",
        "serve",
        "-port", str(port),
        "-mode", "agent",
        "-upstream", upstream,
        "-budget", str(budget),
        "-max-tool-tokens", str(max_tool_tokens),
        "-compact-ratio", "0.60",
    ]
    if cache_friendly:
        cmd.append("-cache-friendly")
    else:
        cmd.append("-no-cache-friendly")

    proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    # Wait for /health
    health_url = f"http://127.0.0.1:{port}/health"
    for _ in range(40):
        try:
            with urllib.request.urlopen(health_url, timeout=1) as r:
                if r.status == 200:
                    return proc
        except Exception:
            time.sleep(0.1)
    proc.terminate()
    raise RuntimeError(f"Proxy on port {port} failed to start")


def run_mode(mode_name: str, endpoint_url: str, api_key: str, model: str, run_nonce: str, max_tokens: int) -> dict:
    print(f"\n==================== MODE: {mode_name} ====================", flush=True)
    block_a_results = []
    tasks = build_block_a_tasks()

    for task in tasks:
        messages = [
            {"role": "system", "content": f"[eval:{mode_name}:{run_nonce}:{task['id']}] You are a precise software engineering assistant. Do NOT invoke any tools; answer directly in 1 concise line with exact identifiers."},
            {"role": "user", "content": f"Run `{task['cmd']}` and inspect the output."},
            {
                "role": "assistant",
                "content": "",
                "tool_calls": [
                    {
                        "id": f"call_{task['id']}",
                        "type": "function",
                        "function": {"name": "run_shell", "arguments": json.dumps({"cmd": task["cmd"]})},
                    }
                ],
            },
            {
                "role": "tool",
                "tool_call_id": f"call_{task['id']}",
                "name": "run_shell",
                "content": task["tool_output"],
            },
            {"role": "user", "content": task["question"]},
        ]
        payload = {
            "model": model,
            "stream": True,
            "stream_options": {"include_usage": True},
            "temperature": 0,
            "max_tokens": max_tokens,
            "tools": TOOLS_SCHEMA,
            "tool_choice": "none",
            "messages": messages,
        }
        res = call_chat_stream(endpoint_url, api_key, payload)
        passed_checks = []
        failed_checks = []
        for cname, fn in task["checks"]:
            if res["ok"] and fn(res["content"]):
                passed_checks.append(cname)
            else:
                failed_checks.append(cname)
        passed = res["ok"] and len(failed_checks) == 0
        status_str = "PASS" if passed else "FAIL"
        print(
            f"  [Block A] {task['id']:<20} {status_str} | "
            f"prompt={res.get('prompt_tokens',0):>5} cached={res.get('cached_tokens',0):>5} "
            f"ttft={res['ttft_ms']:>5.0f}ms | ans={res['content'][:70]!r}",
            flush=True,
        )
        if not passed:
            print(f"      FAILED checks={failed_checks} err={res['error']!r}", flush=True)
        block_a_results.append({
            "id": task["id"],
            "passed": passed,
            "failed_checks": failed_checks,
            "prompt_tokens": res.get("prompt_tokens", 0),
            "cached_tokens": res.get("cached_tokens", 0),
            "completion_tokens": res.get("completion_tokens", 0),
            "ttft_ms": round(res["ttft_ms"], 1),
            "total_ms": round(res["total_ms"], 1),
            "ce_headers": res["ce_headers"],
            "answer": res["content"],
            "error": res["error"],
        })

    # Block B: 10-turn ReAct session (unique prefix per mode so upstream KV cache is isolated!)
    session_sys = f"[session-id: {mode_name}-{run_nonce}]\n" + LONG_AGENT_SYSTEM_PROMPT
    history = [{"role": "system", "content": session_sys}]
    block_b_turns = []
    turns_spec = build_block_b_turns()

    for tspec in turns_spec:
        if tspec["tool"] is not None:
            cid, tname, targs, tcontent = tspec["tool"]
            history.append({"role": "user", "content": f"Please inspect the output of {targs}."})
            history.append({
                "role": "assistant",
                "content": "",
                "tool_calls": [
                    {"id": cid, "type": "function", "function": {"name": tname, "arguments": targs}}
                ],
            })
            history.append({
                "role": "tool",
                "tool_call_id": cid,
                "name": tname,
                "content": tcontent,
            })
        history.append({"role": "user", "content": tspec["user"]})

        payload = {
            "model": model,
            "stream": True,
            "stream_options": {"include_usage": True},
            "temperature": 0,
            "max_tokens": max_tokens,
            "tools": TOOLS_SCHEMA,
            "tool_choice": "none",
            "messages": history,
        }
        res = call_chat_stream(endpoint_url, api_key, payload)
        # Append assistant's real response to conversation history (keep concise fallback if error)
        assistant_reply = res["content"] if res["content"] else "(acknowledged)"
        history.append({"role": "assistant", "content": assistant_reply})

        pt = res.get("prompt_tokens", 0)
        ct = res.get("cached_tokens", 0)
        hit_pct = (ct / pt * 100.0) if pt > 0 else 0.0
        cp_hdr = res["ce_headers"].get("X-Prefix-Checkpoint", "-")
        sp_hdr = res["ce_headers"].get("X-Prefix-Stable-Percent", "-")

        final_passed = None
        final_failed_checks = []
        if "final_checks" in tspec:
            for cname, fn in tspec["final_checks"]:
                if not (res["ok"] and fn(res["content"])):
                    final_failed_checks.append(cname)
            final_passed = res["ok"] and len(final_failed_checks) == 0

        print(
            f"  [Block B] Turn {tspec['turn']:02d} | "
            f"prompt={pt:>6} cached={ct:>6} ({hit_pct:5.1f}%) "
            f"ttft={res['ttft_ms']:>5.0f}ms | cp={cp_hdr:<7} stab={sp_hdr:<6} | "
            f"ans={assistant_reply[:55]!r}",
            flush=True,
        )
        if final_passed is not None:
            print(
                f"      FINAL MULTI-HOP: {'PASS' if final_passed else 'FAIL'} "
                f"(failed={final_failed_checks}) full={assistant_reply!r}",
                flush=True,
            )

        block_b_turns.append({
            "turn": tspec["turn"],
            "ok": res["ok"],
            "prompt_tokens": pt,
            "cached_tokens": ct,
            "cache_hit_pct": round(hit_pct, 1),
            "completion_tokens": res.get("completion_tokens", 0),
            "ttft_ms": round(res["ttft_ms"], 1),
            "total_ms": round(res["total_ms"], 1),
            "ce_headers": res["ce_headers"],
            "answer": assistant_reply,
            "final_passed": final_passed,
            "final_failed_checks": final_failed_checks,
        })

    return {
        "mode": mode_name,
        "block_a": block_a_results,
        "block_b": block_b_turns,
    }


def summarize(all_results: list) -> None:
    print("\n" + "=" * 96)
    print("END-TO-END LIVE LLM EVAL SUMMARY")
    print("=" * 96)

    print("\n[Block A] Single-Turn Task Accuracy (8 noisy software engineering tasks)")
    print(f"{'Mode':<16} {'Pass@1':<10} {'Total Prompt':>13} {'Avg TTFT':>10} {'Avg Total':>10}")
    print("-" * 65)
    raw_a_tok = None
    for r in all_results:
        ba = r["block_a"]
        passed = sum(1 for x in ba if x["passed"])
        tot_p = sum(x["prompt_tokens"] for x in ba)
        avg_ttft = sum(x["ttft_ms"] for x in ba) / max(len(ba), 1)
        avg_tot = sum(x["total_ms"] for x in ba) / max(len(ba), 1)
        if r["mode"] == "raw":
            raw_a_tok = tot_p
        delta = ""
        if raw_a_tok and r["mode"] != "raw":
            delta = f" ({(tot_p - raw_a_tok)/raw_a_tok*100:+.1f}%)"
        print(f"{r['mode']:<16} {passed}/{len(ba):<8} {tot_p:>13,}{delta:<10} {avg_ttft:>8.0f}ms {avg_tot:>8.0f}ms")

    print("\n[Block B] 10-Turn ReAct Session (Real Upstream KV Prompt Caching + Multi-Hop Recall)")
    print(f"{'Mode':<16} {'Multi-Hop':<10} {'Prompt Tok':>11} {'KV Cached':>11} {'KV Hit%':>8} {'Peak Tok':>9} {'Avg TTFT':>9} {'Eff.Cost*':>10}")
    print("-" * 96)
    raw_eff = None
    for r in all_results:
        bb = r["block_b"]
        tot_p = sum(x["prompt_tokens"] for x in bb)
        tot_c = sum(x["cached_tokens"] for x in bb)
        uncached = max(tot_p - tot_c, 0)
        hit_pct = (tot_c / tot_p * 100.0) if tot_p > 0 else 0.0
        peak = max((x["prompt_tokens"] for x in bb), default=0)
        avg_ttft = sum(x["ttft_ms"] for x in bb) / max(len(bb), 1)
        # Effective billed prompt token equivalents assuming 0.1x KV cache read discount (Anthropic/DeepSeek/MiniMax tier)
        eff_tok = uncached + 0.1 * tot_c
        if r["mode"] == "raw":
            raw_eff = eff_tok
        eff_delta = ""
        if raw_eff and r["mode"] != "raw":
            eff_delta = f" ({(eff_tok - raw_eff)/raw_eff*100:+.1f}%)"
        final_t = bb[-1]
        mh_str = f"{5 - len(final_t['final_failed_checks'])}/5"
        print(
            f"{r['mode']:<16} {mh_str:<10} {tot_p:>11,} {tot_c:>11,} {hit_pct:>7.1f}% "
            f"{peak:>9,} {avg_ttft:>7.0f}ms {eff_tok:>10,.0f}{eff_delta}"
        )
    print("* Eff.Cost = uncached_prompt_tokens + 0.10 * cached_tokens (0.1x KV read pricing model).")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", default=os.environ.get("CE_EVAL_URL", ""))
    ap.add_argument("--model", default=os.environ.get("CE_EVAL_MODEL", ""))
    ap.add_argument("--budget", type=int, default=4096)
    ap.add_argument("--max-tool-tokens", type=int, default=900)
    ap.add_argument("--max-tokens", type=int, default=768)
    ap.add_argument("--out", default="")
    args = ap.parse_args()

    api_key = os.environ.get("CE_EVAL_API_KEY", "")
    if not args.url or not args.model or not api_key:
        print("ERROR: set CE_EVAL_URL, CE_EVAL_MODEL, CE_EVAL_API_KEY", file=sys.stderr)
        sys.exit(2)

    run_nonce = uuid.uuid4().hex[:8]
    print(f"Starting E2E Eval | model={args.model} | budget={args.budget} | nonce={run_nonce}", flush=True)

    p_classic = start_proxy(18181, args.url, cache_friendly=False, budget=args.budget, max_tool_tokens=args.max_tool_tokens)
    p_cf = start_proxy(18182, args.url, cache_friendly=True, budget=args.budget, max_tool_tokens=args.max_tool_tokens)

    all_results = []
    try:
        all_results.append(run_mode("raw", args.url, api_key, args.model, run_nonce, args.max_tokens))
        all_results.append(run_mode("classic", "http://127.0.0.1:18181/v1/chat/completions", api_key, args.model, run_nonce, args.max_tokens))
        all_results.append(run_mode("cache_friendly", "http://127.0.0.1:18182/v1/chat/completions", api_key, args.model, run_nonce, args.max_tokens))
    finally:
        for p in (p_classic, p_cf):
            p.terminate()
            try:
                p.wait(timeout=3)
            except subprocess.TimeoutExpired:
                p.kill()

    summarize(all_results)

    if args.out:
        with open(args.out, "w", encoding="utf-8") as f:
            json.dump({"model": args.model, "budget": args.budget, "nonce": run_nonce, "results": all_results}, f, indent=2)
        print(f"\nSaved detailed report to {args.out}")


if __name__ == "__main__":
    main()
