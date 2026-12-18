#!/usr/bin/env python3
"""omarchy-utm-session against a pretend desktop: what it saves and what it reopens."""
import importlib.machinery, importlib.util, io, itertools, json, os, re, shlex, socket, sys, tempfile, threading, trace, types, unittest
from unittest import mock

PROGRAM = os.path.join(os.path.dirname(__file__), "../utm/rootfs/usr/local/bin/omarchy-utm-session")


class Entry:
    def __init__(self, id, wm_class=None, terminal=False, shown=True, takes=False):
        self.get_id, self.get_startup_wm_class = lambda: id + ".desktop", lambda: wm_class
        self.get_boolean, self.should_show = lambda key: terminal, lambda: shown
        self.supports_files, self.supports_uris = lambda: takes == "files", lambda: takes == "uris"


gio = types.SimpleNamespace(AppInfo=types.SimpleNamespace(get_all=lambda: [
    Entry("foot", "foot"), Entry("HEY", "chrome-app.hey.com__-Default"), Entry("Activity Monitor", "org.omarchy.btop"),
    Entry("obsidian", "obsidian"), Entry("writer", "writer", takes="uris"), Entry("localsend"), Entry("base", "libreoffice-base", takes="uris"),
    Entry("files", "folio", takes="uris"), Entry("write", "omawrite", takes="files"),
    Entry("broken"), Entry("nvim", terminal=True), Entry("portal", shown=False)]))
sys.modules |= {"gi": types.ModuleType("gi"), "gi.repository": types.SimpleNamespace(Gio=gio)}
sys.dont_write_bytecode = True
loader = importlib.machinery.SourceFileLoader("session", PROGRAM)
session = importlib.util.module_from_spec(importlib.util.spec_from_loader("session", loader))


def space(asked):
    """The workspace Hyprland shows for the one it was asked for."""
    if asked.isdigit():
        return {"name": asked, "id": int(asked)}
    assert asked.startswith(("name:", "special:")), asked
    return {"name": asked.removeprefix("name:")}


