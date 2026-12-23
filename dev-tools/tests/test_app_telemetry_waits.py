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
        "Conversation observation merged source=gateway rows=3",
    ]
    assert [moment(line) for line in lines] == [None, ("drawerSwipe", 39.8), ("dictation", 353.0), None]


def test_a_sample_gives_one_reading_for_the_chats_opened_in_it():
    intervals = [
        {"end": "2026-11-02T10:00:15.000Z", "historyOpens": {"completed": 2, "completedSeconds": 0.09}},
        {"end": "2026-11-02T10:00:30.000Z", "historyOpens": {"completed": 0, "completedSeconds": 0.0}},
        {"end": "2026-11-02T10:00:45.000Z", "historyOpens": None},
    ]
    assert list(openings(intervals)) == [("2026-11-02T10:00:15.000Z", "chatOpen", 45.0)]
