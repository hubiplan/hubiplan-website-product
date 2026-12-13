#!/usr/bin/env bash
# Rollt einen lokal getesteten Stand der Produktwebseite auf einen Webspace aus.
#
#   scripts/ausrollen.sh <ziel> [Git-Referenz]     per SSH (Standard: HEAD)
#   scripts/ausrollen.sh --zip [Git-Referenz]      nur ZIP bauen, zum Hochladen per FTP
#
# Ziele stehen nur auf dem eigenen Rechner, nie im Repository, in
#   ~/.config/hubiplan/produktseite-ziele
# eine Zeile je Ziel: <name> <benutzer@host>:<ordner> [<eigner-dateien> <eigner-ordner>] [fehlerseite=<datei>]
#   live benutzer@host:/pfad/zum/webordner
#   live admin@host:/home/web/public_html web:web web:www-data
#   live admin@host:/home/web/example.org/public_html web:web web:www-data fehlerseite=/home/web/example.org/document_errors/404.html
# fehlerseite=…: Viele Webspaces (z. B. HestiaCP mit nginx) zeigen bei unbekannten Adressen eine eigene
# Standardseite aus einem Ordner neben dem Webordner. Mit dieser Angabe ersetzt das Skript sie durch
# die 404.html der Produktwebseite (Menü, Rückweg, Deutsch und Englisch).
# Mit Eignern meldet sich das Skript als Verwaltungsbenutzer an und schreibt per sudo als der
# Benutzer aus <eigner-dateien> (nie als root): Dateien gehören dann ihm, Unterordner bekommen die
# Gruppe aus <eigner-ordner>, wenn er in ihr ist. Ohne Eigner schreibt der angemeldete Benutzer selbst.
# SSH-Programm über SSH=… (Standard ssh), z. B. das Windows-ssh.exe aus WSL heraus.
# Braucht auf dem Server nur tar (rsync, falls vorhanden); lokal kein rsync.
#
# Schutz: nur Stände, die scripts/test.sh als getestet vermerkt hat; keine Platzhalter
# („[Angaben folgen]“) mehr; nie ein Rückschritt (der neue Stand muss den live laufenden
# enthalten, laut Datei .fassung im Webordner).
set -euo pipefail

STATE="${HUBIPLAN_PRODUKTSEITE_TESTED_FILE:-$HOME/.local/state/hubiplan-website-product/tested-trees}"
ZIELE="${HUBIPLAN_PRODUKTSEITE_ZIELE:-$HOME/.config/hubiplan/produktseite-ziele}"
SSH="${SSH:-ssh}"

[ $# -ge 1 ] || { sed -n '2,6p' "$0" >&2; exit 2; }
ZIEL_NAME="$1"
REF="${2:-HEAD}"

COMMIT=$(git rev-parse --verify --quiet "$REF^{commit}") || { echo "Abbruch: $REF unbekannt." >&2; exit 2; }
SHA=$(git rev-parse --short "$COMMIT")
TREE=$(git rev-parse "$COMMIT^{tree}")
if ! grep -q "^$TREE " "$STATE" 2> /dev/null; then
    echo "Abbruch: $SHA ist nicht lokal getestet (scripts/test.sh $SHA)." >&2
    exit 1
fi

if [ -d /mnt/e/tmp ]; then mkdir -p /mnt/e/tmp/hubiplan-produktseite; WORK=$(mktemp -d -p /mnt/e/tmp/hubiplan-produktseite)
else WORK=$(mktemp -d); fi
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/quelle"
git archive --format=tar "$COMMIT" | tar -x -C "$WORK/quelle"

PY=python3
for v in "$HOME"/.cache/hubiplan-website-product/venv-*/bin/python; do [ -x "$v" ] && PY="$v"; done
"$PY" "$WORK/quelle/scripts/bauen.py" "$WORK/site"
"$PY" "$WORK/quelle/scripts/pruefen.py" "$WORK/site" --veroeffentlichen
echo "$COMMIT" > "$WORK/site/.fassung"

if [ "$ZIEL_NAME" = "--zip" ]; then
    ZIP="$PWD/hubiplan-produktseite-$SHA.zip"
    (cd "$WORK/site" && rm -f "$ZIP" && zip -qr "$ZIP" .)
    echo "ZIP gebaut: $ZIP (Inhalt in den Webordner hochladen)."
    exit 0
fi

ZEILE=$(awk -v n="$ZIEL_NAME" '$1 == n { $1 = ""; print }' "$ZIELE" 2> /dev/null || true)
FEHLERSEITE=""
FELDER=()
# Ohne Platzhalter-Erweiterung zerlegen (Sicherheitsprüfung 29.11.2026, PROD-L01)
set -f
for f in $ZEILE; do
    case "$f" in fehlerseite=*) FEHLERSEITE="${f#fehlerseite=}" ;; *) FELDER+=("$f") ;; esac
