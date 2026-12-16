"""Run a TLS-only TDS fixture on loopback with throwaway certificates. No SQL Server required."""
from base64 import b64encode
import json
from pathlib import Path
import socket
import ssl
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
WORKER = ROOT / ".build/app/Komo.app/Contents/Resources/SQLServer/KomoSql"


def generate(directory, name, *, wrong_name=False):
    cert = directory / (name + ".pem")
    key = directory / (name + ".key")
    config = directory / "fixture.cnf"
    san = 'DNS:fixture.invalid' if wrong_name else 'IP:127.0.0.1'
    config.write_text("[req]\ndistinguished_name=dn\nx509_extensions=ext\n[dn]\n[ext]\n"
                      f"subjectAltName={san}\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n")
    subprocess.run(["/usr/bin/openssl", "req", "-new", "-x509", "-nodes", "-days", "1",
                    "-config", config, "-newkey", "rsa:2048", "-subj", "/CN=fixture.invalid" if wrong_name else "/CN=127.0.0.1",
                    "-keyout", key, "-out", cert], check=True, capture_output=True)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.maximum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(cert, key)
    der = ssl.PEM_cert_to_DER_cert(cert.read_text())
    return context, b64encode(der).decode()


def handshake(conn, context, preview=False, fragmented=False):
    # SqlClient wraps TLS handshake records in TDS PRELOGIN frames.
    def receive():
        header = conn.recv(8, socket.MSG_WAITALL)
        if len(header) != 8:
            raise EOFError
        length = int.from_bytes(header[2:4], "big")
        assert header[0] == 18 and length > 8
        data = conn.recv(length - 8, socket.MSG_WAITALL)
        if len(data) != length - 8:
            raise EOFError
        return data

    def send(data):
        pieces = [data[:7], data[7:]] if fragmented else [data]
        for i, part in enumerate(pieces, 1):
            kind = 18 if fragmented else 4
            conn.sendall(struct.pack("!BBHHBB", kind, int(i == len(pieces)), len(part) + 8, 0, i, 0) + part)

    first = receive()
    if preview:
        assert first == bytes.fromhex("00 000b 0006 01 0011 0001 ff 100000000000 01")
    send(bytes.fromhex("00 000b 0006 01 0011 0001 ff 100000000000 01"))
    incoming, outgoing = ssl.MemoryBIO(), ssl.MemoryBIO()
    tls = context.wrap_bio(incoming, outgoing, server_side=True)
    try:
        while True:
            incoming.write(receive())
            try:
                tls.do_handshake()
            except ssl.SSLWantReadError:
                if outgoing.pending:
                    send(outgoing.read())
                continue
            if outgoing.pending:
                send(outgoing.read())
            # Observe only the TLS record type. Do not read or process application data.
            return conn.recv(1) == b"\x17"
    except (EOFError, ConnectionError, ssl.SSLError):
        return False


def check(context, pin, accepted, *, rejection=None):
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.settimeout(7)
        listener.listen(1)
        with subprocess.Popen([WORKER], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as worker:
            query = {"sql": "SELECT 1", "parameters": [], "pinned": pin is not None}
            worker.stdin.write(json.dumps(query) + "\n")
            worker.stdin.flush()
            assert worker.stdout.readline().strip() == ("connectPinned" if pin else "connect")
            target = dict(host="127.0.0.1", port=listener.getsockname()[1], database="fixture",
                          account="fixture", password="fixture", certificate=pin)
            worker.stdin.write(json.dumps(target) + "\n")
            worker.stdin.flush()
            conn, _ = listener.accept()
            with conn:
                conn.settimeout(6)
                proceeded = handshake(conn, context)
            result = json.loads(worker.stdout.readline())
            assert worker.wait(timeout=8) == 0
            assert set(result) == {"decision"}
            assert proceeded == accepted, (proceeded, result)
            if not accepted:
                expected = {"certificate_mismatch"} if pin else {"certificate_untrusted", "certificate_invalid"}
                assert result["decision"] in ({rejection} if rejection else expected), result
            print("TLS accepted" if proceeded else result["decision"])


def preview(context, expected_cert, fragmented=False):
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.settimeout(9)
        listener.listen(1)
        with subprocess.Popen([WORKER, "--certificate-preview"], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, text=True) as worker:
            worker.stdin.write(json.dumps(dict(host="127.0.0.1", port=listener.getsockname()[1])) + "\n")
            worker.stdin.flush()
            conn, _ = listener.accept()
            with conn:
                conn.settimeout(8)
                if context:
                    assert not handshake(conn, context, preview=True, fragmented=fragmented)
                else:
                    assert conn.recv(26, socket.MSG_WAITALL)[0] == 18
                    payload = bytes.fromhex("00 000b 0006 01 0011 0001 ff 100000000000 02")
                    conn.sendall(struct.pack("!BBHHBB", 4, 1, len(payload)+8, 0, 1, 0) + payload)
                    assert not conn.recv(1)
            result = json.loads(worker.stdout.readline())
            assert worker.wait(timeout=8) == 0
            if context:
                assert result["decision"] == "preview", result["decision"]
                assert set(result) == {"decision", "certificate"} and result["certificate"] == expected_cert
            else:
                assert result == {"decision": "tls_not_supported"}
            print("preview verified without login:", result["decision"])


with tempfile.TemporaryDirectory() as temp:
    context, first = generate(Path(temp), "first")
    changed, replacement = generate(Path(temp), "replacement")
    preview(context, first)
    preview(changed, replacement, fragmented=True)
    preview(None, None)
    check(context, None, False)
    check(context, first, True)
    check(changed, first, False)
    check(changed, replacement, True)
    other_name, exact = generate(Path(temp), "other-name", wrong_name=True)
    check(other_name, None, False, rejection="certificate_name_mismatch")
    check(other_name, exact, True)
    check(other_name, first, False, rejection="certificate_mismatch")
