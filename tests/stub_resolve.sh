#!/usr/bin/env bash
# Test helper: a resolve-base.sh stand-in. Stores base = WF_BASE, else
# $STUB_BASE, else EPIC-1, for the ticket. Sourced by tests via install_stub_resolve.
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
f="$(ticket_state_file "$1")"
mkdir -p "$(dirname "$f")"
jq -n --arg b "${WF_BASE:-${STUB_BASE:-EPIC-1}}" '{base: $b, source: "stub", chain: []}' | tee "$f"
