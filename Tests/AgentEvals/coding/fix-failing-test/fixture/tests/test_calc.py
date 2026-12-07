import unittest

from calc import average, largest, total


class CalcTests(unittest.TestCase):
    def test_total(self):
        self.assertEqual(total([1, 2, 3]), 6)

    def test_average(self):
        self.assertEqual(average([2, 4, 6]), 4)

    def test_average_single(self):
        self.assertEqual(average([5]), 5)

    def test_largest(self):
        self.assertEqual(largest([3, 9, 2]), 9)


if __name__ == "__main__":
    unittest.main()
