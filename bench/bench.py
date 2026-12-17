#!/usr/bin/env python3
"""Tiny pipelined throughput benchmark for a running Zarnet instance."""
import socket, sys, time

def encode(args):
    parts = [b"*%d\r\n" % len(args)]
    for a in args:
        a = a.encode() if isinstance(a, str) else a
        parts.append(b"$%d\r\n%s\r\n" % (len(a), a))
    return b"".join(parts)

def read_line(f):
    line = f.readline()
    if not line:
        raise ConnectionError("closed")
    return line

def bench(port, total=100000, pipeline=100, value=b"x" * 64):
    s = socket.create_connection(("127.0.0.1", port))
    f = s.makefile("rb")
    # Warm up
    s.sendall(encode(["SET", "bench:key", value]))
    read_line(f)
    # Pre-encode one pipelined operation so client-side Python work does not
    # bottleneck the measured server throughput.
    set_one = encode(["SET", "bench:key", value])
    get_one = encode(["GET", "bench:key"])
    start = time.perf_counter()
    done = 0
    while done < total:
        n = min(pipeline, total - done)
        s.sendall(set_one * n)
        for _ in range(n):
            read_line(f)
        done += n
    set_secs = time.perf_counter() - start

    start = time.perf_counter()
    done = 0
    while done < total:
        n = min(pipeline, total - done)
        s.sendall(get_one * n)
        for _ in range(n):
            hdr = read_line(f)
            ln = int(hdr[1:].strip())
            f.read(ln + 2)
        done += n
    get_secs = time.perf_counter() - start
    s.close()
    print("SET: %d ops in %.3fs = %.0f ops/sec (pipeline=%d)" % (total, set_secs, total / set_secs, pipeline))
    print("GET: %d ops in %.3fs = %.0f ops/sec (pipeline=%d)" % (total, get_secs, total / get_secs, pipeline))

if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 6379
    total = int(sys.argv[2]) if len(sys.argv) > 2 else 100000
    bench(port, total)
