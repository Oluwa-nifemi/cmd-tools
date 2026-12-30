#!/bin/bash
# lsp-train.sh PROJECT FILES EDITS SECONDS CMD...  Plays an LSP session over stdio (bash and perl only), to warm caches or to
# record an AOT profile: opens each of the comma separated FILES, edits it EDITS times, and asks questions in between.
# SECONDS is the wait after the start. With OUT, the file CMD writes to, it first waits for the answer to initialize.
set -e
P=$(cd "$1" && pwd -P); FILES=$2; N=$3; W=$4; shift 4
esc() { perl -0777 -pe 's/\\/\\\\/g; s/"/\\"/g; s/\t/\\t/g; s/\r/\\r/g; s/\n/\\n/g; s/([\x00-\x1f])/sprintf("\\u%04x",ord($1))/ge' "$1"; }
msg() { local LC_ALL=C; printf 'Content-Length: %d\r\n\r\n%s' "${#1}" "$1"; }
ID=10
ask() { ID=$((ID + 1)); msg "{\"jsonrpc\":\"2.0\",\"id\":$ID,\"method\":\"textDocument/$1\",\"params\":{\"textDocument\":{\"uri\":\"$U\"}$2}}"; }
at() { for m in definition hover references documentHighlight completion; do ask $m ",\"position\":{\"line\":$1,\"character\":$2},\"context\":{\"includeDeclaration\":true}"; done; }
cd "$P"
{
  msg "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"processId\":null,\"rootUri\":\"file://$P\",\"capabilities\":{\"workspace\":{\"workspaceEdit\":{\"documentChanges\":true}}}}}"
  msg '{"jsonrpc":"2.0","method":"initialized","params":{}}'
  FIRST=1
  for F in $(printf %s "$FILES" | tr , ' '); do
    U="file://$P/$F"; T=$(esc "$P/$F")
    msg "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"$U\",\"languageId\":\"clojure\",\"version\":1,\"text\":\"$T\"}}}"
    if [ -n "$FIRST" ]; then
      if [ -n "$OUT" ]; then k=0; until grep -aq '"id":1[,}]' "$OUT" 2>/dev/null || [ $k -ge 180 ]; do sleep 1; k=$((k + 1)); done; fi
      sleep "$W"; FIRST=; else sleep 1; fi
    at 3 8
    v=1
    while [ $v -le "$N" ]; do
      v=$((v + 1))
      case $((v % 4)) in
        0) A="(defn train-$v [x] (undefined-$v x)" ;; # not balanced
        1) A="(defn train-$v [x] (let [y (str x)] (when y (train-$v x 1))))" ;;
        *) A="(defn train-$v [x] (undefined-$v x))" ;;
      esac
      msg "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"$U\",\"version\":$v},\"contentChanges\":[{\"text\":\"$T\\n$A\\n\"}]}}"
      sleep 0.3
      if [ $((v % 5)) = 0 ]; then
        at $((v * 3)) 10
        for m in documentSymbol semanticTokens/full codeLens foldingRange; do ask $m; done
      fi
    done
  done
  sleep 2
  msg '{"jsonrpc":"2.0","id":2,"method":"shutdown","params":null}'; sleep 1
  msg '{"jsonrpc":"2.0","method":"exit"}'; sleep 1
} | "$@"
