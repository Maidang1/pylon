"""Public-client OAuth transport. Read one request from stdin, emit a grant on stdout."""
import base64
import hashlib
import hmac
import json
import secrets
import sys
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.error import HTTPError
from urllib.parse import parse_qs, urlencode, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener


class Failure(Exception):
    pass


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def require(value):
    if not isinstance(value, str) or not value or not value.isprintable():
        raise Failure("InvalidOAuthResponse")
    return value


def endpoint(url):
    p = urlsplit(require(url))
    local = p.scheme == "http" and p.hostname in {"127.0.0.1", "::1", "localhost"}
    if not (local or p.scheme == "https") or not p.hostname or p.username is not None or p.fragment:
        raise Failure("UnsafeOAuthEndpoint")
    return url


def request(url, form=None, *, poll=False):
    data = urlencode(form).encode() if form is not None else None
    req = Request(endpoint(url), data, {"Accept": "application/json", "User-Agent": "pylon-agent"})
    try:
        with build_opener(NoRedirect).open(req, timeout=15) as r:
            result = json.load(r)
    except HTTPError as e:
        if e.code not in (400, 401, 403):
            raise Failure("OAuthHttpFailure")
        result = json.load(e)
        if not result.get("error"):
            raise Failure("OAuthHttpFailure")
    if result.get("error"):
        reason = result["error"]
        if poll and reason in ("authorization_pending", "slow_down"):
            return reason
        raise Failure({
            "access_denied": "OAuthDenied",
            "expired_token": "OAuthExpired",
            "invalid_grant": "InvalidGrant",
            "invalid_client": "InvalidClient",
            "invalid_scope": "InvalidScope",
        }.get(reason, "OAuthRejected"))
    return result


def device(profile, common):
    data = request(profile["device_authorization_endpoint"], common)
    code = require(data["device_code"])
    uri = endpoint(data.get("verification_uri_complete") or data["verification_uri"])
    user_code = require(data["user_code"])
    print(f"Open {uri} and enter code {user_code}", file=sys.stderr, flush=True)
    interval = max(1, int(data.get("interval", 5)))
    deadline = time.monotonic() + min(900, int(data["expires_in"]))
    while time.monotonic() + interval < deadline:
        time.sleep(interval)
        result = request(profile["token_endpoint"], {
            "client_id": common["client_id"], "device_code": code,
            "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
        }, poll=True)
        if result == "slow_down":
            interval += 5
        elif result != "authorization_pending":
            return result
    raise Failure("OAuthExpired")


def browser(profile, common):
    state = secrets.token_urlsafe(32)
    verifier = secrets.token_urlsafe(48)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("=")
    result = {}

    class Callback(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            uri = urlsplit(self.path)
            query = parse_qs(uri.query)
            if uri.path != "/callback" or not hmac.compare_digest(query.get("state", [""])[0], state):
                self.send_error(400, "Invalid OAuth callback")
                return
            if "error" in query or "code" not in query:
                result["error"] = "OAuthDenied"
            else:
                result["code"] = query["code"][0]
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(b"Callback received. Return to Pylon to check the login result.")

    with HTTPServer(("127.0.0.1", profile.get("redirect_port", 0)), Callback) as server:
        redirect = f"http://127.0.0.1:{server.server_port}/callback"
        params = {**common, "response_type": "code", "redirect_uri": redirect, "state": state,
                  "code_challenge": challenge, "code_challenge_method": "S256"}
        auth = endpoint(profile["authorization_endpoint"])
        print("Open " + auth + ("&" if "?" in auth else "?") + urlencode(params), file=sys.stderr, flush=True)
        deadline = time.monotonic() + 600
        server.timeout = 1
        while not result and time.monotonic() < deadline:
            server.handle_request()
    if "code" not in result:
        raise Failure(result.get("error", "OAuthExpired"))
    return request(profile["token_endpoint"], {
        "client_id": common["client_id"], "grant_type": "authorization_code",
        "code": result["code"], "redirect_uri": redirect, "code_verifier": verifier,
    })


def run(inp):
    p = inp["profile"]
    client = require(p["client_id"])
    if inp["flow"] != "refresh" and p.get("issuer"):
        issuer = endpoint(p["issuer"])
        u = urlsplit(issuer)
        metadata = request(f"{u.scheme}://{u.netloc}/.well-known/oauth-authorization-server{u.path.rstrip('/')}")
        if metadata.get("issuer") != issuer:
            raise Failure("IssuerMismatch")
        for field in ("token_endpoint", "device_authorization_endpoint", "authorization_endpoint"):
            if not p.get(field):
                p[field] = metadata.get(field)
    token_url = endpoint(p["token_endpoint"])
    old_refresh = inp.get("refresh")
    if inp["flow"] == "refresh":
        data = request(token_url, {"grant_type": "refresh_token", "refresh_token": require(old_refresh), "client_id": client})
    else:
        common = {"client_id": client}
        if p.get("scope"):
            common["scope"] = p["scope"]
        if p.get("resource"):
            common["resource"] = p["resource"]
        flow = inp["flow"]
        if flow == "auto":
            flow = "device" if p.get("device_authorization_endpoint") else "oauth"
        data = (device if flow == "device" else browser)(p, common)
    if data.get("token_type", "Bearer").lower() != "bearer":
        raise Failure("UnsupportedTokenType")
    expires = None
    if "expires_in" in data:
        ttl = int(data["expires_in"])
        if ttl <= 0:
            raise Failure("OAuthExpired")
        expires = int(time.time() * 1000) + ttl * 1000
    print(json.dumps({"access": require(data["access_token"]), "refresh": data.get("refresh_token") or old_refresh,
                      "expires": expires, "client_id": client, "token_endpoint": token_url}))


try:
    run(json.load(sys.stdin))
except Failure as err:
    print(json.dumps({"failure": str(err)}))
    sys.exit(1)
except Exception:
    # No HTTP bodies, tracebacks, codes or token material in diagnostics.
    print(json.dumps({"failure": "OAuthTransportOrResponseError"}))
    sys.exit(1)
