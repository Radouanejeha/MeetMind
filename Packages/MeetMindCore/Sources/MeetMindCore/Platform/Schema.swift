import Foundation

/// Versioned application schema. Never edit a shipped migration; append a new one.
public enum Schema {
    public static let migrations: [Migration] = [
        Migration(version: 1, name: "foundation", statements: [
            """
            CREATE TABLE settings (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL,
                updated_at REAL NOT NULL
            )
            """,
            """
            CREATE TABLE audit_log (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                timestamp REAL NOT NULL,
                actor TEXT NOT NULL,
                action TEXT NOT NULL,
                detail TEXT NOT NULL DEFAULT ''
            )
            """,
            "CREATE INDEX idx_audit_log_timestamp ON audit_log(timestamp DESC)",
        ]),
        Migration(version: 2, name: "assistant_conversations", statements: [
            """
            CREATE TABLE conversations (
                id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                model TEXT NOT NULL,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL
            )
            """,
            """
            CREATE TABLE messages (
                id TEXT PRIMARY KEY,
                conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                role TEXT NOT NULL,
                content TEXT NOT NULL,
                thinking TEXT,
                model TEXT,
                created_at REAL NOT NULL,
                prompt_tokens INTEGER,
                output_tokens INTEGER,
                total_ms REAL,
                load_ms REAL,
                tokens_per_second REAL,
                stopped INTEGER NOT NULL DEFAULT 0
            )
            """,
            "CREATE INDEX idx_messages_conversation ON messages(conversation_id, created_at)",
            """
            CREATE TABLE model_benchmarks (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                model TEXT NOT NULL,
                measured_at REAL NOT NULL,
                load_ms REAL,
                prompt_tokens INTEGER,
                output_tokens INTEGER,
                tokens_per_second REAL,
                total_ms REAL,
                resident_bytes INTEGER,
                vram_bytes INTEGER,
                context_tokens INTEGER
            )
            """,
        ]),
        Migration(version: 3, name: "meetings_and_transcripts", statements: [
            """
            CREATE TABLE meetings (
                id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                started_at REAL NOT NULL,
                ended_at REAL,
                mode TEXT NOT NULL,
                audio_source TEXT NOT NULL DEFAULT '',
                consent_confirmed INTEGER NOT NULL DEFAULT 0,
                kind TEXT NOT NULL DEFAULT 'live'
            )
            """,
            """
            CREATE TABLE transcript_entries (
                id TEXT PRIMARY KEY,
                meeting_id TEXT NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
                source TEXT NOT NULL,
                timestamp REAL NOT NULL,
                offset_ms INTEGER NOT NULL,
                duration_ms INTEGER NOT NULL,
                text TEXT NOT NULL
            )
            """,
            "CREATE INDEX idx_transcript_meeting ON transcript_entries(meeting_id, offset_ms)",
            "CREATE VIRTUAL TABLE transcript_fts USING fts5(text, content='transcript_entries', content_rowid='rowid', tokenize='unicode61')",
            """
            CREATE TRIGGER transcript_ai AFTER INSERT ON transcript_entries BEGIN
                INSERT INTO transcript_fts(rowid, text) VALUES (new.rowid, new.text);
            END
            """,
            """
            CREATE TRIGGER transcript_ad AFTER DELETE ON transcript_entries BEGIN
                INSERT INTO transcript_fts(transcript_fts, rowid, text) VALUES ('delete', old.rowid, old.text);
            END
            """,
        ]),
        Migration(version: 4, name: "knowledge_bases", statements: [
            """
            CREATE TABLE knowledge_bases (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                description TEXT NOT NULL DEFAULT '',
                created_at REAL NOT NULL,
                embedding_model TEXT NOT NULL
            )
            """,
            """
            CREATE TABLE kb_documents (
                id TEXT PRIMARY KEY,
                kb_id TEXT NOT NULL REFERENCES knowledge_bases(id) ON DELETE CASCADE,
                title TEXT NOT NULL,
                path TEXT NOT NULL,
                status TEXT NOT NULL,
                error TEXT,
                chunk_count INTEGER NOT NULL DEFAULT 0,
                page_count INTEGER,
                used_ocr INTEGER NOT NULL DEFAULT 0,
                ingested_at REAL NOT NULL,
                file_hash TEXT NOT NULL
            )
            """,
            "CREATE INDEX idx_kb_documents_kb ON kb_documents(kb_id, path)",
            """
            CREATE TABLE kb_chunks (
                id TEXT PRIMARY KEY,
                kb_id TEXT NOT NULL REFERENCES knowledge_bases(id) ON DELETE CASCADE,
                doc_id TEXT NOT NULL REFERENCES kb_documents(id) ON DELETE CASCADE,
                ordinal INTEGER NOT NULL,
                text TEXT NOT NULL,
                page INTEGER,
                heading TEXT
            )
            """,
            "CREATE INDEX idx_kb_chunks_doc ON kb_chunks(doc_id, ordinal)",
            "CREATE VIRTUAL TABLE kb_chunks_fts USING fts5(text, heading, content='kb_chunks', content_rowid='rowid', tokenize='unicode61')",
            """
            CREATE TRIGGER kb_chunks_ai AFTER INSERT ON kb_chunks BEGIN
                INSERT INTO kb_chunks_fts(rowid, text, heading) VALUES (new.rowid, new.text, new.heading);
            END
            """,
            """
            CREATE TRIGGER kb_chunks_ad AFTER DELETE ON kb_chunks BEGIN
                INSERT INTO kb_chunks_fts(kb_chunks_fts, rowid, text, heading) VALUES ('delete', old.rowid, old.text, old.heading);
            END
            """,
        ]),
        Migration(version: 5, name: "analyses_connectors_summaries", statements: [
            """
            CREATE TABLE analyses (
                id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                created_at REAL NOT NULL,
                meeting_id TEXT REFERENCES meetings(id) ON DELETE SET NULL,
                result_json TEXT NOT NULL,
                narrative_json TEXT
            )
            """,
            """
            CREATE TABLE connectors (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                kind TEXT NOT NULL,
                config_json TEXT NOT NULL,
                created_at REAL NOT NULL
            )
            """,
            "ALTER TABLE meetings ADD COLUMN summary_json TEXT",
            """
            CREATE TABLE research (
                id TEXT PRIMARY KEY,
                question TEXT NOT NULL,
                created_at REAL NOT NULL,
                answer TEXT NOT NULL,
                sources_json TEXT NOT NULL
            )
            """,
        ]),
        Migration(version: 6, name: "meeting_knowledge", statements: [
            """
            CREATE TABLE knowledge_items (
                id TEXT PRIMARY KEY,
                category TEXT NOT NULL,
                kind TEXT NOT NULL,
                meeting_id TEXT REFERENCES meetings(id) ON DELETE CASCADE,
                meeting_title TEXT,
                meeting_date REAL,
                captured_at REAL NOT NULL,
                offset_ms INTEGER,
                title TEXT NOT NULL,
                content_type TEXT,
                text TEXT NOT NULL,
                detail_json TEXT,
                ocr_text TEXT,
                numbers_json TEXT,
                screenshot_path TEXT,
                fingerprint BLOB,
                related_entry_ids TEXT,
                project TEXT,
                status TEXT NOT NULL,
                provenance TEXT NOT NULL,
                embedded INTEGER NOT NULL DEFAULT 0
            )
            """,
            "CREATE INDEX idx_knowledge_meeting ON knowledge_items(meeting_id, captured_at)",
            "CREATE INDEX idx_knowledge_category ON knowledge_items(category, captured_at)",
            "CREATE VIRTUAL TABLE knowledge_fts USING fts5(title, text, content='knowledge_items', content_rowid='rowid', tokenize='unicode61')",
            """
            CREATE TRIGGER knowledge_ai AFTER INSERT ON knowledge_items BEGIN
                INSERT INTO knowledge_fts(rowid, title, text) VALUES (new.rowid, new.title, new.text);
            END
            """,
            """
            CREATE TRIGGER knowledge_ad AFTER DELETE ON knowledge_items BEGIN
                INSERT INTO knowledge_fts(knowledge_fts, rowid, title, text) VALUES ('delete', old.rowid, old.title, old.text);
            END
            """,
            """
            CREATE TABLE knowledge_links (
                from_id TEXT NOT NULL REFERENCES knowledge_items(id) ON DELETE CASCADE,
                to_id TEXT NOT NULL REFERENCES knowledge_items(id) ON DELETE CASCADE,
                relation TEXT NOT NULL,
                score REAL,
                PRIMARY KEY (from_id, to_id)
            )
            """,
            "ALTER TABLE meetings ADD COLUMN consolidated_at REAL",
        ]),
        Migration(version: 7, name: "website_knowledge", statements: [
            """
            CREATE TABLE website_sources (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                root_url TEXT NOT NULL,
                normalized_host TEXT NOT NULL,
                description TEXT NOT NULL DEFAULT '',
                collection_id TEXT REFERENCES knowledge_bases(id) ON DELETE SET NULL,
                owns_collection INTEGER NOT NULL DEFAULT 0,
                configuration_json TEXT NOT NULL,
                status TEXT NOT NULL,
                status_message TEXT,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                last_crawl_at REAL,
                last_success_at REAL,
                generation INTEGER NOT NULL DEFAULT 0
            )
            """,
            """
            CREATE TABLE website_pages (
                id TEXT PRIMARY KEY,
                website_id TEXT NOT NULL REFERENCES website_sources(id) ON DELETE CASCADE,
                url TEXT NOT NULL,
                canonical_url TEXT,
                title TEXT,
                description TEXT,
                language TEXT,
                h1 TEXT,
                content_hash TEXT,
                etag TEXT,
                last_modified TEXT,
                published_at REAL,
                http_status INTEGER,
                crawl_status TEXT NOT NULL,
                kind TEXT NOT NULL DEFAULT 'page',
                depth INTEGER NOT NULL DEFAULT 0,
                discovered_via TEXT NOT NULL DEFAULT 'link',
                doc_id TEXT,
                chunk_count INTEGER NOT NULL DEFAULT 0,
                content_bytes INTEGER NOT NULL DEFAULT 0,
                seen_generation INTEGER NOT NULL DEFAULT 0,
                attempts INTEGER NOT NULL DEFAULT 0,
                last_crawled_at REAL,
                error_message TEXT,
                UNIQUE (website_id, url)
            )
            """,
            "CREATE INDEX idx_website_pages_queue ON website_pages(website_id, crawl_status, depth)",
            "CREATE INDEX idx_website_pages_hash ON website_pages(website_id, content_hash)",
            """
            CREATE TABLE website_crawl_jobs (
                id TEXT PRIMARY KEY,
                website_id TEXT NOT NULL REFERENCES website_sources(id) ON DELETE CASCADE,
                kind TEXT NOT NULL,
                status TEXT NOT NULL,
                started_at REAL NOT NULL,
                completed_at REAL,
                discovered_count INTEGER NOT NULL DEFAULT 0,
                processed_count INTEGER NOT NULL DEFAULT 0,
                failed_count INTEGER NOT NULL DEFAULT 0,
                skipped_count INTEGER NOT NULL DEFAULT 0,
                unchanged_count INTEGER NOT NULL DEFAULT 0,
                removed_count INTEGER NOT NULL DEFAULT 0,
                limit_reached INTEGER NOT NULL DEFAULT 0,
                configuration_snapshot TEXT,
                notes TEXT
            )
            """,
            """
            CREATE TABLE website_crawl_history (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                website_id TEXT NOT NULL REFERENCES website_sources(id) ON DELETE CASCADE,
                page_id TEXT,
                page_url TEXT,
                action TEXT NOT NULL,
                status TEXT NOT NULL,
                timestamp REAL NOT NULL,
                details_json TEXT
            )
            """,
            "CREATE INDEX idx_website_history ON website_crawl_history(website_id, id)",
        ]),
        // One database: vectors move from Qdrant into SQLite. Existing embeddings are rebuilt
        // from the stored text (meeting knowledge via `embedded = 0`, documents and websites by
        // KnowledgeService.rebuildMissingVectors()).
        Migration(version: 8, name: "sqlite_vectors", statements: [
            """
            CREATE TABLE vectors (
                collection TEXT NOT NULL,
                id TEXT NOT NULL,
                doc_id TEXT,
                dimension INTEGER NOT NULL,
                vector BLOB NOT NULL,
                payload_json TEXT,
                PRIMARY KEY (collection, id)
            )
            """,
            "CREATE INDEX idx_vectors_doc ON vectors(collection, doc_id)",
            "UPDATE knowledge_items SET embedded = 0",
        ]),
    ]

    public static var latestVersion: Int { migrations.map(\.version).max() ?? 0 }
}
