"""Read-only simulator routes for the package service. No standalone listener."""
from datetime import datetime
import json
import os
from pathlib import Path
import plistlib
import re
import stat
from xml.parsers.expat import ExpatError
import zipfile
import zlib
from wsgiref.util import FileWrapper

from publish_bundle import unpack

VERSION = r"[0-9]+(?:\.[0-9]+){1,3}"
BUILD = r"[1-9][0-9]{0,9}"
PACKAGE = re.compile(rf"([A-Za-z0-9][A-Za-z0-9_.-]*)-Simulator-arm64-({VERSION})-({BUILD})\.zip")
PREFIX = "/api/simulator-packages/"
ERRORS = {"INVALID_ARGUMENT": "400 Bad Request", "APP_NOT_FOUND": "404 Not Found",
          "BUILD_NOT_FOUND": "404 Not Found", "BUILD_MISMATCH": "409 Conflict",
          "BUILD_RETIRED": "410 Gone", "STORAGE_UNAVAILABLE": "503 Service Unavailable"}


class Problem(Exception):
    pass


def require(condition, code="INVALID_ARGUMENT"):
    if not condition:
        raise Problem(code)


def selector(row):
    return f"{row['version']}({row['build']})"


def filename(code, row):
    return f"{code}-Simulator-arm64-{row['version']}-{row['build']}.zip"


def choose(record, version):
    rows = record.get("versions", [])
    if version == "latest":
        require(rows, "BUILD_NOT_FOUND")
        return rows[0]
    for row in rows:
        if selector(row) == version:
            require(row["bundleID"] == record["bundleID"], "BUILD_MISMATCH")
            return row
    if version in record.get("retired", []):
        raise Problem("BUILD_RETIRED")
    raise Problem("BUILD_NOT_FOUND")


