"""Disposable localhost stand-in for the GitHub GraphQL API, reached by the real gh
binary through HTTP_PROXY (gh talks to http://api.github.localhost/graphql for the
github.localhost host). It holds one pull request whose body lives in a state file,
answers PR queries with that body, and applies updatePullRequest mutations to it.
Every request is logged so the transcript shows exactly what gh sent."""
import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(sys.argv[1])
STATE = sys.argv[2]
LOG = sys.argv[3]


def load():
    with open(STATE, encoding="utf-8") as f:
        return json.load(f)


def save(state):
    with open(STATE, "w", encoding="utf-8") as f:
        json.dump(state, f)


def log(line):
    with open(LOG, "a", encoding="utf-8") as f:
        f.write(line + "\n")


def pr_node(state):
    empty = {"nodes": [], "totalCount": 0}
    return {
        "id": "PR_kwLOCAL0001",
        "number": state["number"],
        "url": f"https://github.localhost/{state['owner']}/{state['repo']}/pull/{state['number']}",
        "title": state["title"],
        "body": state["body"],
        "state": "OPEN",
        "isDraft": False,
        "baseRefName": "main",
        "headRefName": "fm/demo",
        "headRepositoryOwner": {"login": state["owner"]},
        "headRepository": {"name": state["repo"]},
        "isCrossRepository": False,
        "author": {"login": "fixture-user"},
        "assignees": empty,
        "labels": empty,
        "reviewRequests": empty,
        "projectCards": empty,
        "projectItems": empty,
        "milestone": None,
    }


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _send(self, payload, status=200):
        data = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        log(f"GET {self.path} (unhandled)")
        self._send({"message": "not emulated"}, 404)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(length)
        if not self.path.endswith("/graphql"):
            log(f"POST {self.path} (unhandled)")
            self._send({"message": "not emulated"}, 404)
            return
        req = json.loads(raw)
        query = req.get("query", "")
        variables = req.get("variables", {})
        state = load()
        op = query.strip().split("(")[0].split("{")[0].strip()
        if "updatePullRequest" in query:
            with open(LOG + ".queries", "a", encoding="utf-8") as f:
                f.write("=== " + op + "\n" + query + "\n")
            body = variables.get("input", {}).get("body")
            log(f"POST /graphql {op}: updatePullRequest body={json.dumps(body)}")
            if body is not None:
                state["body"] = body
                state["edits"] = state.get("edits", 0) + 1
                save(state)
            sel = query.split("updatePullRequest", 1)[1]
            reply = {"clientMutationId": None} if "clientMutationId" in sel else {}
            if "pullRequest" in sel:
                reply["pullRequest"] = {"id": "PR_kwLOCAL0001"}
            self._send({"data": {"updatePullRequest": reply}})
            return
        with open(LOG + ".queries", "a", encoding="utf-8") as f:
            f.write("=== " + op + "\n" + query + "\n" + json.dumps(variables) + "\n")
        if "projectItems" in query and "PullRequestProjectItems" in op:
            log(f"POST /graphql {op}: no project items")
            self._send({"data": {"repository": {"pullRequest": {"projectItems": {"totalCount": 0, "nodes": [], "pageInfo": {"hasNextPage": False, "endCursor": ""}}}}}})
            return
        if "pullRequest" in query:
            log(f"POST /graphql {op}: returns PR #{state['number']} body ({len(state['body'].encode())} bytes)")
            self._send({"data": {"repository": {"pullRequest": pr_node(state)}}})
            return
        if "viewer" in query:
            log(f"POST /graphql {op}: viewer")
            self._send({"data": {"viewer": {"login": "fixture-user"}}})
            return
        log(f"POST /graphql {op}: unhandled query {query[:200]!r}")
        self._send({"errors": [{"message": "not emulated"}]})


ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
