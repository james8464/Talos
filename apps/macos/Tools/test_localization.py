"""Regression tests for catalog validation; no app launch or preference changes."""
import unittest

from localization_check import placeholders, validate


def unit(value, state="translated"):
    return {"stringUnit": {"state": state, "value": value}}


def entry(value):
    return {"localizations": {"fr": unit(value)}}


class LocalizationValidationTests(unittest.TestCase):
    def test_reordered_positional_arguments_are_valid(self):
        self.assertEqual(validate({"%@: %lld": entry("%2$lld : %1$@")})[1], [])

    def test_changed_argument_type_is_rejected(self):
        self.assertIn("placeholder mismatch", validate({"%lld tasks": entry("%@ tâches")})[1][0])

    def test_missing_repeated_argument_is_rejected(self):
        self.assertNotEqual(placeholders("%@ %@"), placeholders("%@"))

    def test_escaped_percent_and_precision(self):
        self.assertEqual(placeholders("%.2f%%"), [(1, "f")])

    def test_verbatim_code_does_not_need_translation(self):
        self.assertEqual(validate({"curl --help": {"shouldTranslate": False}}), (0, []))

    def test_missing_translation_and_review_state_are_reported(self):
        self.assertIn("missing fr", validate({"Hello": {}})[1][0])
        self.assertIn("unreviewed fr", validate({"Hello": {"localizations": {"fr": unit("Bonjour", "new")}}})[1][0])

    def test_every_plural_form_is_checked(self):
        value = {"localizations": {"fr": {"variations": {"plural": {
            "one": unit("%lld tâche"), "other": unit("%@ tâches")
        }}}}}
        self.assertTrue(any("placeholder mismatch" in e for e in validate({"%lld tasks": value})[1]))

    def test_incomplete_plural_is_rejected(self):
        value = {"localizations": {"fr": {"variations": {"plural": {"other": unit("%lld tâches")}}}}}
        self.assertTrue(any("missing plural forms" in e for e in validate({"%lld tasks": value})[1]))


if __name__ == "__main__":
    unittest.main()
