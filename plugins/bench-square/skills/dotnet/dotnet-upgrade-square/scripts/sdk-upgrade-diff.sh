#!/usr/bin/env bash
# sdk-upgrade-diff.sh - find the SDK changes that a consumer codebase meets when it upgrades an SDK.
#
# It knows nothing about any one API. It compares two tags of an SDK's source, finds the changed files your
# code uses (by name, through the members it reads or sets, and through the operations it calls), and writes
# what changed in them, to read before editing. It assumes the APIMatic C# SDK layout: a src/<Name>/ folder
# with Core/ and Api/, and enums declared as "public static readonly T Name = new(value)" (step 8).
#
# Usage:
#   sdk-upgrade-diff.sh --sdk <sdk-source-dir-or-git-url> --new <new-tag> --project <consumer-code-dir>...
#                       [--old <old-tag> | --package <package-id>] [--out <dir>] [--src <path-in-sdk>]
#                       [--exclude <path-in-sdk>]... [--api <path-in-sdk>] [--ext cs]
#                       [--limits-regex <regex>] [--comment-regex <regex>]
#
#   --sdk      The SDK source: a git checkout, or a git URL, which is cloned into <out>/sdk-src. A partial
#              clone (--filter=blob:none) works: the files the two tags need are fetched in one request.
#   --old      The tag you upgrade from. Or give --package <id>: the version is read from that package's
#              PackageReference in the project's .csproj files. A tag "v<version>" is tried too.
#   --project  Folder of the code you upgrade. Repeatable: give the test project too.
#   --src      SDK folder to compare. Default: the one folder src/<Name>/ that has a Core/ runtime folder.
#   --exclude  SDK folder to leave out; repeatable. Default when --src is detected: <src>/Core.
#   --api      SDK folder of the operation classes. Default: <src>/Api.
#   --out      Where the files go. Default: ${TMPDIR:-/tmp}/sdk-upgrade-diff-<new-tag>.
#
# Writes to --out (the summary it prints says what to do with each file):
#   used-files.txt    the changed files your code uses: those whose type it names, those it reaches through a
#                     member it reads or sets (also through a file that did not change), and the operation,
#                     request and response files of each operation it calls. Every line the script adds has its reason on a '#' line above it. Add files it
#                     missed the same way, then run the same command again: your lines are kept, the rest rebuilt.
#   used-diff.txt     the diff of every file in used-files.txt, 3 lines of context, doc-comment-only hunks left out
#   doc-diff.txt      the doc-comment-only hunks that used-diff.txt left out, minus hunks that only change links
#   removed-used.txt  every member and type your code uses that the new version removes: its declaration and doc
#                     comment at the old tag, where your code uses it, and the members the same file adds
#   limits-used.txt   every hunk in which a validation attribute changed, in the files of used-files.txt
#   limits-other.txt  the other files with such a hunk: your code neither names nor reaches them (their hunks
#                     are in .work/limits.txt)
#   enum-values.txt   every enum in used-files.txt: the values added or dropped since the old tag, and the full list
#                     at the new tag for an enum that is new, that changed, or that is the new type of a member
#                     whose type changed (an unchanged enum your code already used gets one line)
#   no-code-change.txt  files in used-files.txt with no hunk in used-diff.txt (doc comments only, or no change)
#   added.txt         files the new version adds (a renamed file is listed here under its new name)
#   removed.txt       files the new version removes (and renamed files, under their old name)
#
# Runs on Windows, macOS and Linux. Needs bash 3.2 or later (macOS's own is fine), git 2.30 or later, awk and
# sort. On Windows, run it with Git's bash, not WSL's: from PowerShell or cmd, plain `bash` can start WSL, where
# Windows paths do not exist. One launch line that picks the right bash on every OS (the space after "!" keeps
# interactive bash and zsh from reading "!bash" as a history expansion):
#   git -c "alias.sdk-upgrade-diff=! bash '<path>/sdk-upgrade-diff.sh'" sdk-upgrade-diff --sdk ... --new ... --project ...
# Paths may use / or \ on Windows; paths reach awk through the environment, never "awk -v", which eats backslashes.
# Exit codes: 0 done, 2 bad arguments or tools, 3 git failed.
set -euo pipefail

die() { echo "sdk-upgrade-diff: $*" >&2; exit 2; }

sdk= old= new= out= src= api= package= ext=cs
projects=()
excludes=()
limits_regex='\[(StringLength|MaxLength|MinLength|Range|RegularExpression|Minimum|Maximum)\b'
comment_regex='^[[:space:]]*///'

while [ $# -gt 0 ]; do
  case "$1" in
    --sdk) sdk=${2:?}; shift 2 ;;
    --old) old=${2:?}; shift 2 ;;
    --new) new=${2:?}; shift 2 ;;
    --project) projects+=("${2:?}"); shift 2 ;;
    --package) package=${2:?}; shift 2 ;;
    --out) out=${2:?}; shift 2 ;;
    --src) src=${2:?}; shift 2 ;;
    --api) api=${2:?}; shift 2 ;;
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

