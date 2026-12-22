import re

READING = re.compile(r"from=closed .*\bdragGapUs=(?P<drawerSwipe>\d+)|\bstop_to_text_ms=(?P<dictation>\d+)")
CHAT_SHOWN = "transcript presents identity="
CHAT_FILLED = "Conversation observation merged"
CHAT_LEFT = ("scenePhase ->", "app init")


def moment(message: str) -> tuple[str, float | None] | None:
    if match := READING.search(message):
        if match["drawerSwipe"]:
            return "drawerSwipe", int(match["drawerSwipe"]) / 1000
        return "dictation", float(match["dictation"])
    if message.startswith(CHAT_SHOWN):
        return "chatShown", None
    if message.startswith(CHAT_FILLED):
        return "chatFilled", None
    return ("chatLeft", None) if message.startswith(CHAT_LEFT) else None
