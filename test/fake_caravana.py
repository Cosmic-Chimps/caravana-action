#!/usr/bin/env python3
"""A fake Caravana API for testing caravana-deploy.sh.

    fake_caravana.py PORT_FILE LOG_FILE SCENARIO_FILE

It listens on a free local port (written to PORT_FILE), answers the few
endpoints the action uses with behaviour chosen by the scenario file (JSON),
and writes every request it gets (method, path, headers, body) to LOG_FILE as
a JSON list. Python 3 standard library only.

Scenario keys (all optional; see test/run.sh for the defaults):

  token            the bearer token it accepts; anything else is 401
  delay            seconds each request takes (so a process list can be sampled)
  forbid           true: every request is 403 token_scope
  app              null: no such app (404). Else the AppRecord's parts:
                   defined, revision, stoppedAt, app (the App document)
  deploy           what POST /v1/apps/{id}/deployments does:
    initial          status in the 202 answer (default "pending")
    final            healthy | failed | reverted | superseded | never
    polls            reads that still say "running" before the final status (default 1)
    error            the deployment's error text when it did not end healthy
    warnings         list of {field, message}
    post_error       {status, error} or {status, raw}: answer this instead of deploying
    stale_once       1: the first POST with If-Match answers 412 app_changed and the
                     app takes a new revision (fedcba9876543210)
    always_stale     true: every POST with If-Match answers 412 app_changed
    transient_503    this many 503s on the first reads of the deployment
    absolute_location true: the Location header is a full URL
  site             what PUT /v1/apps/{id}/site does: post_error (as for deploy), stale_once
                   (the first PUT with If-Match answers 412), exists_once (true: the
                   first PUT with If-None-Match: * answers 409 app_exists and the app
                   exists from then on); a 202 answer follows the "deploy" settings
  promote          what POST /v1/apps/{id}/promote does: target (app ID of the
                   target), initial, final, polls, error, warnings, post_error
  apps             {app ID: AppRecord parts}: GET /v1/apps/{id} answers that one
                   (404 for an ID not in the map); without it, "app" answers for
                   every ID
  environments     POST /v1/projects/{p}/environments: existing (names that answer
                   409 environment_exists), limit (true: 409 preview_limit)
  delete_app       DELETE /v1/apps/{id}: status (default 204)
  delete_env       DELETE /v1/projects/{p}/environments/{e}: status (default 204);
                   409 answers not_empty
  gh_token         the bearer token the fake GitHub API (/repos/...) accepts
  comments         the pull request's comments, [{id, body}]
  comments_page    page size of the comments list (default 100); a Link rel="next"
                   header (an absolute URL) points at the next page
  gh_fail          status: every comment write answers this instead
"""
import hashlib
import json
import os
import re
import sys
import socketserver
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

port_file, log_file, scenario_file = sys.argv[1:4]
with open(scenario_file) as f:
    scenario = json.load(f)

lock = threading.Lock()
log = []
deployments = {}  # id -> {kind, app_id, reads, digests}
counter = {"deploy": 0, "promote": 0}

APP_PATH = re.compile(r"^/v1/apps/([^/]+)$")
DEPLOYMENTS_PATH = re.compile(r"^/v1/apps/([^/]+)/deployments$")
DEPLOYMENT_PATH = re.compile(r"^/v1/apps/([^/]+)/deployments/([^/]+)$")
PROMOTE_PATH = re.compile(r"^/v1/apps/([^/]+)/promote$")
SITE_PATH = re.compile(r"^/v1/apps/([^/?]+)/site(\?.*)?$")
ENVIRONMENTS_PATH = re.compile(r"^/v1/projects/([^/]+)/environments$")
ENVIRONMENT_PATH = re.compile(r"^/v1/projects/([^/]+)/environments/([^/]+)$")
COMMENTS_PATH = re.compile(r"^/repos/([^/]+/[^/]+)/issues/(\d+)/comments$")
COMMENT_PATH = re.compile(r"^/repos/([^/]+/[^/]+)/issues/comments/(\d+)$")
comments = [dict(c) for c in scenario.get("comments", [])]

FINAL = ("healthy", "failed", "reverted", "superseded")


