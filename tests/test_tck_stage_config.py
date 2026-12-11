import json
import unittest
from pathlib import Path


CONFIG_PATH = Path(__file__).resolve().parents[1] / "vendor-scripts" / "150-tck-tests.params.json"


class TestTckStageConfig(unittest.TestCase):
    def test_stage_enabled_with_existing_gates(self):
        with open(CONFIG_PATH) as f:
            config = json.load(f)

        self.assertIs(config["stageDisabled"], False)
        self.assertEqual(config["stageCondition"], [
            {"param": "RUN_TESTS", "value": True},
            {"param": "ENABLE_TCK", "value": True},
            {"param": "RELEASE_TYPE", "value": "regex:^(RELEASE|WEEKLY)$"},
        ])
        parameters = [parameter for group in config["parameterGroups"]
                      for parameter in group["parameters"]]
        enable_tck = next(parameter for parameter in parameters
                          if parameter["name"] == "ENABLE_TCK")
        self.assertIs(enable_tck["default"], False)
