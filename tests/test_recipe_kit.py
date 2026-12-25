import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("kit", Path(__file__).resolve().parents[1] /
                                             "src/omnitest/adapters/recipe_kit.py")
kit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(kit)

class RecipeKit(unittest.TestCase):
    def test_exact_budget(self):
        self.assertEqual(kit.budget_micros("3.000001"), 3000001)
        for bad in ("0", "-1", "1e2", "0.0000001", "1."):
            with self.assertRaises(kit.Refusal):
                kit.budget_micros(bad)

    def test_seal_and_approval(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root/"inputs").mkdir()
            (root/"inputs"/".hidden").write_text("a")
            (root/"binary").write_bytes(b"binary")
            plan = {"source_sha": "a"*40, "settings": {"label": "é"}, "budget_usd_micros": 1,
                    "sealed_scopes": ["inputs","binary"]}
            plan["artifacts"] = kit.inventory(root, plan["sealed_scopes"])
            kit.write_json(root/"plan.json", plan)
            approval = kit.fingerprint(plan)
            self.assertEqual(kit.verify_plan(root, approval, "a"*40, plan["settings"], 1), plan)
            for args in [("b"*64, "a"*40, plan["settings"], 1),
                         (approval, "b"*40, plan["settings"], 1),
                         (approval, "a"*40, {}, 1),
                         (approval, "a"*40, plan["settings"], 2)]:
                with self.assertRaises(kit.Refusal):
                    kit.verify_plan(root, *args)
            (root/"inputs"/"extra").write_text("unexpected")
            with self.assertRaises(kit.Refusal):
                kit.verify_plan(root, approval, "a"*40, plan["settings"], 1)

    def test_tree_copy_rejects_links_and_preserves_hidden_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = root/"source"
            src.mkdir()
            (src/".hidden").write_bytes(b"\x00x")
            (src/"empty").mkdir()
            kit.copy_tree(src, root/"copy")
            self.assertEqual((root/"copy"/".hidden").read_bytes(), b"\x00x")
            self.assertTrue((root/"copy"/"empty").is_dir())
            (src/"link").symlink_to(root/"copy")
            with self.assertRaises(kit.Refusal):
                kit.copy_tree(src, root/"other")
            (src/"link").unlink()
            os.link(src/".hidden", src/"alias")
            with self.assertRaises(kit.Refusal):
                kit.inventory(root, ["source"])

    def test_credentials_exact_section_and_os_access(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp)/".yek"
            p.write_text("[other]\nKEY=wrong\n[NIMFACTORY]\nkey='correct'\nUNUSED=x\n")
            p.chmod(0o600)
            self.assertEqual(kit.project_keys(p,"nimfactory",["KEY"]), {"KEY":"correct"})
            with self.assertRaises(kit.Refusal):
                kit.project_keys(p,"nim",["KEY"])
            p.write_text("[nimfactory]\nKEY=x\nkey=y\n")
            with self.assertRaises(kit.Refusal):
                kit.project_keys(p,"nimfactory",["KEY"])
            p.write_text("[nimfactory]\nKEY=correct\n")
            if os.geteuid() == 0:
                os.chown(p, 65534, 65534)
            for mode in (0o400, 0o600, 0o640, 0o644, 0o664):
                p.chmod(mode)
                before = p.stat()
                self.assertEqual(kit.project_keys(p,"nimfactory",["KEY"]), {"KEY":"correct"})
                after = p.stat()
                self.assertEqual((before.st_uid, before.st_gid, before.st_mode),
                                 (after.st_uid, after.st_gid, after.st_mode))

    def test_nimagent_historical_layouts_for_any_bound_project(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp)/".yek"
            for header in ("NimFactory", "[nimfactory]", "# NimFactory",
                           "## NimFactory :", "NimFactory=", "NimFactory :"):
                for key in ("OLLAMA_API_KEY=correct", "ollama_key correct",
                            "ollama_api_key: correct", "export OLLAMA_API_KEY='correct' # note"):
                    with self.subTest(header=header, key=key):
                        p.write_text("OLLAMA_API_KEY=foreign-global\nNimAgent\n"
                                     "OLLAMA_API_KEY=foreign-before\n\n"+header+"\n\n"+key+
                                     "\n\nCompanion=\nOLLAMA_API_KEY=foreign-after\n")
                        self.assertEqual(kit.project_keys(p,"nimfactory",["OLLAMA_API_KEY"]),
                                         {"OLLAMA_API_KEY":"correct"})
            p.write_text("## NimAgentLibrary :\nollama_key correct\n")
            self.assertEqual(kit.project_keys(p,"nimagent",["OLLAMA_API_KEY"]),
                             {"OLLAMA_API_KEY":"correct"})

    def test_credentials_never_cross_boundary_or_echo_bad_values(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp)/".yek"
            for boundary in ("other", "# other", "[other]", "other=",
                             "# Other Project", "[nimfactory-prod]"):
                p.write_text("NimFactory\nOPENAI_API_KEY=unused\n"+boundary+
                             "\nOLLAMA_API_KEY=private-foreign\n")
                with self.assertRaises(kit.Refusal) as failure:
                    kit.project_keys(p,"nimfactory",["OLLAMA_API_KEY"])
                self.assertNotIn("private-foreign",str(failure.exception))
            for body in ("NimFactory\nollama_key a\nOLLAMA_API_KEY=b\n",
                         "NimFactory\nOLLAMA_API_KEY=a\n[NIMFACTORY]\nOLLAMA_API_KEY=b\n",
                         "NimFactory\nOLLAMA_API_KEY=\n",
                         "NimFactory\nOLLAMA_API_KEY='private-unclosed\n",
                         "NimFactory\nOther Project\nOLLAMA_API_KEY=private-foreign\n",
                         "NimFactory\nOLLAMA_API_KEY=private\x00bad\n"):
                p.write_text(body)
                with self.assertRaises(kit.Refusal) as failure:
                    kit.project_keys(p,"nimfactory",["OLLAMA_API_KEY"])
                self.assertNotIn("private",str(failure.exception))
            p.write_text("NimFactory\nOLLAMA_CLOUD_API_KEY=correct\n")
            self.assertEqual(kit.project_keys(p,"nimfactory",
                             ["OLLAMA_API_KEY","OLLAMA_CLOUD_API_KEY"]),
                             {"OLLAMA_CLOUD_API_KEY":"correct"})
            with patch.dict(os.environ, {"OLLAMA_API_KEY":"foreign"}):
                p.write_text("NimAgent\nOLLAMA_API_KEY=foreign\n")
                with self.assertRaises(kit.Refusal):
                    kit.project_keys(p,"nimfactory",["OLLAMA_API_KEY"])

    def test_credential_read_safety(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            p = root/"keys"
            p.write_text("NimFactory\nOLLAMA_API_KEY=correct\n")
            link = root/"link"
            link.symlink_to(p)
            fifo = root/"fifo"
            os.mkfifo(fifo)
            for path in (link, fifo, root):
                with self.assertRaises((kit.Refusal,OSError)):
                    kit.project_keys(path,"nimfactory",["OLLAMA_API_KEY"])
            with patch.object(kit,"MAX_CREDENTIAL_BYTES",4):
                with self.assertRaises(kit.Refusal):
                    kit.project_keys(p,"nimfactory",["OLLAMA_API_KEY"])

    def test_capacity_and_publication(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root/"2").mkdir()
            (root/"3").mkdir()
            a,b = os.pipe()
            try:
                env = {"OMNITEST_CAPACITY_FDS":f"{a},{b}", "OMNITEST_TEST_CAPACITY_FDS":str(a),
                       "OMNITEST_MODEL_CAPACITY_FDS":str(b), "OMNITEST_TEST_PARALLELISM":"1",
                       "OMNITEST_MODEL_PARALLELISM":"1", "OMNITEST_PROOF_DIR":str(root),
                       "OMNITEST_PROOF_DEPTH":"2"}
                with patch.dict(os.environ,env,clear=True):
                    self.assertEqual(kit.capacity_fds(1), (a,b))
                    with self.assertRaises(kit.Refusal):
                        kit.capacity_fds(2)
                    kit.public_json("summary.json", {"ok":False})
                    kit.public_json("deep.json", {"count":1}, 3)
                    self.assertEqual(json.loads((root/"2"/"summary.json").read_text()),{"ok":False})
                    self.assertFalse((root/"3"/"deep.json").exists())
            finally:
                os.close(a); os.close(b)

if __name__ == "__main__":
    unittest.main()
