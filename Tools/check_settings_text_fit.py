#!/usr/bin/env python3
"""Checks, on the host and without rendering, that the own tracker's settings pages fit at full size
in every language of the string catalog: notes are set at 60 panel pixels and never shrink, so a
translation that needs more lines than the page has room for fails here instead of being shrunk
below the lens-readable floor on the phone. The wrap arithmetic is PanelTextFit.swift's (a golden
list of cases keeps the two in step: app/Packages/AfterglowPoseSeam/Tests/.../PanelTextFitTests.swift).

  python3 Tools/check_settings_text_fit.py        exit 0 all fit, 1 something overflows
"""
import json
import math
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CATALOG = os.path.join(ROOT, "app/Afterglow/Localizable.xcstrings")
LANGS = ["en", "de", "es", "fr", "it", "ja", "ko", "pt-BR", "zh-Hans"]

LATIN, WIDE, SPACE = 0.58, 1.0, 0.3
FONT, NOTE_WIDTH, PAGE_HEIGHT = 60.0, 1240.0, 1800.0
ROW_CAPACITY_EM = (1330 - 64 - 100) / 60.0   # row width less padding and icon, in em at 60 px


def is_wide(c):
    v = ord(c)
    return (0x1100 <= v <= 0x11FF or 0x2E80 <= v <= 0xA4CF or 0xAC00 <= v <= 0xD7AF or 0xF900 <= v <= 0xFAFF
            or 0xFE30 <= v <= 0xFE4F or 0xFF00 <= v <= 0xFFEF or 0x20000 <= v <= 0x3FFFF)


def lines(text, font=FONT, width=NOTE_WIDTH):
    capacity = width / font
    state = {"lines": 1, "cur": 0.0, "pending": False}

    def place(w):
        gap = SPACE if (state["pending"] and state["cur"] > 0) else 0.0
        state["pending"] = False
        if state["cur"] > 0 and state["cur"] + gap + w > capacity:
            state["lines"] += 1
            state["cur"] = 0.0
            place(w)
            return
        if w > capacity:
            extra = math.ceil(w / capacity) - 1
            state["lines"] += extra
            state["cur"] = w - extra * capacity
        else:
            state["cur"] += gap + w

    word = 0.0
    for c in text:
        if c == "\n" or c == " " or is_wide(c):
            if word > 0:
                place(word)
                word = 0.0
            if c == "\n":
                state["lines"] += 1
                state["cur"] = 0.0
                state["pending"] = False
            elif c == " ":
                state["pending"] = True
            else:
                place(WIDE)
        else:
            word += LATIN
    if word > 0:
        place(word)
    return state["lines"]


def height(n, font=FONT):
    return n * font * 1.25 + 12


def em(text):
    return sum(WIDE if is_wide(c) else SPACE if c == " " else LATIN for c in text)


GOLDEN = [("", 1), ("Hello", 1), ("a b c", 1), ("word " * 12, 2), ("x" * 100, 3), ("line\nbreak", 2), ("日本語" * 10, 2)]


def fill(text):
    return re.sub(r"%(?:\d+\$)?(?:lld|d)", "512", re.sub(r"%(?:\d+\$)?@", "9 MB", text))


def main():
    for text, want in GOLDEN:
        got = lines(text)
        if got != want:
            print(f"golden mismatch {text[:20]!r}: {got} != {want}")
            return 1
    catalog = json.load(open(CATALOG, encoding="utf-8"))["strings"]

    def tr(key, lang):
        if lang == "en":
            return fill(key)
        return fill(catalog[key]["localizations"][lang]["stringUnit"]["value"])

    problems, warnings = [], []
    for lang in LANGS:
        # Tracker page: flow of notes and rows (mirrors SettingsWindow.layoutTracker).
        def note_h(key):
            return height(lines(tr(key, lang))) + 10
        status = "A debug aid: a light and a word for the tracker's health."
        record = "Saves motion data, tracker health and phone model, on this phone only. Nothing is sent unless you send it."
        stops = ["The recording reached its size limit and stopped.", "The recording reached its time limit and stopped.",
                 "The recording stopped because the camera stopped.", "The recording stopped: not enough free space, or a write failed."]
        images = ["Images can only be changed before a recording starts.", "Grayscale and small, but they can show your room and people. Off by default."]
        total = 156 + 104 + note_h(status) + 12 + note_h(record) + 104 + max(note_h(k) for k in stops) + 12 + 104 \
            + max(note_h(k) for k in images) + 12 + 108 + 100
        if total > PAGE_HEIGHT - 20:
            problems.append(f"{lang}: tracker page needs {total:.0f} px of {PAGE_HEIGHT:.0f}")
        # Row labels with their values must fit one line at full size.
        rows = [("Show tracker status", "Off"), ("Record head tracking", "Off"), ("Tap again to confirm", "Off"),
                ("Include camera images", "Off"), ("What is recorded", "›"), ("Recordings", "9 · 512 MB"), ("Next", "1/2")]
        for label, value in rows:
            w = em(tr(label, lang)) + em(tr(value, lang) if value in catalog else value) + (0.4 if value else 0)
            if w > ROW_CAPACITY_EM:
                # Rows (a name and a value on one line) may scale down a little in a long translation, as
                # every row in the app does; the notes above never do. Reported, not failed.
                warnings.append(f"{lang}: row {label!r} needs {w:.1f} em of {ROW_CAPACITY_EM:.1f}: it will scale to {ROW_CAPACITY_EM / w * 60:.0f} px")
        for label in ["Send hand trace to developer", "Own tracker options", "Saved traces"]:
            if em(tr(label, lang)) > ROW_CAPACITY_EM:
                warnings.append(f"{lang}: row {label!r} needs {em(tr(label, lang)):.1f} em of {ROW_CAPACITY_EM:.1f}")
        # Details: every note fits a page alone, and the pages are few.
        details = [
            "This records head tracking, not hands. For hands, use Record hand traces in Settings.",
            "Records: motion sensor data, when each camera frame arrived, the tracker's health and how many features it followed, your phone model, iOS and app version.",
            "Optional and separate: small grayscale camera images. They can show your room and people.",
            "Never recorded: your name, accounts, serial numbers, location, Wi-Fi or network details, audio or colour.",
            "Stored only in this app and left out of backups. The app never uploads anything.",
            "Stops after %lld minutes (%lld with images) or %lld MB. Deleted after %lld days, or when you delete it.",
            "Send shows you what is inside, then the share sheet. You choose where it goes.",
        ]
        budget = PAGE_HEIGHT - 156 - 150
        pages, used = 1, 0.0
        for k in details:
            h = height(lines(tr(k, lang))) + 22
            if h > budget:
                problems.append(f"{lang}: a details note is taller than a page")
            if used + h > budget and used > 0:
                pages += 1
                used = 0.0
            used += h
        if pages > 3:
            problems.append(f"{lang}: details need {pages} pages")
        # A recording's one-line caption must fit the note width in few lines.
        for k in ["Recording now. It can be sent when it ends.", "Ended early. What was saved can still be sent.", "Includes camera images",
                  "Very short. 10 seconds or more helps most."]:
            if lines(tr(k, lang)) > 3:
                problems.append(f"{lang}: {k!r} needs more than 3 lines")
    for w in warnings:
        print("note:", w)
    for p in problems:
        print(p)
    if problems:
        print(f"FAIL: {len(problems)} text-fit problems")
        return 1
    print(f"PASS: tracker pages fit at full size in {len(LANGS)} languages")
    return 0


if __name__ == "__main__":
    sys.exit(main())
