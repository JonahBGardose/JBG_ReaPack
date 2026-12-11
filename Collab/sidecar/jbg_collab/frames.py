from __future__ import annotations

import asyncio
import json
import struct

PROTO = 3
MAX_FRAME = 256 * 1024 * 1024


class FrameError(Exception):
    """Frame non valido."""


def encode(msg: dict) -> bytes:
    # Verifica che msg sia un dict con "type" stringa non vuota
    if not isinstance(msg, dict) or not isinstance(msg.get("type"), str) or msg["type"] == "":
        raise FrameError("messaggio non valido")
    body = json.dumps(msg, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    # Verifica che il corpo non superi la dimensione massima
    if len(body) > MAX_FRAME:
        raise FrameError("corpo troppo grande")
    # Intestazione di lunghezza (4 byte, big-endian) + corpo
    return struct.pack(">I", len(body)) + body


async def read_frame(reader: asyncio.StreamReader) -> dict | None:
    # Legge i 4 byte di lunghezza
    try:
        header = await reader.readexactly(4)
    except asyncio.IncompleteReadError as e:
        # Zero byte letti: chiusura pulita della connessione
        if not e.partial:
            return None
        raise FrameError("frame troncato")
    # Ricava la lunghezza del corpo
    (lunghezza,) = struct.unpack(">I", header)
    if lunghezza == 0 or lunghezza > MAX_FRAME:
        raise FrameError("lunghezza non valida")
    # Legge il corpo del frame
    try:
        corpo = await reader.readexactly(lunghezza)
    except asyncio.IncompleteReadError:
        raise FrameError("frame troncato")
    # Decodifica il JSON
    try:
        msg = json.loads(corpo.decode("utf-8"))
    except ValueError:
        raise FrameError("JSON non valido")
    # Verifica che il risultato sia un dict con "type" stringa non vuota
    if not isinstance(msg, dict) or not isinstance(msg.get("type"), str) or msg["type"] == "":
        raise FrameError("messaggio non valido")
    return msg


async def write_frame(writer: asyncio.StreamWriter, msg: dict) -> None:
    writer.write(encode(msg))
    await writer.drain()
