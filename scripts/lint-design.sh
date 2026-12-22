#!/usr/bin/env bash
# Every size, radius and color in the UI comes from UI/Design.swift. Raw values elsewhere are how
# an interface drifts into 22 font sizes, so they fail the check.
set -euo pipefail
cd "$(dirname "$0")/.."
# AppKit too: layer radii set by assignment and NSFont sizes.
pattern='\.system\(size: *[0-9]|cornerRadius: *[0-9]|cornerRadius *= *[0-9]|Color\(red:|srgbRed:|ofSize: *([0-9]|NSFont\.)|\.font\(\.(caption2?|callout|footnote|body|headline|subheadline|title[23]?)\b'
hits=$(grep -rnE "$pattern" Sources/Tako --include='*.swift' \
  | grep -v '^Sources/Tako/UI/Design.swift:' \
  | grep -v '^Sources/Tako/Ghostty/' \
  | grep -v '// design-exempt' || true)
if [ -n "$hits" ]; then
  echo "Raw design values outside UI/Design.swift (use the tokens):"
  echo "$hits"
  exit 1
fi
echo "design tokens: ok"

# A button or menu drawn as a bare symbol says nothing to VoiceOver, which reads the symbol's file
# name at best. `.help` is not a name: every one needs an accessibilityLabel.
python3 - <<'PY'
import glob, re, sys

unnamed = []
for path in sorted(glob.glob("Sources/Tako/**/*.swift", recursive=True)):
    source = open(path, encoding="utf-8").read()
    for match in re.finditer(r"\blabel:\s*\{", source):
        depth, end = 1, match.end()
        while depth and end < len(source):
            depth += {"{": 1, "}": -1}.get(source[end], 0)
            end += 1
        label = source[match.end():end - 1]
        if "Image(systemName" not in label or re.search(r"\b(Text|Label|SectionHeader)\(", label):
            continue
        # The control's modifiers: lines that start with a dot, and whatever those lines leave open.
        rest, modifiers, still_open = source[end:].split("\n"), [], 0
        for number, line in enumerate(rest):
            text = line.strip()
            if number and not still_open and not text.startswith((".", "//", "}")):
                break
            if text.startswith("}") and not still_open:
                break
            modifiers.append(text)
            still_open += sum(line.count(c) for c in "{(") - sum(line.count(c) for c in "})")
        if "accessibilityLabel" not in label + "\n".join(modifiers):
            unnamed.append(f"{path}:{source.count(chr(10), 0, match.start()) + 1}")
if unnamed:
    print("Symbol-only controls without an .accessibilityLabel:")
    print("\n".join(unnamed))
    sys.exit(1)
print("control names: ok")
PY
