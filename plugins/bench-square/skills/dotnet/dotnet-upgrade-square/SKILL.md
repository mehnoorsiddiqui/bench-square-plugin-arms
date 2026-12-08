---
name: "dotnet-upgrade-square"
description: "Upgrading existing C# code to a new version of the Square .NET SDK — a package version bump on code that already calls Square. Load it before editing any file for the upgrade; it sets the upgrade workflow, the companion skill to load for each kind of change, and how to find the changes that still compile. .NET/C# only; never load it for another language."
---

# Square .NET SDK — Upgrading to a new SDK version

An upgrade skips the plan-first flow in `dotnet-integrate-square` (no `square-planner`, no `square-plan.md`). Work through these steps in order.

## 1. Find every change your code meets

Compile errors show only the members whose type changed or that were removed. Other changes compile and still break the code: a validation attribute (`[StringLength]`, `[MaxLength]`, `[Range]`, `[RegularExpression]`, `[Minimum]`, `[Maximum]`) added or tightened, a default changed, an enum value added or dropped, a wire name changed, or a member the API sends back that was always present can now be missing (required to optional, non-nullable to nullable), an enum it sends back gains values, or a list can now be empty. The SDK never checks validation attributes; the provider refuses the request at runtime (see `dotnet-models`). A value that comes back differently compiles and runs, but the old code was written assuming it could never occur.

Do all of step 1 before you change the package version. Once the build points at the new version, its errors take over, and the changes that still compile are the ones left unread.

- Get both versions: the SDK source at both tags, or both package assemblies. Listing members from them is inspection.
- Start from your code, and let a script, not your memory, decide which SDK files you read. `scripts/sdk-upgrade-diff.sh`, in the same folder as this skill file, does it. It covers operations (`Api/`), request records (`Requests/`), models and enums (`Models/`), errors (`Errors/`), environments (`Servers/`) and the client; only the runtime (`Core/`) is left out. In the line below:
  - `<sdk>` is the SDK source. Pass its git URL and let the script clone it into `<tmp>/sdk-src`; do not clone it yourself first. A checkout you already have works too.
  - `<package>` is the package id. The script reads the version you upgrade from out of the project's `.csproj`; to name it yourself, pass `--old <old-tag>` instead of `--package <package>`.
  - `<project>` is the folder of the code you are upgrading. Pass `--project` once more for each other folder that uses the SDK, the test project included.
  - `<tmp>` is a folder outside the project (in the system temp directory), and `<script>` is the script's path.

  Give every path in full: git runs the script from the top of whatever repository you are in. Run this one line from any shell, on any OS. It launches the script with Git's own bash, so do not swap in plain `bash` (on Windows that can start WSL), keep the space after `!` (without it, an interactive bash or zsh reads `!bash` as a history expansion), and do not rewrite the script's steps yourself:

  ```
  git -c "alias.sdk-upgrade-diff=! bash '<script>'" sdk-upgrade-diff --sdk <sdk> --package <package> --new <new-tag> --project <project> --project <test-project> --out <tmp>
  ```

  It writes its files to `<tmp>` and prints a to-do list. Five of the files are read in full:

  | File | What it holds |
  | --- | --- |
  | `used-diff.txt` | the diff of every file in `used-files.txt`, with the lines around each change, so that every attribute arrives inside its record and next to its member; hunks that change only doc comments are left out |
  | `removed-used.txt` | every member and type your code uses that the new version removes or renames. Each comes with its declaration and doc comment at the old tag, where your code uses it, and the members the same file adds |
  | `limits-used.txt` | every validation attribute that changed in a file of `used-files.txt`, with its record and member |
  | `doc-diff.txt` | the doc comments that changed in the files of `used-files.txt`: the hunks `used-diff.txt` left out, minus those that only change a link |
  | `enum-values.txt` | each enum in `used-files.txt`: the values added or dropped since the old tag, and every value at the new tag for an enum that is new, that changed, or that is the new type of a member whose type changed (an unchanged enum your code already used gets one line) |

  The to-do list also names the files to check, and says what to do with each: `used-files.txt` (the list the other files are built from), `limits-other.txt`, `no-code-change.txt`, `added.txt` and `removed.txt`.

  Then:

  1. Check `used-files.txt`. It holds the changed SDK files your code uses, each under a `#` line giving the reason: the files whose type your code names, the type of every member your code reads or sets (followed up to 4 levels, including a member whose type changed, such as a string that became an enum), and the operation, request and response files of every operation your code calls. Add any file it missed, such as a type your code reaches through a helper without writing a member name the script can match. Edit `used-files.txt` itself: one path per line, with the reason on its own line above it, starting with `#`. Never take a line off. Run the same line again: it keeps your lines and rebuilds every other file. If the summary warns that a line names no file, fix the path and run it again.
  2. Read `used-diff.txt`. If it shows a member whose type is not listed yet, go back to 1.
  3. Read `removed-used.txt`. Every entry is something your code uses that the new version took away; step 5 replaces each one. An entry that says the type was renamed, or that a type of the same name is elsewhere, gives the command that compares the two files: run it.
  4. Read `limits-used.txt`. Then go down `limits-other.txt`: if your code builds one of those records, or one inside another request, add it to `used-files.txt` and go back to 1; if not, say so in the table.
  5. Read `doc-diff.txt` and `enum-values.txt`.

  Read each of the five files to the end, in parts if it is long. Do not cut any of them with `head`, `tail`, `Select-Object -First` or a filter of your own: the script is the filter, and a limit is one line that a cut drops without telling you. Do not leave a file off the list because its diff is small: a one-line attribute change breaks code as surely as a removed member. If the script stops with an error, fix what it names and run it again: a tag (the message lists the real ones), a path, the git version, or a package with no version in the `.csproj` (pass `--old`). Do not do its steps by hand.
