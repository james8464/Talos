# Source benchmark

Run `make benchmark BENCH_MODEL=qwen3.5:4b-q4_K_M` at the repo root. Set `BENCH_LIMIT=4` for a short trial. Requires an installed Ollama model. For the other clients use `BENCH_CLIENT=codex` or `BENCH_CLIENT=claude` with a signed-in CLI, optionally setting `BENCH_MODEL`. Hosted runs consume account usage. Each process receives a synthetic task in a disposable workspace. Talos uses its actual AppModel with read-only tools. Codex runs read-only and Claude Code is restricted to Read. The installed clients have different tools, prompts and caches. Compare client/model combinations only.

The 100 cases interleave 25 repairs, 25 features, 25 refactors and 25 import-tracing tasks with 120 configuration files. Each asks for one replacement expression. A restricted interpreter compares exact types and values on 100 deterministic inputs per task. Refactors also have structural constraints. The runner never executes a submitted program. It checks the fixture contents afterward. A timeout, changed file, invalid answer or runner error cannot earn a pass. The command returns nonzero on any miss. Model answers are discarded.

Reports go under `apps/macos/.build/qa`. Compare with `python3 apps/macos/Tools/Benchmark/compare.py report1.jsonl report2.jsonl`. Use identical suite revisions. Elapsed time includes process launch. Token totals use each client's own accounting, including estimates when flagged. They are unsuitable for direct billing comparisons.

This is a narrow source reasoning test. Run `make agent-all` separately for approved file edits, undo, media and multistep work, `make agent-stress` for concurrent turns, and `make check` for denied operations, retries and crash recovery. Real project performance and uninterrupted operation require separate evidence.

## First paired run

Both clients attempted the same 100 fixtures on revision `48c09ee1`. The Codex CLI used its default model. The reports do not identify that model more precisely.

| Client | Repair | Feature | Refactor | Trace | Total | Median | p95 |
|---|---:|---:|---:|---:|---:|---:|---:|
| Talos with Qwen3.5 4B Q4_K_M | 8 | 6 | 6 | 1 | 21 | 8.05 s | 13.56 s |
| Codex CLI | 25 | 25 | 25 | 23 | 98 | 13.84 s | 22.33 s |

Each category contains 25 cases. Talos had 69 invalid responses, four incorrect results, one structural mismatch and five runner errors. The runner counted all five errors as misses. Codex had two incorrect results. Both passed the same 21 cases. The clients ran concurrently with other tests, so timings include contention. Model, runtime and tool differences prevent attributing this gap to the client alone.

The comparison command pairs by fixture digest. It reports changes relative to the first file and computes the nearest-rank 95th percentile across all attempts. A later revision distinguishes paused turns without an assistant reply from driver errors. Neither outcome earns credit.

## Follow-up runs

The same 100 fixtures were run twice more with the same local model and scoring rules. No attempts were replaced.

| Talos revision | Repair | Feature | Refactor | Trace | Total | Median | p95 |
|---|---:|---:|---:|---:|---:|---:|---:|
| `139e0d53` | 5 | 4 | 3 | 0 | 12 | 8.72 s | 15.93 s |
| `76bb6628` | 11 | 12 | 16 | 0 | 39 | 9.14 s | 13.45 s |

The second run exposed a recurring format error. The model often supplied a full return statement when asked for an expression. The latest revision clarifies the requested form during generation. It preserves the model’s answer. These are development results on a known suite, so they do not establish generalization to new tasks.

On the latest run, 16 tasks passed on both the baseline and latest revisions, 23 newly passed and five previously passing cases failed. The 61 misses comprised 38 invalid answers, 15 wrong results, five incomplete sessions, two structural mismatches and one unchanged answer. The trace category remains unresolved. Repeated runs on independent project tasks are needed to assess reliability.

## Inspection limit and model comparison

After a successful final inspection, local non-goal tool runs can now use one extra text-only turn to answer. The original four tool rounds remain unchanged. A tool request in the extra turn pauses the run without executing the request.

| Client and revision | Repair | Feature | Refactor | Trace | Total | Median | p95 |
|---|---:|---:|---:|---:|---:|---:|---:|
| Talos Qwen3.5 4B Q4_K_M `9f2492e3` | 12 | 13 | 16 | 0 | 41 | 8.91 s | 15.38 s |
| Talos Gemma 4 12B `730eb6a4` | 24 | 24 | 24 | 17 | 89 | 15.57 s | 112.81 s |
| Codex CLI default `48c09ee1` (earlier run) | 25 | 25 | 25 | 23 | 98 | 13.84 s | 22.33 s |

The complete runs used the same fixture digests and strict grading. The newer Talos revisions differ in worktree UI and testing. An earlier Gemma trial stopped at 23 cases to switch builds and is excluded. No trial or targeted rerun was substituted for a miss.

Gemma passed 72 of 75 single-file cases. Its 11 misses included eight wrong answers, one incomplete turn, one unchanged answer and one driver error. The long tail includes concurrent local builds. Codex passed all 89 tasks Gemma passed. Qwen improved from 39 to 41 in the latest two runs but still missed every trace. This small change in a single run does not establish a reliable improvement. The larger gain with Gemma includes a model change.