done
set +f
# Werte landen in Befehlen auf dem Server: nur unbedenkliche Zeichen
for wert in "${FELDER[@]}" "$FEHLERSEITE"; do
    case "$wert" in *[!A-Za-z0-9._/@:-]*) echo "Abbruch: „$wert“ in $ZIELE enthält unerlaubte Zeichen." >&2; exit 2 ;; esac
done
ZIEL="${FELDER[0]:-}"
EIGNER_DATEIEN="${FELDER[1]:-}"
EIGNER_ORDNER="${FELDER[2]:-}"
case "$FEHLERSEITE" in "" | /*/*.html) ;; *) echo "Abbruch: fehlerseite=$FEHLERSEITE ist kein absoluter Pfad auf eine .html-Datei." >&2; exit 2 ;; esac
[ -n "${ZIEL:-}" ] || { echo "Abbruch: Ziel „$ZIEL_NAME“ fehlt in $ZIELE." >&2; exit 2; }
HOST="${ZIEL%%:*}"
ORDNER="${ZIEL#*:}"
case "$ORDNER" in /*/*) ;; *) echo "Abbruch: Zielordner „$ORDNER“ ist kein absoluter Unterordner." >&2; exit 2 ;; esac
# Kein „..“ und kein doppelter oder abschließender Schrägstrich im Pfad: Der Server vergleicht die Pfade
# unten mit ihrer aufgelösten Form (Sicherheitsprüfung 01.12.2026, PW-H1)
for pfad in "$ORDNER" "$FEHLERSEITE"; do
    case "$pfad/" in */../* | */./* | *//*) echo "Abbruch: „$pfad“ in $ZIELE ist kein einfacher absoluter Pfad." >&2; exit 2 ;; esac
done
SUDO=""
if [ -n "${EIGNER_DATEIEN:-}" ]; then
    [ -n "${EIGNER_ORDNER:-}" ] || { echo "Abbruch: Eigner der Ordner fehlt in $ZIELE." >&2; exit 2; }
    SUDO="sudo "
fi

# Mit sudo schreibt das Skript nie als root in den Webordner: Der gehört dem Web-Benutzer, und der
# könnte zwischen Prüfung und Schreiben einen Ordner gegen einen Symlink tauschen. Alles, was den
# Webordner oder die Fehlerseite anfasst, läuft deshalb mit den Rechten von <eigner-dateien>
# (Sicherheitsprüfung 04.12.2026, INFRA-H1). root liest nur das hochgeladene Paket.
if [ -n "$SUDO" ]; then
    ALS="sudo -u ${EIGNER_DATEIEN%%:*} -H --"
    ORDNER_GRUPPE="${EIGNER_ORDNER#*:}"
else
    ALS=""
    ORDNER_GRUPPE=""
fi

# Live-Stand lesen. Fehlt .fassung, kommt „KEINE“; scheitert das Lesen selbst (z. B. sudo), kommt
# nichts davon, und das Ausrollen bricht ab, statt den Rückschrittschutz still zu übergehen
# (Sicherheitsprüfung 06.12.2026, H-03: früher fehlte das Leerzeichen nach „sudo … --“).
# Das kleine Skript kommt über stdin (Windows-ssh.exe reicht verschachtelte Anführungszeichen
# unzuverlässig weiter). Nur eine reguläre Datei, höchstens 100 Zeichen; ein Link oder etwas
# anderes unter dem Namen bricht ab (Sicherheitsprüfung 13.12.2026, L-15).
LIVE=$("$SSH" "$HOST" "${ALS:+$ALS }sh -s '$ORDNER'" << 'FASSUNG_LESEN' | tr -d '\r'
cd "$1" || exit 3
if [ -L .fassung ]; then exit 4; fi
if [ -f .fassung ]; then printf 'F:%s\n' "$(head -c 100 .fassung)"
elif [ -e .fassung ]; then exit 4
else echo KEINE; fi
FASSUNG_LESEN
)
case "$LIVE" in
    KEINE) LIVE="" ;;
    F:*) LIVE="${LIVE#F:}" ;;
    *)
        echo "Abbruch: Stand im Webordner nicht lesbar (Rechte oder sudo prüfen)." >&2
        exit 1
        ;;
esac
if [ -n "$LIVE" ]; then
    # .fassung liegt im Webordner und ist damit fremde Eingabe: nur eine volle Commit-Kennung
    # (Sicherheitsprüfung 01.12.2026, PW-L1)
    case "$LIVE" in *[!0-9a-f]*) LIVE_OK=0 ;; *) LIVE_OK=1 ;; esac
    if [ "$LIVE_OK" = 0 ] || [ "${#LIVE}" -ne 40 ]; then
        echo "Abbruch: .fassung im Webordner enthält keine Commit-Kennung." >&2
        exit 1
    fi
    git cat-file -e "$LIVE^{commit}" 2> /dev/null || git fetch --all --quiet || true
    if ! git merge-base --is-ancestor "$LIVE" "$COMMIT" 2> /dev/null; then
        echo "Abbruch: $SHA enthält den live laufenden Stand ${LIVE:0:7} nicht (Rückschritt)." >&2
        exit 1
    fi
fi

echo "Rolle $SHA nach $ZIEL_NAME aus …"
# Drei einfache SSH-Aufrufe ohne verschachtelte Anführungszeichen (Windows-ssh.exe reicht
# Befehle sonst unzuverlässig weiter): Zwischenordner anlegen, Seite als tar hochladen,
# auf dem Server per Skript über stdin entpacken, Eigner und Rechte setzen und den Inhalt
# des Webordners ersetzen (der Ordner selbst bleibt, mit seinen Eignern und Einstellungen).
T=$("$SSH" "$HOST" "mktemp -d" < /dev/null | tr -d '\r')
case "$T" in /tmp/*) ;; *) echo "Abbruch: Zwischenordner auf dem Server nicht angelegt." >&2; exit 1 ;; esac
case "$T" in *[!A-Za-z0-9._/-]*) echo "Abbruch: Zwischenordner „$T“ unerwartet benannt." >&2; exit 1 ;; esac
tar -C "$WORK/site" -cf - . | "$SSH" "$HOST" "cat > $T/seite.tar"
"$SSH" "$HOST" "${SUDO}bash -s" << SKRIPT
set -eu
T='$T'
ZIEL='$ORDNER'
GRUPPE='$ORDNER_GRUPPE'
trap 'rm -rf "\$T"' EXIT
if [ -n '$ALS' ]; then
    if [ "\$(id -u '${EIGNER_DATEIEN%%:*}')" = 0 ]; then
        echo "Abbruch: Eigner der Dateien darf nicht root sein." >&2; exit 1
    fi
fi
# Ab hier nur noch als Eigner des Webordners (ohne sudo: als angemeldeter Benutzer)
# Das Paket ist die öffentliche Webseite: für den Eigner lesbar machen (sudo schließt weitere Kanäle)
chmod 755 "\$T"
chmod 644 "\$T/seite.tar"
$ALS bash -s "\$ZIEL" "\$GRUPPE" "\$T/seite.tar" << 'ALS_EIGNER'
set -eu
# Als Eigner ist das Arbeitsverzeichnis des Verwaltungsbenutzers oft nicht lesbar; find bricht dann ab
cd /
ZIEL="\$1"
GRUPPE="\$2"
# Kein Symlink, auch nicht in einem Elternordner (Sicherheitsprüfung 01.12.2026, PW-H1)
if [ -L "\$ZIEL" ] || [ ! -d "\$ZIEL" ]; then echo "Abbruch: \$ZIEL ist kein echter Ordner." >&2; exit 1; fi
ECHT="\$(readlink -f "\$ZIEL")"
if [ "\$ECHT" != "\$ZIEL" ]; then
    echo "Abbruch: \$ZIEL führt über einen Symlink nach \$ECHT. Bitte den echten Pfad als Ziel eintragen." >&2
    exit 1
fi
NEU="\$(mktemp -d)"
trap 'rm -rf "\$NEU"' EXIT
tar -x --no-same-owner -f "\$3" -C "\$NEU"
find "\$NEU" -type d -exec chmod 755 {} +
find "\$NEU" -type f -exec chmod 644 {} +
# Gruppe der Unterordner nur, wenn der Eigner in ihr ist (sonst darf er sie nicht setzen; die
# Ordner sind ohnehin für alle lesbar)
if [ -n "\$GRUPPE" ] && id -Gn | tr ' ' '\n' | grep -qx "\$GRUPPE"; then
    find "\$NEU" -mindepth 1 -type d -exec chgrp "\$GRUPPE" {} +
fi
# Der Webordner selbst behält Rechte und Gruppe. Gehört er einer Gruppe, in der der Eigner nicht ist
# (HestiaCP: www-data), werden Gruppen gar nicht übertragen.
chmod --reference="\$ZIEL" "\$NEU"
if chgrp --reference="\$ZIEL" "\$NEU" 2> /dev/null; then MIT_GRUPPE=1; else MIT_GRUPPE=0; fi
if command -v rsync > /dev/null; then
    if [ "\$MIT_GRUPPE" = 1 ]; then rsync -rlpg --delete "\$NEU"/ "\$ZIEL"/
    else rsync -rlp --delete "\$NEU"/ "\$ZIEL"/; fi
else
    find "\$ZIEL" -mindepth 1 -delete
    if [ "\$MIT_GRUPPE" = 1 ]; then cp -RP --preserve=mode,ownership,timestamps "\$NEU"/. "\$ZIEL"/
    else cp -RP --preserve=mode,timestamps "\$NEU"/. "\$ZIEL"/; fi
fi
echo "Webordner aktualisiert."
ALS_EIGNER
F='$FEHLERSEITE'
if [ -n "\$F" ]; then
    # Auch die Fehlerseite schreibt nur der Eigner; Ziel-UID nie aus dem Pfad ableiten
    tar -xOf "\$T/seite.tar" ./404.html | $ALS sh -c '
        set -eu
        F="\$1"; D="\$(dirname "\$F")"
        if [ -L "\$D" ] || [ ! -d "\$D" ] || [ -L "\$F" ]; then
            echo "Abbruch: Ordner oder Fehlerseite \$F ist ein Symlink oder fehlt." >&2; exit 1
        fi
        if [ "\$(readlink -f "\$D")" != "\$D" ]; then
            echo "Abbruch: \$D führt über einen Symlink. Bitte den echten Pfad der Fehlerseite eintragen." >&2; exit 1
        fi
        umask 022
        N="\$(mktemp "\$D/.404.XXXXXX")"
        cat > "\$N" && chmod 644 "\$N" && mv -f "\$N" "\$F"' sh "\$F"
    echo "Fehlerseite des Webspace ersetzt."
fi
SKRIPT
echo "Fertig: $ZIEL_NAME zeigt $SHA."
