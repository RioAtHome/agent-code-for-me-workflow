#!/usr/bin/env bash
# Tests `jira.sh attachments` with a stubbed curl. No network.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fails=0
pass() { echo "ok   $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }

mkdir -p "$T/bin"
# curl stub: issue JSON for API calls; fake bytes for attachment downloads
# (-o FILE), counting downloads; attachment 3 returns 404.
cat > "$T/bin/curl" <<EOF
#!/usr/bin/env bash
cat >/dev/null
out=""; url=""
while [ \$# -gt 0 ]; do case "\$1" in -o) out="\$2"; shift ;; https://*) url="\$1" ;; esac; shift; done
case "\$url" in
  */attachment/content/3) printf '404' ;;
  */attachment/content/*) echo download >> "$T/downloads"; printf 'PNGDATA' > "\$out"; printf '200' ;;
  *) printf '%s\n200' '{"fields":{"attachment":[
      {"id":"1","filename":"Mock up (v2)&final.png","mimeType":"image/png","size":10},
      {"id":"2","filename":"notes.zip","mimeType":"application/zip","size":10},
      {"id":"4","filename":"spec.pdf","mimeType":"application/pdf","size":10},
      {"id":"5","filename":"huge.png","mimeType":"image/png","size":99999999}]}}' ;;
esac
EOF
chmod +x "$T/bin/curl"
cat > "$T/config.json" <<EOF
{ "jira": { "site": "https://example.atlassian.net" } }
EOF
export PATH="$T/bin:$PATH" WF_CONFIG="$T/config.json" WF_ENV_FILE="$T/none.env" \
  JIRA_EMAIL=x JIRA_API_TOKEN=y WF_ATTACH_DIR="$T/cache"
J="$here/../skills/ticket/scripts/jira.sh"

out="$(bash "$J" attachments MTP-1 2>"$T/err")"
[ "$(jq -r '[.[].filename] | join(",")' <<<"$out")" = "Mock up (v2)&final.png,spec.pdf" ] && pass "images and PDFs only" || fail "filter: $out"
p="$(jq -r '.[0].path' <<<"$out")"
[ "$p" = "$T/cache/MTP-1/1-Mock_up__v2__final.png" ] && [ "$(cat "$p")" = PNGDATA ] && pass "saved under cache with a safe name" || fail "path: $p"
grep -q "skipping notes.zip" "$T/err" && grep -q "skipping huge.png (larger than 20 MB)" "$T/err" && pass "skips reported on stderr" || fail "stderr: $(cat "$T/err")"

bash "$J" attachments MTP-1 >/dev/null 2>&1
[ "$(wc -l < "$T/downloads" | tr -d ' ')" = 2 ] && pass "second run uses the cache" || fail "downloads: $(wc -l < "$T/downloads")"

# A failed download fails loudly and leaves no partial file.
sed -i.bak 's/"id":"4","filename":"spec.pdf"/"id":"3","filename":"gone.png"/; s#application/pdf#image/png#' "$T/bin/curl"
if out="$(bash "$J" attachments MTP-1 2>&1)"; then fail "404 should fail"; else
  case "$out" in *"HTTP 404"*) pass "404 fails loudly" ;; *) fail "404: $out" ;; esac
fi
if compgen -G "$T/cache/MTP-1/*.part" >/dev/null; then fail "partial file left"; else pass "no partial file left"; fi

[ "$fails" -eq 0 ] && echo "attachments_test: all passed" || { echo "attachments_test: $fails failed"; exit 1; }
