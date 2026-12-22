import datetime

from remotecoder_tools.app_telemetry_builds import Build, RunSpan
from remotecoder_tools.app_telemetry_moments import moment
from remotecoder_tools.app_telemetry_waits import readings, slowdowns

MONDAY = datetime.datetime(2026, 11, 2, tzinfo=datetime.UTC)


def releases(*swipes: tuple[str, list[float]]) -> tuple[list[RunSpan], list[tuple[str, str, float]]]:
    spans, moments = [], []
    for day, (version, gaps) in enumerate(swipes):
        start = MONDAY + datetime.timedelta(days=day)
        spans.append(RunSpan(version, Build(version, version, None), None, None, start, start + datetime.timedelta(hours=1)))
        moments += [((start + datetime.timedelta(seconds=second + 1)).isoformat(), "drawerSwipe", gap)
                    for second, gap in enumerate(gaps)]
    return spans, moments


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


def test_a_chat_that_was_left_before_its_content_has_no_reading():
    lines = [
        ("2026-11-02T10:00:00.000Z", "transcript presents identity=HOST|thread-a"),
        ("2026-11-02T10:00:00.050Z", "Conversation observation merged source=disk rows=3"),
        ("2026-11-02T10:00:00.900Z", "Conversation observation merged source=gateway rows=3"),
        ("2026-11-02T10:00:02.000Z", "transcript presents identity=HOST|thread-b"),
        ("2026-11-02T10:00:03.000Z", "scenePhase -> background"),
        ("2026-11-02T10:05:00.000Z", "Conversation observation merged source=gateway rows=9"),
        ("2026-11-02T10:06:00.000Z", "from=open end=closed dragUs=33061 dragUpdates=4 dragGapUs=16700"),
        ("2026-11-02T10:06:01.000Z", "from=closed end=open dragUs=48967 dragUpdates=4 dragGapUs=39800"),
        ("2026-11-02T10:06:09.000Z", "dictation transcribed route=saved audio_ms=3996 stop_to_text_ms=353 characters=75"),
    ]
    moments = [(stamp, *found) for stamp, message in lines if (found := moment(message))]

    assert [(wait, milliseconds) for _, wait, milliseconds in readings(moments)] == [
        ("chatOpen", 50.0), ("drawerSwipe", 39.8), ("dictation", 353.0)]
