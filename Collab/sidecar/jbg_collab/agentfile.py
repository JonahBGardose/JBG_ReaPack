"""Cartella di scambio fra il sidecar e l'agente REAPER (PROTOCOL §1).

    io_dir/in/NNNNNNNN.msg     messaggi che scriviamo noi (li legge l'agente)
    io_dir/out/NNNNNNNN.msg    messaggi che scrive l'agente (li leggiamo noi)
    io_dir/agent_state.txt     scritto dall'agente ogni secondo
    io_dir/sidecar_state.txt   scritto da noi
"""
from __future__ import annotations

import os
import time
from pathlib import Path


def format_msg(header: dict, body: str = "") -> bytes:
    """Intestazione `chiave=valore` (type per prima), riga vuota, corpo."""
    if "type" not in header:
        raise ValueError("manca 'type'")

    def pulito(v) -> str:
        return str(v).replace("\r", " ").replace("\n", " ")

    righe = ["type=" + pulito(header["type"])]
    for chiave in sorted(k for k in header if k != "type"):
        righe.append("%s=%s" % (chiave, pulito(header[chiave])))
    return ("\n".join(righe) + "\n\n" + body).encode("utf-8")


def parse_msg(data: bytes) -> tuple[dict[str, str], str]:
    """Contrario di format_msg. Il corpo non viene toccato."""
    testo = data.decode("utf-8", errors="replace")
    testa, sep, corpo = testo.partition("\n\n")
    if not sep:
        corpo = ""
    header: dict[str, str] = {}
    for riga in testa.split("\n"):
        if riga.endswith("\r"):
            riga = riga[:-1]
        if "=" not in riga:
            continue
        chiave, valore = riga.split("=", 1)
        header[chiave] = valore
    if "type" not in header:
        raise ValueError("manca 'type'")
    return header, corpo


def _intero(valore, predefinito: int) -> int:
    try:
        return int(valore)
    except (TypeError, ValueError):
        return predefinito


class AgentLink:
    """Legge e scrive i messaggi nella cartella di scambio."""

    def __init__(self, io_dir: str | os.PathLike) -> None:
        self.io_dir = Path(io_dir)
        self.in_dir = self.io_dir / "in"
        self.out_dir = self.io_dir / "out"
        self.in_dir.mkdir(parents=True, exist_ok=True)
        self.out_dir.mkdir(parents=True, exist_ok=True)
        self.next_write = 1   # prossimo numero in in/
        self.next_read = 1    # prossimo numero in out/
        self.epoch = None     # identificativo dell'avvio dell'agente
        self.last_alive = None  # ultimo "alive" buono letto dall'agente

    def send(self, header: dict, body: str = "") -> None:
        tmp = self.in_dir / ("%08d.tmp" % self.next_write)
        fin = self.in_dir / ("%08d.msg" % self.next_write)
        data = format_msg(header, body)
        for tentativo in (1, 2):
            try:
                tmp.write_bytes(data)
                os.replace(tmp, fin)
                break
            except OSError:
                # l'agente può aver svuotato la cartella proprio adesso (riavvio): un secondo tentativo
                if tentativo == 2:
                    raise
                self.in_dir.mkdir(parents=True, exist_ok=True)
        self.next_write += 1

    def poll(self) -> list[tuple[dict[str, str], str]]:
        """Tutti i messaggi consecutivi pronti in out/ (non salta numeri)."""
        letti = []
        while True:
            p = self.out_dir / ("%08d.msg" % self.next_read)
            if not p.exists():
                break
            try:
                data = p.read_bytes()
            except OSError:
                break  # riproveremo al prossimo giro
            try:
                p.unlink()
            except OSError:
                pass
            self.next_read += 1
            try:
                letti.append(parse_msg(data))
            except ValueError:
                continue  # messaggio rotto: saltato
        return letti

    def check_agent(self) -> bool:
        """Legge agent_state.txt; se l'agente è ripartito riallinea i contatori. True se è vivo."""
        try:
            testo = (self.io_dir / "agent_state.txt").read_text(encoding="utf-8", errors="replace")
        except OSError:
            return self._ultimo_vivo()  # file assente per un attimo (Windows): vale l'ultimo valore buono
        stato: dict[str, str] = {}
        for riga in testo.splitlines():
            if "=" in riga:
                chiave, valore = riga.split("=", 1)
                stato[chiave.strip()] = valore.strip()
        if "epoch" not in stato or "alive" not in stato:
            return self._ultimo_vivo()  # file scritto a metà
        if stato["epoch"] != self.epoch:
            self.epoch = stato["epoch"]
            self.next_write = _intero(stato.get("next_in"), 1)
            numeri = sorted(int(p.stem) for p in self.out_dir.glob("*.msg") if p.stem.isdigit())
            self.next_read = numeri[0] if numeri else _intero(stato.get("next_out"), 1)
        alive = _intero(stato.get("alive"), -1)
        if alive < 0:
            return self._ultimo_vivo()
        self.last_alive = alive
        return time.time() - alive <= 5

    def _ultimo_vivo(self) -> bool:
        return self.last_alive is not None and time.time() - self.last_alive <= 5

    def write_alive(self) -> None:
        tmp = self.io_dir / "sidecar_state.tmp"
        fin = self.io_dir / "sidecar_state.txt"
        tmp.write_text("alive=%d\n" % int(time.time()), encoding="utf-8")
        os.replace(tmp, fin)
