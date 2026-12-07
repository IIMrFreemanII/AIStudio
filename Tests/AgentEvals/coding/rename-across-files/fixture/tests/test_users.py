import unittest

from users import get_usr


class UserTests(unittest.TestCase):
    def test_known(self):
        self.assertEqual(get_usr(1), "ada")

    def test_unknown(self):
        self.assertIsNone(get_usr(99))


if __name__ == "__main__":
    unittest.main()
