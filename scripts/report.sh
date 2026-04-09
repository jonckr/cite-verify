#!/usr/bin/env bash
# report.sh — render a Markdown verification report from a verdicts.jsonl file
#
# Usage: report.sh <path-to-verdicts.jsonl>
#
# Output: Markdown report to stdout.
#
# Security: sanitizes all strings from external sources (Crossref) before
# embedding in the Markdown. Strips terminal control sequences, escapes
# Markdown metacharacters that could be used for report injection.

set -euo pipefail

if [ "$#" -ne 1 ]; then
    echo "usage: report.sh <verdicts.jsonl>" >&2
    exit 2
fi

VERDICTS_FILE="$1"

if [ ! -f "$VERDICTS_FILE" ]; then
    echo "error: verdicts file not found: $VERDICTS_FILE" >&2
    exit 2
fi

# Sanitize a string for safe inclusion in Markdown.
# - Strip terminal control sequences (ESC-anything).
# - Strip non-printable characters except whitespace.
# - Escape Markdown metacharacters that could inject headings or code.
sanitize() {
    printf '%s' "$1" \
        | tr -d '\000-\010\013\014\016-\037\177' \
        | sed -E '
            s/\\/\\\\/g
            s/`/\\`/g
            s/\*/\\*/g
            s/_/\\_/g
            s/\[/\\[/g
            s/\]/\\]/g
            s/^#/\\#/g
        '
}

# Count by status.
total=$(wc -l < "$VERDICTS_FILE" | tr -d ' ')
verified=$(grep -c '"status":"VERIFIED"' "$VERDICTS_FILE" || echo 0)
partial=$(grep -c '"status":"PARTIAL_MATCH"' "$VERDICTS_FILE" || echo 0)
metadata_mismatch=$(grep -c '"status":"METADATA_MISMATCH"' "$VERDICTS_FILE" || echo 0)
not_found=$(grep -c '"status":"NOT_FOUND"' "$VERDICTS_FILE" || echo 0)
needs_manual=$(grep -c '"status":"NEEDS_MANUAL_VERIFICATION"' "$VERDICTS_FILE" || echo 0)

# Strip newlines from counts (some shells leave whitespace).
verified=$(printf '%s' "$verified" | tr -d '[:space:]')
partial=$(printf '%s' "$partial" | tr -d '[:space:]')
metadata_mismatch=$(printf '%s' "$metadata_mismatch" | tr -d '[:space:]')
not_found=$(printf '%s' "$not_found" | tr -d '[:space:]')
needs_manual=$(printf '%s' "$needs_manual" | tr -d '[:space:]')

# Header.
cat <<HEADER
# cite-verify report

**Total citations checked:** $total
**Verified:** $verified
**Partial match:** $partial
**Metadata mismatch (likely hallucination):** $metadata_mismatch
**Not found:** $not_found
**Needs manual verification:** $needs_manual

HEADER

# Critical issues section (metadata mismatches come first).
if [ "$metadata_mismatch" -gt 0 ] || [ "$not_found" -gt 0 ]; then
    printf '## Critical issues\n\n'
    while IFS= read -r verdict; do
        status=$(printf '%s' "$verdict" | jq -r '.status')
        case "$status" in
            METADATA_MISMATCH|NOT_FOUND) ;;
            *) continue ;;
        esac
        idx=$(printf '%s' "$verdict" | jq -r '.index')
        claimed_title=$(printf '%s' "$verdict" | jq -r '.claimed.title // ""')
        claimed_authors=$(printf '%s' "$verdict" | jq -r '.claimed.authors | join(", ")')
        claimed_year=$(printf '%s' "$verdict" | jq -r '.claimed.year // ""')
        canonical_title=$(printf '%s' "$verdict" | jq -r '.lookup.records[0].title // ""')
        canonical_authors=$(printf '%s' "$verdict" | jq -r '[.lookup.records[0].authors[]? | .family] | join(", ")')
        canonical_year=$(printf '%s' "$verdict" | jq -r '.lookup.records[0].year // ""')
        canonical_doi=$(printf '%s' "$verdict" | jq -r '.lookup.records[0].DOI // ""')
        lookup_mode=$(printf '%s' "$verdict" | jq -r '.lookup_mode')
        f1=$(printf '%s' "$verdict" | jq -r '.match.f1 // 0')

        printf '### %s: Citation #%s — %s\n\n' "$status" "$idx" "$(sanitize "$claimed_title")"
        printf '**You cited:** %s (%s). %s.\n\n' \
            "$(sanitize "$claimed_authors")" \
            "$(sanitize "$claimed_year")" \
            "$(sanitize "$claimed_title")"
        if [ "$status" = "METADATA_MISMATCH" ] && [ -n "$canonical_title" ]; then
            printf '**Canonical record at %s:** %s (%s). %s.\n\n' \
                "$(sanitize "$canonical_doi")" \
                "$(sanitize "$canonical_authors")" \
                "$(sanitize "$canonical_year")" \
                "$(sanitize "$canonical_title")"
            printf '**Diagnosis:** The identifier is real but the claimed title does not match. This is the LLM-hallucination pattern. Verify whether you intended to cite the canonical paper above, or whether you meant a different paper entirely. Title similarity F1: %s.\n\n' "$f1"
        else
            printf '**Diagnosis:** No matching record was found in Crossref via %s lookup. Manually verify the citation is real.\n\n' "$lookup_mode"
        fi
    done < "$VERDICTS_FILE"
fi

# Detailed findings.
printf '## All findings\n\n'
printf '| # | Status | Citation |\n'
printf '|---|--------|----------|\n'
while IFS= read -r verdict; do
    idx=$(printf '%s' "$verdict" | jq -r '.index')
    status=$(printf '%s' "$verdict" | jq -r '.status')
    claimed_title=$(printf '%s' "$verdict" | jq -r '.claimed.title // ""')
    claimed_authors=$(printf '%s' "$verdict" | jq -r '.claimed.authors[0] // ""')
    claimed_year=$(printf '%s' "$verdict" | jq -r '.claimed.year // ""')

    icon=""
    case "$status" in
        VERIFIED) icon="OK" ;;
        PARTIAL_MATCH) icon="WARN" ;;
        METADATA_MISMATCH) icon="FAIL" ;;
        NOT_FOUND) icon="FAIL" ;;
        *) icon="?" ;;
    esac

    short=$(sanitize "$claimed_authors $claimed_year $claimed_title" | cut -c1-100)
    printf '| %s | %s %s | %s |\n' "$idx" "$icon" "$status" "$short"
done < "$VERDICTS_FILE"

# Footer with feedback link.
cat <<'FOOTER'

---

**Caught a hallucination? False positive? Missed something?**
Share it at https://github.com/jonckr/cite-verify/issues to help others catch the same pattern.
FOOTER
