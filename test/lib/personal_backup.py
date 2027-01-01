"""Run by test/personal-backup.sh."""

import contextlib
import glob
import importlib.util
import io
import json
import os
import subprocess
import tempfile
import time
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
spec = importlib.util.spec_from_file_location("backup", os.path.join(ROOT, "server-vm/provisioner/personal-backup.py"))
backup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(backup)

VOLUMES = "/home/k3s/storage"
LIMITS = {"files": 50, "megabytes": 1}


def uid(i):
    return f"00000000-0000-0000-0000-{i:012d}"


class Cluster:
    """Two apps with a volume each, and whatever a test makes of it."""

    def __init__(self):
        self.said = None
        self.spaces = [{"metadata": {"name": f"p-{n}", "uid": uid(i), "annotations": {backup.REPOSITORY: f"a.example/{n}"}}} for i, n in enumerate("ab")]
        self.claims = [
            {"metadata": {"name": "data", "namespace": f"p-{n}", "uid": uid(10 + i)}, "spec": {"volumeName": f"pv-{n}"}} for i, n in enumerate("ab")
        ]
        self.disks = [
            {"metadata": {"name": f"pv-{n}"}, "spec": {"hostPath": {"path": f"{VOLUMES}/pvc-{n}"}, "claimRef": {"uid": uid(10 + i)}}}
            for i, n in enumerate("ab")
        ]

    def get(self, kind, *_):
        return {"namespaces": self.spaces, "persistentvolumeclaims": self.claims, "persistentvolumes": self.disks}[kind]

    def tell(self, _, data):
        self.said = {key: json.loads(value) for key, value in data.items()}


class Store:
    def __init__(self, *ids):
        self.have, self.erased, self.broken = list(ids), [], False

    def ids(self):
        return self.have

    def erase(self, id):
        if self.broken:
            raise backup.Failed("rclone 1")
        self.erased.append(id)


def refuses(case, words, what, *args):
    with case.assertRaises(backup.Failed) as no:
        what(*args)
    case.assertIn(words, str(no.exception))


