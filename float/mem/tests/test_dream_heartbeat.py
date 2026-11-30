"""Routine rows the dream may drop (rule D), widened to the controller's idle / monitor-rearm / nothing-new rows
(those were kept forever and packets came back 「all kept」). A row is routine only when every
sentence is one of these forms; quoted words, message numbers, 「」, URLs, decisions and commits never match."""
import pytest

from memcore import dream_check

ROUTINE = [
    "[컨트롤러] 앱A 패널이 10분째 쉬고 있어.",
    "[컨트롤러] 메일 창이 21분째 쉬고 있는데, 새로 들어온 건 없었어.",
    "[컨트롤러] 감시가 30분 만료로 꺼져서 다시 켰어.",
    "[컨트롤러] 30분이 지나 꺼진 감시 3개를 다시 켰어. 꺼져 있던 동안 새로 들어온 알림은 없었어.",
    "[컨트롤러] 컨트롤러 감시를 다시 켰어. 직전 30분 동안 새로 들어온 건 없었어.",           # live #38588
    "[컨트롤러] 컨트롤러 감시를 다시 켰어. 직전 30분은 들어온 이벤트 없이 끝났어.",           # live #38575
    "[컨트롤러] 감시가 30분 만료로 꺼져서 다시 켰어. 지난 30분 동안 들어온 이벤트는 없었어.",
    "[컨트롤러] 알림 감시를 다시 켰어. 지난 30분 동안 텔레그램이나 알림은 하나도 안 들어왔어.",  # live #29961
    "[controller] The appa pane has been idle for 10 minutes.",
    "[controller] Re-armed the controller monitor after the 30-minute timeout. No new events came in.",
]

NOT_ROUTINE = [
    # live #38659 shape: rearm + the list of what is still awaited
    "[컨트롤러] 감시가 30분 만료로 꺼져서 다시 켰어. 지난 30분 동안 들어온 이벤트는 없었어.\n\n"
    "지금 기다리는 건 이거야.\n- **메일:** 11:00 IR 2차 발송 결과",
    "[컨트롤러] 메일 창이 21분째 쉬고 있는데 할 일이 3개 남아 있어.",
    "[컨트롤러] 앱A 패널이 10분째 쉬고 있어. 오너 답을 기다려.",
    "[컨트롤러] 감시를 다시 켰어. 새로 들어온 건 없었어. tg 12003 지시대로 반려했어.",
    "[컨트롤러] 감시를 다시 켰어. 들어온 건 「샘플정원」 신청 하나야.",
    "[컨트롤러] 감시를 다시 켰어. 새로 들어온 알림은 없었어. 커밋 9761a55 배포는 끝났어.",
    "[컨트롤러] 감시를 다시 켰어. https://example.com 는 정상이야.",
    "[controller] The appa pane has been idle for 10 minutes, so I deployed 3f2a9c1.",
    "[controller] Re-armed the monitor. No new events. Decided to ship the build tonight.",
    "[컨트롤러] 지난 30분 사이 들어온 건 4건이고, 전부 위에서 이미 말한 거야.",
    "[컨트롤러] 감시를 다시 켰어. 지난 30분 동안 하나도 안 들어왔는데 결제 서버가 503이야.",
]


@pytest.mark.parametrize("text", ROUTINE)
def test_controller_idle_rearm_nothing_new_rows_are_routine(text):
    assert dream_check.is_heartbeat(text) is True


@pytest.mark.parametrize("text", NOT_ROUTINE)
def test_rows_with_anything_else_are_not_routine(text):
    assert dream_check.is_heartbeat(text) is False
