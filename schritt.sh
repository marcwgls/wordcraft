#!/bin/bash
# schritt.sh plan|holen|test|lint|gegenprobe|build: läuft auf dem GitHub-Rechner, liest job.json.
# Zeilen mit "ERG " holt das Startskript am Ende in die Zusammenfassung.
set -uo pipefail
W=$(pwd); j() { jq -r "$1" "$W/job.json" | tr -d '\r'; }
R=$(j .repo); P=(); for p in $(j '.pakete[]'); do P+=(-p "$p"); done
# noch <sekunden> <befehl ...>: bis zu drei Versuche mit Zeitlimit; klon räumt einen halben Klon vorher weg.
noch() { local t=$1 v; shift; for v in 1 2 3; do timeout "$t" "$@" && return 0; echo "Versuch $v gescheitert: $*"; sleep 3; done; return 1; }
klon() { local z=${!#} v; for v in 1 2 3; do rm -rf "$z"; timeout 240 git clone -q "$@" && return 0; echo "Klonen gescheitert, Versuch $v: $z"; sleep 3; done; return 1; }
zeit() { echo "ZEIT $1 fertig nach $SECONDS s"; }
erg() { echo "ERG $*"; echo "- $*" >> "$GITHUB_STEP_SUMMARY"; }
U=https://github.com/storytold/$R
sha() { local s; s=$(git ls-remote "$1" "$2" | cut -f1 | head -1); [[ $s =~ ^[0-9a-f]{40}$ ]] || { erg "FEHLT: $2 in $1" >&2; exit 1; }; echo "$s"; }
rote() { grep -E '^test .* FAILED$' "$1" | sed -E 's/^test (.*) \.\.\. FAILED$/\1/; s/ - should panic$//' | sort -u; }
[ -d src ] && [ "$1" != holen ] && cd src
[ -f "$W/i18n/.git/HEAD" ] && export CRAFT_I18N_DIR="$W/i18n"
[ -f "$W/fonts/.git/HEAD" ] && export CRAFT_FONTS_DIR="$W/fonts"
case $1 in
plan)
  m=$(sha "$U" refs/heads/main) || exit 1
  if [ -n "$(j '.pr // empty')" ]; then h=$(sha "$U" "refs/pull/$(j .pr)/head") || exit 1; else h=$(sha "https://github.com/marcwgls/$R" "refs/heads/$(j .branch)") || exit 1; fi
  { echo "main=$m"; echo "head=$h"; echo "os=$(jq -c '[.os[]|if .=="windows" then "windows-latest" else "ubuntu-latest" end]' job.json)"; echo "art=$(j .art)"; echo "repo=$R"; echo "probe=$(jq -r 'if (.neu|length)>0 then "ja" else "nein" end' job.json)"; } >> "$GITHUB_OUTPUT"
  erg "main ${m:0:9}, geprüfter Stand ${h:0:9}" ;;
holen)
  git config --global core.autocrlf false; git config --global core.longpaths true
  git config --global user.name ci; git config --global user.email ci@localhost
  if [ "$RUNNER_OS" = Linux ]; then
    # Platz schaffen im Hintergrund, der Rest wartet nicht darauf.
    sudo setsid nohup rm -rf /usr/share/dotnet /usr/local/lib/android /opt/ghc /opt/hostedtoolcache/CodeQL > /dev/null 2>&1 < /dev/null &
    # Ein Paketserver kann hängen: jeder Versuch hat ein Zeitlimit.
    pk="pkg-config clang cmake nasm libxkbcommon-dev libxkbcommon-x11-0 libwayland-dev libx11-dev libxcb1-dev libxcursor-dev libxrandr-dev libxi-dev libgl1-mesa-dev libgtk-3-dev libfontconfig1-dev libfreetype-dev libasound2-dev libva-dev mesa-vulkan-drivers libvulkan1 qpdf poppler-utils xvfb"
    ok=0; for v in 1 2 3; do sudo timeout 60 apt-get -qq -o Acquire::http::Timeout=15 -o Acquire::Retries=2 update && sudo timeout 240 apt-get -qq -o Acquire::http::Timeout=15 -o Acquire::Retries=2 install -y $pk > /tmp/apt.log 2>&1 && { ok=1; break; }; sudo dpkg --configure -a > /dev/null 2>&1; done
    [ $ok = 1 ] || { tail -5 /tmp/apt.log; erg "FEHLER: apt"; exit 1; }
    zeit apt
  fi
  noch 180 rustup toolchain install stable --profile minimal -c clippy -c rustfmt > /dev/null 2>&1 && rustup default stable > /dev/null 2>&1 || { erg "FEHLER: rustup"; exit 1; }
  zeit rustup
  klon --filter=blob:none "$U" src && cd src && noch 180 git checkout -q "$MAIN" || { erg "FEHLER: klonen"; exit 1; }
  noch 120 git fetch -q "$([ -n "$(j '.pr // empty')" ] && echo "$U" || echo "https://github.com/marcwgls/$R")" "$HEAD" || { erg "FEHLER: Stand holen"; exit 1; }
  if [ "$(j .mit_main)" = true ]; then git checkout -q -B probe && git merge -q --no-edit "$HEAD" || { erg "KONFLIKT mit main: $(git diff --name-only --diff-filter=U | tr '\n' ' ')"; exit 1; }
  else git checkout -q -B probe "$HEAD"; fi
  zeit quelltext
  if [ -f craft-i18n.rev ]; then klon --filter=blob:none https://github.com/storytold/craft-i18n ../i18n && noch 180 git -C ../i18n checkout -q "$(tr -d '[:space:]' < craft-i18n.rev)" || { erg "FEHLER: craft-i18n"; exit 1; }; fi
  klon --depth 1 https://github.com/storytold/craft-fonts ../fonts || echo "craft-fonts fehlt"
  zeit zusatzordner; rustc -V; git log --oneline -1; df -h . | tail -1 ;;
