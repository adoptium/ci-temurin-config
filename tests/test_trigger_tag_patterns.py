#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Tests for the gaTagPattern / buildTagPattern values in trigger_config.json.

Each version's patterns must match ONLY that exact major version. For a
version such as jdk32:
    GA    : jdk-32-ga, jdk-32.0.1.1-ga
    build : jdk-32+12_adopt, jdk-32.0.1.1+24_adopt, jdk-32.0.1.0.2+1_adopt
and must NOT match other majors (jdk-320..., jdk-321.0..., jdk-3...),
prefixed/suffixed tags, or tags of the wrong kind.

Patterns are evaluated with `grep -E`, the same engine the trigger scripts in
ci-adoptium-pipelines (detect-ga-tag.sh, detect-build-tag-for-github-release.sh)
use. The scripts apply the pattern to the bare tag name.

Run from the repo root:  python3 -m unittest discover tests
"""

import json
import re
import subprocess
import unittest
from pathlib import Path

CONFIG_PATH = Path(__file__).resolve().parents[1] / "trigger_config.json"


def grep_matches(pattern, tag):
    """True if `grep -E pattern` matches the tag."""
    result = subprocess.run(
        ["grep", "-E", "--", pattern],
        input=tag + "\n",
        capture_output=True,
        text=True,
    )
    return result.returncode == 0


def load_entries():
    """Yield (trigger_type, version_entry) for every versions[] entry."""
    with open(CONFIG_PATH) as f:
        triggers = json.load(f)["triggers"]
    for trigger in triggers:
        for entry in trigger.get("versions", []):
            yield trigger["type"], entry


def major(version):
    return int(re.search(r"(\d+)", version).group(1))


def ga_cases(num):
    """(should_match, should_not_match) GA tags for a jdk9+ major version."""
    return (
        [f"jdk-{num}-ga", f"jdk-{num}.0.1-ga", f"jdk-{num}.0.1.1-ga",
         f"jdk-{num}.0.1.0.2-ga"],
        [f"jdk-{num}0-ga", f"jdk-{num}1.0-ga", f"jdk-{num}0.0.1-ga",
         f"jdk-{num // 10}-ga" if num >= 10 else f"jdk-{num}0-ga",
         f"jdk-{num + 1}-ga", f"jdk-{num + 1}.0.1-ga",
         f"xjdk-{num}-ga", f"jdk-{num}.0.1.1-ga-x", f"jdk-{num}.-ga",
         f"jdk-{num}+12", f"jdk-{num}.0.1.1+24_adopt"],
    )


def build_cases(num):
    """(should_match, should_not_match) build tags for a jdk9+ major version."""
    return (
        [f"jdk-{num}+12_adopt", f"jdk-{num}.0.1.1+24_adopt",
         f"jdk-{num}.0.1.0.2+1_adopt"],     # extended version
        [f"jdk-{num}0+1_adopt", f"jdk-{num}1.0+1_adopt",
         f"jdk-{num}0.0.1+1_adopt",
         f"jdk-{num // 10}+1_adopt" if num >= 10 else f"jdk-{num}0+1_adopt",
         f"jdk-{num + 1}+1_adopt", f"jdk-{num + 1}.0.1+1_adopt",
         f"xjdk-{num}+1_adopt",
         f"jdk-{num}+12",                   # upstream tag, no _adopt
         f"jdk-{num}.0.1+1_adopt-beta", f"jdk-{num}.+1_adopt",
         f"jdk-{num}.0.1.1-ga"],
    )


JDK8_GA = (["jdk8u492-ga"], ["xjdk8u492-ga", "jdk-8u492-ga", "jdk8u-ga",
                             "jdk8u492-ga-x", "jdk8u492-b07_adopt"])
JDK8_BUILD = (["jdk8u492-b07_adopt"], ["jdk8u492-b07", "xjdk8u492-b07_adopt",
                                       "jdk8u492-b07_adopt-beta",
                                       "jdk8u492-ga"])

JDK8_AARCH32_GA = (["jdk8u514-ga-aarch32-20261119"],
                   ["xjdk8u514-ga-aarch32-20261119", "jdk8u514-ga",
                    "jdk8u514-b01-aarch32-20261119_adopt"])
JDK8_AARCH32_BUILD = (["jdk8u514-b01-aarch32-20261119_adopt"],
                      ["jdk8u514-b01-aarch32-20261119", "jdk8u514-b01_adopt",
                       "jdk8u514-ga-aarch32-20261119"])


def is_template(pattern):
    """buildTagPattern values containing "{gaBuildTag}" are exact-name templates."""
    return "{gaBuildTag}" in pattern


def expand(template, tag):
    return template.replace("{gaBuildTag}", tag)


# (upstream build tag, expected mirror tag) for the template-based triggers.
TEMPLATE_CASES = {
    "jdk8": ("jdk8u492-b07", "jdk8u492-b07_adopt"),
    "jdk-9plus": ("jdk-21.0.5+11", "jdk-21.0.5+11_adopt"),
    "jdk8-aarch32": ("jdk8u514-b01-aarch32-20261119",
                     "jdk8u514-b01-aarch32-20261119_adopt"),
}


class TestConfigPatterns(unittest.TestCase):
    def test_config_has_patterns(self):
        keys = [k for _, e in load_entries() for k in e
                if k in ("gaTagPattern", "buildTagPattern")]
        self.assertTrue(keys, "no tag patterns found in trigger_config.json")

    def test_build_tag_templates_expand_to_exact_mirror_tag(self):
        """detect-ga-tag* buildTagPattern is a name template, not a regex."""
        for ttype, entry in load_entries():
            pattern = entry.get("buildTagPattern")
            if pattern is None or not ttype.startswith("detect-ga-tag"):
                continue
            with self.subTest(type=ttype, version=entry["version"]):
                self.assertTrue(is_template(pattern),
                                f"{pattern!r} must contain '{{gaBuildTag}}'")
                if "aarch32" in ttype:
                    key = "jdk8-aarch32"
                elif major(entry["version"]) == 8:
                    key = "jdk8"
                else:
                    key = "jdk-9plus"
                upstream, expected = TEMPLATE_CASES[key]
                self.assertEqual(expand(pattern, upstream), expected)

    def test_patterns_match_only_their_own_version(self):
        for ttype, entry in load_entries():
            version = entry.get("version", "")
            if not re.search(r"\d", version):
                continue
            num = major(version)
            if num == 8:
                if "aarch32" in ttype or "aarch32" in entry.get("monitorRepo", ""):
                    cases = {"gaTagPattern": JDK8_AARCH32_GA, "buildTagPattern": JDK8_AARCH32_BUILD}
                else:
                    cases = {"gaTagPattern": JDK8_GA, "buildTagPattern": JDK8_BUILD}
            else:
                cases = {"gaTagPattern": ga_cases(num),
                         "buildTagPattern": build_cases(num)}
            for key, (good, bad) in cases.items():
                if key not in entry or is_template(entry[key]):
                    continue
                pattern = entry[key]
                for tag in good:
                    with self.subTest(type=ttype, version=version, key=key,
                                      tag=tag, expect="match"):
                        self.assertTrue(grep_matches(pattern, tag),
                                        f"{pattern!r} should match {tag!r}")
                for tag in bad:
                    with self.subTest(type=ttype, version=version, key=key,
                                      tag=tag, expect="reject"):
                        self.assertFalse(grep_matches(pattern, tag),
                                         f"{pattern!r} should NOT match {tag!r}")

    def test_patterns_do_not_match_other_configured_versions(self):
        """No version's pattern may match a tag belonging to another version."""
        entries = [(t, e) for t, e in load_entries()
                   if re.search(r"\d", e.get("version", ""))
                   and major(e["version"]) != 8]
        for ttype, entry in entries:
            num = major(entry["version"])
            for key, make in (("gaTagPattern", ga_cases),
                              ("buildTagPattern", build_cases)):
                if key not in entry or is_template(entry[key]):
                    continue
                for _, other in entries:
                    onum = major(other["version"])
                    if onum == num:
                        continue
                    for tag in make(onum)[0]:
                        with self.subTest(type=ttype, version=entry["version"],
                                          key=key, tag=tag):
                            self.assertFalse(grep_matches(entry[key], tag))


if __name__ == "__main__":
    unittest.main()
