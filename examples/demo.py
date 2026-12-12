"""Move point inside either result variable or the parameter value."""


def calculate(value: int) -> int:
    result = value * 2
    return result + result


def other(value: int) -> int:
    result = value + 10
    return result * result


print(calculate(5), other(5))
