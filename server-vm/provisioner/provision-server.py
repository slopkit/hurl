#!/usr/bin/env python3
"""Privileged SlopKit Push provisioner HTTP service.

Runs on the cluster host (server VM or omega) with the k3s admin kubeconfig and
executes server-vm/provisioner/provision-app.sh on behalf of deploy jobs that
authenticate with a per-app provisioning token. Deploy jobs never receive the
admin kubeconfig.

Configuration (environment):
  PUSH_PROVISION_TOKENS_FILE  JSON object mapping app name -> token or
                               {"token": "...", "registry": "<project path>"}
                               ("registry" is the registry project prefix whose
                               image repositories the app may import)
  PUSH_ADMIN_KUBECONFIG       admin kubeconfig path
  PUSH_PROVISION_HELPER       path to provision-app.sh
  PUSH_K3S_BIN                k3s binary for image import/pull
  PUSH_API_SERVER             API server URL written into issued kubeconfigs
  PUSH_PROVISION_HOST         listen address (default 127.0.0.1)
  PUSH_PROVISION_PORT         listen port (default 7878)
  PUSH_PROVISION_MAX_UPLOAD   max image tar bytes (default 4 GiB)
  PUSH_PROVISION_NEW_APPS     JSON file that opens a second port, where a server
                              such as Pile makes new apps (new_apps.py). Needs
                              PyJWT with cryptography. Off without it.
  PUSH_PROVISION_PREVIEWS_PORT  opens one more port that answers only what previews
                              need, for a proxy on the internet. Off without it.
  PUSH_PROVISION_PREVIEWS_HOST  its listen address (default 127.0.0.1)
  PUSH_PRIVILEGED_APPS        apps whose pods may be privileged. That port refuses
                              them
"""

import hmac
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HELPER = os.environ.get(
    "PUSH_PROVISION_HELPER",
    os.path.join(os.path.dirname(os.path.abspath(__file__)), "provision-app.sh"),
)
MAX_JSON_BYTES = 64 * 1024
MAX_UPLOAD_BYTES = int(os.environ.get("PUSH_PROVISION_MAX_UPLOAD", 4 * 1024**3))
PREVIEW_PATHS = ("/v1/preview/ensure", "/v1/preview/credential", "/v1/preview/data", "/v1/preview/remove")
PREVIEW_RE = re.compile(r"^[a-z0-9]([a-z0-9-]*[a-z0-9])?-rev-[a-z0-9]([a-z0-9-]*[a-z0-9])?$")


def load_tokens(path):
    if not path:
        sys.exit("PUSH_PROVISION_TOKENS_FILE is not set")
    try:
        with open(path, "r", encoding="utf-8") as handle:
            data = json.load(handle)
    except OSError as exc:
        sys.exit(f"cannot read {path}: {exc}")
    except json.JSONDecodeError as exc:
        sys.exit(f"cannot parse {path}: {exc}")
    if not isinstance(data, dict) or not data:
        sys.exit(f"{path} must be a JSON object mapping app name to token")
    tokens = {}
    for app, entry in data.items():
        if isinstance(entry, str):
            token, registry = entry, ""
        elif isinstance(entry, dict):
            token = entry.get("token")
            registry = entry.get("registry", "")
        else:
            sys.exit(f"invalid token entry for app {app!r} in {path}")
        if not isinstance(app, str) or not isinstance(token, str) or len(token) < 8:
            sys.exit(f"invalid token entry for app {app!r} in {path}")
        if not isinstance(registry, str):
            sys.exit(f"invalid registry prefix for app {app!r} in {path}")
        if token in tokens:
            sys.exit(f"duplicate provisioning token in {path}")
        tokens[token] = {"app": app, "registry": registry.rstrip("/")}
    return tokens


TOKENS = load_tokens(os.environ.get("PUSH_PROVISION_TOKENS_FILE"))
NEW_APPS = None


def identities():
    """Tokens that count now: those of the file, and of apps made since."""
    return {**TOKENS, **(NEW_APPS.identities if NEW_APPS else {})}


def helper_env():
    env = os.environ.copy()
    return env


def run_helper(args, stdin_file=None):
    """Run the privileged helper; return (exit_code, stdout, stderr)."""
    if stdin_file is None:
        proc = subprocess.run(
            ["bash", HELPER, *args],
            capture_output=True,
            text=True,
            env=helper_env(),
        )
    else:
        proc = subprocess.run(
            ["bash", HELPER, *args],
            stdin=stdin_file,
            capture_output=True,
            text=True,
            env=helper_env(),
        )
    return proc.returncode, proc.stdout, proc.stderr


