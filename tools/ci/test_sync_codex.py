"""Codex submodule setup must fetch the submodule before it reports success."""

import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[2] / "apps/ios/scripts/sync-codex.sh"
SUBMODULE = "shared/third_party/codex"


class SyncCodexTests(unittest.TestCase):
    """Runs the real script with real Git against a small local submodule."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = pathlib.Path(temporary.name).resolve()
        self.env = {
            **{key: value for key, value in os.environ.items() if not key.startswith("GIT_")},
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_SYSTEM": os.devnull,
            "GIT_CONFIG_COUNT": "3",
            "GIT_CONFIG_KEY_0": "protocol.file.allow",
            "GIT_CONFIG_VALUE_0": "always",
            "GIT_CONFIG_KEY_1": "user.name",
            "GIT_CONFIG_VALUE_1": "Remora Test",
            "GIT_CONFIG_KEY_2": "user.email",
            "GIT_CONFIG_VALUE_2": "test@remora.invalid",
        }

        upstream = root / "codex"
        upstream.mkdir()
        self.git(upstream, "init", "--quiet")
        (upstream / "Cargo.toml").write_text("[workspace]\n")
        self.recorded = self.commit(upstream)

        source = root / "source"
        script = source / "apps/ios/scripts/sync-codex.sh"
        script.parent.mkdir(parents=True)
        shutil.copy2(SCRIPT, script)
        patches = source / "patches/codex"
        patches.mkdir(parents=True)
        self.patched_files = []
        for name in re.findall(r"/patches/codex/([\w.-]+)\.patch\"", SCRIPT.read_text()):
            (patches / f"{name}.patch").write_text(
                f"diff --git a/{name} b/{name}\nnew file mode 100644\n"
                f"--- /dev/null\n+++ b/{name}\n@@ -0,0 +1 @@\n+{name}\n"
            )
            self.patched_files.append(name)
        self.git(source, "init", "--quiet")
        self.git(source, "submodule", "--quiet", "add", str(upstream), SUBMODULE)
        self.commit(source)

        self.worktree = root / "worktree"
        self.git(source, "worktree", "add", "--quiet", "--detach", str(self.worktree))
        self.submodule = self.worktree / SUBMODULE

    def git(self, directory, *args):
        return subprocess.run(
            ["git", "-C", str(directory), *args],
            env=self.env, check=True, capture_output=True, text=True,
        ).stdout.strip()

    def commit(self, directory):
        self.git(directory, "add", "--all")
        self.git(directory, "commit", "--quiet", "--message", "fixture")
        return self.git(directory, "rev-parse", "HEAD")

    def sync(self, *args):
        result = subprocess.run(
            ["bash", str(self.worktree / "apps/ios/scripts/sync-codex.sh"), *args],
            env=self.env, capture_output=True, text=True,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def assert_ready(self, commit):
        self.assertTrue((self.submodule / "Cargo.toml").is_file(), "submodule was not fetched")
        self.assertEqual(self.git(self.submodule, "rev-parse", "HEAD"), commit)
        self.assertTrue(self.patched_files)
        for name in self.patched_files:
            self.assertTrue((self.submodule / name).is_file(), f"{name}.patch was not applied")

    def test_fresh_worktree_fetches_the_recorded_commit(self):
        self.assertEqual(list(self.submodule.iterdir()), [])
        self.sync()
        self.assert_ready(self.recorded)
        self.sync()
        self.assert_ready(self.recorded)

    def test_checked_out_commit_is_preserved_unless_the_recorded_one_is_requested(self):
        self.sync()
        self.git(self.submodule, "commit", "--quiet", "--allow-empty", "--message", "local")
        local = self.git(self.submodule, "rev-parse", "HEAD")
        self.sync("--preserve-current")
        self.assert_ready(local)
        self.sync("--recorded-gitlink")
        self.assert_ready(self.recorded)


if __name__ == "__main__":
    unittest.main()
