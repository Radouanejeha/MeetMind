# Enhancement report: silent agent, screen understanding and continuous RAG learning (2026-11-23)

## Services implemented
| Service | Where | What it does |
|---|---|---|
| Speaking policy & state machine | `Speech/Conversation.swift` | Silent by default. `AddressDetector` separates addressing ("MeetMind, …", "…, MeetMind?") from mentions. Requests are classed as user request, direct question, invitation or follow-up (priority order). Follow-ups only within an active interaction. `AgentState`: SILENT OBSERVER, LISTENING, ANALYZING, QUESTION DETECTED, PREPARING RESPONSE, SPEAKING, INDEXING KNOWLEDGE |
| Request queue | `Speech/MeetingSession.swift` | Priority queue (nothing skipped or interrupted), de-duplicated. Answers are spoken only if the policy allows. Speech is queued and finishes unless the user stops it. Silent-mode switch. Meeting start/end hooks |
| Meeting knowledge store | `Intelligence/KnowledgeStore.swift` | 8 logical collections (meeting, screen, problem, technical, project, decision_action, document, bi) in Qdrant `meetmind_knowledge`, filtered by category, plus SQLite metadata and FTS5. Hybrid retrieval, duplicate suppression, cross-meeting links, provenance, retry of failed embeddings, per-meeting deletion, screenshot retention |
| Screen intelligence | `Intelligence/ScreenIntelligence.swift` | Local pre-classification from OCR (slide, spreadsheet, dashboard, log, error, code, diagram, video call…). The vision model is skipped for video galleries and unchanged content. Structured `ScreenInsight`: title, type, subject, key information, figures, trends, problems, questions, impact, investigations |
| Conversation intelligence | `Intelligence/ConversationIntelligence.swift` | Segments about 90–300 s (not every fragment). Extracts topic, summary, problems, technical issues, project updates, decisions, actions (always open), risks, open questions, KPIs, systems and error codes, disagreements. Items keep transcript entry ids and offsets |
| Orchestrator | `Intelligence/MeetingIntelligence.swift` | Priority job queue (screen > conversation > background > consolidation). Silent background analyst (history, documents, re-run of the matching saved Python investigation, hypotheses, data needed). Unified Ask with [S#]/[K#]/[D#] citations, validated, with a fallback attribution when the model omits labels. Timeline answers for history questions. Consolidation at meeting end (summary, decisions, open actions, risks, unresolved questions, cross-meeting links, `consolidated_at`) |
| One-action activation | `App/Features/Activation/MeetingActivator.swift` | Detects the meeting (EventKit calendar ±30 min, clipboard, Teams windows, saved link). Applies remembered settings: microphone, BlackHole guest routing, screen watching, consent preference. Opens the guest window. Starts everything |
| Global shortcuts | `HotKeyCenter` (Carbon) | ⌥⌘M activate, ⌥⌘Space ask, ⌥⌘S silent on/off, ⌥⌘X stop speech. Customisable on the Meetings page |
| Floating panel | `App/Features/Activation/FloatingPanel.swift` | Always-on-top panel that doesn't take focus. Agent state, status, live conversation, screen intelligence, business intelligence, knowledge, Ask (typed or voice, show or speak), end meeting, silent, stop |

## Database migration
v6 `meeting_knowledge`: `knowledge_items` (provenance, OCR, figures, fingerprint, screenshot path, entry ids, status, embedded), `knowledge_fts`, `knowledge_links`, `meetings.consolidated_at`.

## Dependencies added
None. EventKit and Carbon are macOS system frameworks. Info.plist gains `NSCalendarsFullAccessUsageDescription`.

## Files
Created:
- `Intelligence/{KnowledgeStore,ScreenIntelligence,ConversationIntelligence,MeetingIntelligence}.swift`
- `App/Features/Activation/{MeetingActivator,FloatingPanel}.swift`
- `Tests/{IntelligenceTests,ScreenTests}.swift`

Modified:
- `Conversation.swift`, `MeetingSession.swift`, `Schema.swift`, `AppSettings.swift`, `MeetingStore.swift`, `MeetingAssistant.swift`
- `AppEnvironment.swift`, `MeetMindApp.swift`, `VoiceSettingsView.swift`, `SettingsView.swift`, `MeetingHistoryView.swift`, `LiveAgentView.swift`, `Info.plist`, `ListeningTests.swift`, `UISnapshotter.swift`

## Tests executed (130 tests, 39 suites, all passing, with real Ollama/Qwen, Whisper, Qdrant, Python, Google TTS)
- Silent observer ignores ordinary conversation, including questions between participants and mentions of MeetMind.
- Direct questions and invitations (name at the start or end) are detected; name-then-question works; follow-ups only inside an interaction and only from the same speaker.
- Smart turn holding; speech queue finishes answers; defaults prioritise silence.
- Screen classification; change detection; real OCR; real Qwen vision reading of a dashboard (exact figures and error code).
- **Cross-meeting scenario:** meeting 1 discussion indexed into 21 items (problems, decisions, open action "Sara — end of November"). Meeting 2 dashboard understood, indexed once, duplicate suppressed. The history question was answered with a timeline connecting both meetings, cited "Mobile banking incident review · 23 Nov 2026" and the shared screen. Deleting meeting 1 removes it from retrieval.

## Known limitations
- **Not validated in a live Teams meeting with 5–10 participants.** Scenarios were simulated with transcripts and rendered screens. Live validation is the next step (spec phase 12).
- Visible participation uses the guest + BlackHole route. The official Teams bot still needs Entra/Azure/Windows.
- Speakers are labelled "You" or "Meeting", not per person (no diarization).
- "Someone started sharing" is inferred from screen content (OCR classification). Teams exposes no local share event.
- Calendar detection only sees calendars added to macOS Calendar (add the Outlook/Exchange account there).
- ⌥⌘Space is also Finder's search shortcut; customise it if it doesn't fire.
- No per-user role-based access control (single-user desktop app); knowledge isolation is by category and meeting filters. Data at rest relies on FileVault; no extra column encryption yet.
- Figures read from screens are visual readings, labelled "not verified". Exact numbers need the underlying data source.
- Vision analysis takes 10–20 s per changed screen on qwen3.5:9b; at most one analysis every 10 s.
