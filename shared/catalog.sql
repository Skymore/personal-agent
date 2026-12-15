PRAGMA journal_mode=WAL;
PRAGMA foreign_keys=ON;
CREATE TABLE IF NOT EXISTS reports(day TEXT PRIMARY KEY, payload TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS meetings(id TEXT PRIMARY KEY, metadata TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS cues(
  meeting TEXT NOT NULL REFERENCES meetings(id) ON DELETE CASCADE,
  id TEXT NOT NULL, start REAL NOT NULL, payload TEXT NOT NULL,
  body TEXT NOT NULL, note INTEGER NOT NULL, UNIQUE(meeting, id)
);
CREATE INDEX IF NOT EXISTS cue_time ON cues(meeting, start);
CREATE INDEX IF NOT EXISTS cue_notes ON cues(meeting) WHERE note=1;
CREATE VIRTUAL TABLE IF NOT EXISTS transcripts USING fts5(body, content=cues, tokenize='trigram');
CREATE TRIGGER IF NOT EXISTS cue_insert AFTER INSERT ON cues BEGIN
  INSERT INTO transcripts(rowid,body) VALUES(new.rowid,new.body);
END;
CREATE TRIGGER IF NOT EXISTS cue_delete AFTER DELETE ON cues BEGIN
  INSERT INTO transcripts(transcripts,rowid,body) VALUES('delete',old.rowid,old.body);
END;
CREATE TRIGGER IF NOT EXISTS cue_update AFTER UPDATE OF body ON cues BEGIN
  INSERT INTO transcripts(transcripts,rowid,body) VALUES('delete',old.rowid,old.body);
  INSERT INTO transcripts(rowid,body) VALUES(new.rowid,new.body);
END;
CREATE TABLE IF NOT EXISTS answers(id TEXT PRIMARY KEY, payload TEXT NOT NULL);
CREATE TRIGGER IF NOT EXISTS meeting_remove_answers AFTER DELETE ON meetings BEGIN
  DELETE FROM answers WHERE EXISTS (
    SELECT 1 FROM json_each(answers.payload, '$.sources')
    WHERE json_extract(value, '$.meeting')=old.id
  );
END;
-- A report may quote a deleted transcript even after its source link disappears.
CREATE TRIGGER IF NOT EXISTS meeting_remove_reports AFTER DELETE ON meetings BEGIN
  DELETE FROM reports WHERE EXISTS (
    SELECT 1 FROM json_each(reports.payload, '$.projects') AS project,
                  json_each(project.value, '$.meetings') AS source
    WHERE source.value=old.id
  );
END;
