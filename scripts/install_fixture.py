"""Shared synthetic comic pages and the disposable Windows installation library."""

import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import struct
import sys
import time
import xml.etree.ElementTree as ET
import zipfile
import zlib

TITLE = "CI offline comic"
DATE = "2024-01-03T11:40:00.000"
COLORS = ("de2093", "12bdad", "235edb")


def reader_fault(xml, pid):
    fields = {e.get("Name"): e.text or "" for e in ET.fromstring(xml).findall("./{*}EventData/{*}Data")}
    if fields.get("AppName", "").lower() != "anx_reader.exe":
        return None
    process_id = fields.get("ProcessId", "")
    if not re.fullmatch(r"(?:0[xX][\da-fA-F]+|[0-9]+)", process_id):
        return None
    if int(process_id, 16 if process_id.lower().startswith("0x") else 10) != pid:
        return None
    # Never include paths, event text, dump contents or unrelated processes.
    safe = [f"{key}={fields[key]}" for key in
            ("AppVersion", "ModuleName", "ModuleVersion", "ExceptionCode", "FaultingOffset")
            if re.fullmatch(r"[a-zA-Z0-9._-]{1,120}", fields.get(key, ""))]
    return "Reader Application Error 1000 " + " ".join(safe)


def report_reader_fault(pid):
    """Best-effort diagnostics. The original process failure remains fatal."""
    try:
        import win32evtlog as events
        query = ("*[System[Provider[@Name='Application Error'] and EventID=1000 "
                 "and TimeCreated[timediff(@SystemTime) <= 120000]]]")
        for _ in range(8):
            handle = events.EvtQuery("Application", events.EvtQueryChannelPath |
                                     events.EvtQueryReverseDirection, query)
            for event in events.EvtNext(handle, 32):
                summary = reader_fault(events.EvtRender(event, events.EvtRenderEventXml), pid)
                if summary:
                    print(summary, flush=True)
                    return
            time.sleep(1)
        print("No matching reader Application Error 1000 within 8 seconds", flush=True)
    except Exception as error:
        print(f"Reader event unavailable ({type(error).__name__})", flush=True)


def check_integrity(db, root):
    if db.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
        raise RuntimeError("Damaged test database")
    prefs = json.loads((root / "shared_preferences.json").read_text(encoding="utf-8-sig"))
    if prefs.get("flutter.bookshelfListView") is not True:
        raise RuntimeError("Lost list preference")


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
    # The newly installed candidate must have created its own empty schema.
    database = root / "databases/app_database.db"
    with sqlite3.connect(database.as_uri() + "?mode=rw", uri=True) as db:
        check_integrity(db, root)
        for table in ("tb_books", "tb_notes", "tb_reading_time"):
            if db.execute(f"SELECT 1 FROM {table} LIMIT 1").fetchone() is not None:
                raise RuntimeError(f"New library already contains data in {table}")
        cover = root / "cover/local-comic.png"
        with cover.open("xb") as file:
            file.write(png(COLORS[0]))
        book = root / "file/local-comic.cbz"
        with zipfile.ZipFile(book, "x") as archive:
            for index, color in enumerate(COLORS, 1):
                archive.writestr(f"{index}.png", png(color))
        db.execute("""INSERT INTO tb_books (id,title,cover_path,file_path,last_read_position,
                    reading_percentage,author,is_deleted,description,create_time,update_time,
                    group_id,file_md5) VALUES (1,?,?,?,?,?,'CI',0,'Synthetic',?,?,0,?)""",
                   (TITLE, "cover/local-comic.png", "file/local-comic.cbz", "cbz:1:2:3:0",
                    2 / 3, DATE, DATE, hashlib.md5(book.read_bytes()).hexdigest()))
        db.execute("""INSERT INTO tb_notes (id,book_id,content,cfi,chapter,type,color,reader_note,
                    create_time,update_time) VALUES (1,1,'Sample','cbz:1:2:3:0','2','highlight',
                    'ffff00','Offline note',?,?)""", (DATE, DATE))
        db.execute("INSERT INTO tb_reading_time VALUES (1,1,?,147)", (DATE,))


def check(root, page):
    db_path = root / "databases/app_database.db"
    with sqlite3.connect(db_path.as_uri() + "?mode=ro", uri=True) as db:
        check_integrity(db, root)
        rows = db.execute("""SELECT title, last_read_position, reading_percentage,
                        file_md5 FROM tb_books WHERE is_deleted=0""").fetchall()
        book = root / "file/local-comic.cbz"
        digest = hashlib.md5(book.read_bytes()).hexdigest()
        if len(rows) != 1:
            raise RuntimeError(f"Expected one synthetic comic, got {len(rows)}")
        title, location, percent, stored_digest = rows[0]
        if title != TITLE or stored_digest != digest:
            raise RuntimeError(f"Wrong comic identity (title match {title == TITLE}, file match {stored_digest == digest})")
        if location != f"cbz:1:{page}:3:0" or percent != page / 3:
            match = re.fullmatch(r"cbz:1:(\d+):3:0", location or "")
            actual = match[1] if match else "invalid locator"
            raise RuntimeError(f"Expected page {page}, found {actual}, percentage match {percent == page / 3}")
        if db.execute("""SELECT reader_note FROM tb_notes WHERE book_id=1
                       AND content='Sample'""").fetchall() != [("Offline note",)]:
            raise RuntimeError("Missing or duplicated reader note")
        if db.execute("SELECT sum(reading_time) FROM tb_reading_time WHERE book_id=1").fetchone()[0] < 147:
            raise RuntimeError("Lost previous reading time")
    if (root / "cover/local-comic.png").read_bytes() != png(COLORS[0]):
        raise RuntimeError("Changed original comic cover")
    with zipfile.ZipFile(book) as archive:
        for index, color in enumerate(COLORS, 1):
            if archive.read(f"{index}.png") != png(color):
                raise RuntimeError("Page content changed")
    print(f"PASS local comic page {page}, note, reading time, files and shelf preference")


if __name__ == "__main__":
    if (sys.platform != "win32" or os.getenv("GITHUB_ACTIONS") != "true"
            or os.getenv("RUNNER_ENVIRONMENT") != "github-hosted"):
        raise RuntimeError("Requires a clean GitHub-hosted Windows runner")
    path = Path(os.environ["APPDATA"]) / "com.anxcye/anx_reader"
    if sys.argv[1] == "fault":
        report_reader_fault(int(sys.argv[2]))
    elif sys.argv[1] == "create":
        create(path)
    else:
        check(path, int(sys.argv[1]))
