"""Contract tests with temporary Git repositories, actual tmux and fake keys."""
import json
import os
from pathlib import Path
import pty
import re
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest

BINARY = Path(sys.argv.pop(1) if len(sys.argv) > 1 else "bin/omnitest").resolve()


class Cards(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="omni-card-")
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        self.root = self.base / "atelier"
        self.root.mkdir()
        self.install = self.root / "Omnitest"
        self.state = self.base / "state"
        self.env = {**os.environ, "OMNITEST_HOME": str(self.state),
                    "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.org",
                    "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.org",
                    "GH_TOKEN": "fixture-github-do-not-inherit"}
        self.git(self.root, "init", "-b", "main", self.install)
        self.cli("setup", "--root", self.root, "--installation", self.install)

    def cli(self, *args, code=0):
        result = subprocess.run([BINARY, *args], env=self.env, cwd=self.base, text=True,
                                capture_output=True, stdin=subprocess.DEVNULL, timeout=50)
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        self.assertNotIn("fixture-github-do-not-inherit", result.stdout + result.stderr)
        return result

    def data(self, *args, **kwargs):
        return json.loads(self.cli(*args, "--json", **kwargs).stdout)

    def git(self, directory, *args):
        return subprocess.check_output(["git", "-C", directory, *args],
                                       env=self.env, text=True, stderr=subprocess.PIPE).strip()

    def init(self, name):
        return Path(self.data("init", name)["path"])

    def test_pull_main_install_and_test_then_use_remote_default_without_changing_checkout(self):
        upstream = self.base / "Fresh"
        self.git(self.base, "init", "-b", "trunk", upstream)
        (upstream/"marker").write_text("trunk")
        (upstream/"tests").mkdir()
        (upstream/"tests/test_env.py").write_text(
            "import sys, unittest, pathlib\n"
            "class Check(unittest.TestCase):\n"
            "    def test_env(self):\n"
            "        self.assertEqual(pathlib.Path(sys.prefix), pathlib.Path.cwd()/'.venv')\n")
        self.git(upstream, "add", ".")
        self.git(upstream, "commit", "-m", "Default branch")
        checkout = Path(self.data("init", upstream.as_uri())["path"])
        self.git(checkout, "switch", "-c", "experiment")
        (checkout/"marker").write_text("local edits")
        self.git(upstream, "switch", "-c", "main")
        (upstream/"marker").write_text("main")
        self.git(upstream, "commit", "-am", "New main")
        self.git(upstream, "switch", "trunk")
        card = checkout / "omnicard.json"
        card.write_text(json.dumps({"number":31, "environment":"unittest"}))
        run, = self.data("run", "fresh", "--wait", "--no-publish")
        workspace = Path(run["test_dir"])
        self.assertTrue(workspace.is_relative_to(self.install/"projects/fresh"))
        self.assertEqual((run["test_branch"], run["status"]), ("main", "passed"))
        self.assertEqual((workspace/"marker").read_text(), "main")
        self.assertTrue((workspace/".venv/bin/python").is_file())
        self.assertFalse((checkout/".venv").exists())
        self.git(upstream,"branch","-D","main")
        card.write_text(json.dumps({"number":32, "command":["cat", "marker"]}))
        other, = self.data("run", "fresh", "--latest", "--wait", "--no-publish")
        self.assertEqual(other["test_branch"], "trunk")
        self.assertEqual(self.cli("view", other["session"]).stdout.strip(), "trunk")
        self.assertEqual(self.git(checkout, "branch","--show-current"), "experiment")
        self.assertEqual((checkout/"marker").read_text(), "local edits")
        self.assertEqual((workspace/"marker").read_text(), "main")
        card.write_text(json.dumps({"number":33, "command":["cat", "marker"], "test_dir":True}))
        current, = self.data("run", "fresh", "--wait", "--no-publish")
        self.assertEqual(Path(current["test_dir"]), checkout)
        self.assertEqual(self.cli("view", current["session"]).stdout.strip(), "local edits")

    def test_tag_published_after_clone_without_a_branch_is_fetched_in_isolation(self):
        origin = self.base / "Versioned"
        self.git(self.base, "init", "-b", "main", origin)
        (origin/"marker").write_text("stable")
        self.git(origin, "add", ".")
        self.git(origin, "commit", "-m", "Initial")
        checkout = Path(self.data("init", origin.as_uri())["path"])
        self.git(origin, "switch", "--detach")
        (origin/"marker").write_text("release")
        self.git(origin, "commit", "-am", "Release only")
        self.git(origin, "tag", "v2")
        release = self.git(origin, "rev-parse", "HEAD")
        self.git(origin, "switch", "main")
        (checkout/"omnicard.json").write_text(json.dumps({"version":"v2", "command":["cat", "marker"]}))
        run, = self.data("run", "versioned", "--wait", "--no-publish")
        self.assertEqual(run["source_sha"], release)
        self.assertEqual(self.cli("view", run["session"]).stdout.strip(), "release")
        self.assertEqual((checkout/"marker").read_text(), "stable")
        self.assertEqual(self.git(checkout, "tag"), "")

    def test_missing_full_commit_is_fetched_and_a_bad_version_never_tests_main(self):
        origin = self.base / "Pinned"
        self.git(self.base, "init", "-b", "main", origin)
        (origin/"marker").write_text("stable")
        self.git(origin, "add", ".")
        self.git(origin, "commit", "-m", "Initial")
        checkout = Path(self.data("init", origin.as_uri())["path"])
        self.git(origin, "switch", "--detach")
        (origin/"marker").write_text("specific")
        self.git(origin, "commit", "-am", "Specific commit")
        sha = self.git(origin, "rev-parse", "HEAD")
        self.git(origin, "switch", "main")
        card = checkout/"omnicard.json"
        card.write_text(json.dumps({"number":1,"version":sha,"command":"cat marker"}))
        self.cli("run", "pinned", "--offline", "--no-publish", code=2)
        run, = self.data("run", "pinned", "--wait", "--no-publish")
        self.assertEqual(run["source_sha"], sha)
        self.assertEqual((Path(run["test_dir"])/"marker").read_text(), "specific")
        card.write_text(json.dumps({"number":2,"version":"not-a-release","command":"true"}))
        self.cli("run", "pinned", "--no-publish", code=2)
        self.assertEqual(len(self.data("status")), 1)
        self.assertEqual((checkout/"marker").read_text(), "stable")

    def test_branch_card_uses_exact_branch_in_detached_workspace_only_once(self):
        source = self.base / "Atlas"
        self.git(self.base, "init", "-b", "main", source)
        (source / "data").write_text("main")
        self.git(source, "add", ".")
        self.git(source, "commit", "-m", "root")
        self.git(source, "tag", "feature/try")
        self.git(source, "switch", "-c", "feature/try")
        (source / "data").write_text("test this")
        self.git(source, "commit", "-am", "change")
        sha = self.git(source, "rev-parse", "HEAD")
        self.git(source, "switch", "-c", "omnicards", "main")
        (source / "omnicard-10.json").write_text(json.dumps(
            {"branch": "feature/try", "command": ["cat", "data"]}))
        self.git(source, "add", ".")
        self.git(source, "commit", "-m", "card")
        self.git(source, "switch", "main")
        checkout = Path(self.data("init", source.as_uri())["path"])
        secondary = self.root / "other"
        self.git(checkout, "worktree", "add", "-b", "scratch", secondary, "HEAD")
        (secondary / "omnicard-11.json").write_text('{"command":"false"}')
        clone = self.root / "clone"
        self.git(self.root, "clone", source.as_uri(), clone)
        (clone / "omnicard-12.json").write_text('{"command":"false"}')
        refs = self.git(checkout, "show-ref", "--heads")
        self.cli("discover", "--offline")
        info, = self.data("config", "atlas")["cards"]
        self.assertEqual((info["branch"], info["test_branch"]), ("omnicards", "feature/try"))
        run, = self.data("run", "--wait", "--no-publish")
        self.assertEqual((run["project"], run["test_branch"], run["source_sha"]), ("atlas", "feature/try", sha))
        self.assertEqual(self.cli("view", run["session"]).stdout.strip(), "test this")
        self.assertEqual(self.git(run["test_dir"], "branch", "--show-current"), "")
        self.assertEqual(self.git(checkout, "branch", "--show-current"), "main")
        self.assertEqual(self.git(checkout, "show-ref", "--heads"), refs)
        self.assertEqual((checkout / "data").read_text(), "main")
        self.assertEqual([p["project"] for p in self.data("update", "--all", "--check")], ["atlas"])
        self.assertEqual(self.data("run", "--wait", "--no-publish"), [])
        self.assertEqual(self.data("status")[0]["test_branch"], "feature/try")
        report = self.state / "runs" / run["id"] / "reports" / "report.json"
        self.assertEqual(json.loads(report.read_text())["test_branch"], "feature/try")

    def test_explicit_test_directory_and_invalid_branch_never_change_source(self):
        source = self.root / "fixture"
        self.git(self.root, "init", "-b", "main", source)
        self.git(source, "commit", "--allow-empty", "-m", "init")
        self.git(source, "tag", "tagonly")
        self.cli("discover", "--offline")
        target = self.root / "sandboxWork"
        card = source / "omnicard.json"
        for fields in [{"branch":"tagonly"}, {"branch":"does-not-exist"}, {"branch":"HEAD~1"},
                       {"version":"HEAD", "branch":"main"}]:
            card.write_text(json.dumps({**fields, "number": 44, "command":"true"}))
            self.cli("run", "fixture", "--wait", "--no-publish", code=2)
            self.assertEqual(self.data("status"), [])
        card.write_text(json.dumps({"number": 44, "branche": "main", "test_dir": str(target), "command":"true"}))
        run, = self.data("run", "fixture", "--wait", "--no-publish")
        self.assertEqual(Path(run["test_dir"]), target)
        self.assertNotIn(str(target), self.cli("discover", "--offline", "--all").stdout)
        self.assertTrue((target / ".git").is_dir())

    def test_agent_guide_examples_are_readable_without_launching(self):
        project = self.init("atlas")
        guide = self.cli("--guide").stdout
        self.assertEqual(guide, (Path(__file__).resolve().parents[1] / "AGENTS.md").read_text())
        self.assertEqual(self.data("--guide")["guide"], guide)
        examples = re.findall(r"```json\n(.*?)\n```", guide, re.S)
        for example in examples:
            number = json.loads(example)["number"]
            (project / f"omnicard-{number}.json").write_text(example)
        config = self.data("config", "atlas")
        self.assertEqual(config["errors"], [])
        self.assertEqual([card["number"] for card in config["cards"]], [7, 8, 501])
        self.assertTrue(config["cards"][-1]["approval_required"])
        self.assertEqual(self.data("status"), [])

    def test_minimal_cards_and_isolation_between_projects(self):
        project = self.init("minimal")
        self.cli("config", "minimal", "command", "true")
        self.cli("config", "minimal", "stop_on_error", "true")
        card = project / "omnicard.json"
        for invalid in [{}, {"project":"minimal"}, {"version":" ", "number":None},
                        {"api_key":"do-not-print"}, {"providers":[], "environment":{}},
                        {"redo":True, "stop_on_error":True}]:
            card.write_text(json.dumps(invalid))
            report = self.data("config", "minimal")
            self.assertEqual(report["cards"], [])
            self.assertIn("numéro du test", report["errors"][0])
            self.assertNotIn("do-not-print", str(report))
        for field in [{"command":"true"}, {"version":"v1"}, {"environment":"python"},
                      {"start":"2030-01-01"}, {"providers":["ollama"]}]:
            card.write_text(json.dumps(field))
            self.assertEqual(self.data("config", "minimal")["cards"][0]["number"], 1)
        card.write_text('{"number":7}')
        (project / "testcard.md").write_text("Numéro du test = 8")
        (project / "testcard-9.json").write_text("{}")
        (self.init("empty") / "testcard").write_text("# modèle vide\nversion = ")
        runs = self.data("run", "--wait", "--no-publish", code=2)
        self.assertEqual([(r["project"], r["card_number"], r["status"]) for r in runs],
                         [("minimal", n, "passed") for n in (7, 8, 9)])
        self.assertEqual(self.data("run", "minimal", "--wait"), [])

    def test_documented_cards_and_french_checkboxes(self):
        path = self.init("exemple")
        for filename in ["omnicard.json", "testcard.md"]:
            sample = Path(__file__).resolve().parents[1] / "examples" / filename
            (path / filename).write_bytes(sample.read_bytes())
        config = self.data("config", "exemple")
        self.assertEqual(config["errors"], [])
        self.assertEqual([card["number"] for card in config["cards"]], [1, 2])
        (path / "testcard.md").write_text(
            "Numéro = 2\n- [x] À refaire\n- [x] Arrêt sur erreur\ncommandes = [[\"false\"], [\"true\"]]")
        run, = self.data("run", "exemple", "--latest", "--wait", code=1)
        self.assertTrue(run["stop_on_error"])
        self.assertTrue(self.data("config", "exemple")["cards"][1]["redo"])

    def test_new_project_suffixes_and_diagnostics(self):
        self.cli("set", "suffixes", "Lab,dev")
        self.cli("set", "add_suffix", "Test")
        project = self.init("futur")
        self.assertEqual(project, self.root / "futurlab")
        self.assertEqual(self.data("config", "futur")["cards"], [])
        self.assertIn("Aucune fiche", self.cli("run", "futur", code=2).stderr)
        for folder in ("FirstLAB", "SecondTeSt", "ignorework"):
            (self.root / folder).mkdir()
        known = {Path(p["path"]) for p in self.data("discover", "--offline")}
        self.assertTrue({project, self.root/"FirstLAB", self.root/"SecondTeSt"} <= known)
        self.assertNotIn(self.root / "ignorework", known)
        self.assertEqual(self.data("init", "hors", "--dest", self.base/"alt")["path"], str(self.base/"alt"))
        self.assertIn("inconnu", self.cli("set", "unknown", "x", code=2).stderr)
        (project / "testcard.json").write_text('{"api_key":"SECRET", "numbre":0}')
        (project / "omnicard-2.json").write_text('{"command":["true"]}')
        config = self.data("config", "futur")
        self.assertTrue(config["errors"])
        self.assertNotIn("SECRET", str(config))
        result = self.data("run", "--wait", code=2)
        self.assertEqual([r["card_number"] for r in result], [2])
        self.assertEqual(result[0]["status"], "passed")

    def test_order_dates_skip_retry_index_and_local_publication(self):
        project = self.init("hello")
        log = self.base / "order"
        for n in (10, 2):
            command = [sys.executable, "-c",
                       f"import os; assert os.getenv('TMUX'); assert not os.getenv('GH_TOKEN'); "
                       f"open({str(log)!r},'a').write('{n} ');print('execution-{n}')"]
            (project / f"omnicard-{n}.json").write_text(json.dumps({"command": command}))
        (project / "testcard-9").write_text("fin = 2000-01-01\ncommande = false")
        (project / "testcard-3").write_text("début: 2099-01-01\ncommande: false")
        runs = self.data("run", "--wait")
        self.assertEqual([r["card_number"] for r in runs], [2, 10])
        self.assertEqual(log.read_text(), "2 10 ")
        self.assertTrue(all(r["publication"]["status"] == "published" for r in runs))
        self.assertEqual(self.data("run", "--wait"), [])
        self.assertIn("execution-2", self.cli("view", runs[0]["session"]).stdout)
        output = self.cli("view", "all").stdout
        self.assertIn("execution-2", output)
        self.assertIn("execution-10", output)
        self.assertEqual(self.git(self.install, "branch", "--show-current"), "main")
        self.assertEqual(len(self.git(self.install, "ls-tree", "-r", "--name-only", "results").splitlines()), 6)
        with sqlite3.connect(self.state/"state.sqlite3") as db:
            self.assertEqual(db.execute("select count(*) from card_index").fetchone()[0], 2)
        card = project / "omnicard-2.json"
        card.write_text(json.dumps({**json.loads(card.read_text()), "à refaire": True}))
        self.assertEqual(len(self.data("run", "--wait")), 1)
        self.assertEqual(log.read_text(), "2 10 2 ")

    def test_branch_latest_version_local_and_remote_publication(self):
        repo = self.base / "Source"
        self.git(self.base, "init", "-b", "main", repo)
        (repo / "text").write_text("one")
        self.git(repo, "add", ".")
        self.git(repo, "commit", "-m", "v1")
        sha = self.git(repo, "rev-parse", "HEAD")
        upstream = self.base / "Example.git"
        self.git(self.base, "clone", "--bare", repo, upstream)
        path = Path(self.data("init", upstream.as_uri(), "--parent", self.base/"elsewhere")["path"])
        self.assertEqual(path, self.base/"elsewhere"/"examplework"/"Example")
        self.git(repo, "remote", "add", "origin", upstream)
        (repo / "text").write_text("two")
        self.git(repo, "commit", "-am", "v2")
        self.git(repo, "push", "origin", "main")
        self.git(repo, "switch", "-c", "qa")
        (repo / "omnicard.json").write_text(json.dumps(
            {"number": 12, "command": ["cat", "text"], "version": sha, "results_branch": True}))
        self.git(repo, "add", ".")
        self.git(repo, "commit", "-m", "contract")
        self.git(repo, "push", "origin", "qa")
        self.cli("config", "example", "card_branch", "qa")
        (path/"testcard-7").write_text("command = echo local\nresults_branch: custom")
        first, = self.data("run", "example", "--wait", "--latest")
        self.assertEqual(first["card_number"], 12)
        self.assertEqual(first["source_sha"], sha)
        self.assertEqual(self.cli("view", first["session"]).stdout.strip(), "one")
        self.assertEqual(self.git(path, "rev-parse", "HEAD"), sha)
        self.assertIn("report.json", self.git(upstream, "ls-tree", "--name-only", "-r", "omnitest-results"))
        second, = self.data("run", "--wait")
        self.assertEqual(second["publication"]["branch"], "custom")
        self.assertEqual((Path(second["test_dir"])/"text").read_text(), "two")
        (path/"testcard-7").unlink()
        self.cli("discover")
        self.assertEqual((path/"text").read_text(), "two")

    def test_update_one_or_all_registered_projects_without_running_tests(self):
        repos = {}
        for name in ['alpha','beta']:
            origin = self.base / (name+'.git')
            origin.mkdir()
            self.git(origin, 'init', '-b', 'main')
            (origin/'version').write_text('v1')
            self.git(origin,'add','.')
            self.git(origin,'commit','-m','Initial')
            path=Path(self.data('init',origin.as_uri())['path'])
            repos[name]=(origin,path)
            (origin/'version').write_text('v2')
            self.git(origin,'commit','-am','New version')
        self.init('localonly')
        alpha, beta = repos['alpha'][1],repos['beta'][1]
        self.assertEqual(self.data('update','ALPHA','--check')['status'],'available')
        self.assertEqual((alpha/'version').read_text(),'v1')
        self.assertEqual(self.data('update','alpha')['status'],'updated')
        self.assertEqual((alpha/'version').read_text(),'v2')
        self.assertEqual((beta/'version').read_text(),'v1')
        (alpha/'version').write_text('unsaved')
        source=repos['alpha'][0]
        (source/'version').write_text('v3')
        self.git(source,'commit','-am','Remote ahead')
        result = self.data('update','--all',code=2)
        self.assertEqual({row['project']:row['status'] for row in result},
                         {'alpha':'blocked','beta':'updated','localonly':'local'})
        self.assertEqual((alpha/'version').read_text(),'unsaved')
        self.assertEqual((beta/'version').read_text(),'v2')
        self.assertEqual(self.data('update','beta')['status'],'up_to_date')
        warnings = self.data('discover')
        rows = [item for item in warnings if item["name"] == "alpha"]
        self.assertEqual(len(rows), 1)
        self.assertIn("Modifications locales", rows[0]["sync_warning"])
        self.assertEqual((alpha/"version").read_text(), "unsaved")
        self.git(alpha,'commit','-am','Local history')
        self.cli('update','alpha',code=2)
        self.assertEqual((alpha/'version').read_text(),'unsaved')
        self.cli('update','--all','beta',code=2)
        self.cli('update','missing',code=2)
        self.assertEqual(self.data('status'),[])

    def test_keys_exact_generic_fallback_and_log_masking(self):
        keys = self.base / "secrets.md"
        keys.write_text("shared =\n\nservice_Mistralkey bbb-999\n\nollama: ccc-777\n"
                        "# SHAREDone :\n\nmy-oPeNaI-key = aaa-555\n\nKey: sk-ant-synthetic\n")
        self.cli("set", "secrets_file", keys)
        for name, provider in (("sharedOne", "openai"), ("sharedTwo", "mistral")):
            path = self.init(name)
            (path / "testcard.md").write_text(
                f"providers: {provider}\ncommande: " + json.dumps(
                    [sys.executable, "-c", "import os; print(sorted(k for k in os.environ if k.endswith('_API_KEY'))); "
                     "print(next(v for k,v in os.environ.items() if k.endswith('_API_KEY')))"]))
        runs = self.data("run", "--wait", "--no-publish")
        self.assertEqual(len(runs), 2)
        output = self.cli("view", "sharedOne").stdout
        self.assertIn("OPENAI_API_KEY", output)
        self.assertNotIn("MISTRAL", output)
        self.assertIn("MISTRAL_API_KEY", self.cli("view", "sharedTwo").stdout)
        self.assertIn("[REDACTED]", output)
        card = self.root / "sharedOnework" / "testcard.md"
        card.write_text("number=4\nproviders: mistral\ncommand = true")
        error = self.cli("run", "sharedOne", code=2).stderr
        self.assertIn("openai, anthropic, mistral, ollama", error)
        self.cli("run", "sharedOne", "--provider", "mistral", "--wait")
        card.write_text("number=5\napi_key = sensitive-fake\nproviders: ollama\ncommand = printenv OLLAMA_API_KEY")
        self.cli("run", "sharedOne", "--wait")
        self.assertIn("[REDACTED]", self.cli("view", "sharedOne").stdout)
        for file in self.state.rglob("*"):
            if file.is_file():
                for token in [b"aaa-555", b"bbb-999", b"sensitive-fake"]:
                    self.assertNotIn(token, file.read_bytes(), str(file))

    def test_partial_failure_fail_fast_and_error_card(self):
        path = self.init("control")
        for number, stop in enumerate([False, True], start=1):
            (path / f"omnicard-{number}.json").write_text(json.dumps({
                "stop_on_error": stop, "commands": [["false"], ["echo", "continued"]]}))
        (path / "testcard-3.json").write_text('{"commands":[["false"],["false"]]}')
        partial, stopped, failed = self.data("run", "--wait", code=1)
        self.assertIn("continued", self.cli("view", partial["session"]).stdout)
        self.assertNotIn("continued", self.cli("view", stopped["session"]).stdout)
        self.assertNotIn("error_card", partial)
        for record, count in [(stopped, 1), (failed, 2)]:
            local_error = json.loads(Path(record["error_card"]).read_text())
            self.assertEqual(len(local_error["failures"]), count)
            self.assertEqual(local_error["failures"][0]["cause"], "test_failed")
            self.assertEqual(local_error["failures"][0]["exit_code"], 1)
            prefix = "results:" + record["publication"]["path"]
            self.assertEqual(json.loads(self.git(self.install, "show", prefix + "/errorcard.json")), local_error)
            report = json.loads(self.git(self.install, "show", prefix + "/report.json"))
            if count == 1: self.assertEqual(report["units"][1]["cause"], "stopped_after_error")
        self.assertEqual(self.data("run"), [])

    def test_ordinary_card_diagnostic_propagates_without_recipe_specific_rules(self):
        path = self.init("control")
        details = {"code":"execution","phase":"execution","ledger":"verified","reserved_posts":7,
                   "raw":"NEVER-PUBLISH-PRIVATE-DIAGNOSTIC"}
        command = ("print(" + repr("OMNITEST_DIAGNOSTIC_V2=" + json.dumps(details)) + ");"
                   "print('OMNITEST_DIAGNOSTIC_V1=execution');raise SystemExit(2)")
        (path / "omnicard.json").write_text(json.dumps({
            "number": 1, "commands": [[sys.executable, "-c", command]]}))
        record, = self.data("run", "--wait", "--no-publish", code=1)
        self.assertEqual(record["status"], "failed")
        folder = Path(self.cli("report", record["id"]).stdout.strip())
        fail = json.loads((folder/"errorcard.json").read_text())["failures"][0]
        self.assertEqual(fail["cause"], "test_failed")
        self.assertEqual(fail["exit_code"], 2)
        self.assertEqual(fail["runner_diagnostics"], {
            "code":"execution", "phase":"execution", "ledger":"verified","reserved_posts":7})
        for name in ("errorcard.json", "report.json", "report.md", "junit.xml"):
            content = (folder/name).read_text()
            self.assertIn("reserved_posts", content)
            self.assertNotIn("NEVER-PUBLISH-PRIVATE-DIAGNOSTIC", content)

    def test_preparation_problem_is_reported_and_retryable(self):
        path = self.init("delay")
        card = path / "testcard"
        card.write_text("command = true\nprepare = false")
        record, = self.data("run", "--wait", code=2)
        error = json.loads(Path(record["error_card"]).read_text())
        self.assertEqual(error["failures"][0]["cause"], "preparation_failed")
        self.assertFalse(self.data("config", "delay")["cards"][0]["completed"])
        card.write_text("command = true\nprepare = true")
        retried, = self.data("run", "--wait")
        self.assertEqual(retried["status"], "passed")

    def test_follow_and_running_session_with_in_place_failure(self):
        project = self.init("watch")
        (project / "omnicard").write_text(json.dumps({"test_dir": True, "command": [
            sys.executable, "-c", "import time; print('started',flush=True);time.sleep(2);exit(1)"]}))
        run, = self.data("run")
        self.assertEqual(run["test_dir"], str(project))
        self.assertIn(run["session"], [r["session"] for r in self.data("ps")])
        master, slave = pty.openpty()
        try:
            with subprocess.Popen([BINARY, "view", run["session"], "-f"], env=self.env, stdin=slave,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as follower:
                time.sleep(.5)
                os.write(master, b"q")
                stdout, stderr = follower.communicate(timeout=1)
                self.assertEqual(follower.returncode, 0, stderr)
                self.assertIn(b"started", stdout)
        finally:
            os.close(slave)
            os.close(master)
        self.assertEqual(self.data("ps")[0]["session"], run["session"])
        self.cli("view", run["session"], "--follow")
        self.assertEqual(self.data("ps"), [])
        self.assertEqual(self.data("status", run["session"])["status"], "failed")
        self.assertEqual(self.data("run"), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
