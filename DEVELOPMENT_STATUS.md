# Development Status

_Last updated: 2026-11-23 · 130 automated tests passing (unit + real integrations)_

Legend: ✅ done and tested · 🟡 partial · ⛔ blocked on an external prerequisite

## Phase summary

| Phase | Status | Notes |
|---|---|---|
| 1 Native macOS foundation | ✅ | SwiftUI app, 12 sections, dashboard, SQLite (schema v5), settings, redacted logs, Keychain, resource monitor, service lifecycle, menu bar, first-run screen |
| 2 Ollama + Qwen | ✅ | Streaming assistant, capability-aware model roles, pull/delete/unload, benchmarks (qwen3.5:9b: 53–59 tok/s, 7.85 GB) |
| 3 Google Cloud TTS | ✅ | Default voice en-US-Studio-Q (user's choice), English only, Keychain key, fallback to macOS voice, privacy mode |
| 4 Local Whisper | ✅ | whisper.cpp large-v3-turbo on Metal; live capture of meeting app audio (ScreenCaptureKit) + mic (echo-cancelled); VAD; wake word "MeetMind"; interruption; recording import |
| 5 RAG | ✅ | PDF (with Vision OCR), DOCX, XLSX, PPTX, CSV, TXT, MD, HTML, JSON, XML; local Qdrant + FTS5 hybrid retrieval; validated citations |
| 6 Business Intelligence | ✅ | Python worker: period comparison + significance, segment change decomposition, Pareto, anomalies, trend, forecast, correlation, regression; Plotly charts (HTML/PNG/SVG/CSV); LLM interpretation with numeric grounding check; ranked recommendations |
| 7 Data connectors + web research | ✅/🟡 | SQLite/PostgreSQL/MySQL/Oracle read-only (SELECT-only validator + read-only sessions + audit); REST (API key/bearer/OAuth2 CC, pagination, rate limit); web research with URL citations. 🟡 SQL Server needs ODBC Driver 18 + pyodbc; 🟡 SharePoint/OneDrive need the Entra app (Phase 8) |
| 8 Teams integration | ⛔ | Needs Entra ID app registration, admin consent, Azure Bot and a Windows Server media bridge. The local companion mode (Phase 4) works today with any Teams client |
| 9 Real-time meeting intelligence | ✅ | Rolling context, three participation modes, wake-word answers grounded in transcript + documents + latest analysis, problem detection (Business Analyst mode) → "Investigate with data" |
| 10 Presentations | ✅/🟡 | Presentation window to share in Teams ("Include computer sound") with spoken explanations; PPTX deck export. 🟡 Teams meeting-stage publishing needs the Teams app (Phase 8) |
| 11 Reports + meeting memory | ✅ | Meeting history with FTS search, AI summaries (decisions, actions, owners, deadlines), outstanding actions, Q&A across meetings, 8 templates in PDF/DOCX/XLSX/CSV/Markdown, retention purge |
| 12 Release | 🟡 | Release build (hardened runtime, Apple Development signing), DMG via `scripts/make_dmg.sh`, install guide, runtime setup script. ⛔ Notarization needs a Developer ID Application certificate |

## 2026-11-23 enhancement: silent agent, screen understanding, continuous RAG learning
See docs/ENHANCEMENT_REPORT_2026-11-23.md. Silent observer by default, one-action activation (⌥⌘M), global shortcuts, floating intelligence panel, structured screen insights indexed into RAG, conversation segment extraction, cross-meeting knowledge with citations, silent background analyst, automatic consolidation at meeting end. Not yet validated in a live multi-participant Teams meeting.

## Intelligent audio (voice conversation)
| Capability | Implementation | Status |
|---|---|---|
| Noise cancellation | Apple voice processing on the mic; Voice Isolation (Apple neural mic mode, user-enabled via the system picker); adaptive minimum-statistics noise floor ignores steady fans and AC; gap-tolerant onset with a voiced-ratio check rejects keyboard typing | ✅ (Voice Isolation is a macOS user setting; the app opens the picker) |
| Voice activity detection | Energy VAD, adjustable sensitivity, 300 ms calibration | ✅ |
| Turn detection | Configurable end-of-turn silence + smart turn (waits when a sentence ends with "and/the/of…" or a comma) | ✅ |
| Echo cancellation | Agent speech is played through the voice-processing engine (AEC reference) + transcript echo filter | ✅ (the local macOS-voice fallback is covered by the echo filter only) |
| Barge-in | Sustained speech (default 350 ms) from you or participants stops the agent immediately | ✅ |
| Wake word | “MeetMind” (with ASR variants), optional | ✅ |
| Continuous conversation | Follow-up window after each answer; "Talk to MeetMind (just me)" mode with no wake word | ✅ |
| Automatic silence detection | 400–2000 ms, configurable | ✅ |
| Microphone selection | Core Audio input devices (built-in, USB, Bluetooth headsets), live test meter | ✅ |

Not achievable locally: separating several people talking in the same room into individual speakers (speaker diarization); background conversations are reduced by sensitivity and Voice Isolation, not removed.

## End-to-end scenario (spec §27)
Verified in `BIIntegrationTests.endToEndFailureInvestigation`, using a generated test dataset with a known injected incident:
1. The problem is recognised (meeting problem detector / BI problem statement).
2. RAG: the internal policy document links E1043 to the Card Processing team.
3. The rate rose 1.03% → 2.12% (p < 0.001).
4. Android explains 100% of the change; card payments 99%.
5. E1043 accounts for 67% of failures. Anomalies start on 3 October (the injection date).
6. 5 charts.
7. Hypotheses are kept separate from facts; recommendations are ranked; 0 unverified figures.
8. Report and deck export.

Still manual: speaking the briefing into the live meeting, and answering follow-ups.

## Human-like meeting behaviour and response speed (2026-11-25)
- **Intent understanding** (`Speech/Communication.swift`): `ConversationalIntentClassifier` recognises audio checks, presence checks, opinion, agreement, elaboration, history and summary requests, stop requests, topic changes, invitations, thanks and greetings from general patterns.
- **Turn-taking** (`ConversationController`): explicit "stop" stops speech. Questions addressed to another person by name, topic changes and participants' own statements end the follow-up window. When unsure who a question is for, the agent stays silent.
- **Audio awareness**: "Can you hear me?" is answered from the audio actually received (Whisper no-speech probability, words per second, recency). Never from Teams icons.
- **Communication layer**: compact spoken rules (conclusions not process, no timestamps, no device disclaimers, no filler, confirmed vs. hypothesis), intent guidance, and a `polish` safety net. Screen prompts ignore the call UI. Screen notes carry no timestamps.
- **Memory**: current topic, agreed decisions, open actions and the agent's earlier exchanges (with who asked) are included in every answer.
- **Speed**:
  - Answers are streamed and spoken sentence by sentence.
  - Queued sentences are pre-synthesised.
  - Context lookups are capped at 1.5 s.
  - One shared `num_ctx` everywhere.
  - Compact spoken prompt with a step-wise transcript window.
  - Model and prompt warm-up at activation.
  - Measured with qwen3.5:9b: first sentence after about 2 s from the question (was 2.5–3.3 s, before streaming the full answer took about 4–5 s). The remaining time is prompt processing (about 470 tokens/s on this Mac).
- **Settings → Behaviour**: style, length, when to speak, follow-up window, stop on request, background analysis, screen understanding.
- Tests: `CommunicationTests` (13 unit scenarios) and `CommunicationIntegrationTests` (real model: wording, uncertainty, time to first sentence).

## Single database and website knowledge base (2026-11-25)
- **One database (SQLite):** Qdrant was removed at the user's request.
  - Text, FTS5 keyword index, metadata, crawl queue and vectors all live in `meetmind.sqlite`. Vectors are in the `vectors` table: unit-normalised Float32 BLOBs, exact cosine search with Accelerate, cached per collection.
  - Migration 8 creates the table and existing vectors are rebuilt from the stored text at launch (`rebuildMissingVectors`, `retryPendingEmbeddings`). Done on the user's data: 1,361 items.
- **Website knowledge base** (`Web/`, Knowledge Bases → Websites):
  - Each website is a knowledge base and each page or file is a document, so websites are in hybrid retrieval, meeting answers and citations (page title plus URL) automatically.
  - Discovery: links, sitemap and sitemap index, robots.txt sitemaps, canonical and pagination links.
  - Extraction: a pure-Swift HTML parser keeps main content, headings, tables, code, lists and image alt text, and drops navigation, footers, cookie banners and repeated boilerplate. JavaScript pages use an off-screen WebKit view (no cookies or media, private addresses blocked, timeouts). Linked documents use the existing parser, plus textutil for .doc.
  - Indexing: structure-aware chunking.
  - Sync: incremental, using ETag/Last-Modified and content hashes; pages answering 404/410 are removed.
  - Queue: a persistent SQLite queue (resumable after restart) with pause, resume and stop, a per-site rate limit, retries with backoff, and limits that are always reported as an incomplete crawl.
  - Security: SSRF protection (DNS-resolved private, loopback, link-local, metadata and CGNAT addresses blocked; every redirect validated) and an administrator internal-network allowlist. Page content is treated as data.
  - Tests:
    - `WebsiteCrawlerUnitTests` (10)
    - `VectorStoreTests`
    - end-to-end crawl of a local site (12 scenarios)
    - optional live crawl (`MEETMIND_LIVE_WEB=1`, verified on sqlite.org)
- **Shared screen:**
  - The Teams interface text no longer makes sparse slides look like the gallery view.
  - Questions about the screen, slide, dashboard or chart capture and analyse the Teams window on demand before answering.
- Not built: legacy .xls/.ppt (reported as skipped); authenticated websites (no login automation by design); per-chunk language/freshness filters in retrieval (available in page metadata).

## Decisions needed / external blockers
1. **Teams bot & stage** (Phase 8): an Entra ID tenant with admin consent, an Azure subscription for the Windows media bridge, and a Teams app manifest.
2. **Notarization**: a Developer ID Application certificate and a `notarytool` keychain profile.
3. **SQL Server**: approval to install the Microsoft ODBC Driver 18 and `pyodbc`.
4. **Google TTS key**: restrict it to the Text-to-Speech API with a quota (it was shared in chat).

## Known limitations
- Speaker labels are by source ("You" = microphone, "Meeting" = other participants), not per person. Questions between two remote participants are therefore separated by context (names, statements, topic changes), not by voice.
- Wake-word detection relies on the transcription. Very noisy audio can miss "MeetMind".
- Web search uses DuckDuckGo's HTML endpoint (no key). A keyed search API is recommended for production volume.
- App Sandbox is off because the app manages local helper processes (whisper-server, python).
- App Transport Security applies to the crawler: public plain-http websites are refused (HTTPS only). Local-network names and IP addresses pass ATS (`NSAllowsLocalNetworking`) but still need the administrator internal-host allowlist.
