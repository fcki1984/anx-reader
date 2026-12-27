"""Shared synthetic comic pages and the disposable hosted Windows test library."""

import hashlib
import json
import os
from pathlib import Path
import sqlite3
import struct
import sys
import zipfile
import zlib

TITLE = "CI offline comic"
DATE = "2024-01-03T11:40:00.000"
COLORS = ("de2093", "12bdad", "235edb")


# Same v1 snapshot read by both the frozen and upgraded TopicRecordStore.
TOPIC = {
    "version": 1, "id": "de209300-12bd-4ad0-835e-db0000000000", "time": 1704282000000,
    "question": "CI saved question", "thoughts": "CI saved thoughts",
    "a": {"title": "Source A", "term": "First saved term", "fingerprint": "a" * 32, "anchors": []},
    "b": {"title": "Source B", "term": "Second saved term", "fingerprint": "b" * 32, "anchors": []},
}
TOPIC_PATH = Path("databases/topic_readings") / (TOPIC["id"] + ".json")


def png(color):
    def chunk(name, data):
        return (struct.pack(">I", len(data)) + name + data
                + struct.pack(">I", zlib.crc32(name + data)))

    width, height = 400, 600
    rows = (b"\0" + bytes.fromhex(color) * width) * height
    return (b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows))
            + chunk(b"IEND", b""))


def create(root):
    # The installed 2.0.17 app has already created its real database schema.
    database = root / "databases/app_database.db"
    with sqlite3.connect(database.as_uri() + "?mode=rw", uri=True) as db:
        if db.execute("SELECT COUNT(*) FROM tb_books").fetchone() != (0,):
            raise RuntimeError("Not an empty test library")
        cover = root / "cover/upgrade.png"
        with cover.open("xb") as file:
            file.write(png(COLORS[0]))
        book = root / "file/upgrade.cbz"
        with zipfile.ZipFile(book, "x") as archive:
            for index, color in enumerate(COLORS, 1):
                archive.writestr(f"{index}.png", png(color))
        db.execute("""INSERT INTO tb_books (id,title,cover_path,file_path,last_read_position,
                    reading_percentage,author,is_deleted,description,create_time,update_time,
                    group_id,file_md5) VALUES (1,?,?,?,?,?,'CI',0,'Synthetic',?,?,0,?)""",
                   (TITLE, r"cover\upgrade.png", r"file\upgrade.cbz", "cbz:1:2:3:0",
                    2 / 3, DATE, DATE, hashlib.md5(book.read_bytes()).hexdigest()))
        db.execute("""INSERT INTO tb_notes (id,book_id,content,cfi,chapter,type,color,reader_note,
                    create_time,update_time) VALUES (1,1,'Sample','cbz:1:2:3:0','2','highlight',
                    'ffff00','Offline note',?,?)""", (DATE, DATE))
        db.execute("INSERT INTO tb_reading_time VALUES (1,1,?,147)", (DATE,))

    topic = root / TOPIC_PATH
    topic.parent.mkdir(exist_ok=True)
    with topic.open("x", encoding="utf-8") as file:
        json.dump(TOPIC, file)


def check(root, page):
    if json.loads((root / TOPIC_PATH).read_text(encoding="utf-8")) != TOPIC:
        raise RuntimeError("Changed original saved reading")
    db_path = root / "databases/app_database.db"
    with sqlite3.connect(db_path.as_uri() + "?mode=ro", uri=True) as db:
        rows = db.execute("""SELECT title, last_read_position, reading_percentage,
                        file_md5 FROM tb_books WHERE is_deleted=0""").fetchall()
        book = root / "file/upgrade.cbz"
        digest = hashlib.md5(book.read_bytes()).hexdigest()
        if rows != [(TITLE, f"cbz:1:{page}:3:0", page / 3, digest)]:
            raise RuntimeError(f"Expected original file, title and page {page}")
        if db.execute("""SELECT reader_note FROM tb_notes WHERE book_id=1
                       AND content='Sample'""").fetchall() != [("Offline note",)]:
            raise RuntimeError("Missing or duplicated reader note")
        if db.execute("SELECT sum(reading_time) FROM tb_reading_time WHERE book_id=1").fetchone()[0] < 147:
            raise RuntimeError("Lost previous reading time")
    with zipfile.ZipFile(book) as archive:
        for index, color in enumerate(COLORS, 1):
            if archive.read(f"{index}.png") != png(color):
                raise RuntimeError("Page content changed")
    prefs = json.loads((root / "shared_preferences.json").read_text(encoding="utf-8-sig"))
    if prefs.get("flutter.bookshelfListView") is not True:
        raise RuntimeError("Lost list preference")
    print(f"PASS local comic page {page}, note, reading time, files, saved reading and shelf preference")


if __name__ == "__main__":
    if (sys.platform != "win32" or os.getenv("GITHUB_ACTIONS") != "true"
            or os.getenv("RUNNER_ENVIRONMENT") != "github-hosted"):
        raise RuntimeError("Requires a clean GitHub-hosted Windows runner")
    path = Path(os.environ["APPDATA"]) / "com.anxcye/anx_reader"
    if sys.argv[1] == "create":
        create(path)
    else:
        check(path, int(sys.argv[1]))