class Tests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.dir = folder.name
        quiet = contextlib.redirect_stdout(io.StringIO())
        quiet.__enter__()
        self.addCleanup(quiet.__exit__, None, None, None)

    def test_time_runs_out_for_all_children(self):
        began = time.monotonic()
        mark = f"{os.getpid()}.5"
        refuses(self, "longer than 0.01 minutes", backup.call, ["sh", "-c", f"(trap '' TERM; sleep {mark}) & sleep {mark}"], backup.Budget(0.01))
        self.assertLess(time.monotonic() - began, 40)
        left = []
        for path in glob.glob("/proc/[0-9]*/cmdline"):
            with contextlib.suppress(OSError), open(path, "rb") as line:
                if line.read() == f"sleep\0{mark}\0".encode():
                    left.append(path)
        self.assertEqual(left, [])

    def test_a_command_gets_only_the_environment_meant_for_it(self):
        os.environ["SECRET_OF_ROOT"] = "x"
        said = backup.call(["env"], backup.Budget(1), {"ONE": "1"})[1].decode()
        self.assertIn("ONE=1", said)
        self.assertNotIn("SECRET_OF_ROOT", said)

    def test_an_error_says_nothing_of_the_app(self):
        with self.assertRaises(backup.Failed) as no:
            backup.call(["sh", "-c", "echo 'a\x1b[2Jfile' >&2; exit 7"], backup.Budget(1))
        self.assertEqual(str(no.exception), "sh 7")

    def test_volumes(self):
        cluster = Cluster()
        apps = backup.apps_of(cluster, VOLUMES)
        self.assertEqual({a.name: a.volumes for a in apps.values()}, {"p-a": {"data": "pvc-a"}, "p-b": {"data": "pvc-b"}})
        self.assertEqual(apps["p-a"].id, f"p-a.{uid(0)}")
        # Whatever a volume says, only a directory right below the place is read.
        for path in ("/etc", "/", "", f"{VOLUMES}", f"{VOLUMES}/", f"{VOLUMES}/..", f"{VOLUMES}/.", f"{VOLUMES}/../x", f"{VOLUMES}/a/b", f"{VOLUMES}/-x", f"{VOLUMES}/a\nb"):
            cluster = Cluster()
            cluster.disks[0]["spec"]["hostPath"]["path"] = path
            apps = backup.apps_of(cluster, VOLUMES)
            self.assertIn("not in", apps["p-a"].problem or "", path)
            self.assertEqual((apps["p-a"].volumes, apps["p-b"].problem), ({}, None))
        cluster = Cluster()
        cluster.claims[0]["spec"]["volumeName"] = "pv-b"
        self.assertIn("another claim", backup.apps_of(cluster, VOLUMES)["p-a"].problem)
        cluster.claims[0]["spec"]["volumeName"] = "pv-gone"
        self.assertIsNotNone(backup.apps_of(cluster, VOLUMES)["p-a"].problem)
        cluster.claims[0]["spec"] = {}
        self.assertEqual((backup.apps_of(cluster, VOLUMES)["p-a"].problem, backup.apps_of(cluster, VOLUMES)["p-a"].volumes), (None, {}))

    def measure(self):
        return backup.measure(self.dir, ["v"], LIMITS, backup.Budget(1))

    def test_what_is_too_large(self):
        volume = os.path.join(self.dir, "v")
        os.mkdir(volume)
        os.symlink("/", os.path.join(volume, "all"))
        os.symlink("/dev/zero", os.path.join(volume, "endless"))
        os.mkfifo(os.path.join(volume, "waits"))
        self.assertEqual(self.measure(), (3, 0))
        with open(os.path.join(volume, "holes"), "wb") as file:
            file.truncate(2**40)
        refuses(self, "more than 1 MB", self.measure)
        os.unlink(os.path.join(volume, "holes"))
        for i in range(60):
            os.mkdir(os.path.join(volume, str(i)))
        refuses(self, "more than 50 files", self.measure)
        os.rename(volume, volume + "2")
        os.symlink("v2", volume)
        refuses(self, "no directory", self.measure)

    def test_live_files_are_never_read(self):
        def enter():
            with backup.Snapshot("/proc/sys/kernel", self.dir):
                self.fail("without a snapshot")

        refuses(self, "not on btrfs", enter)

    def reports(self, cluster):
        return backup.Reports({"state": self.dir}, cluster)

    def test_a_deleted_app_keeps_its_backups_for_a_while(self):
        cluster = Cluster()
        a, b = (f"p-{n}.{uid(i)}" for i, n in enumerate("ab"))
        reports, store = self.reports(cluster), Store(a, b)
        reports.apps = {id: {"name": id[:3], "saved": "2026-12-31T21:00:00Z", "problem": None, "note": None} for id in (a, b)}
        del cluster.spaces[0]
        apps = backup.apps_of(cluster, VOLUMES)
        backup.erase_gone(store, reports, apps, 30)
        self.assertEqual((store.erased, set(reports.apps)), ([], {a, b}))
        self.assertIn("it was deleted", reports.apps[a]["note"])
        for days, erased in ((29, []), (31, [a])):
            reports.apps[a]["gone"] = backup.text(backup.now() - backup.datetime.timedelta(days=days))
            store.broken = days == 31
            backup.erase_gone(store, reports, apps, 30)
            if store.broken:
                self.assertIn("could not be erased", reports.apps[a]["problem"])
                store.broken = False
                backup.erase_gone(store, reports, apps, 30)
            self.assertEqual(store.erased, erased)
        self.assertEqual(set(reports.apps), {b})
        reports.write()
        self.assertEqual(set(cluster.said), {"all", b})
        self.assertEqual(self.reports(cluster).apps, reports.apps)

    def test_one_that_breaks_does_not_stop_the_next(self):
        cluster = Cluster()
        reports, store = self.reports(cluster), Store()
        seen = []

        def save(_store, app, *_):
            seen.append(app.name)
            if app.name == "p-a":
                raise ZeroDivisionError("a file's name")

        was, backup.save = backup.save, save
        self.addCleanup(setattr, backup, "save", was)
        for app in backup.apps_of(cluster, VOLUMES).values():
            backup.one(store, reports, app, self.dir, LIMITS, 1)
        self.assertEqual(seen, ["p-a", "p-b"])
        a, b = reports.apps.values()
        self.assertEqual((a["saved"], a["problem"]), (None, "the program broke: ZeroDivisionError"))
        self.assertTrue(b["saved"] and not b["problem"])

    def test_the_store(self):
        settings = {"to": "s3:https://s3.example.com/personal/apps", "region": "r"}
        for name, value in (("passwordFile", "m" * 32), ("keyFile", "key"), ("secretFile", "word")):
            settings[name] = os.path.join(self.dir, name)
            with open(settings[name], "w") as file:
                file.write(value + "\n")
        store = backup.Store(settings)
        self.assertEqual(store.bucket, "personal/apps")
        a, b = f"p-a.{uid(0)}", f"p-a.{uid(1)}"
        self.assertNotEqual(store.password(a), store.password(b))
        # A change here makes every backup that exists unreadable.
        self.assertEqual(store.password(a), "92e1bf7db89ba24784ec54c42d31fe782ac1fa2ea167dd6077afddc57e6e85c6")
        for bad in ("", "..", "p-a", f"{a}/x", f"../{a}", f"{a}\n"):
            refuses(self, "no such app", store.erase, bad)
            refuses(self, "no such app", store.restic, bad, backup.Budget(1), "snapshots")
        with open(settings["passwordFile"], "w") as file:
            file.write("short")
        refuses(self, "shorter than 32", backup.Store, settings)
        os.unlink(settings["passwordFile"])
        refuses(self, "passwordFile: No such file", backup.Store, settings)


if __name__ == "__main__":
    unittest.main()
