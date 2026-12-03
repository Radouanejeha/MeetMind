# Development Plan

Each phase ends with working functionality, automated tests and updated docs.

| # | Phase | Depends on | External prerequisites | Key deliverables |
|---|---|---|---|---|
| 1 | Native macOS foundation | — | Xcode, XcodeGen | App shell, 12-section navigation, dashboard, SQLite + migrations, settings, redacting logger, Keychain, resource monitor, service registry, menu bar extra |
| 2 | Ollama + Qwen | 1 | Ollama running | OllamaClient (tags/show/ps/pull/chat stream/unload), capability-aware ModelRegistry, streaming assistant with persisted conversations, AI Models screen |
| 3 | Google Cloud TTS | 1 | Rotated, restricted API key | GoogleCloudTTSService, voice discovery, sentence chunker, AVAudio speech queue with interruption, local fallback, privacy mode, settings page |
| 4 | Local Whisper | 1 | `brew install whisper-cpp`, model download (consent) | Mic capture (AVAudioEngine), VAD segmentation, timestamped transcription, EN/AR tests |
| 5 | RAG | 2 | embedding model pull, Qdrant binary | Parsers (PDFKit, tesseract OCR, DOCX/XLSX/PPTX via zip+XML), chunking, FTS5 + vector hybrid, citations, KB management UI |
| 6 | Business Intelligence | 1 | Python 3.12 venv (consent) | Python worker, deterministic stats, anomalies, RCA templates, Plotly charts, recommendation schema |
| 7 | Data connectors + web research | 6 | DB drivers | Read-only SQL connectors, REST connector, provenance, web research with citations |
| 8 | Teams PoC | 1 | Entra app registration, Azure Bot, Windows VM | OAuth PKCE, calendar discovery, .NET media bridge PoC, audio in/out, VBSS, stage app |
| 9 | Real-time meeting intelligence | 2–8 | — | Rolling context, problem detection, participation modes, response arbitration |
| 10 | Teams presentations | 6, 8 | Teams app manifest | Presentation builder, stage publishing, voice explanation |
| 11 | Reports + meeting memory | 5, 6 | — | Meeting archive, search, PDF/DOCX/XLSX/MD reports, retention |
| 12 | Production release | all | Developer ID, notarization | Security/perf/offline tests, signing, DMG |

## Critical path
1 → 2 → (3, 4, 5, 6 in parallel) → 7 → 8 → 9 → 10 → 11 → 12.

## Risks
- **Teams media requires Windows/Azure** (high). Mitigation: the bridge is an optional component,
  and the Mac-only workflows (imported audio, mic, documents) work without it.
- **Memory pressure** with LLM + ASR + embeddings. Mitigation: a single multimodal model,
  small embedder, lazy loading and unloading.
- **Python 3.15 wheel availability**. Mitigation: pin the venv to 3.12.
- **Arabic TTS/ASR quality**. Mitigation: validated at runtime; documented per voice.
