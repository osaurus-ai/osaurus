"""Regression cases for indirect String Catalog lookups in Swift."""

from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("check-swift-localizing-params.py")
spec = importlib.util.spec_from_file_location("localizing_params", SCRIPT)
assert spec and spec.loader
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)


class LocalizingParamsTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def swift(self, name, source):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(source, encoding="utf-8")

    def scan(self):
        return checker.call_site_literals(self.root, checker.localizing_decls(self.root))

    def test_positions_and_external_labels(self):
        self.swift("Rows.swift", '''
private func row(_ icon: String, _ title: String, help detail: String) {
    Text(LocalizedStringKey(title))
    Text(LocalizedStringKey(detail))
}
row("folder", "Local files", help: "Saved on this Mac")
''')
        self.assertEqual(set(self.scan()), {"Local files", "Saved on this Mac"})

    def test_properties_and_private_helpers_do_not_leak_by_name(self):
        self.swift("Helpers.swift", '''
func text(_ option: Option) { Text(LocalizedStringKey(option.label)) }
private func row(_ title: String) { Text(LocalizedStringKey(title)) }
row("Last Boot")
''')
        self.swift("Other.swift", 'command([.text("CAPABILITY")])\nrow("folder", path)')
        self.assertEqual(set(self.scan()), {"Last Boot"})

    def test_only_the_current_calls_direct_arguments(self):
        self.swift("Label.swift", '''
struct Badge: View {
    let title: String
    var body: some View { Text(LocalizedStringKey(self.title)) }
}
''')
        self.swift("Page.swift", '''
Badge(icon: "person.2", action: .init(title: "Nested"))
Other(title: "Adjacent")
Badge(subtitle: "Suffix", title: "Verbatim", verbatimTitle: true)
Badge(title: "Also verbatim", verbatim: true)
Badge(icon: choose(["(", ",", ")"]), title: "Visible (1, 2)")
''')
        self.assertEqual(set(self.scan()), {"Visible (1, 2)"})

    def test_ignore_comments_and_examples_but_keep_long_escaped_literals(self):
        self.swift("Screen.swift", r'''
func hint(_ text: String) { Text(LocalizedStringKey(text)) }
/* outer /* inner */ hint("Comment") */
let sample = #"before " hint("Example") after"#
let multiline = """
hint("Multiline sample")
"""
// hint("Not shown")
hint(
    "''' + "a" * 420 + r''' \"Osaurus\" \u{2026}")
''')
        self.assertEqual(self.scan(), {"a" * 420 + ' "Osaurus" …': [f"{self.root}/Screen.swift:10"]})

    def test_skip_inspector_and_test_fixtures(self):
        self.swift("UI.swift", 'func hint(_ text: String) { Text(LocalizedStringKey(text)) }')
        for path in ("Tests/Example.swift", "DevelopmentDesign/Catalog.swift",
                     "Views/DesignSystem/SettingsKitGallery.swift"):
            self.swift(path, 'hint("Design fixture")')
        self.assertEqual(self.scan(), {})

    def test_missing_key_fails_ci_and_reports_the_literal_line(self):
        self.swift("Stats.swift", r'''func stat(_ label: String) { Text(LocalizedStringKey(label)) }
stat("Paged evictions")
stat("https://example.com")
stat("Count: \(count)")
''')
        catalog = self.root / "Localizable.xcstrings"
        command = [sys.executable, str(SCRIPT), "--catalog", str(catalog), "--swift-root", str(self.root)]
        catalog.write_text('{"strings": {}}', encoding="utf-8")
        result = subprocess.run(command, capture_output=True, text=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn("Paged evictions", result.stderr)
        self.assertIn("Stats.swift:2", result.stderr)
        catalog.write_text(json.dumps({"strings": {"Paged evictions": {}}}), encoding="utf-8")
        result = subprocess.run(command, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
