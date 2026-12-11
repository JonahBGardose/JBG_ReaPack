"""La copia del progetto dell'host che viaggia verso il client (P7 §3.1).

- ``per_rete``:  testo della copia salvata dall'agente → forma di rete (righe ``FILE`` come le tracce).
- ``per_client``: forma di rete + percorsi locali → testo del ``.rpp`` temporaneo del client.

Solo libreria standard. Funziona su macOS e Windows.
"""

from __future__ import annotations

import os

from . import mediaref

# absolutize_files: Tiel-Coder (docs/compiti/C16a). set_record_path e _fine_primo_valore: Tiel-Coder
# (C16b1, C16b2). per_rete, per_client e togli_icone: orchestratore.


def absolutize_files(text: str, base_dir: str) -> str:
    """Rende assoluti i percorsi dei file audio relativi in un testo .rpp.

    Percorsi già assoluti (per il sistema corrente o per un sistema qualsiasi)
    vengono lasciati invariati; gli altri vengono resi assoluti rispetto a
    base_dir.
    """
    righe = mediaref._split_lines(text)
    base_absoluta = os.path.abspath(base_dir)
    risultato = []
    for riga, fine in righe:
        parsed = mediaref._parse_file_line(riga)
        if parsed is None:
            # Non è una riga FILE: la lasciamo identica.
            risultato.append(riga + fine)
            continue
        indent, path, rest = parsed
        if os.path.isabs(path) or mediaref._is_abs_elsewhere(path):
            # Percorso già assoluto: non lo tocchiamo.
            risultato.append(riga + fine)
            continue
        nuovo = os.path.normpath(os.path.join(base_absoluta, path))
        risultato.append(indent + "FILE " + mediaref._quote(nuovo) + rest + fine)
    return "".join(risultato)


def _fine_primo_valore(resto: str) -> int:
    # Se la stringa è vuota, la posizione è 0
    if not resto:
        return 0
    # Se inizia con la virgoletta, cerchiamo quella di chiusura
    if resto.startswith('"'):
        pos = resto.find('"', 1)
        if pos == -1:
            return len(resto)
        return pos + 1
    # Altrimenti, cerchiamo il primo spazio o tab
    for i, carattere in enumerate(resto):
        if carattere == ' ' or carattere == '\t':
            return i
    return len(resto)


def set_record_path(text: str, rel: str) -> str:
    # Normalizza il percorso: sostituisce le virgolette con underscore
    rel = rel.replace('"', "_")
    # Divide il testo in righe
    righe = text.split("\n")
    # Cerca la prima riga RECORD_PATH valida
    for i in range(len(righe)):
        riga = righe[i]
        # Salva il ritorno a capo finale, se presente
        cr = "\r" if riga.endswith("\r") else ""
        corpo = riga[:-1] if cr else riga
        # Separa gli spazi/tab iniziali dal resto della riga
        spazi = corpo[:len(corpo) - len(corpo.lstrip(" \t"))]
        dopo = corpo[len(spazi):]
        # Verifica se la riga è una RECORD_PATH valida
        se_valida = (
            dopo == "RECORD_PATH"
            or dopo.startswith("RECORD_PATH ")
            or dopo.startswith("RECORD_PATH\t")
        )
        if not se_valida:
            continue
        # Estrai il resto dopo RECORD_PATH
        resto = dopo[len("RECORD_PATH"):].lstrip(" \t")
        # Trova la posizione subito dopo il primo valore
        fine = _fine_primo_valore(resto)
        coda = resto[fine:]
        # Se non c'è altro, aggiungi un secondo valore vuoto
        if not coda.strip():
            coda = ' ""'
        # Ricostruisci la riga con il nuovo percorso
        righe[i] = spazi + 'RECORD_PATH "' + rel + '"' + coda + cr
        # Modifica solo la prima riga valida
        break
    # Ritorna il testo modificato
    return "\n".join(righe)


def togli_icone(testo: str) -> str:
    """Toglie le righe ``TRACKIMGFN`` (icona della traccia): sono personali, come nelle tracce (P19/P20).

    Il percorso è del computer dell'host (es. ``C:\\Users\\...\\track_icons\\JBG_Collab\\mine.png``):
    sul client non esiste e REAPER aprendo la copia chiederebbe il file mancante. Le icone del client
    le rimette il suo script.
    """
    righe = mediaref._split_lines(testo)
    return "".join(
        riga + fine for riga, fine in righe
        if (riga.split() or [""])[0] != "TRACKIMGFN"
    )


# Cartella di registrazione quando l'host non ne ha una relativa al progetto.
AUDIO_PREDEFINITA = "Audio Files"


def per_rete(testo: str, cartella_copia: str, progetto: str) -> tuple[str, list[dict]]:
    """Host: testo della copia salvata in ``cartella_copia`` → (forma di rete, lista ``media``).

    I percorsi relativi della copia valgono rispetto a dove è stata salvata: prima si rendono
    assoluti, poi si classificano rispetto al progetto vero dell'host (``proj`` / ``ext``).
    """
    return mediaref.to_net(togli_icone(absolutize_files(testo, cartella_copia)), progetto)


def per_client(rete: str, percorsi: list[str], audio: str | None) -> str:
    """Client: forma di rete + percorsi locali → testo del ``.rpp`` temporaneo.

    La cartella di registrazione diventa quella dell'host (relativa), così la cartella
    per utente del client ha lo stesso percorso relativo che si aspetta l'host.
    """
    testo = togli_icone(mediaref.to_local(rete, percorsi))
    return set_record_path(testo, audio_relativa(audio))


def audio_relativa(audio: str | None) -> str:
    """Cartella base di registrazione da usare con P7, relativa con ``/``.

    ``""`` = la cartella del progetto. ``None`` (cartella fuori dal progetto) o un valore non
    valido → ``Audio Files``.
    """
    if not isinstance(audio, str):
        return AUDIO_PREDEFINITA
    if mediaref._is_abs_elsewhere(audio) or ":" in audio:
        return AUDIO_PREDEFINITA
    parti = [p for p in audio.replace("\\", "/").split("/") if p and p != "."]
    if ".." in parti:
        return AUDIO_PREDEFINITA
    return "/".join(parti)
