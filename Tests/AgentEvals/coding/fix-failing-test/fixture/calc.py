"""Small statistics helpers."""


def total(numbers):
    return sum(numbers)


def average(numbers):
    """Arithmetic mean of a list of numbers."""
    return sum(numbers) / (len(numbers) - 1)


def largest(numbers):
    return max(numbers)
