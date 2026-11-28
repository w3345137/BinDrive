import importlib.util
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/verify-release-identity.py"
SPEC = importlib.util.spec_from_file_location("verify_release_identity", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class ReleaseIdentityTests(unittest.TestCase):
    def setUp(self):
        team = "EXAMPLE123"
        self.team = team
        self.app_group = f"{team}.com.workbuddy.bindrive.shared"
        self.credential_group = f"{team}.com.workbuddy.bindrive.credentials"
        self.app = {"com.apple.security.application-groups": [self.app_group],
                    "keychain-access-groups": [self.credential_group]}
        self.extension = dict(self.app)

    def problems(self):
        return MODULE.identity_problems(
            self.team, self.app, self.extension, self.app_group,
            self.app_group, self.credential_group,
        )

    def test_matching_app_and_extension_pass(self):
        self.assertEqual(self.problems(), [])

    def test_team_change_without_group_migration_fails(self):
        self.team = "NEWTEAM123"
        self.assertGreaterEqual(len(self.problems()), 4)

    def test_extension_group_mismatch_fails(self):
        self.extension = {"com.apple.security.application-groups": ["WRONG.shared"],
                          "keychain-access-groups": [self.credential_group]}
        self.assertTrue(any("File Provider 的 App Group" in item for item in self.problems()))


if __name__ == "__main__":
    unittest.main()
