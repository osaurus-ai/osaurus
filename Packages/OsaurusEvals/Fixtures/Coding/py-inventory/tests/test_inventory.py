import contextlib
import io
import os
import tempfile
import unittest

from inventory.cli import main


class InventoryTests(unittest.TestCase):
    def setUp(self):
        handle, self.path = tempfile.mkstemp(suffix=".json")
        os.close(handle)
        os.unlink(self.path)

    def tearDown(self):
        if os.path.exists(self.path):
            os.unlink(self.path)

    def run_cli(self, *args):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(main(["--file", self.path, *args]), 0)
        return out.getvalue()

    def test_add_then_list(self):
        self.run_cli("add", "hammer", "2")
        self.assertIn("hammer\t2", self.run_cli("list"))

    def test_quantity_defaults_to_one(self):
        self.run_cli("add", "tape")
        self.assertIn("tape\t1", self.run_cli("list"))

    def test_adding_again_adds_to_the_quantity(self):
        self.run_cli("add", "nails", "50")
        self.run_cli("add", "nails", "25")
        listing = self.run_cli("list")
        self.assertIn("nails\t75", listing)
        self.assertEqual(listing.count("nails"), 1)

    def test_list_is_sorted_by_name(self):
        self.run_cli("add", "saw")
        self.run_cli("add", "drill")
        names = [line.split("\t")[0] for line in self.run_cli("list").splitlines()]
        self.assertEqual(names, ["drill", "saw"])

    def test_empty_inventory_lists_nothing(self):
        self.assertEqual(self.run_cli("list"), "")


if __name__ == "__main__":
    unittest.main()
