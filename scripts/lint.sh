#!/usr/bin/env bash
# lint.sh — main entry point for cite-verify
#
# Usage:
#   lint.sh                          — read citations from stdin
#   lint.sh -                        — same, explicit
#   lint.sh <file>                   — read citations from a file
#
# Accepts plain text, Markdown, BibTeX, or any file where citations appear
# one per line or separated by blank lines. For .docx files on macOS, the
# caller should first run `textutil -convert txt -- <file>` and pipe the
# result in.
#
# Output: human-readable Markdown report to stdout. Exit code 0 if all
# citations verified cleanly, 1 if any citation flagged as MISMATCH or
# METADATA_MISMATCH, 2 on internal error.
#
# Security: reads input as opaque bytes, 1 MB max per invocation,
# 60 citations max, allowlisted API endpoints only, log file symlink
# check before append, temp files 0600 with trap cleanup.

set -euo pipefail

SKILL_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MATCHER="$SKILL_DIR/scripts/title_match.sh"
LOOKUP="$SKILL_DIR/scripts/crossref_lookup.sh"
PARSER="$SKILL_DIR/scripts/parse_citation.sh"
REPORT="$SKILL_DIR/scripts/report.sh"
LOG_FILE="$SKILL_DIR/logs/verifications.jsonl"

MAX_INPUT_BYTES=1048576   # 1 MB
MAX_CITATIONS=60

TMPDIR_LOCAL=$(mktemp -d -t citeverify-lint)
trap 'rm -rf "$TMPDIR_LOCAL"' EXIT INT TERM

# Read input. Accept file path as first arg, or stdin if arg is "-" or absent.
INPUT_FILE=""
if [ "$#" -ge 1 ] && [ "$1" != "-" ]; then
    INPUT_FILE="$1"
    if [ ! -f "$INPUT_FILE" ]; then
        echo "error: file not found: $INPUT_FILE" >&2
        exit 2
    fi
    # Use -- before the path to prevent option injection if path starts with -.
    cp -- "$INPUT_FILE" "$TMPDIR_LOCAL/input.raw"
else
    cat > "$TMPDIR_LOCAL/input.raw"
fi

# Size bound check.
input_size=$(wc -c < "$TMPDIR_LOCAL/input.raw" | tr -d ' ')
if [ "$input_size" -gt "$MAX_INPUT_BYTES" ]; then
    echo "error: input exceeds ${MAX_INPUT_BYTES} byte limit ($input_size bytes)" >&2
    exit 2
fi

# Strip null bytes for safety.
tr -d '\000' < "$TMPDIR_LOCAL/input.raw" > "$TMPDIR_LOCAL/input.clean"

# Extract individual citations. Strategy: awk paragraph mode splits on
# blank lines; we collapse each paragraph to a single line, and the
# output file contains one citation per line. Downstream we read
# line-by-line — simple and portable.
awk '
BEGIN { RS="" }
{
    gsub(/[[:space:]]+/, " ");
    gsub(/^[[:space:]]+|[[:space:]]+$/, "");
    if (length($0) >= 10) print $0;
}
' "$TMPDIR_LOCAL/input.clean" > "$TMPDIR_LOCAL/citations.lines"

