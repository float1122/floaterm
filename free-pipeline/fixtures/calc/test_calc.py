import calc


def test_add():
    assert calc.add(2, 3) == 5


def test_sub():
    assert calc.sub(5, 3) == 2


def test_div():
    assert calc.div(10, 2) == 5


def test_div_zero():
    import pytest

    with pytest.raises(ZeroDivisionError):
        calc.div(1, 0)


def test_pow2():
    assert calc.pow2(4) == 16


def test_triple():
    assert calc.triple(4) == 12
