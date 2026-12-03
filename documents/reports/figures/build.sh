#!/usr/bin/env bash
# 그림 TeX → PDF → SVG. 사용: bash documents/reports/figures/build.sh [이름.tex ...]
set -euo pipefail
cd "$(dirname "$0")"
files=("$@"); [ ${#files[@]} -eq 0 ] && files=(*.tex)
for t in "${files[@]}"; do
  xelatex -interaction=nonstopmode -halt-on-error "$t" >/dev/null || { tail -30 "${t%.tex}.log"; exit 1; }
  pdftocairo -svg "${t%.tex}.pdf" "${t%.tex}.svg"
done
rm -f ./*.aux ./*.log
