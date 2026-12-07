#!/usr/bin/env bash
# sdk-upgrade-diff.sh - find the SDK changes that a consumer codebase meets when it upgrades an SDK.
#
# API-agnostic: it knows nothing about any one API. It compares two tags of an SDK's source, finds the
# changed files whose type names the consumer code uses, and writes the diffs to read before editing.
#
# Usage:
#   sdk-upgrade-diff.sh --sdk <sdk-source-dir> --old <old-tag> --new <new-tag> --project <consumer-code-dir>
#                       [--out <dir>] [--src <path-in-sdk>] [--exclude <path-in-sdk>]...
#                       [--ext cs] [--limits-regex <regex>] [--comment-regex <regex>]
#
#   --src      SDK folder to compare. Default: the one folder src/<Name>/ that has a Core/ runtime folder.
#   --exclude  SDK folder to leave out; repeatable. Default when --src is detected: <src>/Core.
#   --out      Where the files go. Default: ${TMPDIR:-/tmp}/sdk-upgrade-diff-<new-tag>.
#
# Writes to --out:
#   changed.txt     every file the new version changes (inside --src, minus --exclude)
#   names.txt       the type name of each changed file (its file name without the extension)
#   used-names.txt  the names your code uses: whole word, case-sensitive
#   used-files.txt  the changed files whose type your code names. Edit it to add files your code reaches
#                   without naming them: one path per line, the reason on its own line above, starting
#                   with '#'. Then run the same command again: your lines are kept and the diffs rebuilt.
#   used-diff.txt   the diff of every file in used-files.txt, 3 lines of context, doc-comment-only hunks left out
#   no-code-change.txt  the files in used-files.txt with no hunk in used-diff.txt (only doc comments changed,
#                   or the file did not change): read their doc comments at both tags
#   limits.txt      every changed file in the whole --src in which a validation attribute changed
#   added.txt       files the new version adds
#   removed.txt     files the new version removes
#
# Runs on Windows, macOS and Linux. Needs bash 3.2 or later (macOS's own is fine), git 2.30 or later, awk and
# sort. On Windows, run it with Git's bash, not WSL's: from PowerShell or cmd, plain `bash` can start WSL, where
# Windows paths do not exist. One launch line that picks the right bash on every OS:
#   git -c "alias.sdk-upgrade-diff=!bash '<path>/sdk-upgrade-diff.sh'" sdk-upgrade-diff --sdk ... --old ... --new ... --project ...
# Exit codes: 0 done, 2 bad arguments or tools, 3 git failed.
set -euo pipefail

die() { echo "sdk-upgrade-diff: $*" >&2; exit 2; }

sdk= old= new= project= out= src= ext=cs
excludes=()
limits_regex='\[(StringLength|MaxLength|MinLength|Range|RegularExpression|Minimum|Maximum)\b'
comment_regex='^[[:space:]]*///'

while [ $# -gt 0 ]; do
  case "$1" in
    --sdk) sdk=${2:?}; shift 2 ;;
    --old) old=${2:?}; shift 2 ;;
    --new) new=${2:?}; shift 2 ;;
    --project) project=${2:?}; shift 2 ;;
    --out) out=${2:?}; shift 2 ;;
    --src) src=${2:?}; shift 2 ;;
    --exclude) excludes+=("${2:?}"); shift 2 ;;
    --ext) ext=${2:?}; shift 2 ;;
    --limits-regex) limits_regex=${2:?}; shift 2 ;;
    --comment-regex) comment_regex=${2:?}; shift 2 ;;
    -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done

# git diff -I (leave out doc-comment-only hunks) needs git 2.30 or later.
gv=$(git --version | awk '{ split($3, v, "."); print v[1] * 1000 + v[2] }')
[ "${gv:-0}" -ge 2030 ] || die "needs git 2.30 or later; found: $(git --version)"

[ -n "$sdk" ] && [ -n "$old" ] && [ -n "$new" ] && [ -n "$project" ] || die "--sdk, --old, --new and --project are required (see --help)"
git -C "$sdk" rev-parse --git-dir >/dev/null 2>&1 || die "--sdk is not a git checkout: $sdk"
[ -d "$project" ] || die "--project is not a folder: $project"
for ref in "$old" "$new"; do
  git -C "$sdk" rev-parse --verify --quiet "$ref^{commit}" >/dev/null || die "no tag or commit '$ref' in $sdk (git -C $sdk tag --list)"
done

