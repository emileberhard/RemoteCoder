import re

READING = re.compile(r"from=closed .*\bdragGapUs=(?P<drawerSwipe>\d+)|\bstop_to_text_ms=(?P<dictation>\d+)")


def moment(message: str) -> tuple[str, float] | None:
    if not (match := READING.search(message)):
        return None
    if match["drawerSwipe"]:
        return "drawerSwipe", int(match["drawerSwipe"]) / 1000
    return "dictation", float(match["dictation"])
