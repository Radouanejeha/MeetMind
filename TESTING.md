# Testing

## How to run

```bash
# Unit tests (no network, no Ollama needed). These use a temporary real Keychain service.
cd Packages/MeetMindCore && swift test

# + integration tests against the local Ollama (loads the model, ~20 s)
MEETMIND_INTEGRATION=1 swift test

# + live Google Cloud TTS tests (key from the environment only; never put it in a file)
MEETMIND_GOOGLE_TTS_KEY=… swift test

# + live web research (uses the internet)
MEETMIND_WEB=1 swift test --filter WebResearchLiveTests

# App build (Debug)
xcodegen generate
xcodebuild -project MeetMindAI.xcodeproj -scheme MeetMindAI -configuration Debug -derivedDataPath build build
```

Swift Testing (`import Testing`) is used throughout. The Ollama wire format is tested with a
`URLProtocol` stub (`TestSupport.swift`). The stub is used only in tests, never in production code.

## Coverage by phase

| Suite | What it proves | Type |
|---|---|---|
| Database | migrations reach latest and are idempotent; all value types round-trip (incl. Arabic text); failed transactions roll back; invalid SQL throws; `VACUUM INTO` backup passes integrity check | unit |
| Redactor / Logging | Google keys, bearer tokens, JWTs, `key=`/`password` values are redacted; ordinary text is untouched; file log contains no secret; log rotation | unit |
| Settings | defaults round-trip through SQLite; settings stored by an older version decode with defaults for new keys; validation | unit |
| Keychain | set / get / replace (rotation) / remove against the real login Keychain | unit (system) |
| Platform | resource monitor returns plausible CPU/memory; all Application Support folders created; service registry lifecycle; full `CoreContainer.bootstrap` + backup | unit |
| OllamaClient | tags, show (capabilities, context length), NDJSON chat streaming + metrics, request body (`stream`, `think`, `num_ctx`), in-stream error lines, 404 → model not found, unreachable host, pull progress | unit (stubbed HTTP) |
| ModelCatalog | text-only models are never valid for vision; preferred/fallback resolution; 24 GB memory-fit heuristic; unknown capabilities ignored | unit |
| ContextWindow | newest messages kept within budget; thinking traces are never re-sent | unit |
| ChatService | user + assistant messages persisted with metrics; cascade delete | unit |
| Google Cloud TTS | header-only key, voice filtering/sorting, request body, pitch omitted for Chirp, 5,000-byte limit, error mapping, key masked in description | unit (stubbed HTTP) |
| Speech text | Markdown stripping, single-sentence first chunk, byte limits, long-sentence splitting | unit |
| Speech policy | cloud only when allowed; local/text-only never become cloud | unit |
| Speech engine | ordered playback with prefetch, fallback on failure, no fallback when disabled, immediate stop, new speech interrupts, local/text modes never call the cloud | unit (fake player) |
| Google TTS integration | en-US/en-GB voice lists contain Studio-Q; MP3/LINEAR16/OGG synthesized and decodable by AVFoundation; Chirp+pitch works; invalid key → invalidCredentials | integration |
| Ollama integration | real model discovery; real streamed answer; benchmark; unload frees memory | integration |

