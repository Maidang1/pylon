"""Browser OAuth for user-configured HTTP MCP servers. Python standard library only."""
import argparse
import base64
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
import re
import secrets
import sys
import tempfile
import time
import webbrowser
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.error import HTTPError
from urllib.parse import parse_qs, urlencode, urlsplit, urlunsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener


def endpoint(url):
    parts = urlsplit(url)
    local = parts.scheme == "http" and parts.hostname in {"localhost", "127.0.0.1", "::1"}
    if not (parts.scheme == "https" or local) or not parts.hostname or parts.username or parts.password or parts.fragment:
        raise ValueError("OAuth requires HTTPS or a loopback HTTP endpoint")
    return url


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def request(url, *, form=None, body=None, probe=False):
    data = urlencode(form).encode() if form is not None else json.dumps(body).encode() if body is not None else None
    headers = {"Accept": "application/json, text/event-stream" if probe else "application/json"}
    if data is not None:
        headers["Content-Type"] = "application/x-www-form-urlencoded" if form is not None else "application/json"
    with build_opener(NoRedirect).open(Request(endpoint(url), data, headers), timeout=20) as res:
        return None if probe else json.load(res)


def well_known(url, name):
    p = urlsplit(url)
    return urlunsplit((p.scheme, p.netloc, "/.well-known/" + name + p.path.rstrip("/"), "", ""))


def discover(url):
    challenge = ""
    try:
        request(url, probe=True, body={"jsonrpc": "2.0", "id": 1, "method": "initialize",
                           "params": {"protocolVersion": "2025-03-26", "capabilities": {},
                                      "clientInfo": {"name": "pylon", "version": "1"}}})
    except HTTPError as err:
        challenge = err.headers.get("WWW-Authenticate", "")
    except json.JSONDecodeError:
        pass
    hint = re.search(r'\bresource_metadata="([^"]+)"', challenge, re.I)
    protected = well_known(url, "oauth-protected-resource")
    origin = urlsplit(url)._replace(path="", query="", fragment="").geturl()
    candidates = [hint[1]] if hint else [protected, well_known(origin, "oauth-protected-resource")]
    for candidate in candidates:
        try:
            resource = request(candidate)
            break
        except HTTPError as err:
            if err.code != 404:
                raise
    else:
        raise ValueError("Server does not advertise protected-resource metadata")
    audience = endpoint(resource["resource"]).rstrip("/")
    if url.rstrip("/") != audience and not url.startswith(audience + "/"):
        raise ValueError("Protected resource does not match the configured MCP server")
    issuer = endpoint(resource["authorization_servers"][0])
    for metadata in (well_known(issuer, "oauth-authorization-server"),
                     well_known(issuer, "openid-configuration"), issuer.rstrip("/") + "/.well-known/openid-configuration"):
        try:
            server = request(metadata)
            break
        except HTTPError as err:
            if err.code != 404:
                raise
    else:
        raise ValueError("Authorization server metadata unavailable")
    if server.get("issuer") != issuer or "S256" not in server.get("code_challenge_methods_supported", []):
        raise ValueError("Authorization issuer mismatch or missing PKCE S256")
    scopes = re.search(r'\bscope="([^"]*)"', challenge, re.I)
    return server, audience, scopes[1] if scopes else " ".join(resource.get("scopes_supported", []))


@contextmanager
def grant_lock(path):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    # The directory lock survives atomic credential replacement.
    fd = os.open(path.parent, os.O_RDONLY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def save(path, record):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False) as f:
        try:
            json.dump(record, f)
            f.flush()
            os.replace(f.name, path)
        finally:
            Path(f.name).unlink(missing_ok=True)


def exchange(record, params):
    tokens = request(record["endpoint"], form=dict(params, client_id=record["client"], resource=record["resource"]))
    token = tokens["access_token"]
    if tokens.get("token_type", "").lower() != "bearer" or not token or any(ord(c) < 33 for c in token):
        raise ValueError("Authorization server returned an invalid bearer token")
    record.update(access=token, refresh=tokens.get("refresh_token", record.get("refresh")),
                  expires=time.time() + int(tokens["expires_in"]) if "expires_in" in tokens else None)


