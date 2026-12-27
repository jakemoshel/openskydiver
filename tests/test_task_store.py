"""TaskStore scaling, transactions and upgrades of existing database files."""
from __future__ import annotations

import sqlite3

import pytest

from skydrift.tasks import TaskStore

LEGACY_SCHEMA = """
CREATE TABLE tasks (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  title TEXT NOT NULL,
  status TEXT NOT NULL CHECK (status IN ('active','queued','done')),
  created REAL NOT NULL,
  updated REAL NOT NULL
);
CREATE TABLE notes (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  task_id INTEGER,
  text TEXT NOT NULL,
  created REAL NOT NULL
);
CREATE TABLE history (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  task_id INTEGER,
  session TEXT,
  kind TEXT NOT NULL,
  text TEXT NOT NULL,
  created REAL NOT NULL
);
INSERT INTO tasks (title, status, created, updated) VALUES
  ('finished', 'done', 1, 1), ('waiting', 'queued', 2, 2), ('current', 'active', 3, 3);
INSERT INTO notes (task_id, text, created) VALUES (3, 'one', 1), (2, 'other', 2), (3, 'two', 3);
"""


@pytest.fixture
def legacy_path(tmp_path):
    path = tmp_path / "legacy.sqlite"
    db = sqlite3.connect(path)
    db.executescript(LEGACY_SCHEMA)
    db.close()
    return path


def indexes(store):
    return {r[0] for r in store.db.execute("SELECT name FROM sqlite_master WHERE name LIKE 'idx_%'")}


def test_existing_database_is_upgraded_and_keeps_its_data(legacy_path):
    for _ in range(2):
        s = TaskStore(legacy_path)
        assert indexes(s) == {"idx_tasks_status_updated", "idx_notes_task_id_id"}
        assert s.summary() == "#2 [queued] waiting\n#3 [active] current"
        assert s.active().id == 3
        assert s.notes(3) == ["one", "two"]
        assert s.db.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
        s.close()


def test_file_database_uses_wal_and_persists(tmp_path):
    path = tmp_path / "t.sqlite"
    s = TaskStore(path)
    assert s.db.execute("PRAGMA journal_mode").fetchone()[0] == "wal"
    assert s.db.execute("PRAGMA synchronous").fetchone()[0] == 1
    s.add("kept")
    other = TaskStore(path)
    assert other.summary() == "#1 [active] kept"
    other.close()
    s.close()
    s = TaskStore(path)
    assert s.summary() == "#1 [active] kept"
    s.close()


def test_open_keeps_full_sync_when_wal_is_unavailable(legacy_path):
    TaskStore(legacy_path).close()
    other = sqlite3.connect(legacy_path)
    other.execute("PRAGMA journal_mode=DELETE")
    other.execute("BEGIN")
    other.execute("SELECT * FROM tasks").fetchone()
    s = TaskStore(legacy_path)
    assert s.db.execute("PRAGMA journal_mode").fetchone()[0] == "delete"
    assert s.db.execute("PRAGMA synchronous").fetchone()[0] == 2
    assert s.active().id == 3
    other.close()
    s.close()


def test_reads_use_indexes():
    s = TaskStore()
    s.add("a")
    seen = []
    s.db.set_trace_callback(seen.append)
    s.summary()
    s.active()
    s.notes(1)
    s.db.set_trace_callback(None)
    assert len(seen) == 3
    for sql in seen:
        plan = " ".join(r[3] for r in s.db.execute("EXPLAIN QUERY PLAN " + sql))
        assert "SEARCH" in plan and "SCAN" not in plan, plan


@pytest.mark.parametrize("mutate", [
    lambda s: s.add("new", activate=True), lambda s: s.activate(2), lambda s: s.done(1),
])
def test_each_change_commits_once_with_its_history(mutate):
    s = TaskStore()
    s.add("first")
    s.add("second")
    seen = []
    s.db.set_trace_callback(seen.append)
    mutate(s)
    s.db.set_trace_callback(None)
    assert seen.count("COMMIT") == 1
    assert s.db.execute("SELECT count(*) FROM history").fetchone()[0] == 3

    before = s.list()
    s.db.execute("CREATE TRIGGER fail BEFORE INSERT ON history BEGIN SELECT RAISE(ABORT, 'no'); END")
    with pytest.raises(sqlite3.IntegrityError):
        mutate(s)
    assert not s.db.in_transaction
    assert s.list() == before


def test_new_task_queues_behind_another_writers_first_task(tmp_path):
    path = tmp_path / "shared.sqlite"
    first = TaskStore(path)
    second = TaskStore(path)

    def other_writer(sql):
        if sql.startswith("BEGIN"):
            first.add("already running")

    second.db.set_trace_callback(other_writer)
    try:
        added = second.add("later")
        assert second.active().title == "already running"
        assert added.status == "queued"
    finally:
        first.close()
        second.close()
