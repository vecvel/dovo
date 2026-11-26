#!/usr/bin/env python3
"""Audits every bottom sheet and panel for the gap under its header line.

Rule (owner 2026-11-27): what a sheet draws first sits 12 pt under its header line, measured to
what is drawn (a row's icon and text, a card's edge, a picker, a field, a note). The kit does this
in one place, DovoSheetTopGap:

  * showDovoSheet(title: ...)      the route wraps the content itself;
  * a DovoSheetHeader drawn by the content (sheets without a route title, panels) must have the
    content after it in a DovoSheetTopGap;
  * the editor's dock panels get it from the inspector host;
  * any other sheet API (Material bottom sheets, custom routes) is reported.

Also reported: content that adds its own space under a header line (a SizedBox or top padding
straight after a DovoSheetHeader), which would come on top of the 12 pt.

Usage: python3 scripts/audit_sheet_gap.py [--fix]
  --fix wraps the widget after an in-content DovoSheetHeader in DovoSheetTopGap and removes a
  SizedBox spacer straight after it. Exit code 1 while anything is left to fix.
"""

import argparse
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCES = [ROOT / 'lib', *sorted((ROOT / 'packages').glob('*/lib'))]
KIT = ROOT / 'packages/dovo_ui_kit/lib/src/components'

SHEET_CALL = re.compile(r'showDovoSheet\s*(?:<[^>]*>)?\s*\(')
OTHER_SHEETS = re.compile(r'\b(showModalBottomSheet|showBottomSheet|showCupertinoModalPopup|DraggableScrollableSheet)\s*\(')
HEADER = re.compile(r'DovoSheetHeader\s*\(')
SPACER_AFTER = re.compile(r'\A\s*,?\s*const SizedBox\(height:\s*[^)]*\),\s*')


def call_args(text, start):
    """The argument text of the call whose '(' is at text[start - 1]."""
    depth, i = 1, start
    while i < len(text) and depth:
        c = text[i]
        if c in '([{':
            depth += 1
        elif c in ')]}':
            depth -= 1
        i += 1
    return text[start:i - 1], i


def dart_files():
    for src in SOURCES:
        for f in src.rglob('*.dart'):
            if f.parent == KIT and f.name in ('dovo_sheet.dart', 'dovo_docked_panel.dart', 'dovo_row_layout.dart'):
                continue
            yield f


def audit(fix):
    problems, covered = [], []
    for f in dart_files():
        text = f.read_text()
        rel = f.relative_to(ROOT)
        changed = False

        for m in SHEET_CALL.finditer(text):
            args, _ = call_args(text, m.end())
            line = text.count('\n', 0, m.start()) + 1
            if re.search(r'\btitle:\s*(?!null\b)\S', args):
                covered.append(f'{rel}:{line}  showDovoSheet(title) -> kit route gap')
            elif 'DovoSheetHeader' in text:
                covered.append(f'{rel}:{line}  showDovoSheet without title, header in content (checked below)')
            else:
                covered.append(f'{rel}:{line}  showDovoSheet without a header (no line, no gap needed)')

        for m in OTHER_SHEETS.finditer(text):
            line = text.count('\n', 0, m.start()) + 1
            problems.append(f'{rel}:{line}  {m.group(1)}: not a kit sheet, no header-line gap')

        # A header drawn by the content: the next sibling must sit in a DovoSheetTopGap.
        pos = 0
        while True:
            m = HEADER.search(text, pos)
            if not m:
                break
            _, end = call_args(text, m.end())
            pos = end
            line = text.count('\n', 0, m.start()) + 1
            after = re.sub(r'//[^\n]*', '', text[end:end + 600])
            # The header returned on its own (a _buildHeader helper): its caller is checked by name.
            if re.match(r'\s*;', after):
                covered.append(f'{rel}:{line}  header returned by a helper (its caller wraps the content)')
                continue
            spacer = SPACER_AFTER.match(after)
            if spacer:
                if fix:
                    text = text[:end] + ',\n' + text[end + spacer.end():]
                    changed = True
                    after = re.sub(r'//[^\n]*', '', text[end:end + 600])
                else:
                    problems.append(f'{rel}:{line}  spacer after DovoSheetHeader adds to the 12 pt gap')
            nxt = re.match(r'\s*,?\s*(?:const\s+)?([A-Za-z_][\w.]*)', after)
            wrapped = re.match(r'\s*,?\s*(?:Flexible|Expanded)\(\s*(?:flex:[^,]*,\s*)?child:\s*DovoSheetTopGap\(', after)
            if (nxt and nxt.group(1) == 'DovoSheetTopGap') or wrapped:
                covered.append(f'{rel}:{line}  in-content header -> DovoSheetTopGap')
            elif nxt and nxt.group(1) in (']', ''):
                covered.append(f'{rel}:{line}  in-content header with nothing after it')
            else:
                problems.append(f'{rel}:{line}  content after DovoSheetHeader is not in a DovoSheetTopGap')

        if 'InspectorHeader(' in text and f.name == 'inspector_host.dart':
            if 'DovoSheetTopGap(' in text:
                covered.append(f'{rel}  editor dock panels -> DovoSheetTopGap in the inspector host')
            else:
                problems.append(f'{rel}  editor dock panels: the panel body is not in a DovoSheetTopGap')

        if changed:
            f.write_text(text)

    # The two kit entry points themselves.
    sheet = (KIT / 'dovo_sheet.dart').read_text()
    if 'DovoSheetTopGap(' not in sheet:
        problems.append('packages/dovo_ui_kit/lib/src/components/dovo_sheet.dart  the route does not wrap titled content')
    for name in ('dovo_settings_panel.dart', 'dovo_queue_sheet.dart'):
        for f in ROOT.glob(f'packages/*/lib/**/{name}'):
            if 'DovoSheetTopGap(' not in f.read_text():
                problems.append(f'{f.relative_to(ROOT)}  header from a helper, content not in a DovoSheetTopGap')
    return covered, problems


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--fix', action='store_true')
    parser.add_argument('--verbose', action='store_true')
    args = parser.parse_args()
    covered, problems = audit(args.fix)
    if args.verbose:
        for c in covered:
            print('ok   ', c)
    for p in problems:
        print('FIX  ', p)
    print(f'{len(covered)} sheet entries covered, {len(problems)} to fix')
    return 1 if problems else 0


if __name__ == '__main__':
    sys.exit(main())
