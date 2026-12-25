# 段9: ci.yml の差分に削除が無い（既存の行を書き換えない。足すのは通る）と、YAML として読めること。
set -euo pipefail
cd "$CHECK_REPO"
F=.github/workflows/ci.yml
deleted="$(git diff --numstat origin/main -- "$F" | awk '{print $2}')"
if [ "${deleted:-0}" != 0 ]; then
  echo "失敗: ci.yml の既存の行を $deleted 行削除している" >&2
  exit 1
fi
if git diff origin/main -- "$F" | grep -E '^-' | grep -vE '^---' ; then
  echo "失敗: ci.yml に削除（- で始まる行）がある" >&2
  exit 1
fi
ruby -ryaml -e 'YAML.load_file(ARGV[0]); puts "YAML ok"' "$F"
