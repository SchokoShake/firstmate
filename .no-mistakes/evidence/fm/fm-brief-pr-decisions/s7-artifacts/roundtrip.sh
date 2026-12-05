#!/usr/bin/env bash
# Drives the no-mistakes brief's PR-body edit step with the real gh against the
# disposable localhost GitHub emulator. Args: <workspace> <brief> <repo-root>
set -u
W=$1 BRIEF=$2 REPO=$3
G=$W/gh
# shellcheck disable=SC1091
. "$G/env.sh"
cd "$G" || exit 1
URL=https://github.localhost/fixture-org/fixture-repo/pull/7

reset_state() {
  python3 -I -c 'import json,sys; s=json.load(open(sys.argv[1])); s["body"]=open(sys.argv[2],"rb").read().decode(); s.pop("edits",None); json.dump(s,open(sys.argv[1],"w"))' \
    "$G/state.json" "$G/state.json.original-body"
  : > "$G/requests.log"
}
server_body() {
  python3 -I -c 'import json,sys; sys.stdout.buffer.write(json.load(open(sys.argv[1]))["body"].encode())' "$G/state.json"
}
roundtrip() { # label read-template write-template file
  local label=$1 rt=$2 wt=$3 f=$4 rcmd wcmd
  reset_state
  : > "$f"
  rcmd=${rt//<PR url>/$URL}; rcmd=${rcmd//<file>/$f}
  wcmd=${wt//<PR url>/$URL}; wcmd=${wcmd//<file>/$f}
  echo "## $label"
  echo "\$ $rcmd"; eval "$rcmd"; echo "exit=$?"
  echo "read file: $(wc -c < "$f") bytes (server body: $(wc -c < "$G/state.json.original-body") bytes); last byte: $(tail -c1 "$f" | od -An -c | tr -s ' ')"
  echo "\$ python3 insert_decisions.py $f decisions.md   # the worker inserts the section after ## What Changed"
  python3 -I "$W/scripts/insert_decisions.py" "$f" "$G/decisions.md"
  echo "\$ $wcmd"; eval "$wcmd"; echo "exit=$?"
  echo "-- requests the real gh sent to the localhost GitHub emulator:"; sed 's/^/   /' "$G/requests.log"
  server_body > "$G/$label.final-body.md"
  echo "-- final PR body stored server-side ($(wc -c < "$G/$label.final-body.md") bytes): diff original -> final"
  diff -u --label original-body --label final-body "$G/state.json.original-body" "$G/$label.final-body.md"
  python3 -I - "$G/state.json.original-body" "$G/$label.final-body.md" "$G/decisions.md" <<'PY'
import sys
orig = open(sys.argv[1], "rb").read(); final = open(sys.argv[2], "rb").read()
sec = open(sys.argv[3], "rb").read().rstrip(b"\n") + b"\n\n"
print("   contains '## Decisions' heading line:", b"\n## Decisions\n" in final)
print("   attestation comment intact:", final.count(b"<!-- no-mistakes-attestation") == orig.count(b"<!-- no-mistakes-attestation") == 1)
print("   signature line still the final bytes:", final.endswith(orig.splitlines()[-1]))
stripped = final.replace(sec, b"", 1)
print("   final minus the inserted section == original body, byte for byte:", stripped == orig)
if stripped != orig:
    print("   original tail bytes:", repr(orig[-24:]), " vs final tail bytes:", repr(stripped[-24:]))
wc = final.index(b"## What Changed"); dec = final.index(b"## Decisions"); nxt = final.index(b"## Intent")
print("   section sits directly after ## What Changed (before ## Intent):", wc < dec < nxt)
PY
  echo
}

RT=$(grep -o "read the body with \`[^\`]*\`" "$BRIEF" | sed 's/^read the body with `//; s/`$//')
WT=$(grep -o "write it back with \`[^\`]*\`" "$BRIEF" | sed 's/^write it back with `//; s/`$//')
echo "Real $(gh --version | head -1) against a disposable localhost GitHub GraphQL emulator (HTTP_PROXY=127.0.0.1:18765, GH_HOST=github.localhost, synthetic token, isolated GH_CONFIG_DIR)."
echo "Commands taken verbatim from the scaffolded no-mistakes brief ($BRIEF):"
echo "  read : $RT"
echo "  write: $WT"
echo
roundtrip "branch-brief-template-read" "$RT" "$WT" "$G/body-template.md"
OLDRT=$(git -C "$REPO" show aea0870:bin/fm-brief.sh | grep -o "read the body with \`[^\`]*\`" | sed 's/^read the body with `//; s/`$//')
echo "Adversarial contrast: the read command of the earlier commit aea0870 ($OLDRT), which the fix commit replaced:"
roundtrip "earlier-commit-jq-read" "$OLDRT" "$WT" "$G/body-jq.md"
