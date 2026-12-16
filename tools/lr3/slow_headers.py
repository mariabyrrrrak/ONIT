"""One incomplete loopback request; measure peer close rather than sleep runtime."""
import socket
import time

with socket.create_connection(('127.0.0.1', 80), timeout=3) as sock:
    sock.settimeout(8)
    start = time.monotonic()
    sock.sendall(b'GET / HTTP/1.1\r\nHost: localhost\r\n')
    data = b''
    closed = False
    try:
        while True:
            chunk = sock.recv(4096)
            if not chunk:
                closed = True
                break
            data += chunk
    except ConnectionResetError:
        closed = True
    except socket.timeout:
        pass
    elapsed = time.monotonic() - start
    within = closed and 3.5 <= elapsed <= 7
    print(f'elapsed={elapsed:.3f}s closed={closed} within_timeout={within} response={data[:100]!r}')
    raise SystemExit(0 if within else 1)