class Desktop:
    """Answers the commands the program runs, and opens windows as the real one was seen to."""
    CLASSES = {"foot": "foot", "HEY": "chrome-app.hey.com__-Default", "Activity Monitor": "org.omarchy.btop",
               "obsidian": "md.obsidian.Obsidian", "writer": "writer", "localsend": "org.localsend.localsend_app",
               "base": "libreoffice-startcenter"}
    FLOATS = ("org.omarchy.btop", "org.localsend.localsend_app")  # as window rules make them
    MONITORS = ["Virtual-1", "Virtual-2"]
    LIBREOFFICE = 99  # its one process, which opens the window of every document

    def __init__(self):
        self.clients, self.folders, self.environ, self.fds, self.screens, self.floating = [], {}, {}, {}, {}, set()
        self.cmdlines, self.cwds = {}, {}
        self.launched, self.documents, self.moved, self.clock, self.windows, self.later, self.tips = [], [], 0, 0, 0, [], False
        self.recovering, self.each, self.saved_before_sleeping = False, {}, []

    def open(self, name, workspace, folder="/home/me", floating=False, at=(0, 0), mapped=True, pid=None, tags=(),
             started=None, inherited=False, monitor=None, files=(), title=None, cmdline=("/usr/bin/app",), cwd="/"):
        """A window; a new workspace goes to the focused monitor, the first, unless told."""
        self.windows += 1
        pid = pid or self.windows
        self.folders[str(pid)], self.cmdlines[str(pid)], self.cwds[str(pid)] = folder, "\0".join(cmdline) + "\0", cwd
        if pid > 0:  # another user's: nothing of it can be read
            self.fds[str(pid)] = self.fds.get(str(pid), []) + ["/dev/null", "socket:[42]", *files]
        if started:
            self.environ[str(pid)] = f"A=1\0GIO_LAUNCHED_DESKTOP_FILE=/usr/share/applications/{started}.desktop\0" \
                                     f"GIO_LAUNCHED_DESKTOP_FILE_PID={1 if inherited else pid}\0"
        if space(workspace)["name"] in self.floating and not floating:
            floating, tags = True, [*tags, "omarchy-mode-floated"]  # as Omarchy floats a workspace
        on = self.screens.setdefault(space(workspace)["name"], self.MONITORS.index(monitor) if monitor else 0)
        # LibreOffice opens a document as its Start Center, then renames the window.
        renamed = "libreoffice-base" if name == "libreoffice-startcenter" else name
        # Hyprland gives a closed window's address to the next one.
        address = next(f"0x{n}" for n in itertools.count() if f"0x{n}" not in {c["address"] for c in self.clients})
        self.clients.append({"address": address, "stableId": f"{self.windows:x}", "pid": pid,
                             "initialClass": name, "class": renamed, "workspace": space(workspace), "monitor": on,
                             "floating": floating, "at": list(at), "mapped": mapped, "tags": list(tags),
                             "title": title or (os.path.basename(files[0]) + " — " + renamed if files else renamed)})

    def output(self, *command):
        if command[1:] in (("clients", "-j"), ("monitors", "-j")):
            if self.later and command[1] == "clients":
                self.later.pop(0)()
            for c in self.clients:
                c["monitor"] = self.screens[c["workspace"]["name"]]
            return json.dumps(self.clients if command[1] == "clients" else [{"id": n, "name": m} for n, m in enumerate(self.MONITORS)])
        if command[0] == "omarchy-cmd-terminal-cwd":
            return self.folders[command[1]] + "\n"
        strings = [json.loads(s) for s in re.findall(r'"(?:[^"\\]|\\.)*"', command[2])]
        assert "\\u" not in command[2], "Lua cannot read \\uXXXX"
        if "window.move" in command[2]:
            self.moved += 1
            client = next(c for c in self.clients if "address:" + c["address"] == strings[0])
            client["workspace"] = space(strings[1])
            self.screens.setdefault(client["workspace"]["name"], 0)
            return ""
        if "workspace.move" in command[2]:
            # Hyprland only warns about a workspace or a monitor it does not have.
            assert space(strings[0])["name"] in self.screens, "moved before it existed"
            if strings[1] in self.MONITORS:
                self.screens[space(strings[0])["name"]] = self.MONITORS.index(strings[1])
            return ""
        shell, rule = strings
        # Read as the shell reads it, so a badly quoted folder or document shows.
        words = list(shlex.shlex(shell, posix=True, punctuation_chars=True))
        assert len(words) >= 8 and words[0] == "cd" and words[2:7] == [";", "exec", "uwsm-app", "--", "gtk-launch"], words
        folder, entry, files = words[1], words[7].removesuffix(".desktop"), words[8:]
        self.launched.append(entry)
        self.documents += files
        name = self.CLASSES.get(entry)
        if entry in ("writer", "base"):
            # LibreOffice shows a nameless splash for a moment, from the process the launch started; its own
            # process opens the document's window, out of the rule's reach, and maybe a tip beside it.
            self.open("", rule.removesuffix(" silent"), floating=True, started=entry)
            if self.recovering:  # it asks about its last session before it opens anything
                return ""

            def finish():
                self.clients = [c for c in self.clients if c["class"]]
                self.open(name, "1", folder, pid=self.LIBREOFFICE, files=files)
                if self.tips:
                    self.open("soffice", "1", pid=self.LIBREOFFICE, floating=True, title="Tip of the Day")
            self.later += [lambda: None, finish]
        elif name:
            for _ in range(self.each.get(entry, 1)):  # a browser brings back all its windows at once
                self.open(name, rule.removesuffix(" silent"), folder, name in self.FLOATS, started=entry, files=files)
        return ""

    def sleep(self, seconds):
        if seconds == session.SAVE_EVERY:
            self.saved_before_sleeping.append(session.read())
        self.clock += seconds

    def seen(self):
        return sorted((c["workspace"]["name"], self.MONITORS[c["monitor"]], c["class"], self.folders[str(c["pid"])], c["floating"], c["title"])
                      for c in json.loads(self.output("hyprctl", "clients", "-j")))