# The SDK folder to compare. APIMatic C# SDKs keep their runtime in src/<Name>/Core.
if [ -z "$src" ]; then
  cands=$(git -C "$sdk" ls-tree -d --name-only "$new" src/ 2>/dev/null | while read -r d; do
    git -C "$sdk" cat-file -e "$new:$d/Core" 2>/dev/null && echo "$d"; done || true)
  [ "$(printf '%s\n' "$cands" | grep -c .)" = 1 ] || die "cannot tell which SDK folder to compare; pass --src (candidates: ${cands:-none})"
  src=$cands
  [ ${#excludes[@]} -gt 0 ] || excludes=("$src/Core")
fi
spec=("$src")
excl_text=nothing
if [ ${#excludes[@]} -gt 0 ]; then
  excl_text="${excludes[*]}"
  for e in "${excludes[@]}"; do spec+=(":(exclude)$e"); done
fi

out=${out:-${TMPDIR:-/tmp}/sdk-upgrade-diff-$new}
mkdir -p "$out"
g() { git -C "$sdk" "$@" || { echo "sdk-upgrade-diff: git $* failed" >&2; exit 3; }; }

# 1. Every changed file, and its type name.
g diff --name-only --output="$out/changed.txt" "$old" "$new" -- "${spec[@]}"
awk -F/ -v ext=".$ext" '{ b=$NF; if (substr(b, length(b)-length(ext)+1) == ext) print substr(b, 1, length(b)-length(ext)) }' \
  "$out/changed.txt" | sort -u > "$out/names.txt"

# 2. The names the consumer code uses: whole word, case-sensitive. Tracked and untracked source files,
#    minus what .gitignore ignores (bin/, obj/); --no-index when the project is not a git checkout.
if git -C "$project" rev-parse --git-dir >/dev/null 2>&1; then mode=(--untracked); else mode=(--no-index --exclude-standard); fi
if [ -s "$out/names.txt" ]; then
  git -C "$project" grep "${mode[@]}" -h -o -w -F -f "$out/names.txt" -- "*.$ext" | sort -u > "$out/used-names.txt" || true
else
  : > "$out/used-names.txt"
fi

# 3. The changed files those names belong to, matched on the file name only (folders never match).
#    Lines already in used-files.txt (your additions and their '#' notes) are kept.
found=$(awk -F/ -v ext=".$ext" 'FILENAME == ARGV[1] { u[$0]; next }
  { b=$NF; if (substr(b, length(b)-length(ext)+1) == ext && substr(b, 1, length(b)-length(ext)) in u) print }' \
  "$out/used-names.txt" "$out/changed.txt")
touch "$out/used-files.txt"
printf '%s\n' "$found" | awk '{ sub(/\r$/, "") } FILENAME == ARGV[1] { have[$0]; next } NF && !($0 in have)' "$out/used-files.txt" - >> "$out/used-files.txt"
used=()
while IFS= read -r line; do
  line=${line%$'\r'}
  case "$line" in ''|'#'*) ;; *) used+=("$line") ;; esac
done < <(awk '{ sub(/\r$/, "") } !seen[$0]++' "$out/used-files.txt")

# 4. The diff of every used file. Hunks that change only doc comments are left out; read those at both tags.
#    no-code-change.txt names the used files that therefore have no hunk in used-diff.txt, so none drops silently.
if [ ${#used[@]} -gt 0 ]; then
  g diff -U3 -I"$comment_regex" --output="$out/used-diff.txt" "$old" "$new" -- "${used[@]}"
  awk '/^diff --git / { sub(/^.* b\//, ""); shown[$0]; next } FILENAME == ARGV[1] { next }
       { sub(/\r$/, "") } NF && $0 !~ /^#/ && !($0 in shown) && !seen[$0]++' \
    "$out/used-diff.txt" "$out/used-files.txt" > "$out/no-code-change.txt"
else
  : > "$out/used-diff.txt"; : > "$out/no-code-change.txt"
fi

# 5. Changed limits anywhere in the compared folder, with the record and member around them.
g diff --diff-filter=M -U2 -I"$comment_regex" -G"$limits_regex" --output="$out/limits.txt" "$old" "$new" -- "${spec[@]}"

# 6. Files the new version adds and removes.
g diff --diff-filter=A --name-only --output="$out/added.txt" "$old" "$new" -- "${spec[@]}"
g diff --diff-filter=D --name-only --output="$out/removed.txt" "$old" "$new" -- "${spec[@]}"

lines() { awk 'END { print NR }' "$1"; }
cat <<EOF
sdk-upgrade-diff: $old -> $new, compared $src (excluding: $excl_text)
  $out/changed.txt     $(lines "$out/changed.txt") files changed
  $out/used-names.txt  $(lines "$out/used-names.txt") of $(lines "$out/names.txt") changed type names appear in $project
  $out/used-files.txt  ${#used[@]} files (add the ones your code reaches without naming them, then run again)
  $out/used-diff.txt   $(lines "$out/used-diff.txt") lines: read to the end
  $out/no-code-change.txt  $(lines "$out/no-code-change.txt") used files with no code change (doc comments only, or unchanged): read their doc comments at both tags
  $out/limits.txt      $(lines "$out/limits.txt") lines: read to the end
  $out/added.txt       $(lines "$out/added.txt") files added
  $out/removed.txt     $(lines "$out/removed.txt") files removed
EOF
