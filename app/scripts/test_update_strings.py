"""The new-version notice in all 36 languages (UPD-01, UPD-02, AC17): nothing missing, untranslated or misnamed.

That the texts fit their strips and Settings is measured in BisonUIViewTests/WindowFitTests.swift.

Run: python3 -m unittest discover -s scripts -p "test_*.py"
"""

import json
import re
import unittest
from itertools import count
from pathlib import Path

APP = Path(__file__).resolve().parent.parent
TEXTS = {path.stem: json.loads(path.read_text(encoding="utf-8"))["updates"]
         for path in sorted((APP / "Localizations").glob("*.json"))}
ENGLISH = TEXTS["en"]
# Every translated text: its language, its key, the English and the text itself.
TRANSLATIONS = [(language, key, ENGLISH[key], text) for language, texts in TEXTS.items() if language != "en"
                for key, text in texts.items() if key in ENGLISH]
# The person agrees to contact these, so they are named as they name themselves.
NAMES = {"Tallhorn", "tallhorn.app", "Cloudflare", "GitHub", "macOS"}
ANY_NAME = re.compile(r"(?i)tallhorn(?:\.app)?|cloudflare|github|macos")
PLACEHOLDER = re.compile(r"%(?:(\d)\$)?@")


def shown(text: str, *arguments: str) -> str:
    """The text with its arguments in place, as Foundation puts them there."""
    place = count(1)
    return PLACEHOLDER.sub(lambda match: arguments[int(match[1] or next(place)) - 1], text)


class UpdateStrings(unittest.TestCase):
    def test_every_language_has_every_text_and_no_other(self):
        self.assertEqual(len(TEXTS), 36)
        self.assertGreaterEqual(len(ENGLISH), 17)
        for language, texts in TEXTS.items():
            with self.subTest(language=language):
                self.assertEqual(sorted(texts), sorted(ENGLISH))
                self.assertEqual([key for key, text in texts.items() if not text.strip()], [])

    def test_the_names_stay_as_written(self):
        self.assertEqual({name for text in ENGLISH.values() for name in ANY_NAME.findall(text)}, NAMES)
        for language, key, english, text in TRANSLATIONS:
            with self.subTest(language=language, key=key):
                named = set(ANY_NAME.findall(text))
                self.assertLessEqual(set(ANY_NAME.findall(english)), named, text)
                self.assertLessEqual(named, NAMES, text)  # no "Github" or "MacOS" either

    def test_the_numbers_are_placed_as_text(self):
        """A `%lld` would write a version in a language's own digits, and the app passes text."""
        for language, key, english, text in TRANSLATIONS:
            with self.subTest(language=language, key=key):
                self.assertNotIn("%", PLACEHOLDER.sub("", text))
                self.assertEqual(len(PLACEHOLDER.findall(text)), english.count("%@"), text)
                positions = [int(number) for number in PLACEHOLDER.findall(text) if number]
                if positions:
                    self.assertEqual(sorted(positions), list(range(1, english.count("%@") + 1)), text)

    def test_each_number_is_next_to_its_name(self):
        """Swapped, the strip would say that Tallhorn 28.0 needs macOS 2.0.0."""
        for language, texts in TEXTS.items():
            with self.subTest(language=language):
                text = shown(texts["needsNewerSystem"], "2.0.0", "28.0")
                self.assertRegex(text, r"macOS\s?28\.0(?!\.)")
                self.assertIn("2.0.0", text)

    def test_a_number_stays_right_of_its_name_in_right_to_left_text(self):
        """Foundation isolates each inserted number, so in Arabic and Hebrew "macOS 28.0" would show as "28.0 macOS".
        A left-to-right mark after the number keeps the two together."""
        for language in ("ar", "he"):
            for key, text in TEXTS[language].items():
                with self.subTest(language=language, key=key):
                    self.assertNotRegex(text, r"[A-Za-z] %(\d\$)?@(?!\u200e)")
        self.assertIn("macOS %@\u200e", TEXTS["ar"]["needsNewerSystem"])
        self.assertIn("macOS %@\u200e", TEXTS["he"]["needsNewerSystem"])

    def test_an_ellipsis_is_where_english_has_one(self):
        for language, key, english, text in TRANSLATIONS:
            with self.subTest(language=language, key=key):
                self.assertEqual(text.endswith("…"), english.endswith("…"), text)
                self.assertEqual(text.count("…"), english.count("…"), text)
                self.assertNotIn("...", text)

    def test_the_two_buttons_of_a_strip_say_different_things(self):
        for language, texts in TEXTS.items():
            for one, other in (("dontCheck", "checkDaily"), ("later", "download")):
                with self.subTest(language=language, buttons=(one, other)):
                    self.assertNotEqual(texts[one].strip().casefold(), texts[other].strip().casefold())

    def test_no_sentence_is_left_in_english(self):
        """A short text may be the same ("Updates", "Download…"); one of three words or more may not."""
        sentences = {key for key, text in ENGLISH.items() if len(text.split()) > 2}
        self.assertLessEqual({"question", "dailyCheckExplanation", "dailyCheckSwitch", "availableMessage"}, sentences)
        for language, key, english, text in TRANSLATIONS:
            if key in sentences:
                with self.subTest(language=language, key=key):
                    for sentence in re.split(r"(?<=\.) ", english):  # nor is one of two
                        self.assertNotIn(sentence, text)


if __name__ == "__main__":
    unittest.main()
