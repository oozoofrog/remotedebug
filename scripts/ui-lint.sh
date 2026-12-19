#!/usr/bin/env bash
# Deterministic SwiftUI UI layout lint for RemoteDebug (iOS/iPad + Mac).
# Catches regressions observed on real devices:
#   1. capsule-single-line: Capsule chips/pills without single-line protection wrap into vertical circles in narrow iPad sidebars.
#   2. capsule-no-list-label: Label(...) directly styled with `in: Capsule()` stretches icon-text spacing inside SwiftUI List rows.
#   3. pad-selectable-row-contrast: Selectable iPad List rows must pass `isSelected:` so brand-tint icons remain visible on tint selection.
#   4. no-hardcoded-narrow-sidebar: iPad insetGrouped sidebars narrower than 320pt crush titles and filter bars.
# Optional: pass `--sim <udid>` to also run `gesturectl ax audit` against a booted simulator.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SIM_UDID=""
if [ "${1:-}" = "--sim" ] && [ -n "${2:-}" ]; then
  SIM_UDID="$2"
fi

python3 - "$ROOT" <<'PY'
import pathlib, re, sys

root = pathlib.Path(sys.argv[1])
view_dirs = [
    root / "Apps" / "iOS" / "Views",
    root / "Packages" / "MacHost" / "Sources" / "MacHostUI",
]

violations: list[str] = []

for base in view_dirs:
    if not base.exists():
        continue
    for path in sorted(base.rglob("*.swift")):
        rel = path.relative_to(root)
        lines = path.read_text(encoding="utf-8").splitlines()
        for idx, line in enumerate(lines, start=1):
            if "ui-lint:ignore" in line:
                continue

            # Rule 1: Any `in: Capsule()` chip/pill background must enforce single-line protection nearby
            # (skip non-text shapes like ProgressView / decorative dot / Color.clear).
            if re.search(r"in:\s*Capsule\(\)", line):
                window = "\n".join(lines[max(0, idx - 12):idx])
                has_text_or_label = bool(
                    re.search(r"\b(Text|Label|content)\b", window)
                )
                has_single_line = bool(
                    re.search(r"\.lineLimit\s*\(\s*1\s*\)|\.fixedSize\s*\(", window)
                )
                if has_text_or_label and not has_single_line:
                    violations.append(
                        f"{rel}:{idx}: [capsule-single-line] `in: Capsule()` chip/pill lacks `.lineLimit(1)` or `.fixedSize(...)` in preceding lines."
                    )

            # Rule 2: `Label(` directly styled with `in: Capsule()` inside List stretches spacing
            if re.search(r"in:\s*Capsule\(\)", line):
                window = "\n".join(lines[max(0, idx - 6):idx])
                if re.search(r"\bLabel\s*\(", window) and "HStack(" not in window and "Text(" not in window:
                    violations.append(
                        f"{rel}:{idx}: [capsule-no-list-label] Avoid `Label(...)` directly in a `Capsule()` pill (use `HStack` so SwiftUI List doesn't stretch icon spacing)."
                    )

            # Rule 3: Selectable iPad Files List rows must pass `isSelected:` to tint-colored components
            if path.name == "PadFilesWorkspace.swift":
                if re.search(r"\b(LinkRow|LinkOpenButton|FileListRow|FileQuickActionButton)\(", line):
                    # Only enforce inside selectable row builders (not multi-select dimmed linkRow or inspector)
                    surrounding = "\n".join(lines[max(0, idx - 10):min(len(lines), idx + 6)])
                    if ".tag(FileItem.Route." in surrounding and "isSelected:" not in line:
                        violations.append(
                            f"{rel}:{idx}: [pad-selectable-row-contrast] Selectable iPad row component must pass `isSelected:` to avoid invisible tint-on-tint icons."
                        )

            # Rule 4: iPad insetGrouped sidebar width must be >= 320pt
            if path.name.startswith("Pad") and path.name.endswith(".swift"):
                m = re.search(r"\.frame\(width:\s*(\d+)\)", line)
                if m and int(m.group(1)) < 320:
                    prev = "\n".join(lines[max(0, idx - 12):idx])
                    if ".listStyle(.insetGrouped)" in prev:
                        violations.append(
                            f"{rel}:{idx}: [no-hardcoded-narrow-sidebar] iPad insetGrouped sidebar width {m.group(1)}pt < 320pt crushes titles and filters."
                        )

if violations:
    print(f"UI lint failed with {len(violations)} violation(s):", file=sys.stderr)
    for v in violations:
        print("  -", v, file=sys.stderr)
    sys.exit(1)

print("UI lint passed: 0 static violations across iOS and Mac SwiftUI views.")
PY

if [ -n "$SIM_UDID" ]; then
  if command -v gesturectl >/dev/null 2>&1; then
    echo "Running live Accessibility/HIG UI audit via gesturectl on $SIM_UDID..."
    gesturectl ax audit --udid "$SIM_UDID"
  else
    echo "warning: gesturectl not found; skipping live simulator AX audit." >&2
  fi
fi
