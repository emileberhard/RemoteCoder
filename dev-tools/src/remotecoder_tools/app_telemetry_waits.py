import statistics
from bisect import bisect, bisect_left, bisect_right
from collections.abc import Iterable, Iterator
from dataclasses import dataclass

from .app_telemetry_builds import RunSpan, parse_instant

WAITS = {
    "drawerSwipe": "longest pause under the finger while swiping the drawer open",
    "dictation": "from stopping a dictation to its text",
    "chatOpen": "from showing a chat to its content",
}
FEWEST_READINGS = 20
FEWEST_EARLIER_READINGS = 40
SLOWER_RATIO = 1.3
SLOWER_SHARE = 0.75
WAITS_NOTE = (
    "Each build's readings against the build before it, reaching further back until it has "
    f"{FEWEST_EARLIER_READINGS}. A build is judged on its first {FEWEST_READINGS} readings, then each time they double. "
    f"slower means its median is over {SLOWER_RATIO} times the earlier one and a reading of the new build beats one of "
    f"the earlier build less than {1 - SLOWER_SHARE:.0%} of the time."
)


@dataclass(frozen=True)
class Slowdown:
    wait: str
    version: str
    earlier_versions: tuple[str, ...]
    readings: int
    median_ms: float
    earlier_median_ms: float
    at: str

    def as_json(self) -> dict:
        return {"wait": self.wait, "meaning": WAITS[self.wait], "version": self.version,
                "earlierVersions": list(self.earlier_versions), "readings": self.readings,
                "medianMs": round(self.median_ms, 1), "earlierMedianMs": round(self.earlier_median_ms, 1), "at": self.at}


def readings(moments: Iterable[tuple[str, str, float | None]]) -> Iterator[tuple[str, str, float]]:
    shown = None
    for stamp, name, milliseconds in sorted(set(map(tuple, moments)), key=lambda moment: moment[0]):
        if milliseconds is not None:
            yield stamp, name, milliseconds
        elif name == "chatShown":
            shown = stamp
        else:
            if name == "chatFilled" and shown is not None:
                yield shown, "chatOpen", (parse_instant(stamp) - parse_instant(shown)).total_seconds() * 1000
            shown = None


def slowdowns(spans: Iterable[RunSpan], moments: Iterable[tuple[str, str, float | None]]) -> list[Slowdown]:
    ordered = sorted(spans, key=lambda span: span.start)
    starts = [span.start for span in ordered]
    by_wait: dict[str, dict[str, list[tuple[str, float]]]] = {wait: {} for wait in WAITS}
    for stamp, wait, milliseconds in readings(moments):
        if position := bisect(starts, parse_instant(stamp)):
            version = ordered[position - 1].build.app_version
            by_wait[wait].setdefault(version, []).append((stamp, milliseconds))
    return [slowdown for wait, versions in by_wait.items() for slowdown in _slower(wait, versions)]


def _slower(wait: str, versions: dict[str, list[tuple[str, float]]]) -> Iterator[Slowdown]:
    released = list(versions)
    for index, version in enumerate(released):
        earlier: list[float] = []
        compared: list[str] = []
        for previous in reversed(released[:index]):
            if len(earlier) >= FEWEST_EARLIER_READINGS:
                break
            earlier += [milliseconds for _, milliseconds in versions[previous]]
            compared.append(previous)
        if len(earlier) < FEWEST_EARLIER_READINGS:
            continue
        count = FEWEST_READINGS
        while count <= len(versions[version]):
            first = versions[version][:count]
            taken = [milliseconds for _, milliseconds in first]
            median, usual = statistics.median(taken), statistics.median(earlier)
            if median > usual * SLOWER_RATIO and _share_slower(taken, earlier) > SLOWER_SHARE:
                yield Slowdown(wait, version, tuple(compared), count, median, usual, first[-1][0])
                break
            count *= 2


def _share_slower(taken: list[float], earlier: list[float]) -> float:
    ranked = sorted(earlier)
    beaten = sum((bisect_left(ranked, value) + bisect_right(ranked, value)) / 2 for value in taken)
    return beaten / (len(taken) * len(ranked))
