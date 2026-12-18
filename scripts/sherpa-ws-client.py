#!/usr/bin/env python3
"""Minimal sherpa-onnx offline WebSocket client (stdlib only).

Usage:
  sherpa-ws-client.py ws://127.0.0.1:6006 /path/to/recording.wav
  sherpa-ws-client.py --probe ws://127.0.0.1:6006

Sends one 16-bit mono WAV file to a running
`sherpa-onnx-offline-websocket-server` and prints {"text": "..."} on stdout.
The --probe mode only checks that the server accepts a WebSocket handshake.
"""

import array
import base64
import hashlib
import json
import os
import socket
import struct
import sys
import wave
from urllib.parse import urlsplit

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def parse_ws_url(url):
    parts = urlsplit(url)
    if parts.scheme != "ws":
        raise ValueError("only ws:// URLs are supported")
    if not parts.hostname:
        raise ValueError("missing host in server URL")
    port = parts.port or 80
    path = parts.path or "/"
    if parts.query:
        path += "?" + parts.query
    return parts.hostname, port, path


def read_handshake_response(sock):
    resp = bytearray()
    while b"\r\n\r\n" not in resp:
        chunk = sock.recv(4096)
        if not chunk:
            raise EOFError("connection closed during handshake")
        resp.extend(chunk)
        if len(resp) > 65536:
            raise ValueError("handshake response too large")
    head, _, rest = bytes(resp).partition(b"\r\n\r\n")
    return head, rest


def handshake(sock, host, port, path):
    key = base64.b64encode(os.urandom(16)).decode("ascii")
    host_header = host if port == 80 else f"{host}:{port}"
    request = (
        f"GET {path} HTTP/1.1\r\n"
        f"Host: {host_header}\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        f"Sec-WebSocket-Key: {key}\r\n"
        "Sec-WebSocket-Version: 13\r\n"
        "\r\n"
    )
    sock.sendall(request.encode("ascii"))
    head, leftover = read_handshake_response(sock)
    lines = head.decode("iso-8859-1").split("\r\n")
    if len(lines) < 1 or len(lines[0].split()) < 2 or lines[0].split()[1] != "101":
        raise ValueError("server rejected WebSocket upgrade")
    expected = base64.b64encode(
        hashlib.sha1((key + GUID).encode("ascii")).digest()
    ).decode("ascii")
    headers = {}
    for line in lines[1:]:
        if ":" in line:
            k, v = line.split(":", 1)
            headers[k.strip().lower()] = v.strip()
    if headers.get("sec-websocket-accept") != expected:
        raise ValueError("invalid Sec-WebSocket-Accept")
    return leftover


def mask_bytes(data, mask):
    n = len(data)
    if n == 0:
        return b""
    key = (mask * ((n + 3) // 4))[:n]
    return (int.from_bytes(data, "big") ^ int.from_bytes(key, "big")).to_bytes(n, "big")


def send_frame(sock, opcode, payload=b""):
    mask = os.urandom(4)
    header = bytearray([0x80 | opcode])
    n = len(payload)
    if n < 126:
        header.append(0x80 | n)
    elif n < 65536:
        header.append(0x80 | 126)
        header.extend(struct.pack("!H", n))
    else:
        header.append(0x80 | 127)
        header.extend(struct.pack("!Q", n))
    header.extend(mask)
    sock.sendall(bytes(header) + mask_bytes(payload, mask))


class FrameReader:
    def __init__(self, sock, leftover=b""):
        self.sock = sock
        self.buf = bytearray(leftover)

    def read_exact(self, n):
        while len(self.buf) < n:
            chunk = self.sock.recv(max(4096, n - len(self.buf)))
            if not chunk:
                raise EOFError("connection closed")
            self.buf.extend(chunk)
        out = bytes(self.buf[:n])
        del self.buf[:n]
        return out

    def read_message(self):
        fragments = []
        while True:
            head = self.read_exact(2)
            fin = bool(head[0] & 0x80)
            opcode = head[0] & 0x0F
            masked = bool(head[1] & 0x80)
            length = head[1] & 0x7F
            if length == 126:
                length = struct.unpack("!H", self.read_exact(2))[0]
            elif length == 127:
                length = struct.unpack("!Q", self.read_exact(8))[0]
            mask = self.read_exact(4) if masked else None
            payload = self.read_exact(length)
            if mask:
                payload = mask_bytes(payload, mask)
            if opcode == 8:
                raise EOFError("server closed connection")
            if opcode == 9:
                send_frame(self.sock, 10, payload)
                continue
            if opcode == 10:
                continue
            if opcode in (0, 1, 2):
                fragments.append(payload)
                if fin:
                    return b"".join(fragments)
            else:
                raise ValueError(f"unexpected WebSocket opcode {opcode}")


def read_wav(path):
    with wave.open(path, "rb") as wav:
        if wav.getnchannels() != 1:
            raise ValueError("WAV must be mono")
        if wav.getsampwidth() != 2:
            raise ValueError("WAV must be 16-bit PCM")
        sample_rate = wav.getframerate()
        raw = wav.readframes(wav.getnframes())
    samples = array.array("h")
    samples.frombytes(raw)
    if sys.byteorder == "big":
        samples.byteswap()
    floats = array.array("f", (s / 32768.0 for s in samples))
    if sys.byteorder == "big":
        floats.byteswap()
    return sample_rate, floats


def transcribe(url, wav_path):
    host, port, path = parse_ws_url(url)
    sample_rate, samples = read_wav(wav_path)
    raw = samples.tobytes()
    payload = struct.pack("<II", sample_rate, len(raw)) + raw

    sock = socket.create_connection((host, port), timeout=10)
    try:
        sock.settimeout(600)
        leftover = handshake(sock, host, port, path)
        for i in range(0, len(payload), 10240):
            send_frame(sock, 2, payload[i:i + 10240])
        reader = FrameReader(sock, leftover)
        message = reader.read_message()
        try:
            result = json.loads(message.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise ValueError("invalid transcription response: expected JSON") from exc
        if not isinstance(result, dict) or not isinstance(result.get("text"), str):
            raise ValueError("invalid transcription response: expected a string text field")
        print(json.dumps({"text": result["text"]}))
        try:
            send_frame(sock, 1, b"Done")
            send_frame(sock, 8, struct.pack("!H", 1000))
        except OSError:
            pass
    finally:
        sock.close()


def probe(url):
    host, port, path = parse_ws_url(url)
    sock = socket.create_connection((host, port), timeout=1.5)
    try:
        sock.settimeout(1.5)
        leftover = handshake(sock, host, port, path)
        if leftover:
            return
        try:
            send_frame(sock, 8, struct.pack("!H", 1000))
        except OSError:
            pass
    finally:
        sock.close()


def main(argv):
    probe_only = False
    args = list(argv[1:])
    if "--probe" in args:
        probe_only = True
        args.remove("--probe")
    if probe_only:
        if len(args) != 1:
            print("usage: sherpa-ws-client.py --probe <ws-url>", file=sys.stderr)
            return 2
        try:
            probe(args[0])
            return 0
        except Exception:
            return 1
    if len(args) != 2:
        print("usage: sherpa-ws-client.py [--probe] <ws-url> [wav-file]", file=sys.stderr)
        return 2
    try:
        transcribe(args[0], args[1])
        return 0
    except Exception as exc:
        print(f"sherpa-ws-client: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