class SimulatorAPI:
    """Pass the existing service's catalog function and configured public origin."""

    def __init__(self, root, origin, catalog):
        self.root = Path(root)
        self.origin = origin.rstrip("/")
        if not re.fullmatch(r"https?://[^@/?#\s]+", self.origin):
            raise ValueError("Expected a public origin without a path")
        self.catalog = catalog

    def records(self):
        try:
            records = json.loads((self.root / "versions.json").read_bytes())
        except (OSError, ValueError) as exc:
            raise Problem("STORAGE_UNAVAILABLE") from exc
        require(isinstance(records, dict) and records, "STORAGE_UNAVAILABLE")
        return records

    def path(self, item, row):
        app, code = item["app_name"], item["code"]
        require(len(app) <= 80 and re.fullmatch(r"[a-z0-9]+(?:_[a-z0-9]+)*_ios", app)
                and re.fullmatch(r"[A-Z0-9]+", code)
                and len(row["version"]) <= 48 and re.fullmatch(VERSION, row["version"])
                and re.fullmatch(BUILD, row["build"]) and re.fullmatch("[0-9a-f]{64}", row["sha256"])
                and type(row["size_bytes"]) is int and 0 < row["size_bytes"] <= 2**30
                and isinstance(row["bundleID"], str) and row["bundleID"]
                and re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?Z",
                                 row["create_time"])
                and all(isinstance(row[k], str) for k in ("app", "checkout", "branch", "commit", "scheme")),
                "BUILD_MISMATCH")
        datetime.fromisoformat(row["create_time"][:-1])
        path = self.root
        for part in ("history", app, row["version"], row["sha256"]):
            path /= part
            require(stat.S_ISDIR(path.lstat().st_mode), "BUILD_MISMATCH")
        path /= row["build"] + ".app.zip"
        info = path.lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_size == row["size_bytes"], "BUILD_MISMATCH")
        return path

    def entries(self):
        records = self.records()
        for item in self.catalog():
            code = item["code"]
            row = records.get(f"{code}-Simulator-arm64.app", {})
            if row.get("versions"):
                require(row["app_name"] == item["app_name"] and row["code"] == code
                        and isinstance(row["versions"], list)
                        and all(row[k] == row["versions"][0][k]
                                for k in ("version", "build", "sha256", "bundleID")), "BUILD_MISMATCH")
            yield item, row

    def listing(self):
        result = []
        for item, record in self.entries():
            if record.get("versions"):
                row = choose(record, "latest")
                path = self.path(item, row)
                item = dict(item, filename=filename(item["code"], row), disk_filename=path.name,
                            version=row, package_type="app", file_exists=True,
                            available=item["configured_available"])
            result.append(item)
        return dict(base_path=self.root.name, base_path_exists=True, simulators=result)

    def resolve(self, data):
        require(isinstance(data, dict) and data.get("target") == "simulator"
                and not set(data) - {"target", "app_names", "limit", "version"}
                and not ("version" in data and "limit" in data))
        apps = data.get("app_names")
        require(isinstance(apps, list) and len(apps) == 1 and isinstance(apps[0], str)
                and len(apps[0]) <= 80 and re.fullmatch(r"[a-z0-9]+(?:_[a-z0-9]+)*_ios", apps[0]))
        version, limit = data.get("version", "latest"), data.get("limit", 1)
        require(type(limit) is int and 1 <= limit <= 50)
        require(isinstance(version, str) and (version == "latest" or (
            len(version.partition("(")[0]) <= 48 and re.fullmatch(rf"{VERSION}\({BUILD}\)", version))))
        for item, record in self.entries():
            if item["app_name"] != apps[0] or not item["configured_available"]:
                continue
            row = choose(record, version)
            self.path(item, row)
            name = filename(item["code"], row)
            result = dict(app_name=apps[0], target="simulator", code=item["code"], filename=name,
                          version=row, package_type="app", url=self.origin + PREFIX + name, note="")
            if "limit" in data:
                result["versions"] = record["versions"][:min(limit, 20)]
                seen = {selector(row)}
                previous = row
                for older in result["versions"][1:]:
                    self.path(item, older)
                    require(older["bundleID"] == row["bundleID"] and selector(older) not in seen
                            and datetime.fromisoformat(older["create_time"][:-1])
                            <= datetime.fromisoformat(previous["create_time"][:-1]), "BUILD_MISMATCH")
                    seen.add(selector(older))
                    previous = older
            return dict(target="simulator", results=[result], failed=[], message="OK")
        raise Problem("APP_NOT_FOUND")

    def download(self, name):
        match = PACKAGE.fullmatch(name)
        require(match and len(match[2]) <= 48)
        for item, record in self.entries():
            if item["code"] != match[1] or not item["configured_available"]:
                continue
            row = choose(record, f"{match[2]}({match[3]})")
            path = self.path(item, row)
            stream = path.open("rb")
            try:
                require(os.fstat(stream.fileno()).st_size == row["size_bytes"], "BUILD_MISMATCH")
                with zipfile.ZipFile(stream) as z:
                    info = plistlib.loads(z.read(row["app"] + "/Info.plist"))
                    launcher = z.getinfo(row["app"] + "/" + info["CFBundleExecutable"])
                    require((launcher.external_attr >> 16) & 0o111
                            and info["DTPlatformName"] == "iphonesimulator"
                            and info["CFBundleIdentifier"] == row["bundleID"]
                            and info["CFBundleShortVersionString"] == row["version"]
                            and info["CFBundleVersion"] == row["build"], "BUILD_MISMATCH")
                require(unpack(stream, Path(row["app"]), write=False) == row["sha256"], "BUILD_MISMATCH")
                stream.seek(0)
                return stream, row["size_bytes"]
            except Exception:
                stream.close()
                raise
        raise Problem("APP_NOT_FOUND")

    def __call__(self, env, start_response):
        """WSGI handler for the three simulator operations only. Dispatch batches upstream."""
        path, method = env["PATH_INFO"], env["REQUEST_METHOD"]
        status = "200 OK"
        try:
            if method == "GET" and path == "/api/simulators":
                body = self.listing()
            elif method == "POST" and path == "/api/download-url":
                try:
                    length = int(env.get("CONTENT_LENGTH") or 0)
                    require(0 < length <= 8192)
                    data = json.loads(env["wsgi.input"].read(length))
                except ValueError as exc:
                    raise Problem("INVALID_ARGUMENT") from exc
                body = self.resolve(data)
            elif method == "GET" and path.startswith(PREFIX):
                stream, size = self.download(path[len(PREFIX):])
                start_response(status, [("Content-Type", "application/zip"), ("Content-Length", str(size))])
                return FileWrapper(stream, 1024 * 1024)
            else:
                raise Problem("INVALID_ARGUMENT")
        except (Problem, OSError, KeyError, ValueError, TypeError, AttributeError,
                zipfile.BadZipFile, plistlib.InvalidFileException, ExpatError, zlib.error, EOFError) as exc:
            code = "STORAGE_UNAVAILABLE" if isinstance(exc, OSError) else "BUILD_MISMATCH"
            if isinstance(exc, Problem):
                code = str(exc)
            if path == "/api/simulators":
                code = "STORAGE_UNAVAILABLE"
            status = ERRORS[code]
            body = {"detail": {"code": code, "message": code.replace("_", " ").capitalize()}}
        payload = json.dumps(body).encode()
        start_response(status, [("Content-Type", "application/json"), ("Content-Length", str(len(payload)))])
        return [payload]
