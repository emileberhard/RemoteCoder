import re

READING = re.compile(r"from=closed .*\bdragGapUs=(?P<drawerSwipe>\d+)|\baudio_ms=(?P<audio>\d+) stop_to_text_ms=(?P<dictation>\d+)")
LONG_DICTATION_MS = 8000

OPENED_CHAT = re.compile(r"Conversation opening thread=(\S+) ")


def moment(message: str) -> tuple[str, float] | None:
    if not (match := READING.search(message)):
        return None
    if match["drawerSwipe"]:
        return "drawerSwipe", int(match["drawerSwipe"]) / 1000
    return "longDictation" if int(match["audio"]) >= LONG_DICTATION_MS else "dictation", float(match["dictation"])


def opened_chat(message: str) -> str | None:
    return match[1] if (match := OPENED_CHAT.match(message)) else None
