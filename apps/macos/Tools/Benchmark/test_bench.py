import ast
import re
import unittest
from bench import cases, fixture, grade


class BenchTests(unittest.TestCase):
    def test_every_reference_and_negative_control(self):
        tasks = list(cases())
        self.assertEqual(len(tasks), 100)
        self.assertEqual(len({t[1] for t in tasks}), 100)
        for case in tasks:
            kind, name, _, _, before, answer = case
            with self.subTest(name=name):
                files, prompt = fixture(case)
                self.assertIn("service.py", prompt)
                for source in files.values():
                    ast.parse(source)
                if kind == "trace":
                    answer = re.sub(r"\bk\b", before, answer)
                    self.assertEqual(len(files), 122)
                self.assertEqual(grade(case, answer), "passed")
                self.assertNotEqual(grade(case, before), "passed")
                self.assertNotEqual(grade(case, "None"), "passed")

    def test_no_execution_or_output_extraction(self):
        case = list(cases())[1]
        for text in ("import os", "2**999999999", "1/0", "open('x')", "return max(0, gross - discount)",
                     "max(0, gross - discount) if True else open('x')", "a" * 99999, "().real", "[1]*99999999"):
            self.assertEqual(grade(case, text), "invalid")

    def test_alternative_solution(self):
        case = list(cases())[0]
        self.assertEqual(grade(case, "-(-items // per_page)"), "passed")