[ -n "$sdk" ] && [ -n "$new" ] && [ ${#projects[@]} -gt 0 ] || die "--sdk, --new and --project are required (see --help)"
[ -n "$old" ] || [ -n "$package" ] || die "give --old <tag>, or --package <id> to read it from the project (see --help)"
for p in "${projects[@]}"; do [ -d "$p" ] || die "--project is not a folder: $p"; done

out=${out:-${TMPDIR:-/tmp}/sdk-upgrade-diff-$new}
mkdir -p "$out"
work="$out/.work"
rm -rf "$work"; mkdir -p "$work"

# The SDK source: clone it when --sdk is a URL.
case "$sdk" in
  http://*|https://*|ssh://*|git@*|file://*)
    url=$sdk; sdk="$out/sdk-src"
    if git -C "$sdk" rev-parse --git-dir >/dev/null 2>&1; then
      git -C "$sdk" fetch --quiet --tags origin || { echo "sdk-upgrade-diff: git fetch $url failed" >&2; exit 3; }
    else
      git clone --quiet --no-checkout "$url" "$sdk" || { echo "sdk-upgrade-diff: git clone $url failed" >&2; exit 3; }
    fi ;;
esac
git -C "$sdk" rev-parse --git-dir >/dev/null 2>&1 || die "--sdk is not a git checkout or a git URL: $sdk"

# The old version: read it from the package reference when --old is not given.
if [ -z "$old" ]; then
  old=$(for p in "${projects[@]}"; do find "$p" -name '*.csproj' -type f; done | while IFS= read -r f; do
          awk -v pkg="$package" '{ sub(/\r$/, ""); l = tolower($0) }
            index(l, "include=\"" tolower(pkg) "\"") && match($0, /Version="[^"]*"/) { print substr($0, RSTART + 9, RLENGTH - 10) }' "$f"
        done | sort -u)
  [ -n "$old" ] || die "no PackageReference to $package with a Version in the .csproj files of the project; pass --old"
  [ "$(printf '%s\n' "$old" | grep -c .)" = 1 ] || die "the project references more than one version of $package ($(echo $old)); pass --old"
fi

# A tag, or the tag with a "v" added or taken off.
resolve() {
  local c
  for c in "$1" "v$1" "${1#v}"; do
    if git -C "$sdk" rev-parse --verify --quiet "$c^{commit}" >/dev/null; then echo "$c"; return 0; fi
  done
  return 1
}
tags=$(git -C "$sdk" tag --list | tr '\n' ' ')
r=$(resolve "$old") || die "no tag or commit '$old' in $sdk (tags: ${tags:-none})"; old=$r
r=$(resolve "$new") || die "no tag or commit '$new' in $sdk (tags: ${tags:-none})"; new=$r

# The SDK folder to compare. APIMatic C# SDKs keep their runtime in src/<Name>/Core.
if [ -z "$src" ]; then
  cands=$(git -C "$sdk" ls-tree -d --name-only "$new" src/ 2>/dev/null | while read -r d; do
    git -C "$sdk" cat-file -e "$new:$d/Core" 2>/dev/null && echo "$d"; done || true)
  [ "$(printf '%s\n' "$cands" | grep -c .)" = 1 ] || die "cannot tell which SDK folder to compare; pass --src (candidates: ${cands:-none})"
  src=$cands
  [ ${#excludes[@]} -gt 0 ] || excludes=("$src/Core")
fi
api=${api:-$src/Api}
spec=("$src")
excl_text=nothing
if [ ${#excludes[@]} -gt 0 ]; then
  excl_text="${excludes[*]}"
  for e in "${excludes[@]}"; do spec+=(":(exclude)$e"); done
fi

g() { git -C "$sdk" "$@" || { echo "sdk-upgrade-diff: git $* failed" >&2; exit 3; }; }
# git grep over the SDK at both tags; no match is not an error.
sdk_grep() { local re=$1; shift; git -C "$sdk" grep -E "$re" "$old" -- "$@" || true; git -C "$sdk" grep -E "$re" "$new" -- "$@" || true; }
# git grep over every project's source files (tracked and untracked, minus what .gitignore ignores, such as
# bin/ and obj/); --no-index when a project is not a git checkout. "-n" output starts with the project folder.
proj_grep() {
  local p loc=
  case " $* " in *" -n "*) loc=1 ;; esac
  for p in "${projects[@]}"; do
    if git -C "$p" rev-parse --git-dir >/dev/null 2>&1; then git -C "$p" grep --untracked "$@" -- "*.$ext" || true
    else git -C "$p" grep --no-index --exclude-standard "$@" -- "*.$ext" || true; fi | P="$p/" awk -v loc="$loc" '
      { sub(/\r$/, ""); print (loc ? ENVIRON["P"] : "") $0 }'
  done
}
lines() { awk 'END { print NR }' "$1"; }
list_used() { awk '{ sub(/\r$/, "") } NF && !/^#/ && !seen[$0]++' "$out/used-files.txt"; }
to_array() { used=(); while IFS= read -r l; do if [ -n "$l" ]; then used+=("$l"); fi; done; }
# Appends "path<TAB>reason" lines from stdin to used-files.txt, each path not there yet under its reason.
append_used() {
  awk -F '\t' 'FILENAME == ARGV[1] { sub(/\r$/, ""); have[$0]; next }
    NF && !($1 in have) { have[$1]; print "# " $2; print $1; n++ } END { exit n == 0 }' "$out/used-files.txt" - \
    >> "$out/used-files.txt" || true
}
# Prints "path<TAB>reason" for each type token of stdin ("token<TAB>reason") that names a file of the list $1
# (default: the changed files).
token_files() {
  awk -F '\t' -v ext=".$ext" 'FILENAME == ARGV[1] { b = $0; sub(/\r$/, "", b); sub(/.*\//, "", b)
      if (substr(b, length(b) - length(ext) + 1) == ext) { b = substr(b, 1, length(b) - length(ext)); f[b] = f[b] SUBSEP $0 }; next }
    ($1 in f) { n = split(substr(f[$1], 2), ps, SUBSEP); for (i = 1; i <= n; i++) print ps[i] "\t" $2 }' "${1:-$work/changed.txt}" -
}

# Splits "path<TAB>reason" lines: a changed file is listed in used-files.txt; an unchanged one goes only to
# .work/walk.txt, so that step 3c looks inside it for members that lead to changed files, without listing it.
route() {
  cat > "$work/route.tsv"
  awk -F '\t' 'FILENAME == ARGV[1] { c[$0]; next } NF && ($1 in c)' "$work/changed.txt" "$work/route.tsv" | append_used
  awk -F '\t' 'FILENAME == ARGV[1] { c[$0]; next } NF && !($1 in c) { print $1 }' "$work/changed.txt" "$work/route.tsv" >> "$work/walk.txt"
}

# A partial clone (git clone --filter=blob:none) has the history but not the file contents, and git would fetch
# each file the steps below read from the remote in a request of its own: minutes for a whole SDK. Fetch every
# file the two tags hold under --src that is not there yet, in one request.
# The remote it fetches from: extensions.partialclone (older git), or the remote marked promisor (git 2.4x+).
promisor=$(git -C "$sdk" config --get extensions.partialclone 2>/dev/null \
  || git -C "$sdk" config --get-regexp '^remote\..*\.promisor$' 2>/dev/null \
     | awk 'tolower($2) == "true" { r = $1; sub(/^remote\./, "", r); sub(/\.promisor$/, "", r); print r; exit }' || true)
if [ -n "$promisor" ]; then
  { git -C "$sdk" ls-tree -r "$old" -- "$src"; git -C "$sdk" ls-tree -r "$new" -- "$src"; } 2>/dev/null \
    | awk '$2 == "blob" { print $3 }' | sort -u > "$work/blobs.txt"
  git -C "$sdk" rev-list --objects --no-walk --missing=print "$old" "$new" 2>/dev/null | sed -n 's/^?//p' \
    | awk 'FILENAME == ARGV[1] { b[$0]; next } ($0 in b) && !s[$0]++' "$work/blobs.txt" - > "$work/fetch-blobs.txt" || true
  if [ -s "$work/fetch-blobs.txt" ]; then
    echo "sdk-upgrade-diff: $sdk is a partial clone; fetching the $(lines "$work/fetch-blobs.txt") files the two tags need in one request" >&2
    git -C "$sdk" -c fetch.negotiationAlgorithm=noop fetch --quiet --no-tags --no-write-fetch-head --recurse-submodules=no \
      --filter=blob:none --stdin "$promisor" < "$work/fetch-blobs.txt" \
      || echo "sdk-upgrade-diff: that fetch failed; git fetches each file when it is read instead, which is slow" >&2
  fi
fi

# 1. Every changed file, and its type name. --no-renames: a renamed file is listed under its old name and its new
#    one, so code that names the old type still finds it (git's rename pairs are kept in .work/renames.tsv).
g diff --no-renames --name-only --output="$work/changed.txt" "$old" "$new" -- "${spec[@]}"
awk -F/ -v ext=".$ext" '{ b=$NF; if (substr(b, length(b)-length(ext)+1) == ext) print substr(b, 1, length(b)-length(ext)) }' \
  "$work/changed.txt" | sort -u > "$work/names.txt"

# 2. The names the consumer code uses: whole word, case-sensitive.
if [ -s "$work/names.txt" ]; then
  proj_grep -h -o -w -F -f "$work/names.txt" | sort -u > "$work/used-names.txt"
else
  : > "$work/used-names.txt"
fi

# 3. The changed files your code uses. Lines already in used-files.txt (yours and their '#' notes) are kept.
#    An unchanged file your code uses is not listed, but step 3c still looks inside it (.work/walk.txt): a
#    response that did not change can hold a list of a record that did.
touch "$out/used-files.txt"
: > "$work/walk.txt"
g ls-tree -r --name-only "$new" -- "$src" | awk 'FILENAME == ARGV[1] { if (NF) ex[$0 "/"]; next }
  { for (e in ex) if (index($0, e) == 1) next; print }' <(printf '%s\n' "${excludes[@]+"${excludes[@]}"}") - > "$work/all-files.txt"
sort -u "$work/changed.txt" "$work/all-files.txt" > "$work/index.txt"
awk -F/ -v ext=".$ext" '{ b=$NF; if (substr(b, length(b)-length(ext)+1) == ext) print substr(b, 1, length(b)-length(ext)) }' \
  "$work/all-files.txt" | sort -u > "$work/all-names.txt"
if [ -s "$work/all-names.txt" ]; then
  proj_grep -h -o -w -F -f "$work/all-names.txt" | sort -u > "$work/used-all-names.txt"
else
  : > "$work/used-all-names.txt"
fi
awk -F/ -v ext=".$ext" 'FILENAME == ARGV[1] { u[$0]; next }
  { b=$NF; if (substr(b, length(b)-length(ext)+1) == ext && substr(b, 1, length(b)-length(ext)) in u) print $0 "\tnamed in your code" }' \
  "$work/used-all-names.txt" "$work/all-files.txt" | route
#    a. Named: the type name is the file name (folders never match).
awk -F/ -v ext=".$ext" 'FILENAME == ARGV[1] { u[$0]; next }
  { b=$NF; if (substr(b, length(b)-length(ext)+1) == ext && substr(b, 1, length(b)-length(ext)) in u) print $0 "\tnamed in your code" }' \
  "$work/used-names.txt" "$work/changed.txt" | append_used

#    b. Called: the operation file of each operation the code calls (receiver.Operation(...)), and the files of
#       the types in that operation's signature at either tag.
{ g ls-tree --name-only "$old" "$api/"; g ls-tree --name-only "$new" "$api/"; } 2>/dev/null \
  | awk -F/ -v ext=".$ext" '{ b=$NF; if (substr(b, length(b)-length(ext)+1) == ext) print substr(b, 1, length(b)-length(ext)) }' \
  | sort -u > "$work/api-names.txt"
if [ -s "$work/api-names.txt" ]; then
  proj_grep -h -o -E '\.[A-Z][A-Za-z0-9_]*\.[A-Z][A-Za-z0-9_]*[[:space:]]*\(' \
    | awk 'FILENAME == ARGV[1] { a[$0]; next } { s = $0; gsub(/[.([:space:]]+/, " ", s); split(s, w, " "); if (w[1] in a) print w[1] "." w[2] }' \
      "$work/api-names.txt" - | sort -u > "$work/calls.txt"
else
  : > "$work/calls.txt"
fi
if [ -s "$work/calls.txt" ]; then
  API="$api" awk -F. -v ext=".$ext" '{ ops[$1] = ops[$1] ", " $0 } END { for (c in ops) print ENVIRON["API"] "/" c ext "\toperation your code calls: " substr(ops[c], 3) }' \
    "$work/calls.txt" | awk -F '\t' 'FILENAME == ARGV[1] { ch[$0]; next } ($1 in ch)' "$work/changed.txt" - | sort | append_used
  call_files=(); while IFS= read -r c; do call_files+=("$api/$c.$ext"); done < <(cut -d. -f1 "$work/calls.txt" | sort -u)
  ops_alt=$(cut -d. -f2 "$work/calls.txt" | sort -u | paste -sd'|' -)
  sdk_grep "public[^(=]*[[:space:]]($ops_alt)[[:space:]]*\(" "${call_files[@]}" \
    | awk -v ext=".$ext" 'FILENAME == ARGV[1] { call[$0]; next }
      { sub(/\r$/, ""); i = index($0, ":"); r = substr($0, i + 1); j = index(r, ":"); path = substr(r, 1, j - 1); line = substr(r, j + 1)
        c = path; sub(/.*\//, "", c); c = substr(c, 1, length(c) - length(ext))
        sig = line; sub(/\(.*/, "", sig); n = split(sig, w, /[^A-Za-z0-9_]+/); op = w[n]; if (!((c "." op) in call)) next
        t = line; gsub(/[^A-Za-z0-9_]+/, " ", t); m = split(t, tk, " ")
        for (k = 1; k <= m; k++) if (tk[k] ~ /^[A-Z]/ && tk[k] != op && tk[k] != "Task" && tk[k] != "ValueTask") print tk[k] "\trequest or response of " c "." op " (your code calls it)" }' \
      "$work/calls.txt" - | token_files "$work/index.txt" | sort -u -t "$(printf '\t')" -k1,1 | route
fi

#    c. Reached: the type of every member your code reads or sets (its name appears in your code) on a file
#       already listed or in .work/walk.txt, at either tag; repeated for the files that adds, up to 4 levels. A
#       changed file is listed and an unchanged one walked through; an unchanged one is listed too when it is
#       the new type of a member whose type changed (a string that became an enum: the enum file can be older
#       than both tags).
prop_re='public[[:space:]][^(=]*[[:space:]][A-Za-z_][A-Za-z0-9_]*[[:space:]]*\{[[:space:]]*get'
: > "$work/visited.txt"
for depth in 1 2 3 4; do
  { list_used; cat "$work/walk.txt"; } \
    | awk 'FILENAME == ARGV[1] { v[$0]; next } NF && !($0 in v) && !s[$0]++' "$work/visited.txt" - > "$work/frontier.txt"
  to_array < "$work/frontier.txt"
  [ ${#used[@]} -gt 0 ] || break
  cat "$work/frontier.txt" >> "$work/visited.txt"
  sdk_grep "$prop_re" "${used[@]}" | awk -v ext=".$ext" -v o="$old" '
    { sub(/\r$/, ""); i = index($0, ":"); tag = (substr($0, 1, i - 1) == o) ? "o" : "n"; r = substr($0, i + 1); j = index(r, ":"); path = substr(r, 1, j - 1); line = substr(r, j + 1)
      if (!match(line, /public[ \t][^(=]*[ \t][A-Za-z_][A-Za-z0-9_]*[ \t]*\{[ \t]*get/)) next
      d = substr(line, RSTART, RLENGTH); sub(/[ \t]*\{[ \t]*get$/, "", d); n = split(d, w, /[ \t]+/); name = w[n]
      type = d; sub(/[ \t]+[A-Za-z_][A-Za-z0-9_]*$/, "", type); sub(/^public[ \t]+/, "", type)
      owner = path; sub(/.*\//, "", owner); owner = substr(owner, 1, length(owner) - length(ext))
      gsub(/[^A-Za-z0-9_]+/, " ", type); m = split(type, tk, " ")
      print name "\t-\t" owner "\t" tag
      for (k = 1; k <= m; k++) if (tk[k] ~ /^[A-Z]/ && tk[k] != owner) print name "\t" tk[k] "\t" owner "\t" tag }' | sort -u > "$work/members.tsv"
  cut -f1 "$work/members.tsv" | sort -u > "$work/member-names.txt"
  if [ -s "$work/member-names.txt" ]; then proj_grep -h -o -w -F -f "$work/member-names.txt" | sort -u > "$work/used-members.txt"
  else : > "$work/used-members.txt"; fi
  awk -F '\t' 'FILENAME == ARGV[1] { u[$0]; next } FNR == 1 { pass++ }
    pass == 1 && $4 == "o" { had[$3 SUBSEP $1]; was[$3 SUBSEP $1 SUBSEP $2]; next }
    pass == 2 && ($1 in u) && $4 == "n" && (($3 SUBSEP $1) in had) && !(($3 SUBSEP $1 SUBSEP $2) in was) {
      print $2 "\tthe type of " $3 "." $1 " changed to " $2 " (your code uses " $1 ")" }' \
    "$work/used-members.txt" "$work/members.tsv" "$work/members.tsv" | token_files "$work/all-files.txt" | sort -u -t "$(printf '\t')" -k1,1 | append_used
  awk -F '\t' 'FILENAME == ARGV[1] { u[$0]; next } ($1 in u) { print $2 "\treached through " $3 "." $1 " (your code uses " $1 ")" }' \
    "$work/used-members.txt" "$work/members.tsv" | token_files "$work/index.txt" | sort -u -t "$(printf '\t')" -k1,1 | route
done

#    d. Lines that name no file at either tag.
list_used | awk -v o="$old" -v n="$new" '{ print o ":" $0; print n ":" $0 }' | git -C "$sdk" cat-file --batch-check 2>/dev/null \
  | awk '/ missing$/ { s = $0; sub(/ missing$/, "", s); i = index(s, ":"); p = substr(s, i + 1); miss[p]++ } END { for (p in miss) if (miss[p] == 2) print p }' \
  | sort > "$work/missing.txt" || true
to_array < <(list_used)
list_used > "$work/used.txt"

# 4. The diff of every used file. Hunks that change only doc comments go to doc-diff.txt instead, minus hunks
#    that only change link targets. no-code-change.txt names the used files with no hunk in used-diff.txt.
if [ ${#used[@]} -gt 0 ]; then
  g diff -U3 -I"$comment_regex" --output="$out/used-diff.txt" "$old" "$new" -- "${used[@]}"
  awk '/^diff --git / { sub(/^.* b\//, ""); shown[$0]; next } FILENAME == ARGV[1] { next }
       { sub(/\r$/, "") } NF && $0 !~ /^#/ && !($0 in shown) && !seen[$0]++' \
    "$out/used-diff.txt" "$out/used-files.txt" > "$out/no-code-change.txt"
  g diff -U3 --output="$work/full-diff.txt" "$old" "$new" -- "${used[@]}"
  CRE="$comment_regex" awk '
    function flush(   k, linkonly) {
      if (hb != "" && anych && allc) {
        linkonly = 1; for (k in cnt) if (cnt[k] != 0) linkonly = 0
        if (!linkonly) { if (!shown) { printf "%s", hdr; shown = 1 }; printf "%s", hb }
      }
      hb = ""; anych = 0; allc = 1; split("", cnt)
    }
    BEGIN { re = ENVIRON["CRE"]; allc = 1 }
    { sub(/\r$/, "") }
    /^diff --git / { flush(); hdr = $0 "\n"; shown = 0; inhdr = 1; next }
    inhdr && !/^@@/ { hdr = hdr $0 "\n"; next }
    /^@@/ { flush(); inhdr = 0; hb = $0 "\n"; next }
    hb != "" { hb = hb $0 "\n"; c = substr($0, 1, 1)
      if (c == "+" || c == "-") { body = substr($0, 2); anych = 1; if (body !~ re) allc = 0
        k = body; gsub(/href="[^"]*"/, "", k); gsub(/[[:space:]]+/, " ", k); cnt[k] += (c == "+") ? 1 : -1 } }
    END { flush() }' "$work/full-diff.txt" > "$out/doc-diff.txt"
else
  : > "$out/used-diff.txt"; : > "$out/no-code-change.txt"; : > "$out/doc-diff.txt"
fi

# 5. Changed limits anywhere in the compared folder, with the record and member around them; then split by
#    whether the file is in used-files.txt.
g diff --diff-filter=MR -U2 -I"$comment_regex" -G"$limits_regex" --output="$work/limits.txt" "$old" "$new" -- "${spec[@]}"
OTHER="$out/limits-other.txt" awk 'BEGIN { other = ENVIRON["OTHER"] } FILENAME == ARGV[1] { u[$0]; next }
  /^diff --git / { p = $0; sub(/^.* b\//, "", p); a = $3; sub(/^a\//, "", a); keep = (p in u) || (a in u); if (!keep) print p > other }
  keep' "$work/used.txt" "$work/limits.txt" > "$out/limits-used.txt"
touch "$out/limits-other.txt"

# 6. Files the new version adds and removes.
g diff --no-renames --diff-filter=A --name-only --output="$out/added.txt" "$old" "$new" -- "${spec[@]}"
g diff --no-renames --diff-filter=D --name-only --output="$out/removed.txt" "$old" "$new" -- "${spec[@]}"
g diff -M --diff-filter=R --name-status --output="$work/renames-raw.txt" "$old" "$new" -- "${spec[@]}"
# git pairs small look-alike files by content (CaptureTransactionResponse with EnableEventsResponse). Keep a pair
# only when the names are related: one holds the other, or they share a prefix of half the shorter name.
awk -F '\t' -v ext=".$ext" 'function nm(p) { sub(/.*\//, "", p); return substr(p, 1, length(p) - length(ext)) }
  { a = nm($2); b = nm($3); s = (length(a) < length(b)) ? length(a) : length(b)
    for (k = 0; k < s && substr(a, k + 1, 1) == substr(b, k + 1, 1); k++);
    if (index(a, b) || index(b, a) || k * 2 >= s) print $2 "\t" $3 }' "$work/renames-raw.txt" > "$work/renames.tsv"

# 7. What your code uses that the new version removes: members declared in a '-' line of used-diff.txt and in
#    no '+' line of the same file, and used files the new version deletes.
awk -v ext=".$ext" '
  /^diff --git / { p = $0; sub(/^.* b\//, "", p); next }
  /^(---|\+\+\+) / { next }
  /^[-+]/ { s = substr($0, 1, 1); l = substr($0, 2); sub(/\r$/, "", l)
    if (l !~ /^[ \t]*public[ \t]/) next
    if (match(l, /[A-Za-z_][A-Za-z0-9_]*[ \t]*(\{[ \t]*get|\()/)) { n = substr(l, RSTART, RLENGTH); sub(/[ \t]*(\{.*|\()$/, "", n) } else next
    if (n == "if" || n == "new" || n == "base" || n == "this") next
    sub(/^[ \t]+/, "", l); print p "\t" n "\t" s "\t" l }' "$out/used-diff.txt" > "$work/decl-changes.tsv"
awk -F '\t' '$3 == "-" { minus[$1 SUBSEP $2] } $3 == "+" { plus[$1 SUBSEP $2] }
  END { for (k in minus) if (!(k in plus)) { split(k, a, SUBSEP); print a[1] "\t" a[2] } }' "$work/decl-changes.tsv" | sort -u > "$work/removed-members.tsv"
awk -F/ -v ext=".$ext" 'FILENAME == ARGV[1] { split($0, rn, "\t"); ren[rn[1]] = rn[2]; next }
  FILENAME == ARGV[2] { b = $NF; if (substr(b, length(b) - length(ext) + 1) == ext) now[substr(b, 1, length(b) - length(ext))] = $0; next }
  FILENAME == ARGV[3] { r[$0]; next }
  ($0 in r) { b = $NF; b = substr(b, 1, length(b) - length(ext))
    print $0 "\t" b "\t" (($0 in ren) ? "renamed:" ren[$0] : (b in now) ? "moved:" now[b] : "type") }' \
  "$work/renames.tsv" "$work/all-files.txt" "$out/removed.txt" "$work/used.txt" > "$work/removed-types.tsv"
cut -f2 "$work/removed-members.tsv" | sort -u > "$work/removed-names.txt"
if [ -s "$work/removed-names.txt" ]; then proj_grep -h -o -w -F -f "$work/removed-names.txt" | sort -u > "$work/removed-used-names.txt"
else : > "$work/removed-used-names.txt"; fi
# Prints the declaration of $3 in $1 at tag $2 with the doc comment and attributes above it.
old_decl() {
  git -C "$sdk" show "$2:$1" 2>/dev/null | awk -v name="$3" -v kind="$4" -v tag="$2" '
    { sub(/\r$/, "") }
    /^[ \t]*(\/\/\/|\[)/ { buf = buf $0 "\n"; next }
    { hit = (kind == "type") ? match($0, "(class|record|struct|interface|enum)[ \t]+" name "([^A-Za-z0-9_]|$)") \
                             : ($0 ~ /public[ \t]/ && match($0, "[ \t]" name "[ \t]*(\\{|\\()"))
      if (hit) { printf "%s%s\n", buf, $0; found = 1 }
      buf = "" }
    END { if (!found) print "  (declaration not found at " tag ")" }'
}
: > "$out/removed-used.txt"
{ awk -F '\t' 'FILENAME == ARGV[1] { gone[$1]; next } FILENAME == ARGV[2] { u[$0]; next }
    ($2 in u) && !($1 in gone) { print $1 "\t" $2 "\tmember" }' "$work/removed-types.tsv" "$work/removed-used-names.txt" "$work/removed-members.tsv"
  cat "$work/removed-types.tsv"; } | while IFS="$(printf '\t')" read -r path name kind; do
  {
    case "$kind" in
      moved:*) echo "=== $path: type $name is removed in $new, which has a type of the same name at ${kind#moved:}"
               echo "    compare the two: git -C <sdk> diff $old:$path $new:${kind#moved:}"; echo; continue ;;
      renamed:*) echo "=== $path: type $name is renamed in $new: git pairs this file with ${kind#renamed:}"
               echo "    compare the two: git -C <sdk> diff $old:$path $new:${kind#renamed:}"; echo; continue ;;
    esac
    echo "=== $path: $kind $name is removed in $new"
    echo "--- at $old, with its doc comment:"
    old_decl "$path" "$old" "$name" "$kind"
    echo "--- where your code uses '$name':"
    proj_grep -n -w -F -e "$name" > "$work/uses.txt"
    awk -v n="$(lines "$work/uses.txt")" 'NR <= 8 { print "  " $0 } END { if (n > 8) print "  ... and " n - 8 " more: search for it" ; if (n == 0) print "  (not found by name)" }' "$work/uses.txt"
    if [ "$kind" = member ]; then
      echo "--- members $new adds to the same file (candidates; see also added.txt and the file's operations):"
      awk -F '\t' -v p="$path" '$1 == p && $3 == "-" { m[$2] } $1 == p && $3 == "+" { a[$2] = $4 }
        END { for (k in a) if (!(k in m)) { print "  " a[k]; n++ } if (!n) print "  (none)" }' "$work/decl-changes.tsv"
    fi
    echo
  } >> "$out/removed-used.txt"
done

# 8. Enum values: every "public static readonly T Name = new(value)" of type T in a used file named T. The full
#    list is printed for an enum that is new, that gained or dropped a value, or that is the new type of a member
#    whose type changed (used-files.txt's "the type of" lines): that is where your code maps strings to members.
#    An enum that is none of these gets one line.
awk '/^# the type of /{ t = 1; next } t && NF { print } { t = 0 }' "$out/used-files.txt" | sort -u > "$work/typed-enums.txt"
if [ ${#used[@]} -gt 0 ]; then
  sdk_grep 'public[[:space:]]+static[[:space:]]+readonly[[:space:]]+[A-Za-z_][A-Za-z0-9_]*[[:space:]]+[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=[[:space:]]*new\(' "${used[@]}" \
    | sort -s -t: -k2,2 | awk -v o="$old" -v nw="$new" -v ext=".$ext" '
      FILENAME == ARGV[1] { sub(/\r$/, ""); typed[$0]; next }
      { sub(/\r$/, ""); i = index($0, ":"); tag = substr($0, 1, i - 1); r = substr($0, i + 1); j = index(r, ":"); path = substr(r, 1, j - 1); l = substr(r, j + 1)
        t = path; sub(/.*\//, "", t); t = substr(t, 1, length(t) - length(ext))
        s = l; sub(/^.*readonly[ \t]+/, "", s); split(s, w, /[ \t=]+/); if (w[1] != t) next
        v = l; sub(/^.*new\(/, "", v); sub(/\).*$/, "", v)
        if (tag == o) { old[path, w[2]] = v; hasold[path] = 1 } else { if (!((path, w[2]) in nv)) { if (!(path in types)) plist[++np] = path; order[path] = order[path] SUBSEP w[2]; nv[path, w[2]] = v; types[path] = t } } }
      END {
        for (q = 1; q <= np; q++) { p = plist[q]
          n = split(substr(order[p], 2), ms, SUBSEP); add = ""; line = ""; cnt = 0
          printf "=== %s (%s): %d values at %s%s\n", types[p], p, n, nw, (p in hasold) ? "" : ", none at " o " (new type, or not an enum there)"
          for (k = 1; k <= n; k++) if ((p in hasold) && !((p, ms[k]) in old)) add = add ", " ms[k] " " nv[p, ms[k]]
          drop = ""; for (key in old) { split(key, kk, SUBSEP); if (kk[1] == p && !((p, kk[2]) in nv)) drop = drop ", " kk[2] " " old[key] }
          if (p in hasold) { print "  added since " o ": " (add == "" ? "none" : substr(add, 3)); print "  dropped since " o ": " (drop == "" ? "none" : substr(drop, 3)) }
          if ((p in typed) || !(p in hasold) || add != "" || drop != "") {
            for (k = 1; k <= n; k++) { line = line (cnt ? ", " : "  ") ms[k] " " nv[p, ms[k]]; if (++cnt == 6) { print line; line = ""; cnt = 0 } }
            if (cnt) print line
          } else print "  values unchanged, and your code already used this type: not listed (git show " nw ":" p ")"
          print ""
        } }' "$work/typed-enums.txt" - > "$out/enum-values.txt"
else
  : > "$out/enum-values.txt"
fi

named=$(grep -c '^# named in your code$' "$out/used-files.txt" || true)
reached=$(grep -c -E '^# (reached through|the type of|request or response of|operation your code calls)' "$out/used-files.txt" || true)
yours=$(( ${#used[@]} - named - reached ))
[ "$yours" -ge 0 ] || yours=0
removed_n=$(grep -c '^=== ' "$out/removed-used.txt" || true)
enums_n=$(grep -c '^=== ' "$out/enum-values.txt" || true)
cat <<EOF
sdk-upgrade-diff: $old -> $new, compared $src (excluding: $excl_text); files in $out

Read each of these to the end, in parts if it is long. Never cut one short with head, tail or a filter:
  1. used-diff.txt      $(lines "$out/used-diff.txt") lines: the code changes in every SDK file your code uses
  2. removed-used.txt   $removed_n things your code uses that $new removes, each with its doc comment at $old and the
                        members its file adds: replace each one (skill step 7)
  3. limits-used.txt    $(lines "$out/limits-used.txt") lines: validation limits that changed on the files your code uses
  4. doc-diff.txt       $(lines "$out/doc-diff.txt") lines: doc comments that changed in those files (left out of used-diff.txt)
  5. enum-values.txt    $enums_n enums your code meets: the values added or dropped, and every value at $new for an enum
                        that is new, changed, or the new type of a member whose type changed
Check, then act:
  used-files.txt        ${#used[@]} files: $named named in your code, $reached reached by the script, $yours added by you.
                        Add any file your code reaches that is missing, with a '#' reason line above it, and run again
  limits-other.txt      $(lines "$out/limits-other.txt") files with a changed limit that your code neither names nor reaches: none to
                        act on unless your code builds one of those records
  no-code-change.txt    $(lines "$out/no-code-change.txt") used files whose code did not change: doc comments only (in doc-diff.txt), or
                        no change at all (such as an older enum that a member now has as its type)
  added.txt             $(lines "$out/added.txt") files $new adds: search them for replacements (skill step 7)
  removed.txt           $(lines "$out/removed.txt") files $new removes (the ones your code uses are in removed-used.txt)
$(lines "$work/changed.txt") SDK files changed; $(lines "$work/used-names.txt") of their $(lines "$work/names.txt") type names appear in your code
EOF
if [ -s "$work/missing.txt" ]; then
  echo "WARNING: these lines of used-files.txt name no file at $old or $new; fix the path:"
  sed 's/^/  /' "$work/missing.txt"
fi