- Before editing, and before changing the package version, write a table to `<tmp>/step1-table.md`. Give it one row for every SDK member your code sets or reads, and one for every value it builds itself (keys, ids, references, joined strings). For each row, give the member, its type, attributes and default in the old and new versions. For a value the code builds, give the longest value the code can produce. For a member the code reads, give what the new version can send back that the old one never did (missing, null, empty, a new enum value). Fill every row from `used-diff.txt`, `removed-used.txt`, `limits-used.txt` and `enum-values.txt`. A table you keep in your head is not written.
- The doc comments are where a default, a filter, a paging rule or the purpose of a removed member is explained, and a comment can change where the code does not. `used-diff.txt` is the only file that leaves them out: `doc-diff.txt` has every doc comment that changed in the files your code uses, and `removed-used.txt` has the old doc comment of everything removed. For a row whose meaning neither shows, read its declaration with its doc comment at the tag you need (`git show <old-tag>:<file>`, `git show <new-tag>:<file>`). Never leave doc comments out of anything you read yourself.

## 2. Load the companion for each kind of change

Before editing, load the companion for each kind of change the new version brings:

| Change | Load |
| --- | --- |
| models, enums, type definitions, or field/property types, including changes in how values are represented or accessed | `dotnet-models` |
| operations or request records | `dotnet-calling-endpoints` |
| environments, retries, timeouts or logging | `dotnet-configuration-resilience` |
| client setup | `dotnet-client-initialization` |
| credentials | `dotnet-authentication` |
| errors | `dotnet-error-handling` |

## 3. Rewrite each use on the new version's terms

Write each use of a changed member the way its companion describes using it on the new version, as you would in a fresh integration. Code that compiles only through a string comparison on a typed member, a cast, a serializer, a `[JsonConverter]`, reflection or a file under `src/Square/Core/` is a defect.

Change only what the new version forces. Keep the signature of every method, record and type in your own code unless the new SDK makes the old one impossible; convert between your types and the SDK's where your code calls the SDK. Before changing a signature, search for every caller, tests included.

## 4. Check what you send and what comes back

**What you send.** The new version may be unable to hold something the old code produced: a value its type does not declare, no value for a member that became required, a value over a new or tighter limit. Decide what the code does in each such case and report the decision. Check each value your code builds against its limit for the longest input the code can produce, row by row from the table in step 1.

**What comes back.** For every row in the table where the new version can send back a value the old one never did:

1. Write one concrete example: a response that carries that value (the record with the member left out, the new enum value, the empty list).
2. Trace it through every place your code reads that member, to what the code finally returns, stores or decides (a total, a balance, a status, an allow or refuse).
3. Ask whether that result is still correct, not whether the code still runs. Comparisons are where it usually goes wrong: `==`, `Equals`, a dictionary lookup, a `switch`, a `Where`. A missing value matches nothing, so the record quietly drops out of a sum, a count or a check, and the result is wrong with no error. Code that no longer crashes on a missing value can still give the wrong answer. If the result is still correct, change nothing and say so.
4. If the result is wrong, fix what the code means, not only its types. Find out what the API means when it sends that value (the member's doc comment, the provider's docs). A record with a member left out usually still exists and still affects the result; you only know less about it. Handle it on those terms. Do not leave the comparison because it compiles, filter out records that lack the value, substitute `""`, a default or a placeholder that matches nothing, or throw where the old code returned an answer. Throw only when no correct answer exists, and report it.
5. If the project has tests, add one that feeds the example in and checks the final result.