class Session(unittest.TestCase):
    def setUp(self):
        self.desk = Desktop()
        self.dir = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(self.dir.cleanup)

        def proc(path):
            """The pid of a /proc path, or None for any other; one the desktop does not know is not ours to read."""
            if not path.startswith("/proc/"):
                return None
            if path.split("/")[2] not in self.desk.environ | self.desk.fds:
                raise PermissionError(path)
            return path.split("/")[2]

        def environ(path, *args, **kwargs):
            if not (pid := proc(path)):
                return open(path, *args, **kwargs)
            return io.StringIO(self.desk.cmdlines[pid] if path.endswith("cmdline") else self.desk.environ.get(pid, ""))

        def readlink(path):
            if not (pid := proc(path)):
                return os.readlink(path)
            return self.desk.cwds[pid] if path.endswith("cwd") else self.desk.fds[pid][int(path.split("/")[-1])]
        scandir = os.scandir
        for patch in (mock.patch.object(session, "output", self.desk.output), mock.patch.object(session, "STATE", self.dir.name + "/state"),
                      mock.patch.object(session.time, "sleep", self.desk.sleep), mock.patch.object(session.time, "monotonic", lambda: self.desk.clock),
                      mock.patch.object(session, "open", environ, create=True),
                      mock.patch.object(session.os, "scandir", lambda path: [types.SimpleNamespace(path=f"{path}/{n}") for n, _ in
                                                                              enumerate(self.desk.fds[pid])] if (pid := proc(path)) else scandir(path)),
                      mock.patch.object(session.os, "readlink", readlink), mock.patch.object(session, "HOME", self.dir.name)):
            patch.start()
            self.addCleanup(patch.stop)

    def save(self, ending=False):
        with mock.patch.object(session, "ending", lambda: ending):
            session.save()
        return json.loads(session.read())

    def file(self, name):
        with open(self.dir.name + "/" + name, "w"):
            return self.dir.name + "/" + name

    def restart(self):
        """Every window is gone; the program starts again."""
        self.desk.clients, self.desk.screens, self.desk.launched = [], {}, []
        session.restore(json.loads(session.read()))

    def test_everything_comes_back_where_it_was(self):
        self.desk.open("foot", "2", "/home/me/año nuevo's; \"x\"")
        self.desk.open("foot", "5", "/etc")
        self.desk.open("foot", "special:scratchpad")
        self.desk.open("chrome-app.hey.com__-Default", "3")
        self.desk.open("org.omarchy.btop", "5", floating=True)
        self.desk.open("md.obsidian.Obsidian", "name:notes")
        self.desk.open("writer", "4", files=[self.file("carta del año's \"x\".odt")])
        self.desk.open("libreoffice-startcenter", "8", files=[self.file("lab.odb")])
        self.desk.open("org.localsend.localsend_app", "6", floating=True, started="localsend")
        self.desk.open("foot", "12", "/srv", monitor="Virtual-2")
        before = self.desk.seen()
        self.save()
        self.restart()
        # Only LibreOffice needed moving: the rest opened in their place, without flashing on screen.
        self.assertEqual((self.desk.seen(), self.desk.moved), (before, 2))

    def test_dialogs_and_unknown_windows_are_not_saved(self):
        self.desk.open("writer", "4", pid=50, floating=True, at=(0, 0))
        self.desk.open("writer", "4", pid=50, at=(9, 9))
        # A floating workspace floats every window, but not the dialogs that float on their own.
        self.desk.floating = {"7"}
        self.desk.open("HEY", "7", pid=60, at=(1, 0))
        self.desk.open("HEY", "7", pid=60, at=(2, 0))
        self.desk.open("HEY", "7", pid=60, floating=True, at=(3, 0))
        self.desk.open("portal", "1")
        self.desk.open("org.omarchy.nvim", "1")
        self.desk.open("foot", "1", mapped=False)
        self.assertEqual([s["entry"] for s in self.save()], ["writer.desktop", "HEY.desktop", "HEY.desktop"])

    def test_floating_windows_of_different_programs_are_all_saved(self):
        for x in (0, 9):
            self.desk.open("foot", "1", floating=True, at=(x, 0))
        self.assertEqual([s["entry"] for s in self.save()], ["foot.desktop"] * 2)

    def test_an_application_is_known_by_the_entry_that_started_it(self):
        self.desk.open("org.localsend.localsend_app", "1", started="localsend")
        # Started from a terminal that came from the launcher: it is not that terminal.
        self.desk.open("unknown.app", "1", started="foot", inherited=True)
        self.desk.open("other.app", "1", started="portal")
        self.desk.open("foot", "1", pid=-1)
        self.desk.open("stranger.app", "1", pid=-2)
        self.assertEqual([(s["entry"], s["document"]) for s in self.save()], [("localsend.desktop", None), ("foot.desktop", None)])

    def test_a_document_is_what_the_title_names_in_your_home(self):
        home, notes, hidden, prefix = self.dir.name, self.file("notes.txt"), self.dir.name + "/.hidden/notes.txt", self.file("notes")
        for folder in ("/.hidden", "/Proyectos", "/web"):
            os.mkdir(home + folder)
        self.file(".hidden/notes.txt")
        with tempfile.NamedTemporaryFile(dir="/tmp", suffix=".txt") as outside:
            for name, title, opened, expected in (
                    ("writer", "notes.txt — Writer", dict(files=[hidden, prefix, home + "/gone.txt", notes]), notes),
                    ("writer", "notes.txt", dict(files=[notes]), notes),
                    ("writer", "notes.txt.bak — Writer", dict(files=[notes]), None),
                    ("writer", "gone.txt — Writer", dict(files=[home + "/gone.txt"]), None),  # deleted while open
                    ("writer", os.path.basename(outside.name), dict(files=[outside.name]), None),  # not in your home
                    ("omawrite", "informe – notes.txt", dict(cmdline=["/usr/bin/omawrite", "notes.txt"], cwd=home), notes),
                    ("folio", "web", dict(folder=home + "/web"), home + "/web"),  # Files works in the folder it shows
                    ("folio", os.path.basename(home), dict(folder=home), None),  # your home is no document
                    ("foot", "web", dict(folder=home + "/web"), None),  # a terminal takes no document
                    ("writer", "notes.txt", dict(pid=-1, files=[notes]), None)):  # another user's, not to be read
                self.desk.clients, self.desk.fds = [], {}
                self.desk.open(name, "1", title=title, **opened)
                self.assertEqual(self.save()[0]["document"], expected, title)

    def test_a_document_that_is_gone_is_not_asked_for(self):
        self.desk.open("writer", "4", files=[self.file("a.odt")])
        self.desk.open("writer", "5", files=[self.file("b.odt")])
        self.save()
        os.remove(self.dir.name + "/a.odt")
        self.restart()
        self.assertEqual(self.desk.documents, [self.dir.name + "/b.odt"])

    def test_the_dialogs_that_came_with_a_window_go_with_it(self):
        self.desk.tips = True
        self.desk.open("stray", "1", floating=True)
        self.desk.open("soffice", "6", pid=self.desk.LIBREOFFICE, floating=True)  # another document's, elsewhere
        self.desk.open("calc", "1", pid=self.desk.LIBREOFFICE, floating=True, tags=["omarchy-mode-floated"])  # a window
        session.restore([{"entry": "writer.desktop", "workspace": "4", "monitor": "Virtual-1", "folder": "/", "document": None}])
        self.assertEqual([(c["workspace"]["name"], c["class"]) for c in self.desk.clients],
                         [("1", "stray"), ("6", "soffice"), ("1", "calc"), ("4", "writer"), ("4", "soffice")])

    def test_a_window_closed_while_the_rest_open_does_not_hide_the_next(self):
        launch = self.desk.output

        def closing(*command):
            if "HEY" in " ".join(command):
                self.desk.clients = [c for c in self.desk.clients if c["class"] != "foot"]  # closed by hand
            return launch(*command)
        with mock.patch.object(session, "output", closing):
            session.restore([{"entry": e, "workspace": w, "monitor": "Virtual-1", "folder": "/", "document": None}
                             for e, w in (("foot.desktop", "2"), ("HEY.desktop", "3"))])
        self.assertLess(self.desk.clock, session.OPEN_LIMIT)

    def test_a_late_document_still_goes_to_its_place(self):
        a, b, c, other = self.file("a.odt"), self.file("b.odt"), self.file("c.odt"), self.file("other.odt")
        self.desk.recovering = True
        late = session.restore([{"entry": "writer.desktop", "workspace": w, "monitor": "Virtual-1", "folder": "/", "document": d}
                                for w, d in (("4", a), ("5", b), ("6", c))]
                               + [{"entry": "foot.desktop", "workspace": "2", "monitor": "Virtual-1", "folder": "/", "document": None}])
        self.assertEqual(self.desk.launched, ["foot", "writer", "writer", "writer"])  # documents last
        # The questions answered, LibreOffice opens them where you are, in its own order; you open two of your own.
        for files in ([b], [], [other], [a]):
            self.desk.open("writer", "1", pid=self.desk.LIBREOFFICE, files=files)
        late()
        self.desk.clock += session.LATE_LIMIT
        self.desk.open("writer", "1", pid=self.desk.LIBREOFFICE, files=[c])  # too late: you opened it yourself
        late()
        self.assertEqual(sorted((c["workspace"]["name"], c["title"]) for c in self.desk.clients if c["class"] == "writer"),
                         [("1", "c.odt — writer"), ("1", "other.odt — writer"), ("1", "writer"), ("4", "a.odt — writer"), ("5", "b.odt — writer")])

    def test_a_document_already_open_goes_where_that_document_was(self):
        letter = self.file("letter.odt")
        self.desk.open("writer", "1", pid=self.desk.LIBREOFFICE, files=[letter])
        session.restore([{"entry": "writer.desktop", "workspace": w, "monitor": "Virtual-1", "folder": "/", "document": d}
                         for w, d in (("7", None), ("4", letter))])
        self.assertEqual(sorted((c["workspace"]["name"], c["title"]) for c in self.desk.clients if c["class"] == "writer"),
                         [("4", "letter.odt — writer"), ("7", "writer")])

    def test_a_window_that_came_with_another_is_not_opened_again(self):
        self.desk.each = {"HEY": 2}
        session.restore([{"entry": "HEY.desktop", "workspace": w, "monitor": "Virtual-1", "folder": "/", "document": None} for w in ("3", "6")])
        self.assertEqual((self.desk.launched, sorted(c["workspace"]["name"] for c in self.desk.clients)), (["HEY"], ["3", "6"]))

    def test_windows_are_saved_from_left_to_right(self):
        for x in (900, 10, 400):
            self.desk.open("foot", "1", f"/{x}", at=(x, 0))
        self.assertEqual([s["folder"] for s in self.save()], ["/10", "/400", "/900"])

    def test_a_service_restart_opens_and_moves_nothing(self):
        self.desk.open("foot", "5", "/b", at=(9, 0))
        self.desk.open("foot", "2", "/a", at=(0, 0))
        self.save()
        before = self.desk.seen()
        session.restore(json.loads(session.read()))
        self.assertEqual((self.desk.seen(), self.desk.launched), (before, []))

    def test_what_does_not_open_does_not_stop_the_rest(self):
        session.restore([{"entry": e, "workspace": "1", "monitor": "DP-9", "folder": "/", "document": None}
                         for e in ("gone.desktop", "broken.desktop", "foot.desktop")])
        self.assertEqual(self.desk.launched, ["gone", "broken", "foot"])
        self.assertEqual([c["class"] for c in self.desk.clients], ["foot"])

    def test_windows_closed_by_the_shutdown_stay_saved(self):
        self.desk.open("foot", "2")
        saved = self.save()
        self.desk.clients = []
        self.assertEqual(self.save(ending=True), saved)
        self.assertEqual(self.save(), [])

    def test_an_unchanged_desktop_is_not_written_again(self):
        self.desk.open("foot", "2")
        self.save()
        with mock.patch.object(session.os, "replace") as replace:
            self.save()
        replace.assert_not_called()

    def test_how_an_ending_session_is_recognised(self):
        for omarchy, system, expected in ((0, "running\n", True), (1, "stopping\n", True), (1, "running\n", False)):
            answers = {"pgrep": mock.Mock(returncode=omarchy), "systemctl": mock.Mock(stdout=system)}
            with mock.patch.object(session.subprocess, "run", lambda command, **_: answers[command[0]]):
                self.assertEqual(session.ending(), expected)

    def test_it_restores_and_then_saves_on_every_event(self):
        os.makedirs(self.dir.name + "/hypr/sig")
        server = socket.socket(socket.AF_UNIX)
        self.addCleanup(server.close)
        server.bind(self.dir.name + "/hypr/sig/.socket2.sock")
        server.listen()

        saved, letter = threading.Event(), self.file("letter.odt")

        def hyprland():
            connection = server.accept()[0]
            saved.wait(5)  # restored: what was late shows up now
            self.desk.open("writer", "1", pid=self.desk.LIBREOFFICE, files=[letter])
            connection.sendall(b"openwindow>>1,2,writer,letter\n")
            connection.close()
        threading.Thread(target=hyprland, daemon=True).start()
        with open(session.STATE, "w") as f:
            json.dump([{"entry": "foot.desktop", "workspace": "2", "monitor": "Virtual-1", "folder": "/", "document": None},
                       {"entry": "writer.desktop", "workspace": "4", "monitor": "Virtual-1", "folder": "/", "document": letter}], f)
        self.desk.recovering, save, saves = True, session.save, []

        def saving():
            save()
            saves.append(saved.set())
        with mock.patch.dict(os.environ, XDG_RUNTIME_DIR=self.dir.name, HYPRLAND_INSTANCE_SIGNATURE="sig"), \
                mock.patch.object(session, "save", saving), mock.patch.object(session, "ending", lambda: False):
            session.main()
        self.assertEqual(self.desk.seen(), [("2", "Virtual-1", "foot", "/", False, "foot"), ("4", "Virtual-1", "", "/home/me", True, ""),
                                            ("4", "Virtual-1", "writer", "/home/me", False, "letter.odt — writer")])
        self.assertEqual(len(saves), 2)  # once restored, once for the event
        # Saved as soon as it came, before waiting for more.
        self.assertEqual([[s["workspace"] for s in json.loads(state)] for state in self.desk.saved_before_sleeping], [["2", "4"]])


if __name__ == "__main__":
    counter = trace.Trace(count=1, trace=0)
    counter.runfunc(loader.exec_module, session)
    result = counter.runfunc(unittest.main, exit=False, argv=sys.argv[:1], verbosity=0).result
    lines = trace._find_executable_linenos(PROGRAM)
    missed = sorted(set(lines) - {None} - {line for file, line in counter.results().counts if file == PROGRAM})
    covered = 100 - 100 * len(missed) // len(lines)
    print(f"coverage {covered} %, lines never run: {missed}")
    sys.exit(not result.wasSuccessful() or result.testsRun == 0 or covered < 90)
