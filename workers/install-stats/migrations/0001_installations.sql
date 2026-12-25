CREATE TABLE IF NOT EXISTS installations (
  id_hash TEXT PRIMARY KEY CHECK(length(id_hash) = 64),
  first_seen INTEGER NOT NULL,
  last_seen INTEGER NOT NULL CHECK(last_seen >= first_seen)
);
CREATE INDEX IF NOT EXISTS installations_last_seen ON installations(last_seen);