def app_owns_repo(app, registry, repo):
    """A pushed image may only live under the app's registry project prefix.

    Accepted repositories are <registry>/<app>, <registry>/<app>/<component>
    and the same with a preview name (<app>-rev-<slug>). A configured registry
    prefix pins the project path, so another project's repository that merely
    ends in the app name is rejected.
    """
    repo = repo.strip("/")
    if registry:
        prefix = registry + "/"
        if not repo.startswith(prefix):
            return False
        repo = repo[len(prefix) :]
    parts = repo.split("/")
    if len(parts) not in (1, 2):
        return False
    if not re.fullmatch(rf"{re.escape(app)}(-rev-[a-z0-9-]+)?", parts[0]):
        return False
    if len(parts) == 2 and not re.fullmatch(r"[a-z0-9]([a-z0-9-]*[a-z0-9])?", parts[1]):
        return False
    return True


def validate_image_tar(path, app, registry):
    try:
        with tarfile.open(path, mode="r:*") as archive:
            member = archive.getmember("manifest.json")
            manifest = json.load(archive.extractfile(member))
    except (tarfile.TarError, KeyError, json.JSONDecodeError, OSError) as exc:
        return f"not a docker-archive image tar: {exc}"
    if not isinstance(manifest, list) or not manifest:
        return "image tar manifest.json has no entries"
    seen_tag = False
    for entry in manifest:
        tags = entry.get("RepoTags") or []
        for tag in tags:
            seen_tag = True
            repo = tag.rsplit(":", 1)[0] if ":" in tag else tag
            if not app_owns_repo(app, registry, repo):
                return f"image tag {tag!r} does not belong to app {app!r}"
    if not seen_tag:
        return "image tar has no RepoTags to verify against the app"
    return None


class Handler(BaseHTTPRequestHandler):
    server_version = "push-provisioner"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))
        sys.stderr.flush()

    def send_json(self, status, payload):
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def fail(self, status, message):
        self.send_json(status, {"error": message})

    def authenticate(self):
        header = self.headers.get("Authorization", "")
        if not header.startswith("Bearer "):
            self.fail(401, "missing bearer token")
            return None
        token = header[len("Bearer ") :].strip().encode()
        for expected, identity in identities().items():
            if hmac.compare_digest(token, expected.encode()):
                return identity
        self.fail(401, "invalid provisioning token")
        return None

    def read_json(self, app):
        length = self.headers.get("Content-Length")
        if length is None:
            self.fail(411, "Content-Length required")
            return None
        try:
            size = int(length)
        except ValueError:
            self.fail(400, "invalid Content-Length")
            return None
        if size < 0 or size > MAX_JSON_BYTES:
            self.fail(413, "request body too large")
            return None
        raw = self.rfile.read(size)
        try:
            body = json.loads(raw or b"{}")
        except json.JSONDecodeError:
            self.fail(400, "invalid JSON body")
            return None
        if not isinstance(body, dict):
            self.fail(400, "JSON body must be an object")
            return None
        caller_app = body.get("app")
        if caller_app is not None and caller_app != app:
            self.fail(403, "token does not belong to that app")
            return None
        return body

    def require_preview(self, app, body):
        preview = body.get("preview")
        if not isinstance(preview, str) or not preview.startswith(app + "-rev-"):
            self.fail(400, "preview must be a preview of the token's app")
            return None
        if not PREVIEW_RE.match(preview):
            self.fail(400, "invalid preview name")
            return None
        return preview

    def helper_failure(self, code, stderr, stdout=""):
        detail = (stderr or stdout or "helper failed").strip()
        if code == 2:
            self.fail(400, detail)
        elif code == 3:
            self.fail(404, "preview not found")
        else:
            self.fail(500, detail)

    def do_GET(self):
        if self.path == "/healthz":
            self.send_json(200, {"ok": True})
            return
        self.fail(404, "not found")

    def do_POST(self):
        identity = self.authenticate()
        if identity is None:
            return
        app = identity["app"]

        if self.path in PREVIEW_PATHS:
            self.handle_preview(app, self.path.rsplit("/", 1)[-1])
            return
        if self.path == "/v1/images/pull":
            self.handle_pull(app)
            return
        if self.path == "/v1/images/import":
            self.handle_import(identity)
            return
        if self.path == "/v1/welcome/refresh":
            self.handle_welcome(app)
            return
        self.fail(404, "not found")

    def handle_preview(self, app, action):
        body = self.read_json(app)
        if body is None:
            return
        preview = self.require_preview(app, body)
        if preview is None:
            return

        if action == "ensure":
            code, _, stderr = run_helper(["ensure-preview", app, preview])
            if code != 0:
                self.helper_failure(code, stderr)
                return
            action = "credential"

        if action == "credential":
            code, out, stderr = run_helper(["preview-credential", app, preview])
            if code != 0:
                self.helper_failure(code, stderr)
                return
            if not out.strip():
                self.fail(500, "provisioner produced an empty kubeconfig")
                return
            self.send_json(200, {"kubeconfig": out})
            return

        if action == "data":
            fresh = body.get("fresh", False)
            if not isinstance(fresh, bool):
                self.fail(400, "fresh must be true or false")
                return
            code, out, stderr = run_helper(["copy-data", app, preview, *(["--fresh"] if fresh else [])])
            sys.stderr.write(stderr)
            if code == 3:
                self.fail(409, stderr.strip())
                return
            if code != 0:
                self.helper_failure(code, stderr)
                return
            self.send_json(200, json.loads(out))
            return

        if action == "remove":
            code, _, stderr = run_helper(["remove-preview", app, preview])
            if code != 0:
                self.helper_failure(code, stderr)
                return
            self.send_json(200, {"removed": True})
            return

        self.fail(400, "unknown preview action")

    def handle_pull(self, app):
        body = self.read_json(app)
        if body is None:
            return
        image = body.get("image")
        platform = body.get("platform")
        if not isinstance(image, str) or not isinstance(platform, str):
            self.fail(400, "image and platform are required")
            return
        code, out, stderr = run_helper(["image-pull", image, platform])
        if code != 0:
            self.helper_failure(code, stderr, out)
            return
        self.send_json(200, {"pulled": image})

    def handle_import(self, identity):
        app = identity["app"]
        length = self.headers.get("Content-Length")
        if length is None:
            self.fail(411, "Content-Length required")
            return
        try:
            size = int(length)
        except ValueError:
            self.fail(400, "invalid Content-Length")
            return
        if size <= 0 or size > MAX_UPLOAD_BYTES:
            self.fail(413, "image upload size out of range")
            return

        tmp = tempfile.NamedTemporaryFile(prefix="push-image-", suffix=".tar", delete=False)
        try:
            remaining = size
            while remaining > 0:
                chunk = self.rfile.read(min(1024 * 1024, remaining))
                if not chunk:
                    self.fail(400, "truncated image upload")
                    return
                tmp.write(chunk)
                remaining -= len(chunk)
            tmp.close()

            problem = validate_image_tar(tmp.name, app, identity["registry"])
            if problem:
                self.fail(400, problem)
                return

            with open(tmp.name, "rb") as handle:
                code, out, stderr = run_helper(["image-import"], stdin_file=handle)
            if code != 0:
                self.helper_failure(code, stderr, out)
                return
            self.send_json(200, {"imported": True})
        finally:
            tmp.close()
            try:
                os.unlink(tmp.name)
            except OSError:
                pass

    def handle_welcome(self, app):
        body = self.read_json(app)
        if body is None:
            return
        code, out, stderr = run_helper(["welcome-refresh"])
        if code != 0:
            self.helper_failure(code, stderr, out)
            return
        self.send_json(200, {"issue": out})


