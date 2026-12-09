CREATE TABLE IF NOT EXISTS book_progress_base (
    book_id          INTEGER PRIMARY KEY,
    local_progress   REAL,
    local_page       INTEGER,
    local_xpointer   TEXT,
    remote_progress  REAL,
    remote_page      INTEGER,
    remote_xpointer  TEXT,
    updated_at       INTEGER NOT NULL DEFAULT 0,
    FOREIGN KEY(book_id) REFERENCES book(id)
);
