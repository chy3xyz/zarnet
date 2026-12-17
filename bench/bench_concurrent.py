#!/usr/bin/env python3
"""Multi-client pipelined throughput benchmark for a running Zarnet instance.

Each client uses its own key and pipeline, so the workload exercises striped
shard locks, multiple connection threads and the per-connection Sender writer
threads concurrently. Wall time is measured from a shared start barrier to the
last client finishing, so reported ops/sec is aggregate throughput.
"""
import socket
import sys
import threading
import time

VALUE = b"x" * 64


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


def run_phase(port, clients, ops_per_client, pipeline, mode):
    is_get = mode == "GET"
    barrier = threading.Barrier(clients + 1)
    durations = [0.0] * clients
    errors = []

    def worker(index):
        try:
            key = ("bench:c%d:key" % index).encode()
            if is_get:
                one = encode([b"GET", key])
            else:
                one = encode([b"SET", key, VALUE])
            s = socket.create_connection(("127.0.0.1", port))
            f = s.makefile("rb")
            # Warm up the connection and make sure the key exists for GET.
            s.sendall(encode([b"SET", key, VALUE]))
            read_line(f)
            barrier.wait()
            start = time.perf_counter()
            done = 0
            while done < ops_per_client:
                n = min(pipeline, ops_per_client - done)
                s.sendall(one * n)
                if is_get:
                    for _ in range(n):
                        hdr = read_line(f)
                        ln = int(hdr[1:].strip())
                        f.read(ln + 2)
                else:
                    for _ in range(n):
                        read_line(f)
                done += n
            durations[index] = time.perf_counter() - start
            s.close()
        except Exception as exc:  # noqa: BLE001 - surface worker failure to main
            errors.append(exc)
            try:
                barrier.abort()
            except Exception:
                pass

    threads = [threading.Thread(target=worker, args=(i,)) for i in range(clients)]
    for t in threads:
        t.start()
    try:
        barrier.wait()
    except threading.BrokenBarrierError:
        pass
    for t in threads:
        t.join()
    if errors:
        raise errors[0]
    wall = max(durations)
    total = clients * ops_per_client
    return total, wall, total / wall


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 6379
    per_client = int(sys.argv[2]) if len(sys.argv) > 2 else 20000
    pipeline = int(sys.argv[3]) if len(sys.argv) > 3 else 100
    if len(sys.argv) > 4:
        client_counts = [int(x) for x in sys.argv[4].split(",")]
    else:
        client_counts = [1, 8, 32]
    print("clients=%s per_client=%d pipeline=%d" % (",".join(map(str, client_counts)), per_client, pipeline))
    for n in client_counts:
        set_total, set_wall, set_ops = run_phase(port, n, per_client, pipeline, "SET")
        get_total, get_wall, get_ops = run_phase(port, n, per_client, pipeline, "GET")
        print(
            "clients=%-2d SET %d ops in %.3fs = %.0f ops/sec | GET %d ops in %.3fs = %.0f ops/sec"
            % (n, set_total, set_wall, set_ops, get_total, get_wall, get_ops)
        )


if __name__ == "__main__":
    main()
