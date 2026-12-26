import datetime

from remotecoder_tools.app_telemetry_builds import Build, RunSpan
from remotecoder_tools.app_telemetry_moments import moment
from remotecoder_tools.app_telemetry_waits import openings, slowdowns

MONDAY = datetime.datetime(2026, 11, 2, tzinfo=datetime.UTC)


def releases(*swipes: tuple[str, list[float]], networks: tuple[str, ...] = ()
             ) -> tuple[list[RunSpan], list[dict], list[tuple[str, str, float]]]:
    spans, intervals, moments = [], [], []
    for day, (version, gaps) in enumerate(swipes):
        start = MONDAY + datetime.timedelta(days=day)
        end = start + datetime.timedelta(hours=1)
        context = {"network": networks[day] if networks else "wifi"}
        spans.append(RunSpan(version, Build(version, version, None), None, None, start, end))
        intervals.append({"start": start.isoformat(), "end": end.isoformat(), "context": context, "endContext": context})
        moments += [((start + datetime.timedelta(seconds=second + 1)).isoformat(), "drawerSwipe", gap)
                    for second, gap in enumerate(gaps)]
    return spans, intervals, moments


def test_a_release_slower_than_the_one_before_it_is_reported_once_with_its_readings():
    found = slowdowns(*releases(("4.86.0", [16, 17] * 30), ("4.87.0", [16, 17] * 30), ("4.88.0", [17, 25, 26, 37] * 10)))

    assert [(slow.wait, slow.version, slow.earlier_versions, slow.readings) for slow in found] == [
        ("drawerSwipe", "4.88.0", ("4.87.0",), 20)]
    assert (found[0].earlier_median_ms, found[0].median_ms) == (16.5, 25.5)


def test_a_few_slow_readings_or_too_little_use_do_not_report():
    usual = ("4.87.0", [16, 17] * 30)
    assert slowdowns(*releases(usual, ("4.88.0", [16, 17, 17, 80] * 10))) == []
    assert slowdowns(*releases(usual, ("4.88.0", [40] * 19))) == []
    assert slowdowns(*releases(("4.87.0", [16] * 39), ("4.88.0", [40] * 40))) == []


def test_a_barely_used_release_is_compared_with_older_ones_too():
    found = slowdowns(*releases(("4.86.0", [16, 17] * 30), ("4.87.0", [16] * 3), ("4.88.0", [40] * 20)))
    assert [slow.earlier_versions for slow in found] == [("4.87.0", "4.86.0")]


def test_development_builds_and_readings_outside_every_run_are_left_out():
    usual, slow = ("4.87.0", [16, 17] * 30), ("4.88.0", [40] * 20)
    assert [found.earlier_versions for found in slowdowns(*releases(usual, ("0.0.0", [40] * 60), slow))] == [("4.87.0",)]
    spans, intervals, moments = releases(usual, slow)
    assert slowdowns(spans[:1], intervals, moments) == []


def test_a_release_is_compared_only_with_readings_on_the_same_network():
    wifi, cellular = ("4.86.0", [16, 17] * 30), ("4.87.0", [40, 41] * 30)
    assert slowdowns(*releases(wifi, cellular, networks=("wifi", "cellular"))) == []

    found = slowdowns(*releases(wifi, cellular, ("4.88.0", [40] * 20), networks=("wifi", "cellular", "wifi")))
    assert [(slow.version, slow.network, slow.earlier_versions) for slow in found] == [("4.88.0", "wifi", ("4.86.0",))]


def test_a_reading_while_the_network_changed_is_left_out():
    spans, intervals, moments = releases(("4.86.0", [16, 17] * 30), ("4.87.0", [40] * 20))
    intervals[1]["endContext"] = {"network": "cellular"}
    assert slowdowns(spans, intervals, moments) == []


def test_only_the_waits_a_person_notices_are_read_from_the_logs():
    lines = [
        "from=open end=closed dragUs=33061 dragUpdates=4 dragGapUs=16700",
        "from=closed end=open dragUs=48967 dragUpdates=4 dragGapUs=39800",
        "dictation transcribed route=saved audio_ms=3996 stop_to_text_ms=353 characters=75",
        "dictation transcribed route=saved audio_ms=8000 stop_to_text_ms=420 characters=140",
        "dictation transcribed route=saved audio_ms=unknown stop_to_text_ms=420 characters=140",
        "Conversation observation merged source=gateway rows=3",
    ]
    assert [moment(line) for line in lines] == [None, ("drawerSwipe", 39.8), ("dictation", 353.0), ("longDictation", 420.0), None, None]


def test_an_opening_is_read_apart_for_a_chat_to_build_and_one_still_kept():
    def sample(second: int, completed: int, milliseconds: int) -> dict:
        return {"start": f"2026-11-02T10:00:{second:02}.000Z", "end": f"2026-11-02T10:00:{second + 1:02}.000Z",
                "historyOpens": {"completed": completed, "completedSeconds": milliseconds / 1000}}

    chats = ["a", "b", "a", "c", "d", "e", "f", "g", "b"]
    opened = [(f"2026-11-02T10:00:{5 * index:02}.500Z", chat) for index, chat in enumerate(chats)]
    intervals = [sample(5 * index, 1, 90 + index) for index in range(len(chats))]
    crowded, unlogged = sample(50, 2, 60), sample(55, 1, 20)
    before = ("2026-11-02T09:00:00.000Z", "a")

    read = list(openings([*intervals, crowded, {**unlogged, "historyOpens": None}, unlogged], [before, *opened]))

    assert [(wait, milliseconds) for _, wait, milliseconds in read] == [
        ("chatOpen", 90.0), ("chatOpen", 91.0), ("chatReturn", 92.0), ("chatOpen", 93.0), ("chatOpen", 94.0),
        ("chatOpen", 95.0), ("chatOpen", 96.0), ("chatOpen", 97.0), ("chatOpen", 98.0)]
