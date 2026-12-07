import fcntl
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "editor-in-chief.sh"


class EditorRoutingTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        commands = {
            "pgrep": '#!/bin/bash\ncase "$1" in\n-x) exit "$TEST_XCODE_RUNNING" ;;\n-f) exit "$TEST_CODE_RUNNING" ;;\nesac\n',
            "osascript": '#!/bin/bash\ntouch "$TEST_QUERY_LOG"\nprintf "%s\\n" "$TEST_PROJECTS"\n',
            "xed": '#!/bin/bash\nprintf "xed\\n"; printf "%s\\n" "$@"; exit "${TEST_EXIT:-0}"\n',
            "fresh": '#!/bin/bash\nprintf "fresh\\n"; printf "%s\\n" "$@"; exit "$TEST_EXIT"\n',
            "code": '#!/bin/bash\nif [[ "$1" == --status ]]; then printf "%s\\n" "$TEST_CODE_STATUS"; exit; fi\n[[ "$1" == --reuse-window ]] || exit 2\nshift\nprintf "code\\n"; printf "%s\\n" "$@"; exit "$TEST_EXIT"\n',
        }
        for name, contents in commands.items():
            command = self.bin / name
            command.write_text(contents)
            command.chmod(0o755)

    def check_route(self, projects, target, editor, exit_code=0, suffix="", expected_args=None, wait=False, prefix_args=(), xcode_running=True, code_project=None, new_file=False, missing_parent=False):
        project_paths = [self.root / project for project in projects]
        for project in project_paths:
            project.mkdir(parents=True, exist_ok=True)
        target_path = self.root / target
        if not missing_parent:
            target_path.parent.mkdir(parents=True, exist_ok=True)
            if not new_file:
                target_path.touch()
        if editor == "code" and code_project is None:
            code_project = target_path.parent.relative_to(self.root)
        env = dict(
            os.environ,
            PATH=f"{self.bin}:/usr/bin:/bin",
            HOME=str(self.root),
            TEST_CODE_RUNNING="0" if code_project is not None else "1",
            TEST_CODE_STATUS=(
                f"|  Window (main.cpp — App [editor-in-chief: {self.root / code_project}])"
                if code_project is not None else ""
            ),
            TEST_PROJECTS="\n".join(map(str, project_paths)),
            TEST_EXIT=str(exit_code),
            TEST_XCODE_RUNNING="0" if xcode_running else "1",
            TEST_QUERY_LOG=str(self.root / "xcode-query"),
        )
        result = subprocess.run(
            ["/bin/bash", str(SCRIPT), *(["--wait"] if wait else []), *prefix_args, str(target_path) + suffix],
            env=env, text=True, capture_output=True,
        )
        self.assertEqual(result.returncode, exit_code, result.stderr)
        self.assertEqual((self.root / "xcode-query").exists(), xcode_running and not missing_parent)
        (self.root / "xcode-query").unlink(missing_ok=True)
        if expected_args is None:
            expected_args = [str(target_path.resolve())]
        else:
            expected_args = [arg.replace("{path}", str(target_path.resolve())) for arg in expected_args]
        self.assertEqual(result.stdout.splitlines(), [editor, *(["--wait"] if wait else []), *expected_args])
        if new_file:
            self.assertFalse(target_path.exists())
        if missing_parent:
            self.assertFalse(target_path.parent.exists())

    def test_missing_parent_routes_to_fresh_without_creating_directories(self):
        (self.root / "My Project").mkdir()
        (self.root / "alias").symlink_to("My Project", target_is_directory=True)
        self.check_route(
            ["My Project/App.xcodeproj"], "alias/new folder/nested/proxy-rules.yaml",
            "fresh", suffix=":42:5", expected_args=["{path}:42:5"], wait=True,
            code_project="My Project", missing_parent=True,
        )
        self.assertFalse((self.root / "My Project/new folder").exists())

    def test_new_file_routes_through_canonical_parent(self):
        (self.root / "My Project").mkdir()
        (self.root / "alias").symlink_to("My Project", target_is_directory=True)
        for editor, projects, expected in [
            ("xed", ["My Project/App.xcodeproj"], ["--line", "42", "--create", "{path}"]),
            ("code", [], ["--goto", "{path}:42:5"]),
            ("fresh", [], ["{path}:42:5"]),
        ]:
            with self.subTest(editor=editor):
                self.check_route(
                    projects, "alias/new file.cpp", editor, suffix=":42:5",
                    expected_args=expected, wait=True, new_file=True,
                    code_project="My Project" if editor == "code" else None,
                )

    def test_optional_wait(self):
        for editor, projects in [("xed", ["App/App.xcodeproj"]), ("code", [])]:
            for suffix in ["", ":42", ":42:5"]:
                with self.subTest(editor=editor, suffix=suffix):
                    if not suffix:
                        expected = ["{path}"]
                    elif editor == "xed":
                        expected = ["--line", "42", "{path}"]
                    else:
                        expected = ["--goto", "{path}" + suffix]
                    self.check_route(
                        projects, "App/main.cpp", editor, suffix=suffix,
                        expected_args=expected, wait=True,
                    )

    def test_editor_command_line_and_column(self):
        for editor, projects, expected in [
            ("xed", ["My Project/App.xcodeproj"], ["--line", "42", "{path}"]),
            ("code", [], ["--goto", "{path}:42:5"]),
        ]:
            with self.subTest(editor=editor):
                self.check_route(
                    projects, "My Project/Source/main.cpp", editor,
                    suffix=":42:5", expected_args=expected,
                )

    def test_line_without_column(self):
        for editor, projects, expected in [
            ("xed", ["App/App.xcodeproj"], ["--line", "12", "{path}"]),
            ("code", [], ["--goto", "{path}:12"]),
        ]:
            with self.subTest(editor=editor):
                self.check_route(projects, "App/main.cpp", editor, suffix=":12", expected_args=expected)

    def test_plus_line_argument(self):
        for editor, projects, prefix, expected in [
            ("xed", ["App/App.xcodeproj"], "+91", ["--line", "91", "{path}"]),
            ("xed", ["App/App.xcodeproj"], "+91:5", ["--line", "91", "{path}"]),
            ("code", [], "+91", ["--goto", "{path}:91"]),
            ("code", [], "+91:5", ["--goto", "{path}:91:5"]),
        ]:
            for wait in [False, True]:
                with self.subTest(editor=editor, prefix=prefix, wait=wait):
                    self.check_route(
                        projects, "App/main.cpp", editor, prefix_args=[prefix],
                        expected_args=expected, wait=wait,
                    )

    def test_plus_line_with_numeric_suffix_filename_is_literal(self):
        self.check_route(
            [], "App/name:42", "code", prefix_args=["+7"],
            expected_args=["--goto", "{path}:7"],
        )

    def test_colon_in_filename_with_position(self):
        self.check_route(
            [], "App/name:part.cpp", "code", suffix=":42:5",
            expected_args=["--goto", "{path}:42:5"],
        )

    def test_existing_filename_with_numeric_suffix_is_literal(self):
        self.check_route([], "App/name:42:5", "code")

    def test_nonnumeric_suffix_is_literal(self):
        self.check_route([], "App/name:part", "code")

    def test_spaces_in_project_path_do_not_match_unrelated_files(self):
        self.check_route(["My Project/App.xcodeproj"], "Other/main.cpp", "fresh")

    def test_spaces_and_commas_in_multiple_project_paths(self):
        self.check_route(
            ["First/App.xcodeproj", "My Project, Two/App.xcodeproj"],
            "My Project, Two/Source/main.cpp", "xed",
        )

    def test_sibling_with_shared_prefix(self):
        self.check_route(["App/App.xcodeproj"], "AppOther/main.cpp", "fresh")

    def test_juce_project(self):
        self.check_route(["App/Builds/MacOSX/App.xcodeproj"], "App/Source/main.cpp", "xed")

    def test_cmake_project(self):
        self.check_route(["App/build/App.xcodeproj"], "App/src/main.cpp", "xed")

    def test_no_projects(self):
        self.check_route([], "App/main.cpp", "fresh")

    def test_xcode_not_running_skips_project_query(self):
        self.check_route(
            ["App/App.xcodeproj"], "App/main.cpp", "code", xcode_running=False,
        )

    def test_xcode_not_running_preserves_position_and_wait(self):
        self.check_route(
            [], "App/main.cpp", "code", xcode_running=False, wait=True,
            suffix=":42:5", expected_args=["--goto", "{path}:42:5"],
        )

    def test_unrelated_vscode_project_with_same_name(self):
        self.check_route([], "other/App/main.cpp", "fresh", code_project="first/App")

    def test_fresh_position_and_wait_without_cmux(self):
        self.check_route(
            [], "App/main.cpp", "fresh", wait=True, suffix=":42:5",
            expected_args=["{path}:42:5"],
        )

    def test_dot_opens_current_folder_in_fresh_without_cmux(self):
        folder = self.root / "repo" / "nested folder"
        folder.mkdir(parents=True)
        subprocess.run(["git", "init", "-q", str(folder.parent)], check=True)
        (self.bin / "fresh").write_text('#!/bin/bash\nprintf "%s\\n" "$PWD" "$@"\n')
        env = dict(
            os.environ, HOME=str(self.root), PATH=f"{self.bin}:/usr/bin:/bin",
            TEST_XCODE_RUNNING="0", TEST_CODE_RUNNING="0",
            TEST_PROJECTS=str(folder.parent / "App.xcodeproj"),
            TEST_QUERY_LOG=str(self.root / "xcode-query"),
        )
        result = subprocess.run(
            [str(SCRIPT), "."], cwd=folder, env=env, check=True, text=True,
            capture_output=True,
        )
        self.assertEqual(result.stdout.splitlines(), [str(folder), str(folder)])
        self.assertFalse((self.root / "xcode-query").exists())

    def test_fresh_creates_and_reuses_project_tab(self):
        project = self.root / "Bob's Project"
        project.mkdir()
        subprocess.run(["git", "init", "-q", str(project)], check=True)
        first = project / "one.txt"
        second = project / "src" / 'two "draft".md'
        second.parent.mkdir()
        first.touch()
        second.touch()
        log = self.root / "calls"
        for name, contents in {
            "cmux": """#!/bin/bash
case "$1" in
    open)
        [[ $# == 4 && "$2 $3" == "--focus true" ]] || exit 2
        printf 'cmux open %s\n' "$4" >> "$TEST_LOG"
        [[ ! -e "$TEST_LOG.fail-open" ]]
        ;;
    --json)
        [[ $# == 8 && "${*:2:6}" == "--id-format uuids new-surface --focus true --command" ]] || exit 2
        printf 'tab\n' >> "$TEST_LOG"
        /bin/sh -c "${!#}" || exit
        echo '{"workspace_id":"workspace-id","surface_id":"surface-id"}'
        ;;
    focus-panel)
        printf '%s\n' "$*" >> "$TEST_LOG"
        [[ ! -e "$TEST_LOG.stale-tab" ]]
        ;;
esac
""",
            "fresh": """#!/bin/bash
case "$1 $2 $3" in
    '-a '*) printf '%s' "$2" > "$TEST_LOG.daemon"
            printf 'attach %s\n' "$PWD" >> "$TEST_LOG" ;;
    '--cmd daemon list') [[ ! -e "$TEST_LOG.daemon" ]] ||
                                printf '  %s\n' "$(cat "$TEST_LOG.daemon")" ;;
    '--cmd daemon open-file') [[ "$4" == "$(cat "$TEST_LOG.daemon")" ]] || exit 2
                             shift 4
                             printf 'open %s\n' "$@" >> "$TEST_LOG"
                             if [[ "$TEST_WAIT_FOR_SOURCE" == 1 && "$2" == --wait ]]; then
                                 until [[ -e "$TEST_LOG.source" ]]; do sleep 0.05; done
                             fi ;;
    '--cmd script run') [[ "$4" == --session && "$5" == "$(cat "$TEST_LOG.daemon")" ]] || exit 2
                        cat > "$TEST_LOG.script"
                        if [[ ! -e "$TEST_LOG.polled" ]]; then
                            touch "$TEST_LOG.polled"
                            echo false
                        else
                            touch "$TEST_LOG.source"
                            echo true
                        fi ;;
esac
""",
        }.items():
            command = self.bin / name
            command.write_text(contents)
            command.chmod(0o755)
        env = dict(
            os.environ, HOME=str(self.root),
            PATH=f"{self.bin}:/usr/bin:/bin",
            TEST_XCODE_RUNNING="1", TEST_CODE_RUNNING="1", TEST_LOG=str(log),
        )
        def run_editor(*args):
            subprocess.run([str(SCRIPT), *args], env=env, check=True, timeout=5)

        run_editor(str(first))
        run_editor("--wait", f"{second}:7:3")
        self.assertEqual(log.read_text().splitlines(), [
            "tab", f"attach {project}", f"open {first}",
            "focus-panel --workspace workspace-id --panel surface-id",
            f"open {second}:7:3", "open --wait",
        ])

        run_editor(str(second))
        self.assertEqual(log.read_text().splitlines()[-1], f"cmux open {second}")
        Path(f"{log}.fail-open").touch()
        run_editor(str(second))
        self.assertEqual(log.read_text().splitlines()[-3:], [
            f"cmux open {second}",
            "focus-panel --workspace workspace-id --panel surface-id",
            f"open {second}",
        ])
        Path(f"{log}.fail-open").unlink()

        run_editor("--markdown-mode", "source", f"{second}:7:3")
        self.assertTrue(Path(f"{log}.source").exists())
        script = Path(f"{log}.script").read_text()
        self.assertIn(r'two \"draft\".md', script)
        self.assertIn('editor.runCommand("Markdown: Source Mode")', script)

        Path(f"{log}.source").unlink()
        ps = self.bin / "ps"
        ps.write_text('#!/bin/bash\nprintf "1 /some path/git-mediate\\n"\n')
        ps.chmod(0o755)
        run_editor("--markdown-mode", "default", str(second))
        self.assertFalse(Path(f"{log}.source").exists())
        self.assertEqual(log.read_text().splitlines()[-1], f"open {second}")
        log.write_text("")
        run_editor(str(second))
        self.assertTrue(Path(f"{log}.source").exists())
        self.assertEqual(log.read_text().splitlines(), [
            "focus-panel --workspace workspace-id --panel surface-id",
            f"open {second}",
        ])
        Path(f"{log}.source").unlink()
        env["TEST_WAIT_FOR_SOURCE"] = "1"
        run_editor("--wait", "+7:3", str(second))
        self.assertTrue(Path(f"{log}.source").exists())
        self.assertEqual(log.read_text().splitlines()[-2:], [f"open {second}:7:3", "open --wait"])

        Path(f"{log}.stale-tab").touch()
        run_editor(str(first))
        self.assertEqual(log.read_text().splitlines()[-3:], [
            "tab", f"attach {project}", f"open {first}",
        ])

        Path(f"{log}.stale-tab").unlink()
        folder = second.parent
        log.write_text("")
        subprocess.run([str(SCRIPT), "."], cwd=folder, env=env, check=True, timeout=5)
        run_editor(str(folder))
        self.assertEqual(log.read_text().splitlines(), [
            "tab", f"attach {folder}",
            "focus-panel --workspace workspace-id --panel surface-id",
        ])

    def test_project_paths_are_resolved_like_file_paths(self):
        (self.root / "Actual").mkdir()
        (self.root / "Linked").symlink_to(self.root / "Actual", target_is_directory=True)
        self.check_route(["Linked/App.xcodeproj"], "Actual/main.cpp", "xed")

    def test_fresh_reuses_file_owner_and_directory_daemon(self):
        project = self.root / "Existing project"
        project.mkdir()
        target = project / "one.txt"
        target.touch()
        runtime = self.root / "runtime"
        sockets = runtime / "fresh"
        sockets.mkdir(parents=True)
        (sockets / "manual.pid").write_text("1234\n")
        recovery = self.root / "recovery"
        locks = recovery / "open"
        locks.mkdir(parents=True)
        digest = hashlib.sha256(os.fsencode(target)).hexdigest()
        lock_path = locks / f"{digest[:16]}.lock"
        lock_path.write_text(f"1234\n{target}")
        (self.bin / "fresh").write_text("""#!/bin/bash
case "$*" in
    '--cmd daemon list')
        printf 'Running daemons:\n  manual\n  %s  (name: by-directory)\n' "$TEST_PROJECT"
        ;;
    '--cmd config paths')
        printf '  recovery/:    %s\n' "$TEST_RECOVERY"
        ;;
    *) printf '%s\n' "$@" ;;
esac
""")
        env = dict(
            os.environ, PATH=f"{self.bin}:/usr/bin:/bin",
            XDG_RUNTIME_DIR=str(runtime), TEST_PROJECT=str(project),
            TEST_RECOVERY=str(recovery), TEST_XCODE_RUNNING="1", TEST_CODE_RUNNING="1",
        )

        def run_editor(*args):
            return subprocess.check_output([str(SCRIPT), *args], env=env, text=True).splitlines()

        with lock_path.open() as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.assertEqual(run_editor("--wait", f"{target}:7:3"), [
                "--cmd", "daemon", "open-file", "manual", f"{target}:7:3", "--wait",
            ])
            cmux = self.bin / "cmux"
            cmux.write_text("""#!/bin/bash
[[ "$1" == --json ]] || exit 2
/bin/sh -c "${!#}" >&2
printf '{"workspace_id":"workspace-id","surface_id":"surface-id"}\n'
""")
            cmux.chmod(0o755)
            env["HOME"] = str(self.root)
            result = subprocess.run(
                [str(SCRIPT), str(target)], env=env, text=True, capture_output=True, check=True,
            )
            self.assertEqual(result.stderr.splitlines(), ["-a", "manual"])
            self.assertEqual(result.stdout.splitlines(), [
                "--cmd", "daemon", "open-file", "manual", str(target),
            ])
            cmux.unlink()
        self.assertEqual(run_editor(str(target)), [
            "--cmd", "daemon", "open-file", "by-directory", str(target),
        ])
        self.assertEqual(run_editor(str(project)), ["-a", "by-directory"])

    def test_editor_failure_is_preserved(self):
        for projects, editor in [(["App/App.xcodeproj"], "xed"), ([], "code")]:
            with self.subTest(editor=editor):
                self.check_route(projects, "App/main.cpp", editor, exit_code=7)


if __name__ == "__main__":
    unittest.main()
