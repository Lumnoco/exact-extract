#!/bin/bash
# Parse every YAML we own, before CI does it for us.
#
# Two things have broken here that a parse would have caught instantly:
#   - inline Python in a workflow `run: |` block indented at column 0
#   - a skill's `description:` containing an unquoted `Trigger: `, which puts
#     a `: ` inside a plain scalar and makes the whole frontmatter invalid
#
# `pyyaml` is NOT installed on this machine; Ruby's stdlib YAML is. Do not
# "fix" this script by switching it to python3 -c "import yaml".
#
# Usage:
#   tools/lint_yaml.sh              # everything tracked by git
#   tools/lint_yaml.sh a.yml b.md   # just these
#   tools/lint_yaml.sh --changed    # only what git reports as modified
#
# Exit 0 = all parsed. Exit 1 = at least one did not; the file and the parser's
# own message are printed.

set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1

if ! command -v ruby >/dev/null; then
  echo "lint_yaml: ruby not found — cannot parse YAML, skipping" >&2
  exit 0   # absent linter must not block work
fi

collect_default() {
  git ls-files '*.yml' '*.yaml' 2>/dev/null
  git ls-files '*/SKILL.md' 'SKILL.md' 2>/dev/null
}

collect_changed() {
  { git diff --name-only; git diff --cached --name-only; git ls-files -o --exclude-standard; } 2>/dev/null \
    | grep -E '\.(ya?ml)$|SKILL\.md$' | sort -u
}

# macOS ships bash 3.2, which has no `mapfile` — read into the array by hand.
FILES=()
read_into_files() {
  while IFS= read -r line; do
    [ -n "$line" ] && FILES[${#FILES[@]}]="$line"
  done
}

case "${1:-}" in
  --changed) read_into_files < <(collect_changed) ;;
  "")        read_into_files < <(collect_default) ;;
  *)         FILES=("$@") ;;
esac

fails=0
checked=0

# bash 3.2 + `set -u`: expanding an empty array is an "unbound variable" error.
if [ ${#FILES[@]} -eq 0 ]; then
  echo "lint_yaml: nothing to check"
  exit 0
fi

for f in "${FILES[@]}"; do
  [ -n "$f" ] || continue
  [ -f "$f" ] || continue
  checked=$((checked + 1))

  if [[ "$f" == *SKILL.md ]]; then
    # Frontmatter only: the body is markdown and is not YAML.
    msg="$(ruby -Eutf-8 -ryaml -e '
      begin
        d = File.read(ARGV[0], encoding: "UTF-8")
        m = d.match(/\A---\n(.*?)\n---\n/m)
        abort "no YAML frontmatter block" if m.nil?
        y = YAML.safe_load(m[1])
        abort "frontmatter is not a mapping" unless y.is_a?(Hash)
        abort "missing required key: name"        unless y["name"]
        abort "missing required key: description" unless y["description"]
      rescue Psych::SyntaxError => e
        # Bare message only — the psych.rb backtrace is noise, and this runs
        # on every edit via the PostToolUse hook.
        abort "frontmatter: #{e.problem} at line #{e.line} column #{e.column}"
      end
    ' "$f" 2>&1)"
  else
    msg="$(ruby -Eutf-8 -ryaml -e '
      begin
        YAML.load_file(ARGV[0])
      rescue Psych::SyntaxError => e
        abort "#{e.problem} at line #{e.line} column #{e.column}"
      end
    ' "$f" 2>&1)"
  fi

  if [ -n "$msg" ]; then
    echo "FAIL  $f"
    echo "$msg" | head -3 | sed 's/^/        /'
    fails=$((fails + 1))
  fi
done

if [ $fails -gt 0 ]; then
  echo
  echo "lint_yaml: $fails of $checked file(s) failed to parse"
  exit 1
fi

echo "lint_yaml: $checked file(s) parsed OK"
exit 0
