# MeetMind AI — Architecture

_Last updated: 2026-11-21 (Phases 1–12; see DEVELOPMENT_STATUS.md)_

MeetMind AI is a native macOS (SwiftUI, Swift 6) application that acts as a local-first
AI business analyst. The Mac is the intelligence engine: reasoning, vision, speech
recognition, retrieval and analytics run locally. Network services are optional,
permission-controlled adapters.

## 1. High-level topology

```
┌──────────────────────────── macOS (M4 Pro, 24 GB) ─────────────────────────────┐
│  MeetMind AI.app (SwiftUI)                                                     │
│   ├─ Module A  Desktop UI (Views → ViewModels)                                 │
│   └─ MeetMindCore (Swift package, no UI)                                       │
│        ├─ B  AI Intelligence Engine ──────────► Ollama  127.0.0.1:11434        │
│        ├─ D  Vision Intelligence ─────────────► Ollama (vision-capable model)  │
│        ├─ E  Speech Intelligence ─────────────► whisper.cpp (local process)    │
│        ├─ F  Voice Generation ── AVFoundation / AVSpeechSynthesizer            │
│        │                     └─ Google Cloud TTS (HTTPS, text only, optional)  │
│        ├─ G  RAG Knowledge Engine ────────────► Qdrant (local) + Ollama embed  │
│        ├─ H  Business Intelligence ───────────► Python worker (venv, local)    │
│        ├─ I  Research Engine (optional web)                                    │
│        ├─ J  Data Connectors (read-only DBs, REST, files, SharePoint/OneDrive) │
│        ├─ K  Meeting Memory (SQLite)                                           │
│        ├─ L  Presentation Engine (charts, decks, Teams stage publishing)       │
│        └─ Platform: SQLite, Keychain, Logging, ResourceMonitor, ServiceRegistry│
└───────────────┬───────────────────────────────────────────────────────────────┘
                │ Microsoft Graph (HTTPS, delegated OAuth via Entra ID)
                │ Media bridge protocol (TLS WebSocket, optional)
┌───────────────▼─────────── Optional cloud infrastructure ──────────────────────┐
│  Module C  Teams Media Bridge (C#/.NET, Windows Server VM on Azure)            │
│   - Graph Communications Calling SDK + application-hosted real-time media      │
│   - Forwards PCM audio / VBSS frames to the Mac, injects TTS audio back        │
│  Teams meeting app (stage view, HTTPS-hosted static tab, Teams JS SDK)         │
└────────────────────────────────────────────────────────────────────────────────┘
```

## 2. Code layout

```
MeetMind AI/
├─ project.yml                      XcodeGen spec → MeetMindAI.xcodeproj
├─ App/                             Module A (SwiftUI app target)
│   ├─ MeetMindApp.swift            @main, AppEnvironment bootstrap, MenuBarExtra
│   ├─ Navigation/                  Sidebar + routing
│   ├─ Features/<Feature>/          View + ViewModel per screen
│   └─ Resources/                   Assets, Info.plist, entitlements
├─ Packages/MeetMindCore/           All non-UI logic (unit-testable with `swift test`)
│   └─ Sources/MeetMindCore/
│       ├─ Platform/                AppPaths, Logging, SQLite, Migrations, Keychain,
│       │                           ResourceMonitor, ServiceRegistry
│       ├─ Settings/                AppSettings + SettingsRepository
│       ├─ AI/                      OllamaClient, ModelRegistry, ChatService, Conversations
│       └─ (later) Speech/, Voice/, RAG/, BI/, Connectors/, Teams/, Memory/, Presentation/
├─ bridge/ (Phase 8)                Teams media bridge (C#/.NET) — separate deployable
├─ python/ (Phase 6)                Analytics worker (pandas/numpy/scipy/plotly)
└─ docs/                            Supporting documentation
```

Rules: views contain no business logic; ViewModels are `@MainActor @Observable`;
services are `actor`s or `Sendable` structs; persistence goes through repositories.

## 3. Module interfaces

