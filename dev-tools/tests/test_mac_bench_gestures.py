import pytest

from remotecoder_tools import mac_bench


@pytest.mark.parametrize(("posted", "moved", "disabled", "answered", "hint"), [
    (0, 0, None, True, None),
    (0, 10460, None, True, None),
    (12576, 126, None, True, None),
    (12576, 11000, None, True, None),
    (12576, 2, "markdownCache", False, True),
    (12576, 0, "markdownCache,responsiveScrolling", False, False),
])
def test_only_unanswered_gestures_are_reported_with_the_scrolling_hint(posted, moved, disabled, answered, hint):
    error = mac_bench.unanswered_gestures({"input": {"postedPixels": posted, "movedPixels": moved}}, disabled)
    if answered:
        assert error is None
    else:
        assert f"posted {posted} px" in error and f"moved {moved} px" in error
        assert ("--disable responsiveScrolling" in error) is hint
