# Run with: python3 -B -m unittest discover -s tests -p test_sherpa_ws_client.py
import base64
import hashlib
import json
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import unittest
import wave


CLIENT = Path(__file__).resolve().parents[1] / "scripts" / "sherpa-ws-client.py"
GUID = b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def frame(opcode, payload, final=True):
    return bytes([(0x80 if final else 0) | opcode, len(payload)]) + payload


class ClientTests(unittest.TestCase):
    def setUp(self):
        temp = self.enterContext(tempfile.TemporaryDirectory())
        self.wav = Path(temp) / "test.wav"
        with wave.open(str(self.wav), "wb") as audio:
            audio.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
            audio.writeframes(struct.pack("<hh", -32768, 16384))

    def exchange(self, respond, *, probe=False):
        with socket.create_server(("127.0.0.1", 0)) as server:
            server.settimeout(3)
            port = server.getsockname()[1]
            url = f"ws://127.0.0.1:{port}/dictate?test=1"
            args = ["--probe", url] if probe else [url, str(self.wav)]
            client = subprocess.Popen(
                [sys.executable, str(CLIENT), *args],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            try:
                with server.accept()[0] as peer, peer.makefile("rb") as incoming:
                    peer.settimeout(3)
                    self.assertEqual(incoming.readline(), b"GET /dictate?test=1 HTTP/1.1\r\n")
                    headers = {}
                    for line in iter(incoming.readline, b"\r\n"):
                        key, value = line.split(b":", 1)
                        headers[key.lower()] = value.strip()
                    accept = base64.b64encode(hashlib.sha1(headers[b"sec-websocket-key"] + GUID).digest())
                    upgrade = (b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n"
                               b"Connection: Upgrade\r\nSec-WebSocket-Accept: " + accept + b"\r\n\r\n")
                    respond(peer, incoming, upgrade)
                    stdout, stderr = client.communicate(timeout=3)
                    return client.returncode, stdout, stderr
            finally:
                if client.poll() is None:
                    client.kill()
                client.communicate()

    def read_client_frame(self, incoming):
        opcode, size = incoming.read(2)
        self.assertTrue(opcode & 0x80)
        self.assertTrue(size & 0x80)
        mask = incoming.read(4)
        payload = incoming.read(size & 0x7f)
        return opcode & 0x0f, bytes(b ^ mask[i % 4] for i, b in enumerate(payload))

    def accept_audio(self, peer, incoming, upgrade):
        peer.sendall(upgrade)
        self.assertEqual(self.read_client_frame(incoming), (2, struct.pack("<IIff", 16000, 8, -1.0, 0.5)))

    def test_probe_accepts_valid_handshake(self):
        def respond(peer, incoming, upgrade):
            peer.sendall(upgrade)
            self.assertEqual(self.read_client_frame(incoming), (8, struct.pack("!H", 1000)))

        self.assertEqual(self.exchange(respond, probe=True), (0, "", ""))

    def test_rejects_bad_handshakes(self):
        for response, error in [
            (b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n", "rejected WebSocket upgrade"),
            (b"HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: incorrect\r\n\r\n",
             "invalid Sec-WebSocket-Accept"),
        ]:
            with self.subTest(error=error):
                def respond(peer, _incoming, _upgrade):
                    peer.sendall(response)

                self.assertEqual(self.exchange(respond, probe=True), (1, "", ""))
                code, stdout, stderr = self.exchange(respond)
                self.assertEqual((code, stdout), (1, ""))
                self.assertIn(error, stderr)

    def test_reads_fragmented_transcript_with_interleaved_ping(self):
        def respond(peer, incoming, upgrade):
            self.accept_audio(peer, incoming, upgrade)
            peer.sendall(frame(1, b'{"text":"caf\xc3', final=False) + frame(9, b"ping"))
            self.assertEqual(self.read_client_frame(incoming), (10, b"ping"))
            peer.sendall(frame(0, b'\xa9"}'))
            self.assertEqual(self.read_client_frame(incoming), (1, b"Done"))

        code, stdout, stderr = self.exchange(respond)
        self.assertEqual((code, stderr), (0, ""))
        self.assertEqual(json.loads(stdout), {"text": "café"})

    def test_rejects_malformed_transcripts(self):
        for payload in [b"not JSON", b'{"error":"missing text"}', b'{"text":42}', b"null"]:
            with self.subTest(payload=payload):
                def respond(peer, incoming, upgrade):
                    self.accept_audio(peer, incoming, upgrade)
                    peer.sendall(frame(1, payload))

                code, stdout, stderr = self.exchange(respond)
                self.assertEqual((code, stdout), (1, ""))
                self.assertIn("invalid transcription response", stderr)

    def test_fails_when_server_disconnects_before_transcript(self):
        def respond(peer, incoming, upgrade):
            self.accept_audio(peer, incoming, upgrade)
            peer.sendall(frame(1, b'{"text":"truncated', final=False))
            peer.shutdown(socket.SHUT_WR)

        code, stdout, stderr = self.exchange(respond)
        self.assertEqual((code, stdout), (1, ""))
        self.assertIn("connection closed", stderr)
