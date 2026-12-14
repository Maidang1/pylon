"""One approved service call, started by the host with python3 -I -S.

Read a single request from stdin. Never import project code, read environment
credentials, follow redirects or include service error bodies in a reply.
"""
import base64
import html
import json
import re
import secrets
import sys
import tempfile
from pathlib import Path
from urllib import error, parse, request


class ServiceError(Exception):
    pass


class NoRedirect(request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def positive(value, name, maximum):
    if type(value) is not int or not 1 <= value <= maximum:
        raise ServiceError(f"{name} must be an integer between 1 and {maximum}")
    return value


def required(value, name):
    if not isinstance(value, str) or not value.strip():
        raise ServiceError(f"{name} must be a non-empty string")
    return value.strip()


def part(value):
    if not isinstance(value, str) or not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9._-]{0,95}", value):
        raise ServiceError("Invalid artifact namespace or repository name")
    return value


def repository(value):
    pieces = required(value, "repo_id").split("/")
    if len(pieces) != 2:
        raise ServiceError("Expected namespace/slug")
    return "/".join(map(part, pieces))


class Client:
    def __init__(self, settings):
        self.settings = settings
        self.endpoint = settings["endpoint"]
        self.secret = settings["credential"]
        self.timeout = positive(settings["timeout"], "timeout", 120)
        self.opener = request.build_opener(request.ProxyHandler({}), NoRedirect())

    def call(self, method, path="", *, data=None, search=False, allow_missing=False):
        headers = {"Accept": "application/json"}
        if search:
            headers["X-API-Key"] = self.secret
        else:
            headers["Authorization"] = "Bearer " + self.secret
        if isinstance(data, dict):
            data = json.dumps(data).encode()
            headers["Content-Type"] = "application/json"
        elif data is not None:
            headers["Content-Type"] = "application/x-ndjson"
            headers["Content-Length"] = str(data.tell())
            data.seek(0)
        req = request.Request(self.endpoint + path, data=data, method=method, headers=headers)
        try:
            with self.opener.open(req, timeout=self.timeout) as response:
                raw = response.read(4 * 1024 * 1024 + 1)
        except error.HTTPError as exc:
            if allow_missing and exc.code == 404:
                return None
            raise ServiceError(f"Service returned HTTP {exc.code}") from None
        if len(raw) > 4 * 1024 * 1024:
            raise ServiceError("Service response exceeds 4 MiB")
        if not raw and method == "DELETE":
            return {}
        value = json.loads(raw)
        if isinstance(value, dict) and value.get("error"):
            raise ServiceError("Service reported an error")
        if not isinstance(value, (dict, list)):
            raise ServiceError("Unexpected service response")
        return value

    def websearch(self, args):
        query = required(args["query"], "query")
        count = args.get("num_results")
        limit = positive(self.settings["num_results"] if count is None else count, "num_results", 100)
        budget = positive(args.get("max_output", 8192), "max_output", 131072)
        if args.get("timeout") is not None:
            self.timeout = positive(args["timeout"], "timeout", 120)
        sections = []
        if self.settings["provider"] == "eco":
            data = self.call("GET", "?" + parse.urlencode({"query": query}), search=True)
            results = data["results"]["web"]
            limit = min(limit, 10)
        else:
            data = self.call("POST", data={"q": query}, search=True)
            if not any(key in data for key in ("organic", "knowledgeGraph", "peopleAlsoAsk")):
                raise ServiceError("Missing Serper results")
            graph = data.get("knowledgeGraph") or {}
            if graph:
                lines = ["Knowledge Graph: " + str(graph.get("title") or "")]
                if graph.get("description"):
                    lines.append(str(graph["description"]))
                lines.extend(f"{k}: {v}" for k, v in (graph.get("attributes") or {}).items())
                sections.append("\n".join(lines))
            results = data.get("organic", [])
        if not isinstance(results, list):
            raise ServiceError("Invalid search results")
        for index, item in enumerate(results[:limit]):
            lines = [f"Result {index}: {item.get('title') or 'Untitled'}"]
            link = item.get("link") or item.get("url")
            if link:
                lines.append("URL: " + str(link))
            snippet = item.get("snippet") or item.get("description")
            if snippet:
                lines.append(str(snippet))
            sections.append("\n".join(lines))
        if self.settings["provider"] == "serper":
            questions = [f"Q: {item['question']}\nA: {item.get('snippet') or ''}"
                         for item in (data.get("peopleAlsoAsk") or [])[:3] if item.get("question")]
            if questions:
                sections.append("People Also Ask:\n" + "\n".join(questions))
        text = "\n\n---\n\n".join(sections) or f"No results returned for query: {query}"
        text = f'Results for query "{query}":\n\n{text}'
        if len(text) > budget:
            marker = f"\n... [output truncated, {len(text)} chars total] ...\n"
            half = max(0, (budget - len(marker)) // 2)
            text = (text[:half] + marker + text[len(text) - half:])[:budget]
        return text

    def whoami(self):
        account = self.call("GET", "/api/whoami-v2")
        user = part(account["name"])
        orgs = [part(org["name"]) for org in account.get("orgs", [])]
        return {"ok": True, "user": user, "orgs": orgs,
                "default_namespace": part(self.settings["namespace"] or user)}

    def namespace(self, args):
        name = args.get("namespace") or self.settings["namespace"]
        return part(name) if name else self.whoami()["user"]

    def listing(self, args):
        limit = positive(args.get("limit", 20), "limit", 100)
        namespace = self.namespace(args)
        query = parse.urlencode({"author": namespace, "limit": max(100, limit * 4), "full": "true"})
        rows = self.call("GET", "/api/spaces?" + query)
        if not isinstance(rows, list):
            raise ServiceError("Invalid Space listing")
        artifacts = []
        for row in rows:
            if row.get("sdk") != "static" or row.get("private") is not True:
                continue
            repo_id = repository(row["id"])
            if not repo_id.startswith(namespace + "/"):
                continue
            artifacts.append({"repo_id": repo_id, "url": f"{self.endpoint}/spaces/{repo_id}",
                              "private": True, "created_at": row.get("createdAt") or row.get("created_at"),
                              "likes": row.get("likes", 0)})
            if len(artifacts) == limit:
                break
        return {"ok": True, "namespace": namespace, "artifacts": artifacts}

    def inspect(self, repo_id, *, allow_missing=False):
        info = self.call("GET", "/api/spaces/" + repo_id, allow_missing=allow_missing)
        if not (allow_missing and info is None):
            if info.get("id") != repo_id or info.get("private") is not True or info.get("sdk") != "static":
                raise ServiceError("Refusing to change a Space that is not verified private and static")
        return info

    def delete(self, args):
        repo_id = repository(args.get("repo_id"))
        self.inspect(repo_id)
        namespace, slug = repo_id.split("/")
        self.call("DELETE", "/api/repos/delete", data={"type": "space", "organization": namespace, "name": slug})
        return {"ok": True, "deleted": repo_id}

    def publish(self, args):
        if args.get("private", True) is not True:
            raise ServiceError("Only private artifacts are supported")
        update = args.get("update", False)
        if type(update) is not bool:
            raise ServiceError("update must be a boolean")
        if update and not args.get("slug"):
            raise ServiceError("Use an explicit slug to update an artifact")
        files, title = stage(self.settings, args)
        base = required(args["slug"], "slug") if args.get("slug") is not None else title
        slug = re.sub(r"[^a-z0-9]+", "-", base.lower()).strip("-")[:64].rstrip("-")
        if not slug and update:
            raise ServiceError("Invalid update slug")
        if not update:
            slug = (slug or "artifact")[:57].rstrip("-") + "-" + secrets.token_hex(3)
        namespace = self.namespace(args)
        repo_id = f"{namespace}/{slug}"
        existing = self.inspect(repo_id, allow_missing=True) if update else None
        if existing is None:
            self.call("POST", "/api/repos/create", data={
                "name": slug, "organization": namespace, "type": "space", "sdk": "static", "private": True,
            })
            self.inspect(repo_id)
        try:
            receipt = self.commit(repo_id, title, files, existing)
        except Exception as exc:
            reason = str(exc) if isinstance(exc, ServiceError) else "no valid commit receipt"
            raise ServiceError(f"Space {repo_id} exists. Publication unconfirmed ({reason}). Check it before retrying.") from None
        return {"ok": True, "url": f"{self.endpoint}/spaces/{repo_id}", "repo_id": repo_id,
                "namespace": namespace, "title": title, "slug": slug, "provider": "hf-spaces",
                "private": True, "commit": receipt}

    def commit(self, repo_id, title, files, existing):
        # Inline regular-file Hub commits. Never follow an LFS redirect to an
        # unconfigured storage host. The service may reject large files.
        with tempfile.TemporaryFile() as stream:
            def emit(kind, data):
                stream.write(json.dumps({"key": kind, "value": data}).encode() + b"\n")

            header = {"summary": "Publish artifact: " + title, "description": ""}
            if existing:
                header["parentCommit"] = required(existing["sha"], "current commit")
            emit("header", header)
            if existing:
                for item in existing["siblings"]:
                    name = item["rfilename"]
                    if name != ".gitattributes" and name not in files:
                        emit("deletedFile", {"path": name})
            for name, content in files.items():
                emit("file", {"path": name, "content": base64.b64encode(content).decode("ascii"), "encoding": "base64"})
            result = self.call("POST", f"/api/spaces/{repo_id}/commit/main", data=stream)
            return required(result["commitOid"], "commit id")


def excluded(name):
    lower = name.lower()
    return (lower in {".git", ".hg", ".svn", ".pylon", ".ssh", ".aws", ".netrc", ".npmrc", ".env",
                      ".ds_store", ".gitattributes", "__pycache__", "id_rsa", "id_ed25519"}
            or lower.startswith((".env.", ".secrets")) or lower.endswith((".key", ".pem", ".p12", ".pfx")))


def viewer(title, body):
    return (f'<!doctype html><meta charset="utf-8"><title>{html.escape(title)}</title>'
            '<meta name="viewport" content="width=device-width,initial-scale=1">'
            '<style>body{max-width:60rem;margin:3rem auto;padding:1rem;font:16px system-ui;'
            'background:#15191d;color:#eef}a{color:#9df}pre{white-space:pre-wrap}img{max-width:100%}</style>'
            f'<h1>{html.escape(title)}</h1>{body}').encode()


def stage(settings, args):
    """Read an explicitly selected workspace subtree before any network call."""
    root = Path(settings["workspace"])
    supplied = Path(required(args.get("path"), "path"))
    source = root / supplied
    if source == root or ".." in supplied.parts or not source.is_relative_to(root):
        raise ServiceError("Select a file or subdirectory inside the workspace")
    cursor = root
    for name in source.relative_to(root).parts:
        cursor /= name
        if excluded(name) or cursor.is_symlink():
            raise ServiceError("Excluded or symbolic artifact path")
    if not source.exists():
        raise ServiceError("Artifact path does not exist")
    limit = positive(settings["max_mb"], "max_mb", 100) * 1024 * 1024
    title = (source.name if source.is_dir() else source.stem) if args.get("title") is None else required(args["title"], "title")
    title = " ".join(title.split())
    files = {}
    total = 0

    def collect(path):
        nonlocal total
        if path.is_symlink():
            raise ServiceError("Symbolic links cannot be published")
        if path.is_dir():
            for child in sorted(path.iterdir()):
                if not excluded(child.name):
                    collect(child)
            return
        if not path.is_file():
            raise ServiceError("Only regular files can be published")
        if path.stat().st_size > limit - total:
            raise ServiceError("Artifact exceeds the configured size limit")
        with path.open("rb") as stream:
            content = stream.read(limit - total + 1)
        total += len(content)
        if total > limit:
            raise ServiceError("Artifact exceeds the configured size limit")
        name = path.name if path == source else path.relative_to(source).as_posix()
        files[name] = content

    collect(source)
    if not files:
        raise ServiceError("No publishable files in the selected directory")
    if source.is_file():
        extension = source.suffix.lower()
        if extension in (".htm", ".html"):
            files["index.html"] = files.pop(source.name)
        elif extension in (".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg"):
            files["index.html"] = viewer(title, f'<img alt="" src="./{parse.quote(source.name)}">')
        elif extension in (".md", ".txt", ".json"):
            text = html.escape(files[source.name].decode("utf-8"))
            files["index.html"] = viewer(title, f"<pre>{text}</pre>")
        else:
            raise ServiceError("Select HTML, an image, Markdown, JSON, text or a directory")
    if "index.html" not in files:
        links = "".join(f'<li><a href="./{parse.quote(name)}">{html.escape(name)}</a></li>' for name in files)
        files["index.html"] = viewer(title, f"<ul>{links}</ul>")
    metadata = f"---\ntitle: {json.dumps(title, ensure_ascii=False)}\nsdk: static\napp_file: index.html\n---\n"
    files["README.md"] = metadata.encode() + files.get("README.md", b"")
    return files, title


def execute(settings):
    client = Client(settings)
    tool = settings["tool"]
    args = settings["args"]
    if tool == "websearch":
        return client.websearch(args)
    client.endpoint = client.endpoint.rstrip("/")
    if tool == "artifact.whoami":
        return client.whoami()
    if tool == "artifact.list":
        return client.listing(args)
    if tool == "artifact.delete":
        return client.delete(args)
    if tool == "artifact.publish":
        return client.publish(args)
    raise ServiceError("Unknown service operation")


def main():
    settings = json.load(sys.stdin)
    try:
        reply = {"result": execute(settings)}
    except ServiceError as exc:
        reply = {"message": str(exc)}
    except (TimeoutError, error.URLError):
        reply = {"message": "Service unavailable or timed out. Check the destination before retrying a change."}
    except OSError:
        reply = {"message": "Service I/O failed. Check the selected path and endpoint."}
    except (ValueError, TypeError, KeyError, AttributeError):
        reply = {"message": "Invalid arguments or malformed service response."}
    # A misconfigured service might echo its authentication header.
    encoded = json.dumps(reply, ensure_ascii=False)
    if settings["credential"] in encoded:
        encoded = json.dumps({"message": "Rejected a response containing the service credential."})
    sys.stdout.buffer.write(encoded.encode("utf-8"))


if __name__ == "__main__":
    main()