def error_body(code, message, field=None):
    err = {"code": code, "message": message}
    if field:
        err["field"] = field
    return {"error": err}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):  # keep the test output quiet
        pass

    # --- plumbing ---------------------------------------------------------

    def reply(self, status, body=None, headers=None, raw=None):
        if raw is not None:
            data = raw.encode()
            ctype = "text/plain"
        else:
            data = json.dumps(body if body is not None else {}).encode()
            ctype = "application/json"
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def handle_any(self):
        length = int(self.headers.get("Content-Length") or 0)
        data = self.rfile.read(length) if length else b""
        # A site upload is binary: the log keeps its size and SHA-256, and the
        # routes get text only for the JSON calls.
        raw_body = data.decode("utf-8", "replace")
        entry = {
            "method": self.command,
            "path": self.path,
            "headers": {k.lower(): v for k, v in self.headers.items()},
            "body": raw_body,
        }
        if SITE_PATH.match(self.path):
            entry["body"] = ""
            entry["bytes"] = len(data)
            entry["sha256"] = hashlib.sha256(data).hexdigest()
        with lock:
            log.append(entry)
            with open(log_file + ".tmp", "w") as f:
                json.dump(log, f)
            os.replace(log_file + ".tmp", log_file)
            self.route(raw_body)

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = handle_any

    # --- routes -----------------------------------------------------------

    def route(self, raw_body):
        time.sleep(scenario.get("delay", 0))
        if self.path.startswith("/repos/"):
            return self.github(raw_body)
        token = scenario.get("token", "")
        if self.headers.get("Authorization") != "Bearer " + token:
            return self.reply(401, error_body("unauthorized", "sign in or send a valid API token"))
        if scenario.get("forbid"):
            return self.reply(403, error_body(
                "token_scope", "this token can only deploy app web of project shop"))

        path = self.path
        if (m := DEPLOYMENT_PATH.match(path)) and self.command == "GET":
            return self.get_deployment(m.group(1), m.group(2))
        if (m := DEPLOYMENTS_PATH.match(path)) and self.command == "POST":
            return self.post_deploy(m.group(1), raw_body)
        if (m := SITE_PATH.match(path)) and self.command == "PUT":
            return self.put_site(m.group(1))
        if (m := PROMOTE_PATH.match(path)) and self.command == "POST":
            return self.post_promote(m.group(1), raw_body)
        if (m := APP_PATH.match(path)) and self.command == "GET":
            return self.get_app(m.group(1))
        if (m := APP_PATH.match(path)) and self.command == "DELETE":
            return self.delete_app(m.group(1))
        if (m := ENVIRONMENTS_PATH.match(path)) and self.command == "POST":
            return self.post_environment(m.group(1), raw_body)
        if (m := ENVIRONMENT_PATH.match(path)) and self.command == "DELETE":
            return self.delete_environment(m.group(1), m.group(2))
        return self.reply(404, error_body("not_found", "no such route in the fake"))

    def post_environment(self, project, raw_body):
        cfg = scenario.get("environments", {})
        name = json.loads(raw_body).get("name", "")
        if cfg.get("limit"):
            return self.reply(409, error_body(
                "preview_limit", "project %s has 5 open previews (pr-3, pr-4, pr-7, pr-9, pr-11), its limit; "
                "close one or raise the limit" % project, "name"))
        if name in cfg.get("existing", []):
            return self.reply(409, error_body("environment_exists", "environment %s exists" % name, "name"))
        return self.reply(201, {"name": name, "project": project})

    def delete_app(self, app_id):
        status = scenario.get("delete_app", {}).get("status", 204)
        if status == 404:
            return self.reply(404, error_body("app_not_found", "no app %r" % app_id))
        return self.reply(status, raw="")

    def delete_environment(self, project, name):
        status = scenario.get("delete_env", {}).get("status", 204)
        if status == 409:
            return self.reply(409, error_body("not_empty", "environment %s still has apps: web" % name))
        if status == 404:
            return self.reply(404, error_body("environment_not_found", "no environment %s" % name))
        return self.reply(status, raw="")

    # --- a fake GitHub: the pull request comments ---------------------------

    def github(self, raw_body):
        if self.headers.get("Authorization") != "Bearer " + scenario.get("gh_token", ""):
            return self.reply(401, {"message": "Bad credentials"})
        parts = urlsplit(self.path)
        if self.command != "GET" and scenario.get("gh_fail"):
            return self.reply(scenario["gh_fail"], {"message": "Resource not accessible by integration"})
        if (m := COMMENTS_PATH.match(parts.path)):
            if self.command == "GET":
                size = scenario.get("comments_page", 100)
                page = int(parse_qs(parts.query).get("page", ["1"])[0])
                chunk = comments[(page - 1) * size:page * size]
                headers = {}
                if page * size < len(comments):
                    headers["Link"] = '<http://%s%s?per_page=100&page=%d>; rel="next", <http://x/>; rel="last"' % (
                        self.headers.get("Host"), parts.path, page + 1)
                return self.reply(200, chunk, headers)
            if self.command == "POST":
                new = {"id": 1000 + len(comments), "body": json.loads(raw_body)["body"]}
                comments.append(new)
                return self.reply(201, new)
        if (m := COMMENT_PATH.match(parts.path)) and self.command == "PATCH":
            for c in comments:
                if c["id"] == int(m.group(2)):
                    c["body"] = json.loads(raw_body)["body"]
                    return self.reply(200, c)
            return self.reply(404, {"message": "Not Found"})
        return self.reply(404, {"message": "Not Found"})

    def get_app(self, app_id):
        apps = scenario.get("apps")
        rec = apps.get(app_id) if apps is not None else scenario.get("app")
        if rec is None:
            return self.reply(404, error_body("app_not_found", "no app %r" % app_id))
        body = {
            "app": rec["app"],
            "defined": rec.get("defined", True),
            "revision": rec.get("revision", "0123456789abcdef"),
            "composeKept": False,
            "createdAt": "2026-10-18T10:00:00Z",
            "updatedAt": "2026-10-18T10:00:00Z",
        }
        if rec.get("stoppedAt"):
            body["stoppedAt"] = rec["stoppedAt"]
        return self.reply(200, body, {"ETag": '"%s"' % body["revision"]})

    def location(self, app_id, dep_id, cfg):
        path = "/v1/apps/%s/deployments/%s" % (app_id, dep_id)
        if cfg.get("absolute_location"):
            return "http://%s%s" % (self.headers.get("Host"), path)
        return path

    def post_deploy(self, app_id, raw_body):
        cfg = scenario.get("deploy", {})
        apps = scenario.get("apps")
        rec = apps.get(app_id) if apps is not None else scenario.get("app")
        if cfg.get("post_error"):
            return self.reply_error(cfg["post_error"])

        if_match = self.headers.get("If-Match")
        if if_match is not None:
            # As Caravana: one quoted revision, like getApp's ETag, else 400.
            if len(if_match) < 2 or not (if_match.startswith('"') and if_match.endswith('"')):
                return self.reply(400, error_body("invalid_field", "must be one quoted revision", "If-Match"))
            if_match = if_match[1:-1]
        if raw_body and if_match:
            current = rec.get("revision", "0123456789abcdef") if rec else None
            if cfg.get("always_stale") or (cfg.get("stale_once", 0) > 0):
                if cfg.get("stale_once", 0) > 0:
                    cfg["stale_once"] -= 1
                    if rec:
                        rec["revision"] = "fedcba9876543210"
                return self.reply(412, error_body("app_changed", "the app changed since you read it"))
            if current is not None and if_match != current:
                return self.reply(412, error_body("app_changed", "the app changed since you read it"))

        if not raw_body:
            if rec is None:
                return self.reply(404, error_body("app_not_found", "no app %r" % app_id))
            if not rec.get("defined", True):
                return self.reply(409, error_body("app_not_defined", "the app has no services yet"))

        digests = {}
        if raw_body:
            doc = json.loads(raw_body)
            for svc in doc.get("services", []):
                img = svc["image"]
                digests[svc["name"]] = img if "@sha256:" in img else img + "@sha256:" + "a" * 64
        elif rec:
            for svc in rec["app"].get("services", []):
                digests[svc["name"]] = svc["image"] + "@sha256:" + "b" * 64

        counter["deploy"] += 1
        dep_id = "dep%d" % counter["deploy"]
        deployments[dep_id] = {"kind": "deploy", "app_id": app_id, "reads": 0, "digests": digests,
                               "transient": cfg.get("transient_503", 0)}
        body = self.deployment_body(dep_id, app_id, cfg.get("initial", "pending"), cfg, digests)
        return self.reply(202, body, {"Location": self.location(app_id, dep_id, cfg)})

    def put_site(self, app_id):
        cfg = scenario.get("site", {})
        apps = scenario.get("apps")
        rec = apps.get(app_id) if apps is not None else scenario.get("app")
        if cfg.get("post_error"):
            return self.reply_error(cfg["post_error"])
        if self.headers.get("Content-Type") not in ("text/html", "application/zip", "application/gzip"):
            return self.reply(415, error_body("unsupported_media_type", "request body must be a page or an archive"))
        if_match = self.headers.get("If-Match")
        if_none = self.headers.get("If-None-Match")
        if if_none is not None and rec is None and cfg.get("exists_once"):
            # Another writer makes the app just before this upload lands.
            cfg["exists_once"] = False
            made = {"defined": True, "revision": "0123456789abcdef", "app": {
                "id": app_id, "source": {"kind": "site"},
                "services": [{"name": "web", "image": "caddy@sha256:" + "e" * 64}]}}
            if apps is not None:
                apps[app_id] = made
            else:
                scenario["app"] = made
            return self.reply(409, error_body("app_exists", "app %r exists" % app_id, "id"))
        if if_none is not None:
            if if_none != "*":
                return self.reply(400, error_body("invalid_field", "must be *", "If-None-Match"))
            if rec is not None:
                return self.reply(409, error_body("app_exists", "app %r exists" % app_id))
        if if_match is not None:
            if len(if_match) < 2 or not (if_match.startswith('"') and if_match.endswith('"')):
                return self.reply(400, error_body("invalid_field", "must be one quoted revision", "If-Match"))
            if rec is None:
                return self.reply(404, error_body("app_not_found", "no app %r" % app_id))
            if cfg.get("stale_once", 0) > 0:
                cfg["stale_once"] -= 1
                rec["revision"] = "fedcba9876543210"
                return self.reply(412, error_body("app_changed", "the app changed since you read it"))
            if if_match[1:-1] != rec.get("revision", "0123456789abcdef"):
                return self.reply(412, error_body("app_changed", "the app changed since you read it"))
        counter["deploy"] += 1
        dep_id = "dep%d" % counter["deploy"]
        digests = {"web": "caddy@sha256:" + "e" * 64}
        dcfg = scenario.get("deploy", {})
        deployments[dep_id] = {"kind": "deploy", "app_id": app_id, "reads": 0, "digests": digests,
                               "transient": dcfg.get("transient_503", 0)}
        body = self.deployment_body(dep_id, app_id, dcfg.get("initial", "pending"), dcfg, digests)
        return self.reply(202, body, {"Location": self.location(app_id, dep_id, dcfg)})

    def post_promote(self, app_id, raw_body):
        cfg = scenario.get("promote", {})
        if cfg.get("post_error"):
            return self.reply_error(cfg["post_error"])
        target = cfg.get("target", "shop--production--web")
        counter["promote"] += 1
        dep_id = "prom%d" % counter["promote"]
        digests = {"web": "ghcr.io/acme/web@sha256:" + "c" * 64}
        deployments[dep_id] = {"kind": "promote", "app_id": target, "reads": 0, "digests": digests,
                               "transient": cfg.get("transient_503", 0)}
        body = self.deployment_body(dep_id, target, cfg.get("initial", "pending"), cfg, digests)
        return self.reply(202, body, {"Location": self.location(target, dep_id, cfg)})

    def get_deployment(self, app_id, dep_id):
        dep = deployments.get(dep_id)
        if dep is None or dep["app_id"] != app_id:
            return self.reply(404, error_body("deployment_not_found", "no such deployment"))
        cfg = scenario.get("deploy" if dep["kind"] == "deploy" else "promote", {})
        if dep["transient"] > 0:
            dep["transient"] -= 1
            return self.reply(503, raw="upstream unavailable")
        dep["reads"] += 1
        final = cfg.get("final", "healthy")
        if final == "never" or dep["reads"] <= cfg.get("polls", 1):
            status = "running"
        else:
            status = final
        return self.reply(200, self.deployment_body(dep_id, app_id, status, cfg, dep["digests"]))

    def deployment_body(self, dep_id, app_id, status, cfg, digests):
        body = {
            "id": dep_id,
            "appId": app_id,
            "trigger": "manual",
            "status": status,
            "digests": digests,
            "warnings": cfg.get("warnings", []),
            "definitionRecorded": True,
            "composeKept": False,
            "createdAt": "2026-10-18T10:00:00Z",
            "updatedAt": "2026-10-18T10:00:00Z",
        }
        if status != "pending":
            body["jobVersion"] = 7
        if status in ("failed", "reverted", "superseded"):
            body["error"] = cfg.get("error", "the health check never passed")
        return body

    def reply_error(self, spec):
        if "raw" in spec:
            return self.reply(spec["status"], raw=spec["raw"])
        return self.reply(spec["status"], {"error": spec["error"]})


class Server(ThreadingHTTPServer):
    def server_bind(self):
        # HTTPServer.server_bind asks DNS for this host's name, which hangs
        # where there is no resolver; the name is never used here.
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = "127.0.0.1", self.server_address[1]


server = Server(("127.0.0.1", 0), Handler)
with open(port_file, "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