## 5. Replace what the new version removed

For each entry in `removed-used.txt` from step 1, and for anything else your code uses that the new version removes, do these in order:

1. Write down what your code used it for, as the result its caller relies on, not as the name of the SDK member.
2. Search the new version for what gives that result now. Start from the entry in `removed-used.txt`: the old doc comment and any `[Obsolete]` message often name the replacement, and it lists the members the same file adds. Then look in two places. First, the members the new version adds to models your code still uses: `used-diff.txt` from step 1 shows them, and a removed model or change type is often replaced by new fields on a model that stayed. Second, every operation of the controller that lost it and of the controllers that work on the same records, including new ones in `added.txt` from step 1, and check `removed.txt` for what went with it; read their doc comments. Keep the command you searched with.
3. If the new version gives that result, rewrite the body of your method to get it that way. The method, its signature, its callers and the tests that call it stay as they are. If more than one candidate fits, compare them before choosing. Prefer the one that gives the result in the same call and leaves the records in the end state the old code left them in. A candidate that needs later calls to finish, or leaves pending what the old code completed, changes the method's behaviour. Use a new member only to replace something that was removed.
4. If the search finds nothing, the method still stays. Make it fail the way your code already reports a provider failure, and report the behaviour that is lost and the search that found nothing. For a removed model member with nothing in its place, delete the code that set it and change a test only where it asserts that member.

A method of your own code that is deleted, left with an empty body, or returns success without calling the API is a defect: its callers go on as if the work was done. A model's extension-data bag carries fields the API defines that this SDK never modelled; a member the new version removed stays removed.

## 6. Finish

Before the summary, print every declaration and test your change took out of your own code, and read all of it. `<start>` is the commit you began from:

```
git diff -U0 <start> -- . | grep -vE '^(---|\+\+\+) ' | grep -E '^-.*\b(public|internal|protected)\b|^-\s*\[(Fact|Theory|Test|TestMethod|TestCase)'
```

For each line, find the line that replaced it. Where nothing replaced it, or the signature differs, restore it, or name the change in the new SDK that made the old one impossible.

Keep every other result the same. In the summary, say how you compared the two versions, list each change you found that still compiles and what you did about it, list each member that can now come back differently with the example you traced and the result before and after your change, name what replaced each thing the new version removed and where you found it, list each declaration or test you removed with its reason, and report any behaviour the new version cannot keep. Claim a check only if you can name the command that made it. Then read your whole change against *Excuses that break an upgrade* below.

## Excuses that break an upgrade

If you catch yourself thinking one of these, stop and go back to the step named.

| The thought | What is true | Step |
| --- | --- | --- |
| "I know which SDK types my code uses." | Memory misses the ones the code reaches through a property. The script builds the list; add to it, never take away. | 1 |
| "The script is awkward in my shell; I'll run its steps myself." | Hand-run steps are where files get dropped. Run the one launch line in step 1 as written; it works from any shell. | 1 |
| "I'll bump the package and let the build show me what changed." | The build shows only what stopped compiling. Write the table from the script's files first; change the version after. | 1 |
| "The diff is long; the first few hundred lines will do." "I saw the output." "That file only has a count in the summary." | Only what reached you is read: a preview, a `head`, or a file you never opened is unread, and the lines you cut off are the ones you never check. Read every line of the five files step 1 names, in parts if you need to, and open every file the to-do list says to check. | 1 |
| "That limit is on a type my code doesn't use." | Search for it first. A record your code builds inside another request is still sent. | 1, 4 |
| "Doc comments are noise; I'll skip doc-diff.txt." | It already leaves out link-only changes; what is left is text that changed. The doc comment is where a default, a filter or a paging rule is explained. | 1 |
| "The compiler already found what was removed." | It found the names. `removed-used.txt` also has each one's old doc comment, which often names the replacement, and the members its file adds. | 1, 5 |
| "The docs don't mention it, so it doesn't exist." | Silence in a doc is not a fact about the code. If the source shows a cursor, a limit or a flag, the source wins. | 1, 4 |
| "That case is unlikely." | The new version made it possible. Decide what the code does when it happens. | 4 |
| "This new operation's summary says it does what the old one did." | Several candidates can match a summary. Read what each one does to the data, compare them, and say which you picked and why. | 5 |
| "My new assertion fails, so I'll drop it." | It failed for a reason. Find the reason before you change the assertion. | 6 |
