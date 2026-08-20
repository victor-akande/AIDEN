#!/usr/bin/env python3
"""Wait until RDP really answers. Usage: rdp_wait.py SECONDS NAME=HOST:PORT...

An open port is not enough: Windows must reply to an RDP connection request.
Exits 1 if any seat is still not answering when the time runs out.
"""
import socket
import sys
import threading
import time

REQUEST = bytes([3, 0, 0, 19, 14, 0xE0, 0, 0, 0, 0, 0, 1, 0, 8, 0, 3, 0, 0, 0])


def answers(host, port):
    try:
        with socket.create_connection((host, port), timeout=3) as s:
            s.settimeout(4)
            s.sendall(REQUEST)
            reply = s.recv(19)
            return len(reply) > 5 and reply[0] == 3 and reply[5] == 0xD0
    except OSError:
        return False


def main():
    limit = float(sys.argv[1])
    start = time.monotonic()
    late = []
    lock = threading.Lock()

    def watch(name, host, port):
        while True:
            if answers(host, port):
                with lock:
                    print(f"    {name}  ready after {time.monotonic() - start:.0f}s", flush=True)
                return
            if time.monotonic() - start >= limit:
                with lock:
                    late.append(name)
                    print(f"    {name}  NOT ANSWERING", flush=True)
                return
            time.sleep(1)

    threads = []
    for arg in sys.argv[2:]:
        name, address = arg.split("=", 1)
        host, port = address.rsplit(":", 1)
        threads.append(threading.Thread(target=watch, args=(name, host, int(port))))
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    return 1 if late else 0


sys.exit(main())
