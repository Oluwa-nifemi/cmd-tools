"""Minimal nREPL client, standing in for clj-nrepl-eval in the tests.

usage: clj_nrepl_eval.py -p PORT CODE      evaluate
       clj_nrepl_eval.py -p PORT --ops     list the server's ops (middleware)
"""
import socket
import sys


def encode(value):
    if isinstance(value, list):
        return b"l" + b"".join(map(encode, value)) + b"e"
    if isinstance(value, str):
        data = value.encode()
        return str(len(data)).encode() + b":" + data
    return b"d" + b"".join(encode(k) + encode(v) for k, v in value.items()) + b"e"


def decode(stream):
    head = stream.read(1)
    if not head:
        raise EOFError
    if head == b"i":
        digits = b""
        while (char := stream.read(1)) != b"e":
            digits += char
        return int(digits)
    if head in (b"l", b"d"):
        items = []
        while stream.peek(1)[:1] != b"e":
            items.append(decode(stream))
        stream.read(1)
        return items if head == b"l" else dict(zip(items[::2], items[1::2]))
    while not head.endswith(b":"):
        head += stream.read(1)
    return stream.read(int(head[:-1])).decode(errors="replace")


def main():
    port, code = int(sys.argv[2]), sys.argv[3]
    with socket.create_connection(("127.0.0.1", port), 10) as connection:
        connection.settimeout(60)
        stream = connection.makefile("rb")
        request = {"op": "describe"} if code == "--ops" else {"op": "eval", "code": code}
        connection.sendall(encode(request))
        failed = False
        while True:
            reply = decode(stream)
            for key in ("out", "value"):
                if key in reply:
                    print(reply[key])
            if "ops" in reply:
                print("\n".join(sorted(reply["ops"])))
            status = reply.get("status", [])
            failed = failed or "eval-error" in status
            if "done" in status:
                break
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