test)
  L=$RUNNER_TEMP/t.log; s=$SECONDS; f=$(j '.filter // empty')
  cargo test --locked --no-fail-fast "${P[@]}" -- ${f:+"$f"} > "$L" 2>&1; r=$?; t=$((SECONDS-s))
  n=$(grep -E '^test result' "$L" | awk '{a+=$4}END{print a+0}'); mapfile -t F < <(rote "$L")
  if [ $r = 0 ]; then erg "TESTS $RUNNER_OS grün: $n bestanden, $t s"; exit 0; fi
  if [ ${#F[@]} = 0 ]; then grep -E '^error' -A6 "$L" | head -60; tail -25 "$L"; erg "TESTS $RUNNER_OS: baut nicht oder Abbruch ohne roten Test"; exit 1; fi
  grep -E '^---- .* stdout' -A8 "$L" | head -150
  git checkout -q "$MAIN" && cargo test --locked --no-fail-fast "${P[@]}" -- --exact "${F[@]}" > "$L.main" 2>&1
  neu=0; for x in "${F[@]}"; do if grep -qF "test $x ... FAILED" "$L.main"; then erg "rot, auch auf main: $x"; else erg "ROT NUR MIT DEM PR: $x"; neu=1; fi; done
  erg "TESTS $RUNNER_OS: $n bestanden, ${#F[@]} rot, $t s"; exit $neu ;;
lint)
  cargo fmt "${P[@]}" --check > "$RUNNER_TEMP/f.log" 2>&1; a=$?; head -40 "$RUNNER_TEMP/f.log"
  cargo clippy --locked "${P[@]}" --all-targets --no-deps -- -D warnings > "$RUNNER_TEMP/c.log" 2>&1; b=$?; [ $b = 0 ] || grep -E '^error' -A8 "$RUNNER_TEMP/c.log" | head -80
  erg "FORMAT $([ $a = 0 ] && echo sauber || echo FEHLER), CLIPPY $([ $b = 0 ] && echo sauber || echo FEHLER)"; exit $((a||b)) ;;
gegenprobe)
  mapfile -t D < <(j '.fix[]'); git checkout -q "$MAIN" -- "${D[@]}" || { erg "GEGENPROBE: Datei fehlt auf main"; exit 1; }
  mapfile -t N < <(j '.neu[]'); L=$RUNNER_TEMP/g.log; cargo test --locked --no-fail-fast "${P[@]}" -- "${N[@]}" > "$L" 2>&1
  r=0; for x in "${N[@]}"; do z=$(grep -E "^test (.*::)?$x \.\.\. " "$L" | head -1); case $z in *FAILED) erg "GEGENPROBE gut, scheitert ohne den Fix: $x";; *ok) erg "GEGENPROBE SCHLECHT, besteht auch ohne den Fix: $x"; r=1;; *) erg "GEGENPROBE unklar, nicht gelaufen: $x"; r=1;; esac; done
  [ $r = 0 ] || grep -E '^error' -A6 "$L" | head -40; exit $r ;;
build)
  s=$SECONDS; rel=$(j .release); cargo build --locked "${P[@]}" $([ "$rel" = true ] && echo --release) || { erg "BUILD $RUNNER_OS gescheitert"; exit 1; }
  mkdir -p "$W/aus"; find "target/$([ "$rel" = true ] && echo release || echo debug)" -maxdepth 1 -type f \( -name '*.exe' -o -name '*.dll' -o -name '*.so' -o \( -perm -u+x ! -name '*.*' \) \) -exec cp {} "$W/aus/" \;
  erg "BUILD $RUNNER_OS fertig, $((SECONDS-s)) s: $(ls "$W/aus" | tr '\n' ' ')" ;;
esac