def login(args, path):
    server, resource, scope = discover(args.url)
    state, verifier = secrets.token_urlsafe(32), secrets.token_urlsafe(48)
    code = None
    failure = None

    class Callback(BaseHTTPRequestHandler):
        def log_message(self, *unused):
            pass

        def do_GET(self):
            nonlocal code, failure
            parsed = urlsplit(self.path)
            params = parse_qs(parsed.query)
            if parsed.path != "/callback" or params.get("state") != [state]:
                self.send_error(400, "Invalid callback")
                return
            if ("iss" in params or server.get("authorization_response_iss_parameter_supported")) and params.get("iss") != [server["issuer"]]:
                failure = "Authorization issuer mismatch"
            elif params.get("error") or not params.get("code"):
                failure = "Authorization was declined or no code was returned"
            else:
                code = params["code"][0]
            self.send_response(400 if failure else 200)
            self.end_headers()
            self.wfile.write(b"Return to the Pylon terminal.")

    with HTTPServer(("127.0.0.1", args.port), Callback) as callback:
        redirect = f"http://127.0.0.1:{callback.server_port}/callback"
        client = args.client_id
        if not client:
            if "registration_endpoint" not in server:
                raise ValueError("Use --client-id and --port for a preregistered OAuth client")
            client = request(server["registration_endpoint"], body={
                "client_name": "Pylon", "redirect_uris": [redirect], "token_endpoint_auth_method": "none",
                "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"]})["client_id"]
        auth = endpoint(server["authorization_endpoint"])
        query = dict(response_type="code", client_id=client, redirect_uri=redirect, state=state,
                     code_challenge_method="S256", resource=resource,
                     code_challenge=base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("="))
        scope = args.scopes.replace(",", " ") if args.scopes else scope
        if scope:
            query["scope"] = scope
        link = auth + ("&" if "?" in auth else "?") + urlencode(query)
        print("Authorize Pylon in your browser:\n" + link, file=sys.stderr, flush=True)
        if not args.no_browser:
            webbrowser.open(link)
        deadline = time.monotonic() + 300
        while not code and not failure and time.monotonic() < deadline:
            callback.timeout = max(0, deadline - time.monotonic())
            callback.handle_request()
    if not code:
        raise ValueError(failure or "Authorization callback timed out")
    record = dict(url=args.url, client=client, resource=resource, endpoint=endpoint(server["token_endpoint"]))
    exchange(record, dict(grant_type="authorization_code", code=code, redirect_uri=redirect, code_verifier=verifier))
    with grant_lock(path):
        save(path, record)


def revision(path):
    st = path.stat()
    return dict(inode=st.st_ino, mtime_ns=st.st_mtime_ns, ctime_ns=st.st_ctime_ns)


def refresh(path, url, expected):
    with grant_lock(path):
        try:
            if revision(path) != expected:
                return
        except FileNotFoundError:
            return
        record = json.loads(path.read_text())
        if record["url"] != url:
            return
        if not record.get("refresh"):
            raise ValueError("OAuth token cannot be refreshed; run mcp login again")
        exchange(record, dict(grant_type="refresh_token", refresh_token=record["refresh"]))
        save(path, record)
        print(json.dumps(revision(path)))


def main():
    parser = argparse.ArgumentParser()
    for name in ("action", "path", "url"):
        parser.add_argument(name)
    parser.add_argument("--revision", type=json.loads)
    parser.add_argument("--scopes")
    parser.add_argument("--client-id")
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--no-browser", action="store_true")
    args = parser.parse_args()
    path = Path(args.path)
    if args.action == "logout":
        with grant_lock(path):
            path.unlink(missing_ok=True)
    elif args.action == "login":
        login(args, path)
    elif args.action == "refresh" and args.revision is not None:
        refresh(path, args.url, args.revision)
    else:
        parser.error("expected login, logout or refresh with --revision")


if __name__ == "__main__":
    try:
        main()
    except (OSError, KeyError, TypeError, ValueError) as err:
        sys.exit("MCP OAuth: " + str(err))
