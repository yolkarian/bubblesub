#!/usr/bin/env python3
"""Injects pointer and key events into a headless Wayland compositor.

A compositor without input hardware gives its seat no pointer and no keyboard,
so a Wayland client never receives an event. wayvnc creates a virtual pointer
and keyboard (wlr-virtual-pointer, virtual-keyboard) for a connected VNC
client and turns the client's events into input; this is the smallest such
client: an RFB 3.8 handshake, then pointer and key messages.

Commands arrive one per line on a FIFO, which the caller keeps open:

    move X Y        place the pointer
    click B         press and release button B (1 left, 2 middle, 3 right)
    key NAME        press and release a key (Escape, Return, Tab, ... or a character)
    quit

Every command is acknowledged with "ok <command>" on stdout.
"""

import os
import socket
import struct
import sys
import threading
import time

KEYSYMS = {
    "Escape": 0xFF1B, "Return": 0xFF0D, "Tab": 0xFF09, "BackSpace": 0xFF08,
    "Delete": 0xFFFF, "Shift": 0xFFE1, "Ctrl": 0xFFE3, "Alt": 0xFFE9,
}


def read_exactly(sock, count):
    data = b""
    while len(data) < count:
        chunk = sock.recv(count - len(data))
        if not chunk:
            raise ConnectionError("the server closed the connection")
        data += chunk
    return data


def connect(host, port):
    """RFB 3.8 handshake with the "None" security type; returns the socket.

    wayvnc is started just before this and needs a moment to listen, so the
    connection is retried for up to 20 seconds.
    """
    deadline = time.monotonic() + 20
    while True:
        try:
            sock = socket.create_connection((host, port), timeout=10)
            break
        except ConnectionRefusedError:
            if time.monotonic() > deadline:
                raise
            time.sleep(0.5)
    read_exactly(sock, 12)  # the server's "RFB 003.008\n"
    sock.sendall(b"RFB 003.008\n")
    kinds = read_exactly(sock, read_exactly(sock, 1)[0])
    if 1 not in kinds:
        raise ConnectionError("the server offers no 'None' security type: %r" % list(kinds))
    sock.sendall(bytes([1]))
    if struct.unpack(">I", read_exactly(sock, 4))[0] != 0:
        raise ConnectionError("the security handshake failed")
    sock.sendall(bytes([1]))  # ClientInit: share the desktop
    read_exactly(sock, 4 + 16)  # framebuffer size and pixel format
    read_exactly(sock, struct.unpack(">I", read_exactly(sock, 4))[0])  # desktop name
    sock.settimeout(None)
    sock.sendall(struct.pack(">BxHi", 2, 1, 0))  # SetEncodings: Raw; no frame is ever requested
    # The server may still send messages (bell, clipboard); keep the pipe empty.
    threading.Thread(target=lambda: [sock.recv(65536) for _ in iter(int, 1)], daemon=True).start()
    return sock


def main():
    fifo = sys.argv[1]
    host = sys.argv[2] if len(sys.argv) > 2 else "127.0.0.1"
    port = int(sys.argv[3]) if len(sys.argv) > 3 else 5900
    sock = connect(host, port)
    print("connected", flush=True)

    position = [0, 0]

    def pointer(mask):
        sock.sendall(struct.pack(">BBHH", 5, mask, position[0], position[1]))

    def key(sym, down):
        sock.sendall(struct.pack(">BBxxI", 4, 1 if down else 0, sym))

    while True:
        with open(fifo) as pipe:  # EOF when the writer closes: reopen
            for line in pipe:
                words = line.split()
                if not words:
                    continue
                command, args = words[0], words[1:]
                if command == "move":
                    position[:] = [int(args[0]), int(args[1])]
                    pointer(0)
                elif command == "click":
                    mask = 1 << (int(args[0]) - 1)
                    pointer(mask)
                    time.sleep(0.12)
                    pointer(0)
                elif command == "key":
                    sym = KEYSYMS.get(args[0]) or ord(args[0])
                    key(sym, True)
                    time.sleep(0.05)
                    key(sym, False)
                elif command == "quit":
                    return
                else:
                    print("unknown command: " + line.strip(), flush=True)
                    continue
                print("ok " + line.strip(), flush=True)


if __name__ == "__main__":
    main()