# Collect parsed records. Limit to MAX_CITATIONS to prevent DoS.
count=0
: > "$TMPDIR_LOCAL/records.jsonl"
while IFS= read -r content || [ -n "$content" ]; do
    [ -z "$content" ] && continue
    [ ${#content} -lt 10 ] && continue
    count=$((count + 1))
    if [ "$count" -gt "$MAX_CITATIONS" ]; then
        echo "warning: input has more than $MAX_CITATIONS citations, stopping" >&2
        break
    fi
    "$PARSER" "$content" >> "$TMPDIR_LOCAL/records.jsonl"
done < "$TMPDIR_LOCAL/citations.lines"

if [ "$count" -eq 0 ]; then
    echo "error: no citations found in input" >&2
    exit 2
fi

# For each parsed citation, look up Crossref and match title.
: > "$TMPDIR_LOCAL/verdicts.jsonl"
idx=0
while IFS= read -r record; do
    idx=$((idx + 1))
    # Extract fields.
    title=$(printf '%s' "$record" | jq -r '.title // ""')
    doi=$(printf '%s' "$record" | jq -r '.doi // ""')
    nber=$(printf '%s' "$record" | jq -r '.nber_number // ""')
    arxiv=$(printf '%s' "$record" | jq -r '.arxiv_id // ""')
    year=$(printf '%s' "$record" | jq -r '.year // ""')
    first_author=$(printf '%s' "$record" | jq -r '.authors[0] // ""')
    raw=$(printf '%s' "$record" | jq -r '.raw // ""')

    # Determine query path priority: DOI > NBER > arXiv > title search.
    lookup_result='{"ok":false,"error":"no lookup attempted","records":[]}'
    lookup_mode="none"
    if [ -n "$doi" ]; then
        lookup_mode="doi"
        lookup_result=$("$LOOKUP" doi "$doi" 2>/dev/null || echo '{"ok":false,"error":"lookup failed","records":[]}')
    elif [ -n "$nber" ]; then
        lookup_mode="nber"
        lookup_result=$("$LOOKUP" nber "$nber" 2>/dev/null || echo '{"ok":false,"error":"lookup failed","records":[]}')
    elif [ -n "$title" ] && [ ${#title} -ge 10 ]; then
        lookup_mode="search"
        lookup_result=$("$LOOKUP" search "$title" "$first_author" 2>/dev/null || echo '{"ok":false,"error":"lookup failed","records":[]}')
    else
        lookup_mode="insufficient_data"
    fi

    # If the lookup succeeded, match the claimed title against the top result.
    match_verdict="NEEDS_MANUAL_VERIFICATION"
    match_result='{"verdict":"NEEDS_MANUAL_VERIFICATION","f1":0}'
    ok=$(printf '%s' "$lookup_result" | jq -r '.ok // false')
    if [ "$ok" = "true" ]; then
        hit_count=$(printf '%s' "$lookup_result" | jq '.records | length')
        if [ "$hit_count" -gt 0 ]; then
            canonical_title=$(printf '%s' "$lookup_result" | jq -r '.records[0].title // ""')
            if [ -n "$canonical_title" ] && [ -n "$title" ]; then
                match_result=$("$MATCHER" "$title" "$canonical_title" 2>/dev/null || echo '{"verdict":"ERROR","f1":0}')
                match_verdict=$(printf '%s' "$match_result" | jq -r '.verdict // "ERROR"')
            fi
        fi
    fi

    # Map internal match verdict to user-facing status.
    case "$match_verdict" in
        EXACT|STRONG_MATCH|MATCH)
            status="VERIFIED" ;;
        WEAK_MATCH)
            status="PARTIAL_MATCH" ;;
        MISMATCH)
            if [ "$lookup_mode" = "doi" ] || [ "$lookup_mode" = "nber" ]; then
                status="METADATA_MISMATCH"
            else
                status="NOT_FOUND"
            fi
            ;;
        INSUFFICIENT)
            status="NEEDS_MANUAL_VERIFICATION" ;;
        *)
            if [ "$ok" = "true" ]; then
                status="NEEDS_MANUAL_VERIFICATION"
            else
                status="NOT_FOUND"
            fi
            ;;
    esac

    # Build the verdict record. -c for compact single-line output so the
    # downstream logging loop can read one verdict per line.
    jq -nc \
        --argjson idx "$idx" \
        --arg status "$status" \
        --arg lookup_mode "$lookup_mode" \
        --argjson record "$record" \
        --argjson lookup "$lookup_result" \
        --argjson match "$match_result" \
        '{
            index: $idx,
            status: $status,
            lookup_mode: $lookup_mode,
            claimed: $record,
            lookup: $lookup,
            match: $match
        }' >> "$TMPDIR_LOCAL/verdicts.jsonl"
done < "$TMPDIR_LOCAL/records.jsonl"

# Append to local log (after symlink check).
if [ -L "$LOG_FILE" ]; then
    echo "warning: log file is a symlink, refusing to write: $LOG_FILE" >&2
elif [ -e "$LOG_FILE" ] || touch "$LOG_FILE" 2>/dev/null; then
    chmod 600 "$LOG_FILE" 2>/dev/null || true
    timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
    while IFS= read -r verdict; do
        claimed_hash=$(printf '%s' "$verdict" | jq -r '.claimed.raw // ""' | shasum -a 256 | awk '{print $1}')
        jq -n \
            --arg ts "$timestamp" \
            --arg hash "$claimed_hash" \
            --arg status "$(printf '%s' "$verdict" | jq -r '.status')" \
            --arg mode "$(printf '%s' "$verdict" | jq -r '.lookup_mode')" \
            '{timestamp:$ts, citation_hash:("sha256:"+$hash), status:$status, lookup_mode:$mode}' >> "$LOG_FILE"
    done < "$TMPDIR_LOCAL/verdicts.jsonl"
fi

# Render the markdown report.
"$REPORT" "$TMPDIR_LOCAL/verdicts.jsonl"

# Exit code: 1 if any citation is METADATA_MISMATCH or NOT_FOUND, 0 otherwise.
if grep -q -E '"status":"(METADATA_MISMATCH|NOT_FOUND)"' "$TMPDIR_LOCAL/verdicts.jsonl"; then
    exit 1
fi
exit 0