| Module | Primary interface (Swift) | Backing technology | Status |
|---|---|---|---|
| A Desktop | SwiftUI scenes | SwiftUI/AppKit | ✅ |
| B AI Engine | `OllamaClient`, `ChatService`, `ModelRegistry` | Ollama HTTP API | ✅ |
| C Teams | `TeamsAuthService`, `MeetingDiscoveryService`, `MediaBridgeClient` | MSAL/OAuth PKCE, Graph, .NET bridge | ⛔ |
| D Vision | `VisionService.analyze(image:prompt:)` | Ollama vision model, Vision.framework OCR | 🟡 OCR only |
| E Speech | `TranscriptionService` (AsyncStream of segments) | whisper.cpp, Silero/energy VAD | ✅ |
| F Voice | `SpeechOutput` protocol: `GoogleCloudTTSService`, `LocalSpeechService`, `TextOnly` | Google TTS REST, AVFoundation | ✅ |
| G RAG | `KnowledgeBaseService`, `Retriever` | Qdrant, Ollama embeddings, SQLite FTS5 | ✅ |
| H BI | `AnalyticsEngine.run(job:)` | Python worker over stdio JSON-RPC | ✅ |
| I Research | `WebResearchService` | URLSession, HTML/PDF extraction | ✅ |
| J Connectors | `DataConnector` protocol | libpq/MySQL/ODBC drivers, REST | ✅ |
| K Memory | `MeetingRepository`, `MeetingSearch` | SQLite + FTS5 + embeddings | ✅ |
| L Presentation | `PresentationBuilder`, `StagePublisher` | Plotly, Teams meeting app | ✅ (stage ⛔) |

All long-running work is exposed as `async` functions or `AsyncThrowingStream`s so
the UI never blocks.

## 4. Model strategy for 24 GB unified memory

Measured on this machine (2026-11-21): `qwen3.5:9b` (9.7B, NVFP4, MLX runner, 7.6 GB on
disk) reports capabilities `completion, vision, tools, thinking`. One resident multimodal
model therefore covers both reasoning (Module B) and screen understanding (Module D),
avoiding a second large model in memory.

| Role | Default | Approx. resident | Notes |
|---|---|---|---|
| Reasoning + vision | `qwen3.5:9b` | ~8–10 GB | Installed. Qwen3 14B (~9 GB Q4) is an option, but not together with a separate VL model. |
| Embeddings | `qwen3-embedding:0.6b` or `nomic-embed-text` | ~0.5–1 GB | Not installed; user-approved pull. |
| ASR | whisper.cpp `large-v3-turbo` (q5) | ~1 GB | Not installed. |
| Qdrant | local binary | ~0.2–0.5 GB | Not installed. |

`ModelRegistry` checks the capabilities Ollama reports. It never sends images to a model
that lacks `vision`. `ResourceMonitor` reports system memory pressure, and the AI Models
screen can unload models (`keep_alive: 0`). Benchmarks are tracked in TESTING.md.

## 5. Data and storage

`~/Library/Application Support/MeetMindAI/` with subfolders `config, database, knowledge_bases,
vector_store, meetings, transcripts, reports, charts, presentations, models, cache, logs, temp`.

- SQLite (`database/meetmind.sqlite`, WAL mode), versioned migrations in `Migrations.swift`.
- Secrets live only in the macOS Keychain (`service = ai.meetmind.MeetMindAI`).
- Logs go through `Log`, which redacts secrets (keys, bearer tokens) before writing to the
  rotating file log and `os.Logger`.

## 6. Microsoft Teams integration (summary — see TECHNICAL_REQUIREMENTS.md §4)

A native macOS app **cannot** access Teams meeting media directly. The supported path for
raw audio/video is an application-hosted media bot, which Microsoft requires to be
written in C#/.NET with the `Microsoft.Graph.Communications.Calls.Media` library and run
on **Windows Server in Azure**. MeetMind therefore splits into:

1. **macOS app** (always): Entra ID sign-in, Outlook calendar discovery, analysis,
   TTS, reports.
2. **Teams Media Bridge** (optional, Azure Windows VM): joins as an identified bot.
   It streams meeting audio and VBSS screen-share frames to the Mac and plays the Mac's
   TTS audio into the meeting. It runs no AI inference.
3. **Teams meeting app** (optional, HTTPS static tab): renders the published findings on
   the meeting stage.

Without the bridge, MeetMind still works on imported recordings, screenshots, documents
and the local microphone (with the user's consent).

## 7. Local helper processes
| Process | Started | Bound to | Purpose |
|---|---|---|---|
| `whisper-server` (whisper.cpp) | first "Start listening"/import | 127.0.0.1:random | speech → text (Metal) |
| `qdrant` | first knowledge-base use | 127.0.0.1:random, telemetry off | vector search |
| `python -I meetmind_worker.py` | first analysis/report | stdin/stdout only | deterministic statistics, charts, reports, read-only SQL |
All are stopped when the app quits.

## 8. Concurrency and lifecycle

`ServiceRegistry` (actor) owns long-lived services and reports `ServiceStatus` values
(`.notConfigured, .starting, .running, .degraded(String), .failed(String), .stopped`) to the
dashboard. It starts services when the app launches and stops them cleanly from
`applicationWillTerminate`. Inference has per-request timeouts and is cancelled through Task
cancellation.
