-- schema.sql
CREATE TABLE config_sync (
    id           BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id      TEXT        NOT NULL,
    file_type    TEXT        NOT NULL CHECK (file_type IN ('settings', 'keybindings')),
    content      TEXT        NOT NULL,            -- raw JSONC; store verbatim, don't coerce to jsonb
    content_hash TEXT        NOT NULL,            -- SHA-256 hex of canonicalized content
    device_id    TEXT        NOT NULL,
    version      BIGINT      NOT NULL DEFAULT 1,  -- optimistic concurrency token
    updated_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT uq_config_sync_user_file UNIQUE (user_id, file_type)
);

CREATE TABLE config_sync_history (
    id           BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id      TEXT        NOT NULL,
    file_type    TEXT        NOT NULL,
    content      TEXT        NOT NULL,
    content_hash TEXT        NOT NULL,
    device_id    TEXT        NOT NULL,
    version      BIGINT      NOT NULL,
    archived_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX idx_history_lookup ON config_sync_history (user_id, file_type, version DESC);

CREATE OR REPLACE FUNCTION fn_archive_config_version()
RETURNS TRIGGER AS $$
BEGIN
    -- Only archive when content actually changed; ignore no-op touches.
    IF OLD.content_hash IS DISTINCT FROM NEW.content_hash THEN
        INSERT INTO config_sync_history
            (user_id, file_type, content, content_hash, device_id, version)
        VALUES
            (OLD.user_id, OLD.file_type, OLD.content, OLD.content_hash,
             OLD.device_id, OLD.version);
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_archive_config_version
    BEFORE UPDATE ON config_sync
    FOR EACH ROW
    EXECUTE FUNCTION fn_archive_config_version();