class PreviewsHandler(Handler):
    """What a proxy may pass on from the internet: previews, and nothing else."""

    # Nobody who is slower than this with a request makes previews.
    timeout = 30

    def end_headers(self):
        # A refused request's body is never read. On a connection that the proxy
        # uses again it would count as somebody's next request.
        self.send_header("Connection", "close")
        super().end_headers()

    def do_POST(self):
        if self.path not in PREVIEW_PATHS:
            self.fail(404, "not found")
            return
        identity = self.authenticate()
        if identity is None:
            return
        if identity["app"] in os.environ.get("PUSH_PRIVILEGED_APPS", "").split():
            self.fail(403, "previews of a privileged app are made on the cluster's host only")
            return
        self.handle_preview(identity["app"], self.path.rsplit("/", 1)[-1])


def serve_beside(host, port, handler, what):
    server = ThreadingHTTPServer((host, port), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    sys.stderr.write(f"{what} on {host}:{port}\n")


def serve_new_apps(path):
    global NEW_APPS
    import new_apps

    with open(path, encoding="utf-8") as handle:
        config = json.load(handle)
    NEW_APPS = new_apps.NewApps(config, {identity["app"] for identity in TOKENS.values()}, run_helper)
    serve_beside(config["host"], config["port"], new_apps.handler(Handler, NEW_APPS), "new apps")


def main():
    if os.environ.get("PUSH_PROVISION_NEW_APPS"):
        serve_new_apps(os.environ["PUSH_PROVISION_NEW_APPS"])
    if os.environ.get("PUSH_PROVISION_PREVIEWS_PORT"):
        previews_host = os.environ.get("PUSH_PROVISION_PREVIEWS_HOST", "127.0.0.1")
        serve_beside(previews_host, int(os.environ["PUSH_PROVISION_PREVIEWS_PORT"]), PreviewsHandler, "previews")
    host = os.environ.get("PUSH_PROVISION_HOST", "127.0.0.1")
    port = int(os.environ.get("PUSH_PROVISION_PORT", "7878"))
    server = ThreadingHTTPServer((host, port), Handler)
    sys.stderr.write(f"push-provisioner listening on {host}:{port}\n")
    sys.stderr.flush()
    server.serve_forever()


if __name__ == "__main__":
    main()
