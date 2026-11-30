"""The task slot used to fill at 30; it now holds 50."""
from memcore import notes, store

PANE = "22222222-0000-0000-0000-000000000001"


def put(c, slot, key, value):
    return notes.set_note(c, slot=slot, pane_id=PANE, scope="floatterm", key=key, value=value)


def test_task_slot_holds_fifty():
    assert notes.LIMITS["task"] == 50
    c = store.connect(":memory:")
    for i in range(50):
        put(c, "task", "k%d" % i, "v")
    try:
        put(c, "task", "k50", "v")
        raise AssertionError("over the limit")
    except notes.NoteError as e:
        assert "가득" in str(e)
