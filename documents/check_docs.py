#!/usr/bin/env python3
"""md 파일의 링크, 앵커, img 경로 검사. 오류가 있으면 종료 코드 1.

python3 documents/check_docs.py
"""
import re, os, sys, glob, urllib.parse

DOC = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(DOC)


def links(txt):
    """인라인 링크 목록. 경로 안에 괄호가 있을 수 있어 괄호 짝을 센다."""
    out, i = [], 0
    while (i := txt.find('](', i)) >= 0:
        j, depth = i + 2, 1
        while j < len(txt) and depth:
            depth += {'(': 1, ')': -1}.get(txt[j], 0)
            j += 1
        if depth == 0:
            body = txt[i + 2:j - 1].strip()
            out.append(body.split()[0] if body else '<EMPTY>')
        i = j
    return out


def slug(h):
    """제목 -> GitHub 앵커"""
    s = re.sub(r'[^\w\s가-힣-]', '', h.strip().lower())
    return s.replace(' ', '-')


def main():
    files = sorted(os.path.relpath(p, ROOT) for p in
                   glob.glob(os.path.join(ROOT, '**', '*.md'), recursive=True)
                   if '_workspace' not in p)
    text = {f: open(os.path.join(ROOT, f), encoding='utf-8').read() for f in files}
    anchors = {f: {slug(h) for h in re.findall(r'^#{1,6}\s+(.+)$', text[f], re.M)} for f in files}

    errors = []
    for f in files:
        base = os.path.dirname(f)
        # 코드 블록은 뺀다
        body = re.sub(r'```.*?```', '', text[f], flags=re.S)
        for tgt in links(body):
            if tgt == '<EMPTY>':
                errors.append(f'[링크] {f}  빈 링크')
                continue
            if tgt.startswith(('http', 'mailto')) or '<' in tgt:
                continue
            path, _, frag = tgt.partition('#')
            target = os.path.normpath(os.path.join(base, urllib.parse.unquote(path))) if path else f
            if path and not os.path.exists(os.path.join(ROOT, target)):
                errors.append(f'[링크] {f} → {tgt}  (파일 없음)')
            elif frag and target in anchors and slug(urllib.parse.unquote(frag)) not in anchors[target]:
                errors.append(f'[앵커] {f} → {tgt}  (절 없음)')
        for src in re.findall(r'<img[^>]+src="([^"]+)"', body):
            if not src.startswith('http') and not os.path.exists(
                    os.path.join(ROOT, base, urllib.parse.unquote(src))):
                errors.append(f'[그림] {f} → {src}  (파일 없음)')

    print(f'문서 {len(files)}개 검사')
    for e in errors:
        print('  오류  ' + e)
    print(f'오류 {len(errors)}건')
    return 1 if errors else 0


if __name__ == '__main__':
    sys.exit(main())