## Phases 4–11 suites
| Suite | What it proves | Type |
|---|---|---|
| Audio segmentation | VAD finds utterances in irregular chunks; ignores clicks/noise; splits long speech; valid WAV | unit |
| Wake word & transcript | "MeetMind/Meet mind/meat mind" + question extraction; Whisper artefact cleanup; context trimming | unit |
| Meeting store | transcripts, FTS search, cascade delete, retention purge; live session refuses to start without consent | unit |
| Whisper integration | macOS `say` speech → whisper.cpp exact transcript; imported recording → wake-word question | integration |
| Document parsing | CSV quoting, Markdown headings, HTML stripping, table chunking with headers, chunk provenance, citation validation | unit |
| RAG integration | generated DOCX/XLSX/PPTX/PDF + scanned PDF (OCR) → real Qdrant + embeddings → correct retrieval, page-level citation, grounded answer, unchanged-file skip, delete | integration |
| BI unit | numeric grounding flags invented figures; findings formatted only from computed numbers | unit |
| BI integration | end-to-end failure investigation (see DEVELOPMENT_STATUS); read-only SQL rejects DELETE/UPDATE/DROP/INSERT/PRAGMA and leaves data untouched | integration |
| Connectors & research | JSON flattening/paths, no secrets in configs, DuckDuckGo parsing, publication dates, privacy gate | unit |
| Reports integration | LLM meeting summary (decision + owner/deadline), PDF/DOCX/XLSX/CSV/MD reports, PPTX deck | integration |
| Noise handling & VAD | steady fan noise ignored; fast typing ignored; sensitivity; configurable end-of-turn silence; speech duration for barge-in | unit |
| Turn detection & conversation | unfinished sentences held and merged; echo filter; wake word required/optional; name-then-question; follow-up window | unit |
| Audio devices | real Core Audio input list with stable UIDs; echo-cancelled engine playback | unit / integration |
| Web research live (`MEETMIND_WEB=1`) | real search → 5 sources fetched → URL-cited answer | live |

## Latest results (2026-11-21, M4 Pro 24 GB, macOS 15.6, Ollama 0.40.17)

- Full run (`MEETMIND_INTEGRATION=1`, TTS key set): **110 tests in 30 suites passed** (≈58 s).
- Whisper large-v3-turbo q5_0: server start 0.6 s; 4.3 s of speech transcribed in 2.5 s (first request, including warm-up).
- RAG: 5 documents (incl. OCR) indexed in 1.3 s after warm-up.
- BI investigation on 271,400 rows: 12 s (Python) + LLM interpretation ~20 s.

- `swift test` (with both integration flags): **59 tests in 16 suites passed.**
- Google TTS live: en-US-Studio-Q — MP3 1.6 s, LINEAR16 1.8 s, OGG Opus 1.6 s for one sentence; 69 en-US and 63 en-GB voices usable.
- `MEETMIND_INTEGRATION=1 swift test`: all passed, including the integration suite.
- App: Debug build succeeds. The app launches and creates `~/Library/Application Support/MeetMindAI/`
  (see DEVELOPMENT_STATUS.md for the manual smoke test).

### Measured model benchmark

| Model | Context | Load | Throughput | Resident (`/api/ps`) |
|---|---|---|---|---|
| qwen3.5:9b (NVFP4, MLX runner) | 16,384 | warm (<10 ms); cold load not yet isolated | **53–59 tok/s** | **7.85 GB** |

Findings:
- `qwen3.5:9b` reports `completion, vision, tools, thinking`. It **thinks by default** unless
  `think: false` is sent explicitly. With a small `num_predict`, the whole budget went to the reasoning trace
  and the answer was empty. `ChatConfiguration.thinking` is therefore tri-state, and `false` is always
  sent to thinking-capable models when thinking is off.
- About 7.9 GB resident leaves roughly 7 GB for whisper.cpp (~1 GB), an embedding model (~0.6 GB) and Qdrant
  under the 60% budget. A separate 14B text model plus a VL model would not fit together, so one multimodal model
  is the default.

## Manual acceptance checks (Phase 1–2)

1. Launch the app with Ollama running → Dashboard shows Ollama running with 1 model, and live CPU and memory.
2. Quit Ollama → within 20 s the dashboard shows "Not reachable … Launch Ollama.app". Relaunch → recovers.
3. Live AI Agent → ask a question → tokens stream. Stop mid-answer → the partial answer is saved and marked "Stopped".
4. AI Models → Benchmark → the result row shows tok/s and resident memory. Unload → "Loaded in memory" empties.
5. Settings → change endpoint to an invalid value → validation blocks Save.
6. Settings → Storage → Back up now → a file appears in `backups/`. Check integrity → passes.
7. Offline (Wi-Fi off) → the assistant still answers (local inference).

## Not testable here
Teams bot media, meeting-stage publishing (Phase 8 infrastructure), notarization (needs Developer ID), PostgreSQL/MySQL/Oracle/SQL Server against real servers (drivers installed; validator and read-only path tested with SQLite).
