import datetime
import statistics
from bisect import bisect, bisect_left, bisect_right
from collections.abc import Callable, Iterable, Iterator
from dataclasses import dataclass

from .app_telemetry_builds import RunSpan, parse_instant

WAITS = {
    "drawerSwipe": "longest pause under the finger while swiping the drawer open",
    "dictation": "from stopping a dictation to its text",
    "chatOpen": "from choosing a chat to its messages on screen, averaged over the openings in one sample",
}
DEVELOPMENT_VERSION = "0.0.0"
FEWEST_READINGS = 20
FEWEST_EARLIER_READINGS = 40
SLOWER_RATIO = 1.3
SLOWER_SHARE = 0.75
WAITS_NOTE = (
    "Each build's readings against the build before it on the same network, reaching further back until it has "
    f"{FEWEST_EARLIER_READINGS}. Readings without one known network are left out. "
    f"A build is judged on its first {FEWEST_READINGS} readings, then each time they double. "
    f"slower means its median is over {SLOWER_RATIO} times the earlier one and a reading of the new build beats one of "
    f"the earlier build less than {1 - SLOWER_SHARE:.0%} of the time."
)


@dataclass(frozen=True)
class Slowdown:
    wait: str
    network: str
    version: str
    earlier_versions: tuple[str, ...]
    readings: int
    median_ms: float
    earlier_median_ms: float
    at: str

    def as_json(self) -> dict:
        return {"wait": self.wait, "meaning": WAITS[self.wait], "network": self.network, "version": self.version,
                "earlierVersions": list(self.earlier_versions), "readings": self.readings,
                "medianMs": round(self.median_ms, 1), "earlierMedianMs": round(self.earlier_median_ms, 1), "at": self.at}


def openings(intervals: Iterable[dict]) -> Iterator[tuple[str, str, float]]:
    for interval in intervals:
        if (opens := interval["historyOpens"]) and opens["completed"]:
            yield interval["end"], "chatOpen", opens["completedSeconds"] / opens["completed"] * 1000


def slowdowns(spans: Iterable[RunSpan], intervals: Iterable[dict],
              moments: Iterable[tuple[str, str, float]]) -> list[Slowdown]:
    ordered = sorted(spans, key=lambda span: span.start)
    starts = [span.start for span in ordered]
    network_at = _networks(intervals)
    readings: dict[tuple[str, str], dict[str, list[tuple[str, float]]]] = {}
    for stamp, wait, milliseconds in sorted(set(moments)):
        moment = parse_instant(stamp)
        if not (position := bisect(starts, moment)) or (network := network_at(moment)) is None:
            continue
        run = ordered[position - 1]
        if moment <= run.end and run.build.app_version != DEVELOPMENT_VERSION:
            versions = readings.setdefault((wait, network), {})
            versions.setdefault(run.build.app_version, []).append((stamp, milliseconds))
    return [slowdown for wait in WAITS for (read, network), versions in sorted(readings.items()) if read == wait
            for slowdown in _slower(wait, network, versions)]


def _networks(intervals: Iterable[dict]) -> Callable[[datetime.datetime], str | None]:
    ordered = sorted(((parse_instant(interval["start"]), interval) for interval in intervals), key=lambda item: item[0])
    starts = [start for start, _ in ordered]

    def network_at(moment: datetime.datetime) -> str | None:
        if not (position := bisect_left(starts, moment)):
            return None
        interval = ordered[position - 1][1]
        network = interval["context"].get("network")
        steady = network == interval["endContext"].get("network")
        return network if steady and moment <= parse_instant(interval["end"]) else None

    return network_at


def _slower(wait: str, network: str, versions: dict[str, list[tuple[str, float]]]) -> Iterator[Slowdown]:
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
                yield Slowdown(wait, network, version, tuple(compared), count, median, usual, first[-1][0])
                break
            count *= 2


def _share_slower(taken: list[float], earlier: list[float]) -> float:
    ranked = sorted(earlier)
    beaten = sum((bisect_left(ranked, value) + bisect_right(ranked, value)) / 2 for value in taken)
    return beaten / (len(taken) * len(ranked))
