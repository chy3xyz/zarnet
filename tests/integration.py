#!/usr/bin/env python3
"""End-to-end integration tests for Zarnet using only the Python stdlib.

The script starts a freshly built zig-out/bin/zarnet server on an ephemeral
port, drives it over raw RESP2/RESP3 sockets, and also exercises AOF restart
and authentication.
"""
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.path.join(ROOT, "zig-out", "bin", "zarnet")


class RespError(Exception):
    pass


class Client:
    def __init__(self, port, timeout=5.0):
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=timeout)
        self.f = self.sock.makefile("rb")

    def close(self):
        try:
            self.f.close()
        finally:
            self.sock.close()

    @staticmethod
    def encode(args):
        out = [b"*%d\r\n" % len(args)]
        for a in args:
            if isinstance(a, str):
                a = a.encode()
            elif isinstance(a, int):
                a = str(a).encode()
            out.append(b"$%d\r\n" % len(a))
            out.append(a)
            out.append(b"\r\n")
        return b"".join(out)

    def send_raw(self, data):
        if isinstance(data, str):
            data = data.encode()
        self.sock.sendall(data)

    def send(self, *args):
        self.sock.sendall(self.encode(args))

    def read_line(self):
        line = self.f.readline()
        if not line:
            raise ConnectionError("connection closed")
        if not line.endswith(b"\r\n"):
            raise ValueError("bad line: %r" % line)
        return line[:-2]

    def read_reply(self, raise_error=True):
        line = self.read_line()
        t = line[:1]
        rest = line[1:]
        if t == b"+":
            return rest.decode("utf-8", "replace")
        if t == b"-":
            err = RespError(rest.decode("utf-8", "replace"))
            if raise_error:
                raise err
            return err
        if t == b":":
            return int(rest)
        if t == b"$":
            n = int(rest)
            if n == -1:
                return None
            data = self.f.read(n)
            crlf = self.f.read(2)
            if len(data) != n or crlf != b"\r\n":
                raise ValueError("bad bulk")
            return data
        if t == b"*":
            n = int(rest)
            if n == -1:
                return None
            return [self.read_reply(False) for _ in range(n)]
        if t == b"%":
            n = int(rest)
            d = {}
            for _ in range(n):
                k = self.read_reply(False)
                v = self.read_reply(False)
                d[k if not isinstance(k, bytes) else k.decode()] = v
            return d
        if t == b"_":
            return None
        if t == b",":
            return float(rest)
        raise ValueError("unknown reply type: %r" % line)

    def cmd(self, *args):
        self.send(*args)
        return self.read_reply()


def wait_port(port, timeout=10.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            s = socket.create_connection(("127.0.0.1", port), timeout=0.2)
            s.close()
            return True
        except OSError:
            time.sleep(0.05)
    return False


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


class ServerProc:
    def __init__(self, workdir, extra=None):
        self.port = free_port()
        cmd = [BIN, "--port", str(self.port), "--bind", "127.0.0.1", "--dir", workdir]
        if extra:
            cmd += extra
        self.proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        if not wait_port(self.port):
            err = self.proc.stderr.read().decode(errors="replace") if self.proc.stderr else ""
            raise RuntimeError("server did not start: " + err)

    def stop(self):
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()
        if self.proc.stderr:
            self.proc.stderr.close()


FAILURES = []
PASSED = 0


def run_test(name, fn):
    global PASSED
    try:
        fn()
        PASSED += 1
        print("ok   -", name)
    except Exception as e:
        FAILURES.append((name, e))
        print("FAIL -", name, ":", repr(e))


def eq(actual, expected, msg=""):
    if actual != expected:
        raise AssertionError("%r != %r %s" % (actual, expected, msg))


def expect_err(fn, contains=None):
    try:
        fn()
    except RespError as e:
        if contains and contains.lower() not in str(e).lower():
            raise AssertionError("error %r does not contain %r" % (str(e), contains))
        return str(e)
    raise AssertionError("expected RespError")


def sc(c, *args):
    return c.cmd(*args)


def b(x):
    return x if isinstance(x, bytes) else str(x).encode()


def s(x):
    if isinstance(x, bytes):
        return x.decode()
    return x


# ---------------------------------------------------------------------------
# Test groups
# ---------------------------------------------------------------------------

def test_basic_connection(port):
    c = Client(port)
    eq(c.cmd("PING"), "PONG")
    eq(c.cmd("PING", "hello"), b"hello")
    eq(c.cmd("ECHO", "abc"), b"abc")
    eq(c.cmd("QUIT"), "OK")
    c.close()
    # Inline commands and binary safety.
    c = Client(port)
    c.send_raw("PING\r\n")
    eq(c.read_reply(), "PONG")
    c.send_raw('SET inline-key "hello world"\r\n')
    eq(c.read_reply(), "OK")
    eq(c.cmd("GET", "inline-key"), b"hello world")
    binval = b"\x00\x01\r\n\xff binary"
    eq(c.cmd("SET", "bin", binval), "OK")
    eq(c.cmd("GET", "bin"), binval)
    # Pipelining.
    c.send_raw(Client.encode(["SET", "pipe", "1"]) + Client.encode(["INCR", "pipe"]) + Client.encode(["GET", "pipe"]))
    eq(c.read_reply(), "OK")
    eq(c.read_reply(), 2)
    eq(c.read_reply(), b"2")
    eq(c.cmd("DEL", "inline-key", "bin", "pipe"), 3)
    c.close()


def test_protocol_framing(port):
    c = Client(port)
    eq(c.cmd("FLUSHALL"), "OK")

    # Fragmented multibulk request: split header, bulk header and payload across writes.
    payload = Client.encode(["SET", "frag", "split-value"])
    c.send_raw(payload[:1])
    time.sleep(0.02)
    c.send_raw(payload[1:9])
    time.sleep(0.02)
    c.send_raw(payload[9:])
    eq(c.read_reply(), "OK")
    eq(c.cmd("GET", "frag"), b"split-value")

    # Pipelined second command split across two sends.
    cmd1 = Client.encode(["SET", "p1", "a"])
    cmd2 = Client.encode(["GET", "p1"])
    c.send_raw(cmd1 + cmd2[:5])
    eq(c.read_reply(), "OK")
    time.sleep(0.02)
    c.send_raw(cmd2[5:])
    eq(c.read_reply(), b"a")

    # Inline commands with blank/whitespace-only lines in front.
    c.send_raw(b"\r\n\n   \nPING\r\n")
    eq(c.read_reply(), "PONG")
    c.send_raw(b'SET inline2 "a b"\r\n')
    eq(c.read_reply(), "OK")
    eq(c.cmd("GET", "inline2"), b"a b")

    # Empty arrays are consumed without producing a reply.
    c.send_raw(b"*0\r\n*-1\r\n" + Client.encode(["PING"]))
    eq(c.read_reply(), "PONG")

    # Blank-line flood is discarded incrementally (more bytes than the initial buffer).
    c.send_raw(b"\r\n" * 40000 + Client.encode(["PING"]))
    eq(c.read_reply(), "PONG")

    # Large bulk value forces receive-buffer growth past the pool max class.
    big = (b"0123456789abcdef" * (100 * 1024))  # 1.6 MiB
    eq(c.cmd("SET", "big", big), "OK")
    eq(c.cmd("STRLEN", "big"), len(big))
    eq(c.cmd("GET", "big"), big)
    eq(c.cmd("DEL", "big"), 1)
    # Buffer shrinks back after the large request and keeps serving.
    eq(c.cmd("PING"), "PONG")

    # Malformed protocol: error reply followed by connection close.
    bad = Client(port)
    bad.send_raw(b"*2\r\n$3\r\nGET\r\n:1\r\n")
    err = bad.read_reply(raise_error=False)
    eq(isinstance(err, RespError), True)
    assert "Protocol error" in str(err), err
    try:
        bad.read_reply()
        raise AssertionError("expected connection close after protocol error")
    except (ConnectionError, OSError):
        pass
    bad.close()

    # Oversized bulk declaration is rejected immediately.
    bad2 = Client(port)
    bad2.send_raw(b"*1\r\n$536870913\r\n")
    err2 = bad2.read_reply(raise_error=False)
    eq(isinstance(err2, RespError), True)
    assert "Protocol error" in str(err2), err2
    bad2.close()
    c.close()


def test_strings(port):
    c = Client(port)
    eq(c.cmd("FLUSHALL"), "OK")
    eq(c.cmd("GET", "missing"), None)
    eq(c.cmd("SET", "k", "v"), "OK")
    eq(c.cmd("GET", "k"), b"v")
    eq(c.cmd("SET", "k", "v2", "NX"), None)
    eq(c.cmd("SET", "k", "v2", "NX", "GET"), b"v")
    eq(c.cmd("SET", "k", "v2", "XX"), "OK")
    eq(c.cmd("SET", "k", "v3", "XX", "GET"), b"v2")
    eq(c.cmd("GET", "k"), b"v3")
    eq(c.cmd("SET", "k", "v4"), "OK")
    eq(c.cmd("SET", "k", "v5", "GET"), b"v4")
    eq(c.cmd("GET", "k"), b"v5")
    eq(c.cmd("SETNX", "k", "x"), 0)
    eq(c.cmd("SETNX", "new", "x"), 1)
    eq(c.cmd("GET", "new"), b"x")
    eq(c.cmd("GETSET", "new", "y"), b"x")
    eq(c.cmd("GET", "new"), b"y")
    eq(c.cmd("GETDEL", "k"), b"v5")
    eq(c.cmd("GET", "k"), None)
    eq(c.cmd("GETDEL", "k"), None)
    # SET options errors
    expect_err(lambda: c.cmd("SET", "k", "v", "NX", "XX"), "syntax")
    expect_err(lambda: c.cmd("SET", "k", "v", "EX", "0"), "invalid expire")
    expect_err(lambda: c.cmd("SET", "k", "v", "BOGUS"), "syntax")
    # TTL via SET EX / PX / KEEPTTL
    eq(c.cmd("SET", "e", "v", "EX", "100"), "OK")
    ttl = c.cmd("TTL", "e")
    assert 98 <= ttl <= 100, ttl
    eq(c.cmd("SET", "e", "v2", "KEEPTTL"), "OK")
    ttl2 = c.cmd("TTL", "e")
    assert 95 <= ttl2 <= 100, ttl2
    # SET KEEPTTL overwrites non-string values through GarnetApi overwrite/keyInfo.
    eq(c.cmd("RPUSH", "keep:list", "a"), 1)
    eq(c.cmd("EXPIRE", "keep:list", "100"), 1)
    eq(c.cmd("SET", "keep:list", "str", "KEEPTTL"), "OK")
    eq(c.cmd("GET", "keep:list"), b"str")
    assert 90 <= c.cmd("TTL", "keep:list") <= 100
    # SET over a non-string with GET returns WRONGTYPE without overwriting.
    eq(c.cmd("RPUSH", "get:list", "a"), 1)
    expect_err(lambda: c.cmd("SET", "get:list", "v", "GET"), "WRONGTYPE")
    eq(c.cmd("LRANGE", "get:list", "0", "-1"), [b"a"])
    eq(c.cmd("SETEX", "e2", "50", "v"), "OK")
    assert 48 <= c.cmd("TTL", "e2") <= 50
    eq(c.cmd("PSETEX", "e3", "50000", "v"), "OK")
    assert 48000 <= c.cmd("PTTL", "e3") <= 50000
    expect_err(lambda: c.cmd("SETEX", "e4", "0", "v"), "invalid expire")
    # GETEX
    eq(c.cmd("GETEX", "e", "PX", "70000"), b"v2")
    assert 68000 <= c.cmd("PTTL", "e") <= 70000
    eq(c.cmd("GETEX", "e", "PERSIST"), b"v2")
    eq(c.cmd("TTL", "e"), -1)
    eq(c.cmd("GETEX", "e"), b"v2")
    eq(c.cmd("GETEX", "getex:missing"), None)
    eq(c.cmd("GETEX", "getex:missing", "EX", "30"), None)
    eq(c.cmd("EXISTS", "getex:missing"), 0)
    # APPEND / STRLEN / GETRANGE / SETRANGE
    eq(c.cmd("APPEND", "app", "Hello"), 5)
    eq(c.cmd("APPEND", "app", " World"), 11)
    eq(c.cmd("GET", "app"), b"Hello World")
    eq(c.cmd("STRLEN", "app"), 11)
    eq(c.cmd("STRLEN", "nope"), 0)
    eq(c.cmd("GETRANGE", "app", "0", "4"), b"Hello")
    eq(c.cmd("GETRANGE", "app", "-5", "-1"), b"World")
    eq(c.cmd("GETRANGE", "app", "5", "1"), b"")
    eq(c.cmd("SETRANGE", "app", "6", "Zarnet"), 12)
    eq(c.cmd("GET", "app"), b"Hello Zarnet")
    eq(c.cmd("SETRANGE", "pad", "5", "x"), 6)
    eq(c.cmd("GET", "pad"), b"\x00\x00\x00\x00\x00x")
    eq(c.cmd("SETRANGE", "app", "0", ""), 12)
    eq(c.cmd("SETRANGE", "nokey", "0", ""), 0)
    eq(c.cmd("EXISTS", "nokey"), 0)
    # APPEND/SETRANGE preserve an existing TTL.
    eq(c.cmd("SET", "app:ttl", "ab", "EX", "100"), "OK")
    eq(c.cmd("APPEND", "app:ttl", "cd"), 4)
    eq(c.cmd("SETRANGE", "app:ttl", "1", "ZZ"), 4)
    eq(c.cmd("GET", "app:ttl"), b"aZZd")
    assert 90 <= c.cmd("TTL", "app:ttl") <= 100
    # MSET / MGET / MSETNX
    eq(c.cmd("MSET", "a", "1", "b", "2"), "OK")
    eq(c.cmd("MGET", "a", "b", "nope"), [b"1", b"2", None])
    eq(c.cmd("MSETNX", "a", "x", "c", "3"), 0)
    eq(c.cmd("EXISTS", "c"), 0)
    eq(c.cmd("MSETNX", "c", "3", "d", "4"), 1)
    eq(c.cmd("GET", "c"), b"3")
    expect_err(lambda: c.cmd("MSET", "x"), "wrong number")
    # Counters
    eq(c.cmd("INCR", "n"), 1)
    eq(c.cmd("INCRBY", "n", "9"), 10)
    eq(c.cmd("DECR", "n"), 9)
    eq(c.cmd("DECRBY", "n", "4"), 5)
    eq(c.cmd("SET", "notnum", "abc"), "OK")
    expect_err(lambda: c.cmd("INCR", "notnum"), "not an integer")
    eq(c.cmd("SET", "notnum", "1_0"), "OK")
    expect_err(lambda: c.cmd("INCR", "notnum"), "not an integer")
    eq(c.cmd("SET", "big", str(2**63 - 1)), "OK")
    expect_err(lambda: c.cmd("INCR", "big"), "overflow")
    eq(c.cmd("INCRBYFLOAT", "f", "0.1"), b"0.1")
    eq(c.cmd("INCRBYFLOAT", "f", "0.2"), b"0.3")
    eq(c.cmd("INCRBYFLOAT", "f", "-0.3"), b"0")
    expect_err(lambda: c.cmd("INCRBYFLOAT", "f", "inf"), "NaN")
    eq(c.cmd("SET", "f:ttl", "1.5", "EX", "100"), "OK")
    eq(c.cmd("INCRBYFLOAT", "f:ttl", "0.5"), b"2")
    assert 90 <= c.cmd("TTL", "f:ttl") <= 100
    eq(c.cmd("SET", "notfloat", "abc"), "OK")
    expect_err(lambda: c.cmd("INCRBYFLOAT", "notfloat", "1.5"), "not a valid float")
    # Bits
    eq(c.cmd("SETBIT", "bits", "7", "1"), 0)
    eq(c.cmd("GETBIT", "bits", "7"), 1)
    eq(c.cmd("GETBIT", "bits", "0"), 0)
    eq(c.cmd("SETBIT", "bits", "7", "0"), 1)
    eq(c.cmd("SETBIT", "bits", "0", "1"), 0)
    eq(c.cmd("SETBIT", "bits", "1", "1"), 0)
    eq(c.cmd("BITCOUNT", "bits"), 2)
    eq(c.cmd("SET", "bytes", "foobar"), "OK")
    eq(c.cmd("BITCOUNT", "bytes"), 26)
    eq(c.cmd("BITCOUNT", "bytes", "0", "0"), 4)
    eq(c.cmd("BITCOUNT", "bytes", "1", "1"), 6)
    expect_err(lambda: c.cmd("SETBIT", "bits", "1", "2"), "bit is not")
    eq(c.cmd("SET", "bit:ttl", "a", "EX", "100"), "OK")
    eq(c.cmd("SETBIT", "bit:ttl", "0", "1"), 0)
    eq(c.cmd("GETBIT", "bit:ttl", "0"), 1)
    assert 90 <= c.cmd("TTL", "bit:ttl") <= 100
    # Wrong type
    eq(c.cmd("LPUSH", "mylist", "x"), 1)
    expect_err(lambda: c.cmd("GET", "mylist"), "WRONGTYPE")
    expect_err(lambda: c.cmd("INCR", "mylist"), "WRONGTYPE")
    expect_err(lambda: c.cmd("APPEND", "mylist", "x"), "WRONGTYPE")
    expect_err(lambda: c.cmd("SETRANGE", "mylist", "0", "x"), "WRONGTYPE")
    expect_err(lambda: c.cmd("SETBIT", "mylist", "0", "1"), "WRONGTYPE")
    expect_err(lambda: c.cmd("BITCOUNT", "mylist"), "WRONGTYPE")
    expect_err(lambda: c.cmd("INCRBYFLOAT", "mylist", "1.5"), "WRONGTYPE")
    c.close()


def test_expiry(port):
    c = Client(port)
    eq(c.cmd("FLUSHDB"), "OK")
    eq(c.cmd("EXPIRE", "nope", "10"), 0)
    eq(c.cmd("TTL", "nope"), -2)
    eq(c.cmd("SET", "x", "1"), "OK")
    eq(c.cmd("TTL", "x"), -1)
    eq(c.cmd("EXPIRE", "x", "100"), 1)
    assert 98 <= c.cmd("TTL", "x") <= 100
    assert 98000 <= c.cmd("PTTL", "x") <= 100000
    t = int(time.time())
    exp = c.cmd("EXPIRETIME", "x")
    assert abs(exp - (t + 100)) <= 2, (exp, t)
    eq(c.cmd("PERSIST", "x"), 1)
    eq(c.cmd("PERSIST", "x"), 0)
    eq(c.cmd("TTL", "x"), -1)
    # NX/XX/GT/LT
    eq(c.cmd("EXPIRE", "x", "100", "XX"), 0)
    eq(c.cmd("EXPIRE", "x", "100", "NX"), 1)
    eq(c.cmd("EXPIRE", "x", "50", "GT"), 0)
    eq(c.cmd("EXPIRE", "x", "200", "GT"), 1)
    eq(c.cmd("EXPIRE", "x", "50", "LT"), 1)
    expect_err(lambda: c.cmd("EXPIRE", "x", "10", "NX", "XX"), "not compatible")
    # A key with no expiry counts as +infinity for GT/LT.
    eq(c.cmd("SET", "noexp", "1"), "OK")
    eq(c.cmd("EXPIRE", "noexp", "100", "GT"), 0)
    eq(c.cmd("EXPIRE", "noexp", "100", "LT"), 1)
    assert 98 <= c.cmd("TTL", "noexp") <= 100
    # PERSIST/TTL work on non-string keys via keyInfo.
    eq(c.cmd("RPUSH", "persist:list", "a", "b"), 2)
    eq(c.cmd("EXPIRE", "persist:list", "100"), 1)
    eq(c.cmd("PERSIST", "persist:list"), 1)
    eq(c.cmd("TTL", "persist:list"), -1)
    eq(c.cmd("PERSIST", "persist:list"), 0)
    # Actual expiry
    eq(c.cmd("PEXPIRE", "x", "80"), 1)
    time.sleep(0.15)
    eq(c.cmd("GET", "x"), None)
    eq(c.cmd("TTL", "x"), -2)
    eq(c.cmd("EXISTS", "x"), 0)
    # Past absolute expiration deletes immediately
    eq(c.cmd("SET", "y", "1"), "OK")
    eq(c.cmd("EXPIREAT", "y", "1"), 1)
    eq(c.cmd("EXISTS", "y"), 0)
    eq(c.cmd("SET", "z", "1"), "OK")
    eq(c.cmd("PEXPIREAT", "z", str(int(time.time() * 1000) + 60000)), 1)
    assert c.cmd("PTTL", "z") > 0
    eq(c.cmd("PEXPIRETIME", "z") > int(time.time() * 1000), True)
    # SET with EXAT
    eq(c.cmd("SET", "w", "1", "EXAT", str(int(time.time()) + 120)), "OK")
    assert 115 <= c.cmd("TTL", "w") <= 120
    c.close()


def test_key_commands(port):
    c = Client(port)
    eq(c.cmd("FLUSHDB"), "OK")
    eq(c.cmd("SET", "k1", "v1"), "OK")
    eq(c.cmd("SET", "k2", "v2"), "OK")
    eq(c.cmd("EXISTS", "k1", "k2", "nope", "k1"), 3)
    eq(c.cmd("TOUCH", "k1", "nope"), 1)
    eq(c.cmd("TYPE", "k1"), "string")
    eq(c.cmd("TYPE", "nope"), "none")
    eq(sorted(c.cmd("KEYS", "*")), [b"k1", b"k2"])
    eq(sorted(c.cmd("KEYS", "k?")), [b"k1", b"k2"])
    eq(c.cmd("KEYS", "z*"), [])
    eq(c.cmd("RENAME", "k1", "k3"), "OK")
    eq(c.cmd("GET", "k3"), b"v1")
    eq(c.cmd("EXISTS", "k1"), 0)
    expect_err(lambda: c.cmd("RENAME", "missing", "x"), "no such key")
    expect_err(lambda: c.cmd("RENAMENX", "missing", "x"), "no such key")
    eq(c.cmd("RENAME", "k2", "k2"), "OK")
    eq(c.cmd("RENAMENX", "k2", "k2"), 0)
    eq(c.cmd("RENAMENX", "k3", "k2"), 0)
    eq(c.cmd("RENAMENX", "k3", "k4"), 1)
    eq(c.cmd("GET", "k4"), b"v1")
    eq(c.cmd("COPY", "missing", "k9"), 0)
    eq(c.cmd("EXISTS", "k9"), 0)
    eq(c.cmd("COPY", "k4", "k5"), 1)
    eq(c.cmd("GET", "k5"), b"v1")
    eq(c.cmd("COPY", "k4", "k5"), 0)
    eq(c.cmd("COPY", "k4", "k5", "REPLACE"), 1)
    eq(c.cmd("COPY", "k4", "k5", "REPLACE", "DB", "1"), 1)
    eq(c.cmd("SET", "cp:ttl", "v", "EX", "100"), "OK")
    eq(c.cmd("COPY", "cp:ttl", "cp:ttl2"), 1)
    assert 90 <= c.cmd("TTL", "cp:ttl2") <= 100
    eq(c.cmd("SELECT", "1"), "OK")
    eq(c.cmd("GET", "k5"), b"v1")
    eq(c.cmd("SELECT", "0"), "OK")
    eq(c.cmd("MOVE", "k5", "2"), 1)
    eq(c.cmd("EXISTS", "k5"), 0)
    eq(c.cmd("SELECT", "2"), "OK")
    eq(c.cmd("GET", "k5"), b"v1")
    eq(c.cmd("DBSIZE"), 1)
    eq(c.cmd("SELECT", "0"), "OK")
    expect_err(lambda: c.cmd("MOVE", "k4", "99"), "out of range")
    expect_err(lambda: c.cmd("SELECT", "999"), "out of range")
    # COPY of compound types preserves TTL
    eq(c.cmd("RPUSH", "L", "a", "b"), 2)
    eq(c.cmd("EXPIRE", "L", "100"), 1)
    eq(c.cmd("COPY", "L", "L2"), 1)
    eq(c.cmd("LRANGE", "L2", "0", "-1"), [b"a", b"b"])
    assert 90 <= c.cmd("TTL", "L2") <= 100
    # MOVE of compound types preserves TTL
    eq(c.cmd("RPUSH", "mvL", "a", "b"), 2)
    eq(c.cmd("EXPIRE", "mvL", "100"), 1)
    eq(c.cmd("MOVE", "mvL", "1"), 1)
    eq(c.cmd("EXISTS", "mvL"), 0)
    eq(c.cmd("SELECT", "1"), "OK")
    eq(c.cmd("LRANGE", "mvL", "0", "-1"), [b"a", b"b"])
    assert 90 <= c.cmd("TTL", "mvL") <= 100
    eq(c.cmd("SELECT", "0"), "OK")
    # SCAN iteration
    eq(c.cmd("FLUSHDB"), "OK")
    names = ["scan:%03d" % i for i in range(25)]
    for n in names:
        c.cmd("SET", n, "1")
    eq(c.cmd("LPUSH", "otherlist", "y"), 1)
    eq(c.cmd("LPUSH", "scanlist", "x"), 1)
    seen = []
    cur = b"0"
    while True:
        res = c.cmd("SCAN", cur, "MATCH", "scan:*", "COUNT", "7")
        cur = res[0]
        seen.extend(s(x) for x in res[1])
        if s(cur) == "0":
            break
    eq(sorted(seen), sorted(names))
    res = c.cmd("SCAN", "0", "TYPE", "list")
    eq(sorted(s(x) for x in res[1]), ["otherlist", "scanlist"])
    rk = c.cmd("RANDOMKEY")
    assert rk in [b"otherlist", b"scanlist"] or s(rk).startswith("scan:")
    # DEL / UNLINK
    eq(c.cmd("DEL", "otherlist", "scanlist", "nope"), 2)
    eq(c.cmd("UNLINK", "scan:000"), 1)
    eq(c.cmd("FLUSHALL"), "OK")
    eq(c.cmd("DBSIZE"), 0)
    eq(c.cmd("RANDOMKEY"), None)
    c.close()


def test_lists(port):
    c = Client(port)
    eq(c.cmd("FLUSHDB"), "OK")
    eq(c.cmd("LPUSH", "l", "a", "b", "c"), 3)
    eq(c.cmd("LRANGE", "l", "0", "-1"), [b"c", b"b", b"a"])
    eq(c.cmd("RPUSH", "l", "d", "e"), 5)
    eq(c.cmd("LRANGE", "l", "0", "-1"), [b"c", b"b", b"a", b"d", b"e"])
    eq(c.cmd("LLEN", "l"), 5)
    eq(c.cmd("LINDEX", "l", "0"), b"c")
    eq(c.cmd("LINDEX", "l", "-1"), b"e")
    eq(c.cmd("LINDEX", "l", "10"), None)
    eq(c.cmd("LRANGE", "l", "1", "3"), [b"b", b"a", b"d"])
    eq(c.cmd("LRANGE", "l", "-2", "-1"), [b"d", b"e"])
    eq(c.cmd("LRANGE", "l", "10", "20"), [])
    eq(c.cmd("LSET", "l", "1", "B"), "OK")
    eq(c.cmd("LINDEX", "l", "1"), b"B")
    expect_err(lambda: c.cmd("LSET", "l", "99", "x"), "index out of range")
    expect_err(lambda: c.cmd("LSET", "missing", "0", "x"), "no such key")
    eq(c.cmd("LINSERT", "l", "BEFORE", "B", "X"), 6)
    eq(c.cmd("LINSERT", "l", "AFTER", "B", "Y"), 7)
    eq(c.cmd("LINSERT", "l", "BEFORE", "zzz", "Q"), -1)
    eq(c.cmd("LRANGE", "l", "0", "-1"), [b"c", b"X", b"B", b"Y", b"a", b"d", b"e"])
    eq(c.cmd("LPOP", "l"), b"c")
    eq(c.cmd("RPOP", "l"), b"e")
    eq(c.cmd("LPOP", "l", "2"), [b"X", b"B"])
    eq(c.cmd("RPOP", "l", "1"), [b"d"])
    eq(c.cmd("LPOP", "l", "0"), [])
    eq(c.cmd("LRANGE", "l", "0", "-1"), [b"Y", b"a"])
    eq(c.cmd("LPUSHX", "missing", "v"), 0)
    eq(c.cmd("RPUSHX", "l", "d", "d"), 4)
    eq(c.cmd("LPUSHX", "l", "start"), 5)
    eq(c.cmd("LRANGE", "l", "0", "-1"), [b"start", b"Y", b"a", b"d", b"d"])
    eq(c.cmd("LREM", "l", "2", "d"), 2)
    eq(c.cmd("LRANGE", "l", "0", "-1"), [b"start", b"Y", b"a"])
    eq(c.cmd("RPUSH", "l", "d", "d"), 5)
    eq(c.cmd("LREM", "l", "-1", "d"), 1)
    eq(c.cmd("LRANGE", "l", "0", "-1"), [b"start", b"Y", b"a", b"d"])
    eq(c.cmd("LREM", "l", "0", "d"), 1)
    eq(c.cmd("LRANGE", "l", "0", "-1"), [b"start", b"Y", b"a"])
    eq(c.cmd("LTRIM", "l", "0", "0"), "OK")
    eq(c.cmd("LRANGE", "l", "0", "-1"), [b"start"])
    eq(c.cmd("LTRIM", "l", "5", "10"), "OK")
    eq(c.cmd("EXISTS", "l"), 0)
    c.cmd("SET", "str", "v")
    expect_err(lambda: c.cmd("LPUSH", "str", "x"), "WRONGTYPE")
    # LPOS
    eq(c.cmd("RPUSH", "pos", "a", "b", "c", "b", "a", "b"), 6)
    eq(c.cmd("LPOS", "pos", "b"), 1)
    eq(c.cmd("LPOS", "pos", "b", "RANK", "2"), 3)
    eq(c.cmd("LPOS", "pos", "b", "RANK", "-1"), 5)
    eq(c.cmd("LPOS", "pos", "b", "COUNT", "0"), [1, 3, 5])
    eq(c.cmd("LPOS", "pos", "b", "RANK", "-1", "COUNT", "2"), [5, 3])
    eq(c.cmd("LPOS", "pos", "zzz"), None)
    eq(c.cmd("LPOS", "pos", "zzz", "COUNT", "0"), [])
    # LMOVE / RPOPLPUSH
    eq(c.cmd("RPUSH", "src", "1", "2", "3"), 3)
    eq(c.cmd("LMOVE", "src", "dst", "LEFT", "RIGHT"), b"1")
    eq(c.cmd("LMOVE", "src", "dst", "RIGHT", "LEFT"), b"3")
    eq(c.cmd("LRANGE", "src", "0", "-1"), [b"2"])
    eq(c.cmd("LRANGE", "dst", "0", "-1"), [b"3", b"1"])
    eq(c.cmd("RPOPLPUSH", "src", "dst"), b"2")
    eq(c.cmd("EXISTS", "src"), 0)
    eq(c.cmd("LRANGE", "dst", "0", "-1"), [b"2", b"3", b"1"])
    eq(c.cmd("RPOPLPUSH", "dst", "dst"), b"1")
    eq(c.cmd("LRANGE", "dst", "0", "-1"), [b"1", b"2", b"3"])
    eq(c.cmd("LMOVE", "missing", "dst", "LEFT", "LEFT"), None)
    # pop to empty deletes key
    eq(c.cmd("RPUSH", "tmp", "only"), 1)
    eq(c.cmd("LPOP", "tmp"), b"only")
    eq(c.cmd("EXISTS", "tmp"), 0)
    eq(c.cmd("LPOP", "tmp", "2"), None)
    expect_err(lambda: c.cmd("LMOVE", "dst", "str", "LEFT", "LEFT"), "WRONGTYPE")
    # Incremental GarnetApi list writes preserve TTL in place.
    eq(c.cmd("RPUSH", "lttl", "a"), 1)
    eq(c.cmd("EXPIRE", "lttl", "100"), 1)
    eq(c.cmd("RPUSH", "lttl", "b"), 2)
    assert 90 <= c.cmd("TTL", "lttl") <= 100
    eq(c.cmd("LSET", "lttl", "0", "A"), "OK")
    eq(c.cmd("LTRIM", "lttl", "0", "0"), "OK")
    assert 90 <= c.cmd("TTL", "lttl") <= 100
    # LMOVE preserves the remaining TTLs on both lists.
    eq(c.cmd("RPUSH", "lmttl1", "a", "b"), 2)
    eq(c.cmd("EXPIRE", "lmttl1", "100"), 1)
    eq(c.cmd("RPUSH", "lmttl2", "x"), 1)
    eq(c.cmd("EXPIRE", "lmttl2", "50"), 1)
    eq(c.cmd("LMOVE", "lmttl1", "lmttl2", "LEFT", "RIGHT"), b"a")
    assert 90 <= c.cmd("TTL", "lmttl1") <= 100
    assert 40 <= c.cmd("TTL", "lmttl2") <= 50
    # A no-match LREM leaves WATCH untouched; LSET bumps even for the same value.
    eq(c.cmd("RPUSH", "wlist", "a", "b"), 2)
    eq(c.cmd("WATCH", "wlist"), "OK")
    eq(c.cmd("LREM", "wlist", "0", "missing"), 0)
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "wlist:tx", "1"), "QUEUED")
    eq(c.cmd("EXEC"), ["OK"])
    eq(c.cmd("GET", "wlist:tx"), b"1")
    eq(c.cmd("WATCH", "wlist"), "OK")
    eq(c.cmd("LSET", "wlist", "0", "a"), "OK")
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "wlist:tx2", "1"), "QUEUED")
    eq(c.cmd("EXEC"), None)
    # Rotating a one-element list onto itself is a no-op and leaves WATCH intact.
    eq(c.cmd("RPUSH", "mwlist", "only"), 1)
    eq(c.cmd("WATCH", "mwlist"), "OK")
    eq(c.cmd("LMOVE", "mwlist", "mwlist", "LEFT", "LEFT"), b"only")
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "wlist:tx3", "1"), "QUEUED")
    eq(c.cmd("EXEC"), ["OK"])
    eq(c.cmd("LRANGE", "mwlist", "0", "-1"), [b"only"])
    # LPOS MAXLEN bounds scanning; read commands leave WATCH untouched.
    eq(c.cmd("LPOS", "pos", "b", "COUNT", "0", "MAXLEN", "2"), [1])
    eq(c.cmd("LPOS", "pos", "b", "RANK", "-1", "MAXLEN", "2"), 5)
    eq(c.cmd("WATCH", "pos"), "OK")
    eq(c.cmd("LRANGE", "pos", "0", "-1"), [b"a", b"b", b"c", b"b", b"a", b"b"])
    eq(c.cmd("LPOS", "pos", "b", "COUNT", "0"), [1, 3, 5])
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "pos:tx", "1"), "QUEUED")
    eq(c.cmd("EXEC"), ["OK"])
    c.close()


def test_hashes(port):
    c = Client(port)
    eq(c.cmd("FLUSHDB"), "OK")
    eq(c.cmd("HSET", "h", "a", "1", "b", "2"), 2)
    eq(c.cmd("HSET", "h", "a", "10", "c", "3"), 1)
    eq(c.cmd("HGET", "h", "a"), b"10")
    eq(c.cmd("HGET", "h", "missing"), None)
    eq(c.cmd("HMGET", "h", "a", "missing", "c"), [b"10", None, b"3"])
    eq(c.cmd("HLEN", "h"), 3)
    eq(c.cmd("HEXISTS", "h", "b"), 1)
    eq(c.cmd("HEXISTS", "h", "z"), 0)
    eq(c.cmd("HSTRLEN", "h", "a"), 2)
    eq(sorted(c.cmd("HKEYS", "h")), [b"a", b"b", b"c"])
    eq(sorted(c.cmd("HVALS", "h")), [b"10", b"2", b"3"])
    all = c.cmd("HGETALL", "h")
    eq(dict(zip(all[0::2], all[1::2])), {b"a": b"10", b"b": b"2", b"c": b"3"})
    eq(c.cmd("HSETNX", "h", "a", "99"), 0)
    eq(c.cmd("HSETNX", "h", "d", "4"), 1)
    eq(c.cmd("HMSET", "h", "e", "5", "f", "6"), "OK")
    eq(c.cmd("HDEL", "h", "a", "a", "nope"), 1)
    eq(c.cmd("HSET", "h", "num", "10"), 1)
    eq(c.cmd("HINCRBY", "h", "num", "5"), 15)
    eq(c.cmd("HINCRBY", "h", "num", "-3"), 12)
    eq(c.cmd("HSET", "h", "str", "abc"), 1)
    expect_err(lambda: c.cmd("HINCRBY", "h", "str", "1"), "not an integer")
    eq(c.cmd("HINCRBYFLOAT", "h", "num", "0.5"), b"12.5")
    eq(c.cmd("HINCRBYFLOAT", "h", "newf", "1.25"), b"1.25")
    # HRANDFIELD
    eq(c.cmd("HRANDFIELD", "missing"), None)
    eq(c.cmd("HRANDFIELD", "missing", "3"), [])
    f = c.cmd("HRANDFIELD", "h")
    assert f in c.cmd("HKEYS", "h")
    two = c.cmd("HRANDFIELD", "h", "2")
    eq(len(two), 2)
    eq(len(set(two)), 2)
    wv = c.cmd("HRANDFIELD", "h", "2", "WITHVALUES")
    eq(len(wv), 4)
    rep = c.cmd("HRANDFIELD", "h", "-10")
    eq(len(rep), 10)
    # HSCAN
    seen = {}
    cur = b"0"
    while True:
        res = c.cmd("HSCAN", "h", cur, "COUNT", "2")
        cur = res[0]
        flat = res[1]
        for i in range(0, len(flat), 2):
            seen[flat[i]] = flat[i + 1]
        if s(cur) == "0":
            break
    eq(seen, dict(zip(c.cmd("HGETALL", "h")[0::2], c.cmd("HGETALL", "h")[1::2])))
    # Delete all fields deletes key
    all_fields = c.cmd("HKEYS", "h")
    eq(c.cmd("HDEL", "h", *all_fields), len(all_fields))
    eq(c.cmd("EXISTS", "h"), 0)
    eq(c.cmd("HLEN", "h"), 0)
    eq(c.cmd("HGETALL", "h"), [])
    expect_err(lambda: c.cmd("HGET", "nope_type_err", "f") if False else c.cmd("HSET", "str2", "f"), "wrong number")
    # Incremental API semantics: TTL survives in-place writes, and a repeated
    # HSET with the same value still bumps the WATCH version (aborting EXEC).
    eq(c.cmd("HSET", "ht", "f", "1", "g", "2"), 2)
    eq(c.cmd("PEXPIRE", "ht", "100000"), 1)
    eq(c.cmd("HSET", "ht", "f", "10"), 0)
    eq(c.cmd("HINCRBY", "ht", "n", "5"), 5)
    eq(c.cmd("HINCRBYFLOAT", "ht", "g", "0.5"), b"2.5")
    eq(c.cmd("HDEL", "ht", "n"), 1)
    ttl = c.cmd("PTTL", "ht")
    assert 90000 <= ttl <= 100000, ttl
    eq(c.cmd("WATCH", "ht"), "OK")
    eq(c.cmd("HSET", "ht", "f", "10"), 0)
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "ht:tx", "1"), "QUEUED")
    eq(c.cmd("EXEC"), None)
    eq(c.cmd("GET", "ht:tx"), None)
    eq(c.cmd("HDEL", "ht", "f", "g"), 2)
    eq(c.cmd("EXISTS", "ht"), 0)
    c.cmd("SET", "strkey", "v")
    expect_err(lambda: c.cmd("HGET", "strkey", "f"), "WRONGTYPE")
    # Incremental read paths: reads leave a WATCH untouched; cursors beyond
    # capacity finish cleanly; HRANDFIELD clamps count and handles zero.
    eq(c.cmd("HSET", "hr", "a", "1", "b", "2", "c", "3"), 3)
    eq(c.cmd("WATCH", "hr"), "OK")
    eq(sorted(c.cmd("HKEYS", "hr")), [b"a", b"b", b"c"])
    eq(sorted(c.cmd("HVALS", "hr")), [b"1", b"2", b"3"])
    eq(dict(zip(c.cmd("HGETALL", "hr")[0::2], c.cmd("HGETALL", "hr")[1::2])), {b"a": b"1", b"b": b"2", b"c": b"3"})
    eq(len(set(c.cmd("HRANDFIELD", "hr", "2"))), 2)
    eq(len(c.cmd("HRANDFIELD", "hr", "5")), 3)
    eq(len(set(c.cmd("HRANDFIELD", "hr", "5"))), 3)
    eq(len(c.cmd("HRANDFIELD", "hr", "2", "WITHVALUES")), 4)
    eq(len(c.cmd("HRANDFIELD", "hr", "5", "WITHVALUES")), 6)
    eq(len(c.cmd("HRANDFIELD", "hr", "-4")), 4)
    eq(len(c.cmd("HRANDFIELD", "hr", "-3", "WITHVALUES")), 6)
    eq(c.cmd("HRANDFIELD", "hr", "0"), [])
    eq(c.cmd("HRANDFIELD", "hr", "0", "WITHVALUES"), [])
    expect_err(lambda: c.cmd("HRANDFIELD", "hr", "-9223372036854775808", "WITHVALUES"), "out of range")
    res = c.cmd("HSCAN", "hr", "999999")
    eq(res[0], b"0")
    eq(res[1], [])
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "hr:tx", "1"), "QUEUED")
    eq(c.cmd("EXEC"), ["OK"])
    # Multi-page HGETALL/HKEYS/HVALS/HSCAN over a hash larger than one page
    # (128 entries) after deleting most fields.
    pairs = []
    for i in range(150):
        pairs += ["f%03d" % i, "v%03d" % i]
    eq(c.cmd("HSET", "bighash", *pairs), 150)
    eq(c.cmd("HDEL", "bighash", *["f%03d" % i for i in range(130)]), 130)
    remain = {"f%03d" % i: b"v%03d" % i for i in range(130, 150)}
    flat = c.cmd("HGETALL", "bighash")
    eq(len(flat), 40)
    eq(dict(zip([s(x) for x in flat[0::2]], flat[1::2])), remain)
    eq(sorted(s(x) for x in c.cmd("HKEYS", "bighash")), sorted(remain))
    eq(sorted(c.cmd("HVALS", "bighash")), sorted(remain.values()))
    cur = b"0"
    found = {}
    while True:
        res = c.cmd("HSCAN", "bighash", cur, "MATCH", "f01*", "COUNT", "7")
        cur = res[0]
        flat = res[1]
        for i in range(0, len(flat), 2):
            found[s(flat[i])] = flat[i + 1]
        if s(cur) == "0":
            break
    eq(found, {k: v for k, v in remain.items() if k.startswith("f01")})
    # Expired hashes read as missing for every whole-value path.
    eq(c.cmd("HSET", "hexp", "a", "1"), 1)
    eq(c.cmd("PEXPIRE", "hexp", "1"), 1)
    time.sleep(0.02)
    eq(c.cmd("HGETALL", "hexp"), [])
    eq(c.cmd("HKEYS", "hexp"), [])
    eq(c.cmd("HVALS", "hexp"), [])
    eq(c.cmd("HRANDFIELD", "hexp"), None)
    eq(c.cmd("HRANDFIELD", "hexp", "2"), [])
    res = c.cmd("HSCAN", "hexp", "0")
    eq(res[0], b"0")
    eq(res[1], [])
    expect_err(lambda: c.cmd("HKEYS", "strkey"), "WRONGTYPE")
    expect_err(lambda: c.cmd("HVALS", "strkey"), "WRONGTYPE")
    expect_err(lambda: c.cmd("HRANDFIELD", "strkey"), "WRONGTYPE")
    expect_err(lambda: c.cmd("HRANDFIELD", "strkey", "2"), "WRONGTYPE")
    expect_err(lambda: c.cmd("HSCAN", "strkey", "0"), "WRONGTYPE")
    c.close()


def test_sets(port):
    c = Client(port)
    eq(c.cmd("FLUSHDB"), "OK")
    eq(c.cmd("SADD", "s", "a", "b", "c"), 3)
    eq(c.cmd("SADD", "s", "a", "d"), 1)
    eq(c.cmd("SCARD", "s"), 4)
    eq(sorted(c.cmd("SMEMBERS", "s")), [b"a", b"b", b"c", b"d"])
    eq(c.cmd("SISMEMBER", "s", "a"), 1)
    eq(c.cmd("SISMEMBER", "s", "z"), 0)
    eq(c.cmd("SMISMEMBER", "s", "a", "z", "b"), [1, 0, 1])
    eq(c.cmd("SREM", "s", "a", "z"), 1)
    eq(c.cmd("SCARD", "s"), 3)
    eq(c.cmd("SADD", "s2", "b", "c", "e"), 3)
    eq(sorted(c.cmd("SINTER", "s", "s2")), [b"b", b"c"])
    eq(sorted(c.cmd("SUNION", "s", "s2")), [b"b", b"c", b"d", b"e"])
    eq(sorted(c.cmd("SDIFF", "s", "s2")), [b"d"])
    eq(sorted(c.cmd("SDIFF", "s2", "s")), [b"e"])
    eq(sorted(c.cmd("SINTER", "s", "missing")), [])
    eq(sorted(c.cmd("SINTER", "missing", "s2")), [])
    eq(sorted(c.cmd("SUNION", "missing", "s2")), [b"b", b"c", b"e"])
    eq(c.cmd("SINTERSTORE", "dest", "s", "s2"), 2)
    eq(sorted(c.cmd("SMEMBERS", "dest")), [b"b", b"c"])
    eq(c.cmd("SUNIONSTORE", "dest", "s", "s2"), 4)
    eq(sorted(c.cmd("SMEMBERS", "dest")), [b"b", b"c", b"d", b"e"])
    eq(c.cmd("SDIFFSTORE", "dest", "s", "s2"), 1)
    eq(c.cmd("SMEMBERS", "dest"), [b"d"])
    eq(c.cmd("SINTERSTORE", "dest", "s", "missing"), 0)
    eq(c.cmd("EXISTS", "dest"), 0)
    eq(c.cmd("SINTERCARD", "2", "s", "s2"), 2)
    eq(c.cmd("SINTERCARD", "2", "s", "s2", "LIMIT", "1"), 1)
    # SMOVE
    eq(c.cmd("SMOVE", "s", "s2", "d"), 1)
    eq(c.cmd("SISMEMBER", "s2", "d"), 1)
    eq(c.cmd("SISMEMBER", "s", "d"), 0)
    eq(c.cmd("SMOVE", "s", "s2", "zzz"), 0)
    eq(c.cmd("SMOVE", "missing", "s2", "b"), 0)
    # SPOP
    eq(c.cmd("SADD", "pop", "x", "y", "z"), 3)
    one = c.cmd("SPOP", "pop")
    assert one in [b"x", b"y", b"z"]
    eq(c.cmd("SCARD", "pop"), 2)
    two = c.cmd("SPOP", "pop", "2")
    eq(len(two), 2)
    eq(c.cmd("EXISTS", "pop"), 0)
    eq(c.cmd("SPOP", "pop"), None)
    eq(c.cmd("SPOP", "pop", "2"), [])
    # SRANDMEMBER
    eq(c.cmd("SADD", "r", "1", "2", "3"), 3)
    assert c.cmd("SRANDMEMBER", "r") in [b"1", b"2", b"3"]
    eq(len(c.cmd("SRANDMEMBER", "r", "2")), 2)
    eq(len(set(c.cmd("SRANDMEMBER", "r", "5"))), 3)
    eq(len(c.cmd("SRANDMEMBER", "r", "-5")), 5)
    eq(c.cmd("SRANDMEMBER", "r", "0"), [])
    eq(c.cmd("SRANDMEMBER", "missing"), None)
    eq(c.cmd("SRANDMEMBER", "missing", "2"), [])
    # SSCAN
    cur = b"0"
    found = set()
    while True:
        res = c.cmd("SSCAN", "r", cur, "MATCH", "*", "COUNT", "1")
        cur = res[0]
        found.update(s(x) for x in res[1])
        if s(cur) == "0":
            break
    eq(found, {"1", "2", "3"})
    c.cmd("SET", "skey", "v")
    expect_err(lambda: c.cmd("SMEMBERS", "skey"), "WRONGTYPE")
    # STORE overwrites any type and clears TTL; empty results remove destination.
    c.cmd("SET", "sinter:dest", "x", "EX", "100")
    eq(c.cmd("SINTERSTORE", "sinter:dest", "s", "s2"), 2)
    eq(c.cmd("TYPE", "sinter:dest"), "set")
    eq(c.cmd("TTL", "sinter:dest"), -1)
    eq(c.cmd("SINTERSTORE", "sinter:dest", "s", "missing"), 0)
    eq(c.cmd("EXISTS", "sinter:dest"), 0)
    # Incremental GarnetApi set writes preserve TTL in place.
    eq(c.cmd("SADD", "sttl", "a"), 1)
    eq(c.cmd("EXPIRE", "sttl", "100"), 1)
    eq(c.cmd("SADD", "sttl", "b"), 1)
    assert 90 <= c.cmd("TTL", "sttl") <= 100
    eq(c.cmd("SREM", "sttl", "a"), 1)
    assert 90 <= c.cmd("TTL", "sttl") <= 100
    eq(c.cmd("SADD", "smttl1", "a", "b"), 2)
    eq(c.cmd("EXPIRE", "smttl1", "100"), 1)
    eq(c.cmd("SADD", "smttl2", "x"), 1)
    eq(c.cmd("EXPIRE", "smttl2", "100"), 1)
    eq(c.cmd("SMOVE", "smttl1", "smttl2", "a"), 1)
    assert 90 <= c.cmd("TTL", "smttl1") <= 100
    assert 90 <= c.cmd("TTL", "smttl2") <= 100
    # No-op SADD/SREM leave WATCH untouched; a real SADD bumps it.
    eq(c.cmd("SADD", "sw", "a", "b"), 2)
    eq(c.cmd("WATCH", "sw"), "OK")
    eq(c.cmd("SADD", "sw", "a"), 0)
    eq(c.cmd("SREM", "sw", "zzz"), 0)
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "sw:tx", "1"), "QUEUED")
    eq(c.cmd("EXEC"), ["OK"])
    eq(c.cmd("GET", "sw:tx"), b"1")
    eq(c.cmd("WATCH", "sw"), "OK")
    eq(c.cmd("SADD", "sw", "c"), 1)
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "sw:tx2", "1"), "QUEUED")
    eq(c.cmd("EXEC"), None)
    # SPOP count 0 and SMOVE onto the same key are no-ops for WATCH.
    eq(c.cmd("SADD", "snoop", "a"), 1)
    eq(c.cmd("WATCH", "snoop"), "OK")
    eq(c.cmd("SPOP", "snoop", "0"), [])
    eq(c.cmd("SMOVE", "snoop", "snoop", "a"), 1)
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "sw:tx3", "1"), "QUEUED")
    eq(c.cmd("EXEC"), ["OK"])
    eq(c.cmd("SCARD", "snoop"), 1)
    # SSCAN cursors beyond capacity finish cleanly; reads do not bump WATCH.
    eq(c.cmd("WATCH", "r"), "OK")
    eq(sorted(c.cmd("SMEMBERS", "r")), [b"1", b"2", b"3"])
    assert c.cmd("SRANDMEMBER", "r") in [b"1", b"2", b"3"]
    eq(c.cmd("SRANDMEMBER", "r", "0"), [])
    res = c.cmd("SSCAN", "r", "999999")
    eq(res[0], b"0")
    eq(res[1], [])
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "r:tx", "1"), "QUEUED")
    eq(c.cmd("EXEC"), ["OK"])
    # Multi-page SMEMBERS/SSCAN over a set larger than one page.
    names = ["m%03d" % i for i in range(150)]
    eq(c.cmd("SADD", "bigset", *names), 150)
    eq(sorted(s(x) for x in c.cmd("SMEMBERS", "bigset")), names)
    cur = b"0"
    found = set()
    while True:
        res = c.cmd("SSCAN", "bigset", cur, "MATCH", "m1*", "COUNT", "7")
        cur = res[0]
        found.update(s(x) for x in res[1])
        if s(cur) == "0":
            break
    eq(found, {n for n in names if n.startswith("m1")})
    # Set operations over sets larger than one iteration page.
    eq(c.cmd("SADD", "bigsub", *names[10:40]), 30)
    eq(sorted(s(x) for x in c.cmd("SINTER", "bigset", "bigsub")), names[10:40])
    eq(c.cmd("SINTERCARD", "2", "bigset", "bigsub"), 30)
    eq(c.cmd("SINTERCARD", "2", "bigset", "bigsub", "LIMIT", "9"), 9)
    eq(c.cmd("SINTERCARD", "2", "bigset", "bigsub", "LIMIT", "0"), 30)
    eq(c.cmd("SINTERCARD", "2", "bigset", "bigsub", "LIMIT", "99"), 30)
    eq(c.cmd("SINTERCARD", "1", "bigset"), 150)
    eq(sorted(s(x) for x in c.cmd("SUNION", "bigset", "bigsub")), names)
    eq(sorted(s(x) for x in c.cmd("SDIFF", "bigset", "bigsub")), names[:10] + names[40:])
    # dest == source is safe for every STORE variant.
    eq(c.cmd("SUNIONSTORE", "bigsub", "bigsub", "bigset"), 150)
    eq(sorted(s(x) for x in c.cmd("SMEMBERS", "bigsub")), names)
    eq(sorted(s(x) for x in c.cmd("SINTER", "bigsub", "bigset")), names)
    eq(c.cmd("SADD", "alias_src", "a", "b", "c"), 3)
    eq(c.cmd("SADD", "alias_other", "b", "c", "d"), 3)
    eq(c.cmd("SUNIONSTORE", "alias_src", "alias_src", "alias_other"), 4)
    eq(sorted(c.cmd("SMEMBERS", "alias_src")), [b"a", b"b", b"c", b"d"])
    eq(c.cmd("SINTERSTORE", "alias_src", "alias_src", "alias_other"), 3)
    eq(sorted(c.cmd("SMEMBERS", "alias_src")), [b"b", b"c", b"d"])
    eq(c.cmd("SDIFFSTORE", "alias_src", "alias_src", "alias_other"), 0)
    eq(c.cmd("EXISTS", "alias_src"), 0)
    # Read-only set operations leave WATCH untouched; STORE bumps it, clears
    # TTL, and replaces even with an identical result.
    eq(c.cmd("SUNIONSTORE", "sop:dest", "bigset"), 150)
    eq(c.cmd("WATCH", "sop:dest"), "OK")
    eq(c.cmd("SINTERCARD", "2", "bigset", "bigsub"), 150)
    eq(sorted(s(x) for x in c.cmd("SINTER", "bigset", "bigsub")), names)
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "sop:tx", "1"), "QUEUED")
    eq(c.cmd("EXEC"), ["OK"])
    eq(c.cmd("EXPIRE", "sop:dest", "100"), 1)
    eq(c.cmd("WATCH", "sop:dest"), "OK")
    eq(c.cmd("SUNIONSTORE", "sop:dest", "bigset"), 150)
    eq(c.cmd("TTL", "sop:dest"), -1)
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "sop:tx2", "1"), "QUEUED")
    eq(c.cmd("EXEC"), None)
    # WRONGTYPE wins over missing keys and leaves STORE destinations untouched.
    expect_err(lambda: c.cmd("SINTER", "s", "skey"), "WRONGTYPE")
    expect_err(lambda: c.cmd("SINTER", "missing", "skey"), "WRONGTYPE")
    expect_err(lambda: c.cmd("SUNION", "skey", "s"), "WRONGTYPE")
    expect_err(lambda: c.cmd("SDIFF", "s", "skey"), "WRONGTYPE")
    expect_err(lambda: c.cmd("SINTERCARD", "2", "missing", "skey"), "WRONGTYPE")
    eq(c.cmd("SET", "sop:wrongdest", "keep"), "OK")
    expect_err(lambda: c.cmd("SINTERSTORE", "sop:wrongdest", "s", "skey"), "WRONGTYPE")
    eq(c.cmd("GET", "sop:wrongdest"), b"keep")
    eq(c.cmd("SINTERSTORE", "sop:wrongdest", "s", "missing"), 0)
    eq(c.cmd("EXISTS", "sop:wrongdest"), 0)
    # Expired source sets are treated as missing.
    eq(c.cmd("SADD", "sop:exp", "b", "c"), 2)
    eq(c.cmd("PEXPIRE", "sop:exp", "1"), 1)
    time.sleep(0.02)
    eq(c.cmd("SINTER", "sop:exp", "s"), [])
    eq(c.cmd("SINTERCARD", "2", "sop:exp", "s"), 0)
    eq(c.cmd("SINTERSTORE", "sop:expdest", "sop:exp", "s"), 0)
    eq(c.cmd("EXISTS", "sop:expdest"), 0)
    expect_err(lambda: c.cmd("SINTERCARD", "0", "s"), "numkeys")
    expect_err(lambda: c.cmd("SINTERCARD", "2", "s", "s2", "LIMIT", "-1"), "LIMIT")
    expect_err(lambda: c.cmd("SRANDMEMBER", "skey"), "WRONGTYPE")
    expect_err(lambda: c.cmd("SSCAN", "skey", "0"), "WRONGTYPE")
    c.close()


def test_zsets(port):
    c = Client(port)
    eq(c.cmd("FLUSHDB"), "OK")
    eq(c.cmd("ZADD", "z", "1", "a", "2", "b", "3", "c"), 3)
    eq(c.cmd("ZADD", "z", "4", "a", "5", "d"), 1)
    eq(c.cmd("ZADD", "z", "10", "a"), 0)
    eq(c.cmd("ZADD", "z", "CH", "10", "a", "20", "e"), 1)
    eq(c.cmd("ZCARD", "z"), 5)
    eq(c.cmd("ZSCORE", "z", "b"), b"2")
    eq(c.cmd("ZSCORE", "z", "missing"), None)
    eq(c.cmd("ZMSCORE", "z", "a", "missing", "b"), [b"10", None, b"2"])
    eq(c.cmd("ZADD", "z", "NX", "99", "b"), 0)
    eq(c.cmd("ZSCORE", "z", "b"), b"2")
    eq(c.cmd("ZADD", "z", "XX", "GT", "CH", "1", "b"), 0)
    eq(c.cmd("ZSCORE", "z", "b"), b"2")
    eq(c.cmd("ZADD", "z", "XX", "GT", "CH", "50", "b"), 1)
    eq(c.cmd("ZSCORE", "z", "b"), b"50")
    eq(c.cmd("ZADD", "z", "XX", "LT", "CH", "40", "b"), 1)
    eq(c.cmd("ZADD", "z", "INCR", "5", "b"), b"45")
    eq(c.cmd("ZADD", "z", "NX", "INCR", "5", "b"), None)
    eq(c.cmd("ZSCORE", "z", "b"), b"45")
    expect_err(lambda: c.cmd("ZADD", "z", "NX", "XX", "1", "m"), "not compatible")
    expect_err(lambda: c.cmd("ZADD", "z", "GT", "NX", "1", "m"), "not compatible")
    expect_err(lambda: c.cmd("ZADD", "z", "notafloat", "m"), "not a valid float")
    # Ordered queries
    eq(c.cmd("ZADD", "o", "1", "one", "2", "two", "3", "three", "4", "four"), 4)
    eq(c.cmd("ZRANGE", "o", "0", "-1"), [b"one", b"two", b"three", b"four"])
    eq(c.cmd("ZRANGE", "o", "1", "2"), [b"two", b"three"])
    eq(c.cmd("ZREVRANGE", "o", "0", "-1"), [b"four", b"three", b"two", b"one"])
    eq(c.cmd("ZRANGE", "o", "0", "-1", "WITHSCORES"), [b"one", b"1", b"two", b"2", b"three", b"3", b"four", b"4"])
    eq(c.cmd("ZRANGE", "o", "1", "3", "REV"), [b"three", b"two", b"one"])
    eq(c.cmd("ZRANGE", "o", "0", "1", "REV"), [b"four", b"three"])
    eq(c.cmd("ZRANK", "o", "three"), 2)
    eq(c.cmd("ZREVRANK", "o", "three"), 1)
    eq(c.cmd("ZRANK", "o", "missing"), None)
    eq(c.cmd("ZRANK", "o", "three", "WITHSCORE"), [2, b"3"])
    # Bounds
    eq(c.cmd("ZCOUNT", "o", "2", "3"), 2)
    eq(c.cmd("ZCOUNT", "o", "(2", "3"), 1)
    eq(c.cmd("ZCOUNT", "o", "-inf", "+inf"), 4)
    eq(c.cmd("ZCOUNT", "o", "3", "2"), 0)
    eq(c.cmd("ZRANGEBYSCORE", "o", "2", "3"), [b"two", b"three"])
    eq(c.cmd("ZRANGEBYSCORE", "o", "2", "3", "WITHSCORES"), [b"two", b"2", b"three", b"3"])
    eq(c.cmd("ZRANGEBYSCORE", "o", "-inf", "+inf", "LIMIT", "1", "2"), [b"two", b"three"])
    eq(c.cmd("ZRANGE", "o", "3", "2", "BYSCORE", "REV", "LIMIT", "0", "2"), [b"three", b"two"])
    eq(c.cmd("ZRANGE", "o", "(1", "+inf", "BYSCORE"), [b"two", b"three", b"four"])
    eq(c.cmd("ZREVRANGEBYSCORE", "o", "3", "2"), [b"three", b"two"])
    eq(c.cmd("ZREVRANGEBYSCORE", "o", "+inf", "-inf", "LIMIT", "0", "2"), [b"four", b"three"])
    # Lex
    eq(c.cmd("ZADD", "lex", "0", "a", "0", "b", "0", "c", "0", "d"), 4)
    eq(c.cmd("ZRANGEBYLEX", "lex", "-", "+"), [b"a", b"b", b"c", b"d"])
    eq(c.cmd("ZRANGEBYLEX", "lex", "[b", "(d"), [b"b", b"c"])
    eq(c.cmd("ZRANGEBYLEX", "lex", "-", "+", "LIMIT", "1", "2"), [b"b", b"c"])
    eq(c.cmd("ZREVRANGEBYLEX", "lex", "+", "-"), [b"d", b"c", b"b", b"a"])
    eq(c.cmd("ZLEXCOUNT", "lex", "[b", "[c"), 2)
    eq(c.cmd("ZLEXCOUNT", "lex", "-", "+"), 4)
    expect_err(lambda: c.cmd("ZRANGEBYLEX", "lex", "b", "+"), "not valid string range")
    # ZINCRBY
    eq(c.cmd("ZINCRBY", "o", "1.5", "one"), b"2.5")
    eq(c.cmd("ZSCORE", "o", "one"), b"2.5")
    eq(c.cmd("ZINCRBY", "newz", "3", "m"), b"3")
    # ZPOPMIN / ZPOPMAX
    eq(c.cmd("ZPOPMIN", "o"), [b"two", b"2"])
    eq(c.cmd("ZPOPMAX", "o"), [b"four", b"4"])
    eq(c.cmd("ZPOPMIN", "o", "5"), [b"one", b"2.5", b"three", b"3"])
    eq(c.cmd("EXISTS", "o"), 0)
    eq(c.cmd("ZPOPMIN", "o"), [])
    # ZREM / range removals
    eq(c.cmd("ZADD", "r", "1", "a", "2", "b", "3", "c", "4", "d", "5", "e"), 5)
    eq(c.cmd("ZREM", "r", "a", "zzz"), 1)
    eq(c.cmd("ZREMRANGEBYRANK", "r", "0", "0"), 1)
    eq(c.cmd("ZREMRANGEBYSCORE", "r", "4", "5"), 2)
    eq(c.cmd("ZRANGE", "r", "0", "-1"), [b"c"])
    eq(c.cmd("ZREMRANGEBYLEX", "r", "[c", "[c"), 1)
    eq(c.cmd("EXISTS", "r"), 0)
    # ZUNIONSTORE / ZINTERSTORE
    eq(c.cmd("ZADD", "z1", "1", "a", "2", "b"), 2)
    eq(c.cmd("ZADD", "z2", "3", "b", "4", "c"), 2)
    eq(c.cmd("ZUNIONSTORE", "zu", "2", "z1", "z2"), 3)
    eq(c.cmd("ZRANGE", "zu", "0", "-1", "WITHSCORES"), [b"a", b"1", b"c", b"4", b"b", b"5"])
    eq(c.cmd("ZUNIONSTORE", "zu", "2", "z1", "z2", "WEIGHTS", "2", "3", "AGGREGATE", "SUM"), 3)
    eq(c.cmd("ZSCORE", "zu", "b"), b"13")
    eq(c.cmd("ZSCORE", "zu", "a"), b"2")
    eq(c.cmd("ZUNIONSTORE", "zu", "2", "z1", "z2", "AGGREGATE", "MIN"), 3)
    eq(c.cmd("ZSCORE", "zu", "b"), b"2")
    eq(c.cmd("ZUNIONSTORE", "zu", "2", "z1", "z2", "AGGREGATE", "MAX"), 3)
    eq(c.cmd("ZSCORE", "zu", "b"), b"3")
    eq(c.cmd("ZINTERSTORE", "zi", "2", "z1", "z2"), 1)
    eq(c.cmd("ZRANGE", "zi", "0", "-1", "WITHSCORES"), [b"b", b"5"])
    eq(c.cmd("ZINTERSTORE", "zi", "2", "z1", "missing"), 0)
    eq(c.cmd("EXISTS", "zi"), 0)
    # ZRANDMEMBER
    eq(c.cmd("ZRANDMEMBER", "z1"), b"a") if c.cmd("ZCARD", "z1") == 1 else None
    r = c.cmd("ZRANDMEMBER", "z1", "2")
    eq(sorted(r), [b"a", b"b"])
    rw = c.cmd("ZRANDMEMBER", "z1", "2", "WITHSCORES")
    eq(len(rw), 4)
    eq(c.cmd("ZRANDMEMBER", "nope"), None)
    # duplicate members with same score in ordering by member
    eq(c.cmd("ZADD", "dup", "1", "b", "1", "a", "1", "c"), 3)
    eq(c.cmd("ZRANGE", "dup", "0", "-1"), [b"a", b"b", b"c"])
    # ZDIFF / ZDIFFSTORE
    eq(c.cmd("ZADD", "zd1", "1", "a", "2", "b", "3", "c"), 3)
    eq(c.cmd("ZADD", "zd2", "10", "b", "20", "d"), 2)
    eq(c.cmd("ZDIFF", "2", "zd1", "zd2"), [b"a", b"c"])
    eq(c.cmd("ZDIFF", "2", "zd1", "zd2", "WITHSCORES"), [b"a", b"1", b"c", b"3"])
    eq(c.cmd("ZDIFF", "2", "zmissing", "zd1"), [])
    eq(c.cmd("ZDIFFSTORE", "zdiff:out", "2", "zd1", "zd2"), 2)
    eq(c.cmd("ZRANGE", "zdiff:out", "0", "-1", "WITHSCORES"), [b"a", b"1", b"c", b"3"])
    c.cmd("SET", "zdiff:over", "x", "EX", "100")
    eq(c.cmd("ZDIFFSTORE", "zdiff:over", "2", "zd1", "zd2"), 2)
    eq(c.cmd("TYPE", "zdiff:over"), "zset")
    eq(c.cmd("TTL", "zdiff:over"), -1)
    c.cmd("SET", "zdiff:empty", "x")
    eq(c.cmd("ZDIFFSTORE", "zdiff:empty", "2", "zd1", "zd1"), 0)
    eq(c.cmd("EXISTS", "zdiff:empty"), 0)
    # ZUNION / ZINTER / ZINTERCARD
    eq(c.cmd("ZUNION", "2", "zd1", "zd2", "WITHSCORES"), [b"a", b"1", b"c", b"3", b"b", b"12", b"d", b"20"])
    eq(c.cmd("ZUNION", "2", "zd1", "zd2", "WEIGHTS", "2", "3", "AGGREGATE", "SUM", "WITHSCORES"), [b"a", b"2", b"c", b"6", b"b", b"34", b"d", b"60"])
    eq(c.cmd("ZUNION", "2", "zd1", "zmissing", "WITHSCORES"), [b"a", b"1", b"b", b"2", b"c", b"3"])
    eq(c.cmd("ZINTER", "2", "zd1", "zd2", "WITHSCORES"), [b"b", b"12"])
    eq(c.cmd("ZINTER", "2", "zd1", "zd2", "AGGREGATE", "MIN", "WITHSCORES"), [b"b", b"2"])
    eq(c.cmd("ZINTER", "2", "zd1", "zd2", "AGGREGATE", "MAX", "WITHSCORES"), [b"b", b"10"])
    eq(c.cmd("ZINTER", "2", "zd1", "zmissing", "WITHSCORES"), [])
    eq(c.cmd("ZINTERCARD", "2", "zd1", "zd2"), 1)
    eq(c.cmd("ZINTERCARD", "2", "zd1", "zd1"), 3)
    eq(c.cmd("ZINTERCARD", "2", "zd1", "zd2", "LIMIT", "1"), 1)
    eq(c.cmd("ZINTERCARD", "2", "zd1", "zmissing"), 0)
    expect_err(lambda: c.cmd("ZINTERCARD", "2", "zd1", "zd2", "LIMIT", "-1"), "negative")
    # ZRANGESTORE
    eq(c.cmd("ZADD", "zrs:src", "1", "a", "2", "b", "3", "c"), 3)
    eq(c.cmd("ZRANGESTORE", "zrs:dst", "zrs:src", "1", "2"), 2)
    eq(c.cmd("ZRANGE", "zrs:dst", "0", "-1", "WITHSCORES"), [b"b", b"2", b"c", b"3"])
    eq(c.cmd("ZRANGESTORE", "zrs:score", "zrs:src", "2", "3", "BYSCORE"), 2)
    eq(c.cmd("ZRANGE", "zrs:score", "0", "-1", "WITHSCORES"), [b"b", b"2", b"c", b"3"])
    eq(c.cmd("ZADD", "zlex2", "0", "a", "0", "b", "0", "c", "0", "d"), 4)
    eq(c.cmd("ZRANGESTORE", "zrs:lex", "zlex2", "[b", "(d", "BYLEX"), 2)
    eq(c.cmd("ZRANGE", "zrs:lex", "0", "-1"), [b"b", b"c"])
    c.cmd("SET", "zrs:over", "x", "EX", "100")
    eq(c.cmd("ZRANGESTORE", "zrs:over", "zrs:src", "0", "-1"), 3)
    eq(c.cmd("TYPE", "zrs:over"), "zset")
    eq(c.cmd("TTL", "zrs:over"), -1)
    c.cmd("SET", "zrs:del", "v")
    eq(c.cmd("ZRANGESTORE", "zrs:del", "zrs:src", "5", "6", "BYSCORE"), 0)
    eq(c.cmd("EXISTS", "zrs:del"), 0)
    eq(c.cmd("ZRANGESTORE", "zrs:src", "zrs:src", "0", "-1"), 3)
    eq(c.cmd("ZRANGE", "zrs:src", "0", "-1"), [b"a", b"b", b"c"])
    # ZMPOP
    eq(c.cmd("ZADD", "zmp1", "1", "a", "2", "b", "3", "c"), 3)
    eq(c.cmd("ZMPOP", "2", "zmp:missing", "zmp1", "MIN", "COUNT", "2"), [b"zmp1", [[b"a", b"1"], [b"b", b"2"]]])
    eq(c.cmd("ZCARD", "zmp1"), 1)
    eq(c.cmd("ZMPOP", "1", "zmp1", "MAX"), [b"zmp1", [[b"c", b"3"]]])
    eq(c.cmd("EXISTS", "zmp1"), 0)
    eq(c.cmd("ZMPOP", "1", "zmp1", "MIN"), None)
    eq(c.cmd("ZADD", "zmp:ttl", "1", "a", "2", "b"), 2)
    eq(c.cmd("EXPIRE", "zmp:ttl", "100"), 1)
    eq(c.cmd("ZMPOP", "1", "zmp:ttl", "MAX", "COUNT", "1"), [b"zmp:ttl", [[b"b", b"2"]]])
    assert 90 <= c.cmd("TTL", "zmp:ttl") <= 100
    eq(c.cmd("ZCARD", "zmp:ttl"), 1)
    c.cmd("SET", "zmp:str", "v")
    expect_err(lambda: c.cmd("ZMPOP", "2", "zmp:str", "zmp:ttl", "MIN"), "WRONGTYPE")
    expect_err(lambda: c.cmd("ZMPOP", "1", "zmp:ttl", "MIN", "COUNT", "0"), "count should be greater than 0")
    # ZDIFFSTORE destination == source is safe through incremental writeback.
    eq(c.cmd("ZADD", "zalias", "1", "a", "2", "b", "3", "c"), 3)
    eq(c.cmd("ZADD", "zalias2", "10", "b"), 1)
    eq(c.cmd("ZDIFFSTORE", "zalias", "2", "zalias", "zalias2"), 2)
    eq(c.cmd("ZRANGE", "zalias", "0", "-1", "WITHSCORES"), [b"a", b"1", b"c", b"3"])
    # Incremental ZSET writes preserve TTL and skip no-op version bumps.
    eq(c.cmd("ZADD", "zttl", "1", "a", "2", "b"), 2)
    eq(c.cmd("PEXPIRE", "zttl", "100000"), 1)
    eq(c.cmd("ZADD", "zttl", "3", "c"), 1)
    eq(c.cmd("ZINCRBY", "zttl", "1", "a"), b"2")
    eq(c.cmd("ZREM", "zttl", "b"), 1)
    ttl = c.cmd("PTTL", "zttl")
    assert 90000 <= ttl <= 100000, ttl
    eq(c.cmd("WATCH", "zttl"), "OK")
    eq(c.cmd("ZADD", "zttl", "2", "a"), 0)
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "zttl:tx", "1"), "QUEUED")
    eq(c.cmd("EXEC"), ["OK"])
    eq(c.cmd("UNWATCH"), "OK")
    # Incremental ZSET reads: ZSCAN follows hash-slot cursors and reads never
    # bump a WATCH version.
    eq(c.cmd("ZADD", "zx:scan", "1", "a", "2", "b", "3", "c"), 3)
    seen = {}
    cur = b"0"
    while True:
        res = c.cmd("ZSCAN", "zx:scan", cur, "COUNT", "1")
        cur = res[0]
        flat = res[1]
        for i in range(0, len(flat), 2):
            seen[flat[i]] = flat[i + 1]
        if s(cur) == "0":
            break
    eq(seen, {b"a": b"1", b"b": b"2", b"c": b"3"})
    res = c.cmd("ZSCAN", "zx:scan", "999999")
    eq(res[0], b"0")
    eq(res[1], [])
    res = c.cmd("ZSCAN", "zx:missing", "0")
    eq(res[0], b"0")
    eq(res[1], [])
    eq(c.cmd("ZADD", "zx:big", *sum(([str(i), "m%03d" % i] for i in range(150)), [])), 150)
    eq(c.cmd("ZREM", "zx:big", *["m%03d" % i for i in range(130)]), 130)
    eq(c.cmd("ZCARD", "zx:big"), 20)
    cur = b"0"
    found = {}
    while True:
        res = c.cmd("ZSCAN", "zx:big", cur, "MATCH", "m13*", "COUNT", "7")
        cur = res[0]
        flat = res[1]
        for i in range(0, len(flat), 2):
            found[s(flat[i])] = flat[i + 1]
        if s(cur) == "0":
            break
    eq(sorted(found), ["m%03d" % i for i in range(130, 140)])
    for name, score in found.items():
        eq(float(score), float(int(name[1:])))

    # ZRANDMEMBER positive/negative counts and RESP2/RESP3 layouts.
    zr = c.cmd("ZRANDMEMBER", "zx:scan", "2")
    eq(len(zr), 2)
    eq(len(set(zr)), 2)
    for m in zr:
        assert m in (b"a", b"b", b"c")
    eq(sorted(c.cmd("ZRANDMEMBER", "zx:scan", "5")), [b"a", b"b", b"c"])
    eq(c.cmd("ZRANDMEMBER", "zx:scan", "0"), [])
    eq(c.cmd("ZRANDMEMBER", "zx:scan", "0", "WITHSCORES"), [])
    eq(c.cmd("ZRANDMEMBER", "zx:missing"), None)
    eq(c.cmd("ZRANDMEMBER", "zx:missing", "2"), [])
    eq(c.cmd("ZRANDMEMBER", "zx:missing", "-2"), [])
    rep = c.cmd("ZRANDMEMBER", "zx:scan", "-5")
    eq(len(rep), 5)
    for m in rep:
        assert m in (b"a", b"b", b"c")
    rw = c.cmd("ZRANDMEMBER", "zx:scan", "-5", "WITHSCORES")
    eq(len(rw), 10)
    for i in range(0, 10, 2):
        assert rw[i] in (b"a", b"b", b"c")
        eq(rw[i + 1], c.cmd("ZSCORE", "zx:scan", rw[i]))
    expect_err(lambda: c.cmd("ZRANDMEMBER", "zx:scan", "-9223372036854775808", "WITHSCORES"), "out of range")
    c3 = Client(port)
    eq(c3.cmd("HELLO", "3")["proto"], 3)
    rp3 = c3.cmd("ZRANDMEMBER", "zx:scan", "2", "WITHSCORES")
    eq(len(rp3), 2)
    for pair in rp3:
        assert isinstance(pair, list) and len(pair) == 2
        assert pair[0] in (b"a", b"b", b"c")
        eq(pair[1], float(c3.cmd("ZSCORE", "zx:scan", pair[0])))
    rn3 = c3.cmd("ZRANDMEMBER", "zx:scan", "-4", "WITHSCORES")
    eq(len(rn3), 4)
    for pair in rn3:
        assert isinstance(pair, list) and len(pair) == 2
        assert pair[0] in (b"a", b"b", b"c")
    c3.close()

    # ZPOPMIN/ZPOPMAX count zero preserves TTL and version; ties order by member.
    eq(c.cmd("ZADD", "zx:pop", "1", "a", "2", "b", "3", "c"), 3)
    eq(c.cmd("PEXPIRE", "zx:pop", "100000"), 1)
    eq(c.cmd("ZPOPMIN", "zx:pop", "0"), [])
    ttl = c.cmd("PTTL", "zx:pop")
    assert 90000 <= ttl <= 100000, ttl
    eq(c.cmd("ZCARD", "zx:pop"), 3)
    eq(c.cmd("ZPOPMAX", "zx:pop", "0"), [])
    eq(c.cmd("ZPOPMIN", "dup"), [b"a", b"1"])
    eq(c.cmd("ZPOPMAX", "dup"), [b"c", b"1"])
    eq(c.cmd("ZPOPMIN", "dup"), [b"b", b"1"])
    eq(c.cmd("EXISTS", "dup"), 0)
    eq(c.cmd("ZMPOP", "1", "zmp:ttl", "MAX"), [b"zmp:ttl", [[b"a", b"1"]]])
    eq(c.cmd("EXISTS", "zmp:ttl"), 0)

    # ZADD duplicate members and pre-state option decisions keep CH counts.
    eq(c.cmd("ZADD", "zx:add", "1", "m", "2", "m"), 1)
    eq(c.cmd("ZSCORE", "zx:add", "m"), b"2")
    eq(c.cmd("ZADD", "zx:add", "CH", "3", "m", "4", "m"), 2)
    eq(c.cmd("ZSCORE", "zx:add", "m"), b"4")
    eq(c.cmd("ZADD", "zx:add", "CH", "4", "m"), 0)
    eq(c.cmd("ZADD", "zx:add", "NX", "5", "m", "1", "n"), 1)
    eq(c.cmd("ZSCORE", "zx:add", "m"), b"4")
    eq(c.cmd("ZSCORE", "zx:add", "n"), b"1")
    eq(c.cmd("ZADD", "zx:add", "XX", "6", "m", "7", "x"), 0)
    eq(c.cmd("ZSCORE", "zx:add", "m"), b"6")
    eq(c.cmd("ZSCORE", "zx:add", "x"), None)
    eq(c.cmd("ZADD", "zx:add", "XX", "CH", "7", "m", "1", "y"), 1)
    eq(c.cmd("ZSCORE", "zx:add", "m"), b"7")
    eq(c.cmd("ZSCORE", "zx:add", "y"), None)
    eq(c.cmd("ZINCRBY", "zx:add", "0", "m"), b"7")
    eq(c.cmd("ZSCORE", "zx:add", "m"), b"7")
    eq(c.cmd("ZINCRBY", "zx:incr:new", "0", "m"), b"0")
    eq(c.cmd("ZSCORE", "zx:incr:new", "m"), b"0")
    expect_err(lambda: c.cmd("ZINCRBY", "zx:add", "nan", "m"), "not a valid float")
    expect_err(lambda: c.cmd("ZINCRBY", "zx:add", "inf", "m"), "not a number")
    eq(c.cmd("ZSCORE", "zx:add", "m"), b"7")
    eq(c.cmd("ZMSCORE", "zx:missing", "a", "b"), [None, None])

    # STORE commands write back incrementally: dest == source is safe, existing
    # destinations overwrite any type and clear TTL, empty results delete them.
    eq(c.cmd("ZADD", "zx:ua", "1", "a", "2", "b", "3", "c"), 3)
    eq(c.cmd("ZADD", "zx:ub", "10", "b", "20", "d"), 2)
    eq(c.cmd("PEXPIRE", "zx:ua", "100000"), 1)
    eq(c.cmd("ZUNIONSTORE", "zx:ua", "2", "zx:ua", "zx:ub"), 4)
    eq(c.cmd("ZRANGE", "zx:ua", "0", "-1", "WITHSCORES"), [b"a", b"1", b"c", b"3", b"b", b"12", b"d", b"20"])
    eq(c.cmd("TTL", "zx:ua"), -1)
    eq(c.cmd("ZADD", "zx:ia", "1", "a", "2", "b", "3", "c"), 3)
    eq(c.cmd("ZADD", "zx:ib", "10", "b", "20", "c"), 2)
    eq(c.cmd("ZINTERSTORE", "zx:ia", "2", "zx:ia", "zx:ib"), 2)
    eq(c.cmd("ZRANGE", "zx:ia", "0", "-1", "WITHSCORES"), [b"b", b"12", b"c", b"23"])
    eq(c.cmd("ZADD", "zx:da", "1", "a", "2", "b", "3", "c"), 3)
    eq(c.cmd("ZADD", "zx:db", "10", "b"), 1)
    eq(c.cmd("PEXPIRE", "zx:da", "100000"), 1)
    eq(c.cmd("ZDIFFSTORE", "zx:da", "2", "zx:da", "zx:db"), 2)
    eq(c.cmd("ZRANGE", "zx:da", "0", "-1", "WITHSCORES"), [b"a", b"1", b"c", b"3"])
    eq(c.cmd("TTL", "zx:da"), -1)
    eq(c.cmd("ZADD", "zx:rs", "1", "a", "2", "b", "3", "c"), 3)
    eq(c.cmd("ZRANGESTORE", "zx:rs", "zx:rs", "1", "1"), 1)
    eq(c.cmd("ZRANGE", "zx:rs", "0", "-1", "WITHSCORES"), [b"b", b"2"])
    eq(c.cmd("ZRANGESTORE", "zx:rsmiss", "zx:rs", "5", "6", "BYSCORE"), 0)
    eq(c.cmd("EXISTS", "zx:rsmiss"), 0)
    c.cmd("SET", "zx:over", "x", "EX", "100")
    eq(c.cmd("ZUNIONSTORE", "zx:over", "2", "zd1", "zd2"), 4)
    eq(c.cmd("TYPE", "zx:over"), "zset")
    eq(c.cmd("TTL", "zx:over"), -1)

    # Expired sorted sets read as missing everywhere and recreate without TTL.
    eq(c.cmd("ZADD", "zx:exp", "1", "a", "2", "b"), 2)
    eq(c.cmd("PEXPIRE", "zx:exp", "1"), 1)
    time.sleep(0.02)
    eq(c.cmd("ZCARD", "zx:exp"), 0)
    eq(c.cmd("ZSCORE", "zx:exp", "a"), None)
    eq(c.cmd("ZMSCORE", "zx:exp", "a", "b"), [None, None])
    eq(c.cmd("ZRANGE", "zx:exp", "0", "-1"), [])
    eq(c.cmd("ZRANK", "zx:exp", "a"), None)
    eq(c.cmd("ZCOUNT", "zx:exp", "-inf", "+inf"), 0)
    eq(c.cmd("ZRANDMEMBER", "zx:exp"), None)
    eq(c.cmd("ZRANDMEMBER", "zx:exp", "2"), [])
    eq(c.cmd("ZPOPMIN", "zx:exp"), [])
    eq(c.cmd("ZREM", "zx:exp", "a"), 0)
    eq(c.cmd("ZSCAN", "zx:exp", "0"), [b"0", []])
    eq(c.cmd("ZUNION", "2", "zx:exp", "zx:scan", "WITHSCORES"), [b"a", b"1", b"b", b"2", b"c", b"3"])
    eq(c.cmd("ZADD", "zx:exp", "5", "z"), 1)
    eq(c.cmd("TTL", "zx:exp"), -1)

    # Large sorted sets across multiple pages for range/rank/random/scan/pop.
    large_pairs = []
    for i in range(200):
        large_pairs += [str(i), "m%03d" % i]
    eq(c.cmd("ZADD", "zx:large", *large_pairs), 200)
    eq(c.cmd("ZCARD", "zx:large"), 200)
    eq(len(c.cmd("ZRANGE", "zx:large", "0", "-1")), 200)
    eq(c.cmd("ZRANGE", "zx:large", "0", "2"), [b"m000", b"m001", b"m002"])
    eq(c.cmd("ZREVRANGE", "zx:large", "0", "1"), [b"m199", b"m198"])
    eq(c.cmd("ZRANGEBYSCORE", "zx:large", "100", "109", "LIMIT", "2", "3"), [b"m102", b"m103", b"m104"])
    eq(c.cmd("ZRANK", "zx:large", "m150"), 150)
    eq(c.cmd("ZREVRANK", "zx:large", "m150"), 49)
    eq(c.cmd("ZCOUNT", "zx:large", "-inf", "+inf"), 200)
    r = c.cmd("ZRANDMEMBER", "zx:large", "5")
    eq(len(r), 5)
    eq(len(set(r)), 5)
    for m in r:
        assert b"m000" <= m <= b"m199"
    r = c.cmd("ZRANDMEMBER", "zx:large", "-5")
    eq(len(r), 5)
    for m in r:
        assert b"m000" <= m <= b"m199"
    eq(len(c.cmd("ZRANDMEMBER", "zx:large", "500")), 200)
    cur = b"0"
    huge = {}
    while True:
        res = c.cmd("ZSCAN", "zx:large", cur, "MATCH", "m1??", "COUNT", "37")
        cur = res[0]
        flat = res[1]
        for i in range(0, len(flat), 2):
            huge[s(flat[i])] = flat[i + 1]
        if s(cur) == "0":
            break
    eq(sorted(huge), ["m%03d" % i for i in range(100, 200)])
    eq(float(huge["m150"]), 150.0)
    eq(c.cmd("ZPOPMIN", "zx:large", "3"), [b"m000", b"0", b"m001", b"1", b"m002", b"2"])
    eq(c.cmd("ZPOPMAX", "zx:large", "3"), [b"m199", b"199", b"m198", b"198", b"m197", b"197"])
    eq(c.cmd("ZCARD", "zx:large"), 194)
    rest = c.cmd("ZPOPMIN", "zx:large", "500")
    eq(len(rest), 388)
    eq(rest[0], b"m003")
    eq(rest[-2], b"m196")
    eq(c.cmd("EXISTS", "zx:large"), 0)

    # Read-only commands and no-op writes leave a WATCH version untouched;
    # modifying removals abort a watched transaction.
    eq(c.cmd("ZADD", "zx:w", "1", "a", "2", "b", "3", "c"), 3)
    eq(c.cmd("WATCH", "zx:w"), "OK")
    eq(c.cmd("ZRANGE", "zx:w", "0", "-1"), [b"a", b"b", b"c"])
    eq(c.cmd("ZREVRANGE", "zx:w", "0", "-1", "WITHSCORES"), [b"c", b"3", b"b", b"2", b"a", b"1"])
    eq(c.cmd("ZRANGEBYSCORE", "zx:w", "-inf", "+inf", "LIMIT", "0", "2"), [b"a", b"b"])
    eq(c.cmd("ZRANK", "zx:w", "b"), 1)
    eq(c.cmd("ZREVRANK", "zx:w", "b"), 1)
    eq(c.cmd("ZCOUNT", "zx:w", "1", "3"), 3)
    eq(c.cmd("ZLEXCOUNT", "zx:w", "-", "+"), 3)
    assert c.cmd("ZRANDMEMBER", "zx:w") in (b"a", b"b", b"c")
    eq(len(c.cmd("ZRANDMEMBER", "zx:w", "2")), 2)
    eq(len(c.cmd("ZRANDMEMBER", "zx:w", "-3")), 3)
    eq(c.cmd("ZPOPMIN", "zx:w", "0"), [])
    res = c.cmd("ZSCAN", "zx:w", "0")
    eq(res[0], b"0")
    eq(len(res[1]), 6)
    eq(c.cmd("ZUNION", "2", "zx:w", "zx:missing", "WITHSCORES"), [b"a", b"1", b"b", b"2", b"c", b"3"])
    eq(c.cmd("ZINTER", "2", "zx:w", "zx:missing"), [])
    eq(c.cmd("ZDIFF", "2", "zx:w", "zx:missing"), [b"a", b"b", b"c"])
    eq(c.cmd("ZINTERCARD", "2", "zx:w", "zx:w"), 3)
    eq(c.cmd("ZREM", "zx:w", "nope"), 0)
    eq(c.cmd("ZREMRANGEBYRANK", "zx:w", "5", "9"), 0)
    eq(c.cmd("ZREMRANGEBYSCORE", "zx:w", "10", "20"), 0)
    eq(c.cmd("ZREMRANGEBYLEX", "zx:w", "[x", "[z"), 0)
    eq(c.cmd("ZADD", "zx:w", "1", "a"), 0)
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "zx:w:tx", "1"), "QUEUED")
    eq(c.cmd("EXEC"), ["OK"])
    eq(c.cmd("GET", "zx:w:tx"), b"1")
    eq(c.cmd("WATCH", "zx:w"), "OK")
    eq(c.cmd("ZREM", "zx:w", "a"), 1)
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "zx:w:tx2", "1"), "QUEUED")
    eq(c.cmd("EXEC"), None)
    eq(c.cmd("GET", "zx:w:tx2"), None)
    # Wrong type
    c.cmd("SET", "s1", "v")
    expect_err(lambda: c.cmd("ZSCORE", "s1", "a"), "WRONGTYPE")
    expect_err(lambda: c.cmd("ZMSCORE", "s1", "a"), "WRONGTYPE")
    expect_err(lambda: c.cmd("ZSCAN", "s1", "0"), "WRONGTYPE")
    expect_err(lambda: c.cmd("ZRANDMEMBER", "s1", "2"), "WRONGTYPE")
    expect_err(lambda: c.cmd("ZRANDMEMBER", "s1", "-2", "WITHSCORES"), "WRONGTYPE")
    expect_err(lambda: c.cmd("ZPOPMIN", "s1"), "WRONGTYPE")
    expect_err(lambda: c.cmd("ZDIFF", "2", "zx:missing", "s1"), "WRONGTYPE")
    expect_err(lambda: c.cmd("ZINTERCARD", "2", "zx:missing", "s1"), "WRONGTYPE")
    expect_err(lambda: c.cmd("ZDIFF", "2", "zd1", "s1"), "WRONGTYPE")
    expect_err(lambda: c.cmd("ZUNION", "2", "zd1", "s1"), "WRONGTYPE")
    expect_err(lambda: c.cmd("ZRANGESTORE", "zrs:src", "s1", "0", "-1"), "WRONGTYPE")
    expect_err(lambda: c.cmd("ZMPOP", "1", "s1", "MIN"), "WRONGTYPE")
    c.close()


def test_pubsub(port):
    sub = Client(port)
    sub2 = Client(port)
    pub = Client(port)
    sub.send("SUBSCRIBE", "news", "sports")
    eq([sub.read_reply(), sub.read_reply()], [[b"subscribe", b"news", 1], [b"subscribe", b"sports", 2]])
    eq(sub2.cmd("PSUBSCRIBE", "news.*"), [b"psubscribe", b"news.*", 1])
    eq(pub.cmd("PUBLISH", "news", "hello"), 1)
    eq(sub.read_reply(), [b"message", b"news", b"hello"])
    eq(pub.cmd("PUBLISH", "news.tech", "zig"), 1)
    eq(sub2.read_reply(), [b"pmessage", b"news.*", b"news.tech", b"zig"])
    eq(pub.cmd("PUBLISH", "nobody", "x"), 0)
    eq(sorted(pub.cmd("PUBSUB", "CHANNELS")), [b"news", b"sports"])
    eq(pub.cmd("PUBSUB", "CHANNELS", "news*"), [b"news"])
    eq(pub.cmd("PUBSUB", "NUMSUB", "news", "none"), [b"news", 1, b"none", 0])
    eq(pub.cmd("PUBSUB", "NUMPAT"), 1)
    # Restricted commands in subscriber mode (RESP2)
    expect_err(lambda: sub.cmd("GET", "x"), "only")
    # PING allowed in subscribe mode
    eq(pub.cmd("PING"), "PONG")
    # Unsubscribe
    eq(sub.cmd("UNSUBSCRIBE", "news"), [b"unsubscribe", b"news", 1])
    eq(pub.cmd("PUBLISH", "news", "after"), 0)
    eq(sub.cmd("UNSUBSCRIBE"), [b"unsubscribe", b"sports", 0])
    eq(sub.cmd("UNSUBSCRIBE"), [b"unsubscribe", None, 0])
    eq(sub2.cmd("PUNSUBSCRIBE"), [b"punsubscribe", b"news.*", 0])
    eq(sub.cmd("PING"), "PONG")
    # RESP3 allows normal commands while subscribed and pushes messages
    sub3 = Client(port)
    hello = sub3.cmd("HELLO", "3")
    eq(hello["proto"], 3)
    ack = sub3.cmd("SUBSCRIBE", "ch3")
    eq(ack, [b"subscribe", b"ch3", 1])
    eq(pub.cmd("PUBLISH", "ch3", "payload"), 1)
    eq(sub3.read_reply(), [b"message", b"ch3", b"payload"])
    eq(sub3.cmd("SET", "resp3key", "v"), "OK")
    eq(sub3.cmd("GET", "resp3key"), b"v")
    eq(sub3.cmd("GET", "missing3"), None)
    eq(sub3.cmd("PUNSUBSCRIBE"), [b"punsubscribe", None, 1])
    sub3.close()
    # PUNSUBSCRIBE with no pattern when none subscribed
    eq(pub.cmd("PUNSUBSCRIBE"), [b"punsubscribe", None, 0])
    sub.close()
    sub2.close()
    pub.close()


def test_transactions(port):
    c = Client(port)
    other = Client(port)
    eq(c.cmd("FLUSHDB"), "OK")
    eq(c.cmd("MULTI"), "OK")
    expect_err(lambda: c.cmd("MULTI"), "nested")
    eq(c.cmd("SET", "t", "1"), "QUEUED")
    eq(c.cmd("INCR", "t"), "QUEUED")
    eq(c.cmd("GET", "t"), "QUEUED")
    eq(c.cmd("EXEC"), ["OK", 2, b"2"])
    eq(c.cmd("GET", "t"), b"2")
    eq(c.cmd("DISCARD"), "OK") if False else expect_err(lambda: c.cmd("DISCARD"), "without MULTI")
    expect_err(lambda: c.cmd("EXEC"), "without MULTI")
    # DISCARD
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "t", "discarded"), "QUEUED")
    eq(c.cmd("DISCARD"), "OK")
    eq(c.cmd("GET", "t"), b"2")
    # Errors at queue time abort EXEC
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "t", "x"), "QUEUED")
    expect_err(lambda: c.cmd("NOSUCHCMD"), "unknown")
    expect_err(lambda: c.cmd("EXEC"), "EXECABORT")
    eq(c.cmd("GET", "t"), b"2")
    # Runtime error inside EXEC does not abort other commands
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "t", "abc"), "QUEUED")
    eq(c.cmd("INCR", "t"), "QUEUED")
    eq(c.cmd("SET", "t2", "ok"), "QUEUED")
    res = c.cmd("EXEC")
    eq(res[0], "OK")
    assert isinstance(res[1], RespError), res[1]
    eq(res[2], "OK")
    # WATCH success
    eq(c.cmd("SET", "w", "1"), "OK")
    eq(c.cmd("WATCH", "w"), "OK")
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "w", "2"), "QUEUED")
    eq(c.cmd("EXEC"), ["OK"])
    eq(c.cmd("GET", "w"), b"2")
    # WATCH abort due to other client
    eq(c.cmd("WATCH", "w"), "OK")
    eq(other.cmd("SET", "w", "3"), "OK")
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "w", "4"), "QUEUED")
    eq(c.cmd("EXEC"), None)
    eq(c.cmd("GET", "w"), b"3")
    # UNWATCH
    eq(c.cmd("WATCH", "w"), "OK")
    eq(c.cmd("UNWATCH"), "OK")
    eq(other.cmd("SET", "w", "5"), "OK")
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("GET", "w"), "QUEUED")
    eq(c.cmd("EXEC"), [b"5"])
    expect_err(lambda: c.cmd("WATCH", "w") if c.cmd("MULTI") == "OK" and c.cmd("WATCH", "w") else None, "inside MULTI")
    c.cmd("DISCARD")
    c.close()
    other.close()


def test_server_commands(port):
    c = Client(port)
    t = c.cmd("TIME")
    eq(len(t), 2)
    ts = int(t[0])
    assert abs(ts - int(time.time())) <= 2
    eq(c.cmd("COMMAND", "COUNT") > 100, True)
    names = c.cmd("COMMAND", "LIST")
    assert b"GET" in names and b"SET" in names and b"ZADD" in names
    info = c.cmd("COMMAND", "INFO", "GET", "NOSUCH")
    eq(info[0][0], b"GET")
    eq(info[0][1], 2)
    eq(info[1], None)
    eq(isinstance(c.cmd("COMMAND", "DOCS"), list), True)
    assert len(c.cmd("COMMAND")) == c.cmd("COMMAND", "COUNT")
    # COMMAND INFO flags still come from the preserved spec flag strings.
    eq("readonly" in info[0][2], True)
    fastinfo = c.cmd("COMMAND", "INFO", "GETBIT")
    eq("readonly" in fastinfo[0][2] and "fast" in fastinfo[0][2], True)
    sinfo = c.cmd("COMMAND", "INFO", "SET")
    eq("write" in sinfo[0][2] and "denyoom" in sinfo[0][2], True)
    # Mixed-case command names route through StaticStringMap(CommandId) and each
    # migrated handler module's switch(id).
    eq(c.cmd("gEt", "__missing__"), None)
    eq(c.cmd("lPuSh", "dispatch:mix", "a"), 1)
    eq(c.cmd("LLeN", "dispatch:mix"), 1)
    eq(c.cmd("hSeT", "dispatch:mix:h", "f", "v"), 1)
    eq(c.cmd("sAdD", "dispatch:mix:s", "m"), 1)
    eq(c.cmd("zAdD", "dispatch:mix:z", "1", "m"), 1)
    eq(c.cmd("pInG"), "PONG")
    eq(c.cmd("dEl", "dispatch:mix", "dispatch:mix:h", "dispatch:mix:s", "dispatch:mix:z"), 4)
    eq(c.cmd("CLIENT", "SETNAME", "tester"), "OK")
    eq(c.cmd("CLIENT", "GETNAME"), b"tester")
    cid = c.cmd("CLIENT", "ID")
    assert isinstance(cid, int) and cid > 0
    ci = s(c.cmd("CLIENT", "INFO"))
    assert "name=tester" in ci and ("id=%d" % cid) in ci
    cl = s(c.cmd("CLIENT", "LIST"))
    assert "name=tester" in cl and "id=%d" % cid in cl
    eq(c.cmd("CLIENT", "SETINFO", "LIB-NAME", "test"), "OK")
    eq(c.cmd("CLIENT", "GETREDIR"), -1)
    cg = c.cmd("CONFIG", "GET", "port")
    eq(cg, [b"port", b(str(port))])
    cg = c.cmd("CONFIG", "GET", "appendonly")
    eq(cg, [b"appendonly", b"no"])
    cg = c.cmd("CONFIG", "GET", "dir")
    eq(cg[0], b"dir")
    many = c.cmd("CONFIG", "GET", "*")
    eq(len(many) % 2, 0)
    assert b"databases" in many
    eq(c.cmd("CONFIG", "SET", "save", ""), "OK")
    eq(c.cmd("CONFIG", "SET", "requirepass", ""), "OK")
    eq(c.cmd("CONFIG", "RESETSTAT"), "OK")
    eq(c.cmd("CONFIG", "REWRITE"), "OK")
    expect_err(lambda: c.cmd("CONFIG", "SET", "nonsense", "1"), "unsupported")
    inf = s(c.cmd("INFO"))
    for key in ["redis_version", "tcp_port", "connected_clients", "role:master", "db0:keys", "aof_enabled"]:
        assert key in inf, (key, inf)
    inf_s = s(c.cmd("INFO", "Server"))
    assert "redis_version" in inf_s and "connected_clients" not in inf_s
    inf_k = s(c.cmd("INFO", "Keyspace"))
    assert "db0:keys" in inf_k
    eq(c.cmd("SAVE"), "OK")
    eq(c.cmd("BGSAVE"), "Background saving started")
    assert abs(c.cmd("LASTSAVE") - int(time.time())) <= 3
    eq(c.cmd("ROLE"), [b"master", 0, []])
    eq(c.cmd("WAIT", "0", "0"), 0)
    eq(c.cmd("DEBUG", "JMAP"), "OK")
    eq(c.cmd("MEMORY", "DOCTOR"), b"Sam, I have no memory problems")
    eq(c.cmd("MEMORY", "PURGE"), "OK")
    c.cmd("SET", "memkey", "x" * 100)
    assert c.cmd("MEMORY", "USAGE", "memkey") > 100
    eq(c.cmd("OBJECT", "ENCODING", "memkey"), b"raw")
    expect_err(lambda: c.cmd("OBJECT", "ENCODING", "no-such-key"), "no such key")
    # unknown command and arity errors
    e = expect_err(lambda: c.cmd("FOOBAR", "1"), "unknown command")
    assert "FOOBAR" in e
    expect_err(lambda: c.cmd("GET"), "wrong number")
    expect_err(lambda: c.cmd("SET", "k"), "wrong number")
    # RESP3 HELLO
    h = c.cmd("HELLO", "3")
    eq(h["server"], b"redis")
    eq(h["proto"], 3)
    eq(h["mode"], b"standalone")
    eq(h["role"], b"master")
    eq(c.cmd("GET", "missing"), None)
    c.cmd("SET", "h3", "v")
    eq(c.cmd("HGETALL", "nohash"), {})
    c.cmd("HSET", "h4", "a", "1", "b", "2")
    eq(c.cmd("HGETALL", "h4"), {"a": b"1", "b": b"2"})
    out = c.cmd("HELLO", "2")
    assert isinstance(out, list)
    eq(len(out), 14)
    c.cmd("HELLO", "3")
    eq(c.cmd("RESET"), "RESET")
    eq(c.cmd("GET", "h3"), b"v")
    c.close()


def test_auth():
    d = tempfile.mkdtemp(prefix="zarnet-auth-")
    srv = ServerProc(d, ["--requirepass", "s3cret"])
    try:
        c = Client(srv.port)
        expect_err(lambda: c.cmd("GET", "x"), "NOAUTH")
        expect_err(lambda: c.cmd("PING"), "NOAUTH")
        expect_err(lambda: c.cmd("AUTH", "wrong"), "WRONGPASS")
        eq(c.cmd("AUTH", "s3cret"), "OK")
        eq(c.cmd("PING"), "PONG")
        eq(c.cmd("SET", "a", "1"), "OK")
        # AUTH with default username
        c2 = Client(srv.port)
        eq(c2.cmd("AUTH", "default", "s3cret"), "OK")
        eq(c2.cmd("GET", "a"), b"1")
        # HELLO AUTH
        c3 = Client(srv.port)
        h = c3.cmd("HELLO", "3", "AUTH", "default", "s3cret", "SETNAME", "cli")
        eq(h["proto"], 3)
        eq(c3.cmd("CLIENT", "GETNAME"), b"cli")
        eq(c3.cmd("GET", "a"), b"1")
        c4 = Client(srv.port)
        expect_err(lambda: c4.cmd("HELLO", "3"), "NOAUTH")
        expect_err(lambda: c4.cmd("HELLO", "3", "AUTH", "default", "bad"), "WRONGPASS")
        # CONFIG SET requirepass runtime change
        eq(c.cmd("CONFIG", "SET", "requirepass", "newpass"), "OK")
        c5 = Client(srv.port)
        expect_err(lambda: c5.cmd("AUTH", "s3cret"), "WRONGPASS")
        eq(c5.cmd("AUTH", "newpass"), "OK")
        # RESET deauthenticates
        eq(c5.cmd("RESET"), "RESET")
        expect_err(lambda: c5.cmd("GET", "a"), "NOAUTH")
        for x in (c, c2, c3, c4, c5):
            x.close()
    finally:
        srv.stop()
        shutil.rmtree(d, ignore_errors=True)


def test_aof_persistence():
    d = tempfile.mkdtemp(prefix="zarnet-aof-")
    srv = ServerProc(d, ["--appendonly", "yes"])
    try:
        c = Client(srv.port)
        eq(c.cmd("SET", "k1", "v1"), "OK")
        eq(c.cmd("SET", "k2", "v2", "PX", "60000"), "OK")
        eq(c.cmd("SETEX", "k3", "120", "v3"), "OK")
        eq(c.cmd("RPUSH", "list", "a", "b", "c"), 3)
        eq(c.cmd("HSET", "hash", "f1", "1", "f2", "2"), 2)
        eq(c.cmd("SADD", "set", "x", "y"), 2)
        eq(c.cmd("ZADD", "zset", "1", "m1", "2.5", "m2"), 2)
        eq(c.cmd("ZADD", "zset2", "1", "a", "2", "b", "3", "c"), 3)
        eq(c.cmd("ZDIFFSTORE", "zaof", "2", "zset2", "zset"), 3)
        eq(c.cmd("ZRANGESTORE", "zrsaof", "zset2", "0", "-1"), 3)
        eq(c.cmd("ZMPOP", "1", "zset2", "MIN", "COUNT", "2"), [b"zset2", [[b"a", b"1"], [b"b", b"2"]]])
        eq(c.cmd("INCR", "counter"), 1)
        eq(c.cmd("INCRBY", "counter", "5"), 6)
        eq(c.cmd("EXPIRE", "k1", "100"), 1)
        eq(c.cmd("PERSIST", "k1"), 1)
        eq(c.cmd("SETRANGE", "tombstone", "0", "abc"), 3)
        eq(c.cmd("DEL", "tombstone"), 1)
        eq(c.cmd("SPOP", "set"), b"x") if False else None
        popped = c.cmd("SPOP", "set")
        assert popped in [b"x", b"y"]
        eq(c.cmd("SELECT", "1"), "OK")
        eq(c.cmd("SET", "db1key", "db1val"), "OK")
        eq(c.cmd("FLUSHDB"), "OK")
        eq(c.cmd("SET", "db1kept", "yes"), "OK")
        eq(c.cmd("SELECT", "0"), "OK")
        eq(c.cmd("EXPIRE", "k2", "80"), 1)
        # Give the OS a moment to accept writes, then terminate abruptly.
        time.sleep(0.1)
        c.close()
        srv.proc.kill()
        srv.proc.wait()
    finally:
        srv.stop()

    srv2 = ServerProc(d, ["--appendonly", "yes"])
    try:
        c = Client(srv2.port)
        eq(c.cmd("GET", "k1"), b"v1")
        eq(c.cmd("GET", "k2"), b"v2")
        assert 70 <= c.cmd("TTL", "k2") <= 80, c.cmd("TTL", "k2")
        eq(c.cmd("GET", "k3"), b"v3")
        assert 110 <= c.cmd("TTL", "k3") <= 120
        eq(c.cmd("LRANGE", "list", "0", "-1"), [b"a", b"b", b"c"])
        allh = c.cmd("HGETALL", "hash")
        eq(dict(zip(allh[0::2], allh[1::2])), {b"f1": b"1", b"f2": b"2"})
        eq(c.cmd("SCARD", "set"), 1)
        eq(c.cmd("ZRANGE", "zset", "0", "-1", "WITHSCORES"), [b"m1", b"1", b"m2", b"2.5"])
        eq(c.cmd("ZRANGE", "zaof", "0", "-1", "WITHSCORES"), [b"a", b"1", b"b", b"2", b"c", b"3"])
        eq(c.cmd("ZRANGE", "zrsaof", "0", "-1", "WITHSCORES"), [b"a", b"1", b"b", b"2", b"c", b"3"])
        eq(c.cmd("ZRANGE", "zset2", "0", "-1", "WITHSCORES"), [b"c", b"3"])
        eq(c.cmd("GET", "counter"), b"6")
        eq(c.cmd("EXISTS", "tombstone"), 0)
        eq(c.cmd("TTL", "k1"), -1)
        eq(c.cmd("SELECT", "1"), "OK")
        eq(c.cmd("GET", "db1key"), None)
        eq(c.cmd("GET", "db1kept"), b"yes")
        eq(c.cmd("SELECT", "0"), "OK")
        # New writes continue appending after replay.
        eq(c.cmd("SET", "after-restart", "ok"), "OK")
        c.close()
    finally:
        srv2.stop()
        shutil.rmtree(d, ignore_errors=True)


def test_aof_partial_record():
    d = tempfile.mkdtemp(prefix="zarnet-aof-partial-")
    srv = ServerProc(d, ["--appendonly", "yes"])
    try:
        c = Client(srv.port)
        eq(c.cmd("SET", "k1", "v1"), "OK")
        eq(c.cmd("SET", "k2", "v2"), "OK")
        c.close()
        srv.proc.kill()
        srv.proc.wait()
    finally:
        srv.stop()
    aof = os.path.join(d, "appendonly.aof")
    with open(aof, "ab") as f:
        f.write(b"*3\r\n$3\r\nSET\r\n$7\r\npartial")  # truncated trailing command
    srv2 = ServerProc(d, ["--appendonly", "yes"])
    try:
        c = Client(srv2.port)
        eq(c.cmd("GET", "k1"), b"v1")
        eq(c.cmd("GET", "k2"), b"v2")
        eq(c.cmd("SET", "k3", "v3"), "OK")
        c.close()
        srv2.proc.kill()
        srv2.proc.wait()
    finally:
        srv2.stop()
    srv3 = ServerProc(d, ["--appendonly", "yes"])
    try:
        c = Client(srv3.port)
        eq(c.cmd("GET", "k1"), b"v1")
        eq(c.cmd("GET", "k3"), b"v3")
        c.close()
    finally:
        srv3.stop()
        shutil.rmtree(d, ignore_errors=True)


def test_concurrency(port):
    c = Client(port)
    c.cmd("FLUSHDB")
    c.cmd("SET", "shared", "0")
    c.close()
    errors = []
    def worker():
        try:
            cl = Client(port)
            for _ in range(50):
                cl.cmd("INCR", "shared")
            cl.close()
        except Exception as e:
            errors.append(e)
    threads = [threading.Thread(target=worker) for _ in range(8)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    eq(errors, [])
    c = Client(port)
    eq(c.cmd("GET", "shared"), b"400")
    # Concurrent different ops
    c.cmd("DEL", "h")
    def hworker(i):
        try:
            cl = Client(port)
            for j in range(30):
                cl.cmd("HSET", "h", "f%d_%d" % (i, j), "v")
            cl.close()
        except Exception as e:
            errors.append(e)
    threads = [threading.Thread(target=hworker, args=(i,)) for i in range(6)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    eq(errors, [])
    eq(c.cmd("HLEN", "h"), 180)
    c.close()


def test_sharded_locking(port):
    c = Client(port)
    c.cmd("FLUSHDB")
    c.close()
    errors = []

    # Many connections updating distinct keys plus a shared hash/zset.
    c = Client(port)
    c.cmd("SET", "shard_counter", "0")
    c.cmd("DEL", "shard_hash", "shard_zset")
    c.close()

    def worker(idx):
        try:
            cl = Client(port)
            for j in range(40):
                cl.cmd("INCR", "shard_counter")
                cl.cmd("HSET", "shard_hash", "f%d_%d" % (idx, j), "v")
                cl.cmd("ZINCRBY", "shard_zset", "1", "m")
                cl.cmd("SET", "solo:%d" % idx, str(j))
            cl.close()
        except Exception as e:
            errors.append(e)

    threads = [threading.Thread(target=worker, args=(i,)) for i in range(12)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    eq(errors, [])
    c = Client(port)
    eq(c.cmd("GET", "shard_counter"), b"480")
    eq(c.cmd("HLEN", "shard_hash"), 480)
    eq(c.cmd("ZSCORE", "shard_zset", "m"), b"480")
    eq(c.cmd("GET", "solo:7"), b"39")
    c.close()

    # Multi-key commands with reversed key order must not deadlock.
    def multi_worker(idx):
        try:
            cl = Client(port)
            for _ in range(40):
                if idx % 2 == 0:
                    eq(cl.cmd("MSET", "mk_a", "1", "mk_b", "2"), "OK")
                else:
                    eq(cl.cmd("MSET", "mk_b", "2", "mk_a", "1"), "OK")
            cl.close()
        except Exception as e:
            errors.append(e)

    threads = [threading.Thread(target=multi_worker, args=(i,)) for i in range(8)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    eq(errors, [])
    c = Client(port)
    eq(c.cmd("MGET", "mk_a", "mk_b"), [b"1", b"2"])
    c.close()

    # WATCH/MULTI/EXEC compare-and-set retry loop.
    c = Client(port)
    c.cmd("SET", "cas_counter", "0")
    c.close()

    def cas_worker():
        try:
            cl = Client(port)
            for _ in range(25):
                while True:
                    eq(cl.cmd("WATCH", "cas_counter"), "OK")
                    cur = int(cl.cmd("GET", "cas_counter"))
                    eq(cl.cmd("MULTI"), "OK")
                    eq(cl.cmd("SET", "cas_counter", str(cur + 1)), "QUEUED")
                    res = cl.cmd("EXEC")
                    if res is not None:
                        eq(res, ["OK"])
                        break
            cl.close()
        except Exception as e:
            errors.append(e)

    threads = [threading.Thread(target=cas_worker) for _ in range(6)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    eq(errors, [])
    c = Client(port)
    eq(c.cmd("GET", "cas_counter"), b"150")
    c.close()


def stat_value(info, key):
    for line in info.splitlines():
        if line.startswith(key + ":"):
            return int(line.split(":", 1)[1].strip())
    return 0


def test_sender():
    # --- hard limit overflow + non-blocking PUBLISH + healthy subscriber ---
    d = tempfile.mkdtemp(prefix="zarnet-sender-hard-")
    srv = ServerProc(d, [
        "--client-output-buffer-limit-hard", "262144",
        "--client-output-buffer-limit-soft", "0",
        "--client-output-buffer-limit-soft-seconds", "0",
    ])
    try:
        pub = Client(srv.port)
        slow = Client(srv.port)
        fast = Client(srv.port)
        slow.send("SUBSCRIBE", "chan")
        eq(slow.read_reply(), [b"subscribe", b"chan", 1])
        fast.send("SUBSCRIBE", "chan")
        eq(fast.read_reply(), [b"subscribe", b"chan", 1])
        payload = b"x" * 32768
        count = 80
        got = []
        errors = []

        def reader():
            try:
                for _ in range(count):
                    got.append(fast.read_reply())
            except Exception as e:
                errors.append(e)

        th = threading.Thread(target=reader)
        th.start()
        t0 = time.time()
        for _ in range(count):
            pub.cmd("PUBLISH", "chan", payload)
        elapsed = time.time() - t0
        th.join(timeout=10)
        assert not th.is_alive(), "healthy subscriber reader stalled"
        eq(errors, [])
        eq(len(got), count)
        assert elapsed < 3.0, "PUBLISH blocked on slow subscriber: %.2fs" % elapsed
        deadline = time.time() + 3.0
        disc = 0
        inf = ""
        while time.time() < deadline:
            inf = s(pub.cmd("INFO", "Stats"))
            disc = stat_value(inf, "slow_client_disconnects")
            if disc >= 1:
                break
            time.sleep(0.05)
        assert disc >= 1, "expected slow_client_disconnects >= 1, info=%r" % inf
        deadline = time.time() + 3.0
        numsub = None
        while time.time() < deadline:
            numsub = pub.cmd("PUBSUB", "NUMSUB", "chan")
            if numsub == [b"chan", 1]:
                break
            time.sleep(0.05)
        eq(numsub, [b"chan", 1])
        slow.sock.settimeout(0.5)
        closed = False
        deadline = time.time() + 3.0
        try:
            while time.time() < deadline:
                try:
                    chunk = slow.sock.recv(65536)
                except socket.timeout:
                    break
                if not chunk:
                    closed = True
                    break
        except (ConnectionResetError, BrokenPipeError):
            closed = True
        assert closed, "slow subscriber socket was not closed"
        eq(pub.cmd("PUBLISH", "chan", "after"), 1)
        eq(fast.read_reply(), [b"message", b"chan", b"after"])
        slow.close()
        fast.close()
        pub.close()
    finally:
        srv.stop()
        shutil.rmtree(d, ignore_errors=True)

    # --- soft limit watchdog disconnects without further publishes ---
    d = tempfile.mkdtemp(prefix="zarnet-sender-soft-")
    srv = ServerProc(d, [
        "--client-output-buffer-limit-hard", "0",
        "--client-output-buffer-limit-soft", "65536",
        "--client-output-buffer-limit-soft-seconds", "1",
    ])
    try:
        pub = Client(srv.port)
        slow = Client(srv.port)
        slow.send("SUBSCRIBE", "soft")
        eq(slow.read_reply(), [b"subscribe", b"soft", 1])
        payload = b"y" * 65536
        t0 = time.time()
        for _ in range(256):
            pub.cmd("PUBLISH", "soft", payload)
        elapsed = time.time() - t0
        assert elapsed < 2.5, "PUBLISH blocked on slow subscriber: %.2fs" % elapsed
        deadline = time.time() + 4.0
        disc = 0
        inf = ""
        while time.time() < deadline:
            inf = s(pub.cmd("INFO", "Stats"))
            disc = stat_value(inf, "slow_client_disconnects")
            if disc >= 1:
                break
            time.sleep(0.05)
        assert disc >= 1, "soft limit watchdog did not disconnect: %r" % inf
        deadline = time.time() + 3.0
        numsub = None
        while time.time() < deadline:
            numsub = pub.cmd("PUBSUB", "NUMSUB", "soft")
            if numsub == [b"soft", 0]:
                break
            time.sleep(0.05)
        eq(numsub, [b"soft", 0])
        slow.close()
        pub.close()
    finally:
        srv.stop()
        shutil.rmtree(d, ignore_errors=True)


def test_shutdown(port):
    # Use a dedicated server so we don't kill the shared test instance.
    d = tempfile.mkdtemp(prefix="zarnet-shut-")
    srv = ServerProc(d, [])
    try:
        c = Client(srv.port)
        eq(c.cmd("SHUTDOWN"), "OK")
        c.close()
        srv.proc.wait(timeout=5)
        assert srv.proc.returncode == 0
    finally:
        srv.stop()
        shutil.rmtree(d, ignore_errors=True)


def test_bitmap_hll_geo(port):
    c = Client(port)
    eq(c.cmd("FLUSHDB"), "OK")

    # ---- Bitmap extensions ----
    eq(c.cmd("SET", "b1", b"\xff\x0f"), "OK")
    eq(c.cmd("SET", "b2", b"\x0f\xff"), "OK")
    eq(c.cmd("BITOP", "AND", "bd", "b1", "b2"), 2)
    eq(c.cmd("GET", "bd"), b"\x0f\x0f")
    eq(c.cmd("BITOP", "OR", "bd", "b1", "b2"), 2)
    eq(c.cmd("GET", "bd"), b"\xff\xff")
    eq(c.cmd("BITOP", "XOR", "bd", "b1", "b2"), 2)
    eq(c.cmd("GET", "bd"), b"\xf0\xf0")
    eq(c.cmd("BITOP", "NOT", "bd", "b1"), 2)
    eq(c.cmd("GET", "bd"), b"\x00\xf0")
    eq(c.cmd("BITOP", "OR", "bd", "missing", "b2"), 2)
    eq(c.cmd("GET", "bd"), b"\x0f\xff")
    eq(c.cmd("BITOP", "AND", "bd", "missing", "b2"), 2)
    eq(c.cmd("GET", "bd"), b"\x00\x00")
    eq(c.cmd("SET", "bd", "x"), "OK")
    eq(c.cmd("BITOP", "OR", "bd", "missing1", "missing2"), 0)
    eq(c.cmd("EXISTS", "bd"), 0)
    eq(c.cmd("SET", "bd", "x", "EX", "100"), "OK")
    eq(c.cmd("BITOP", "OR", "bd", "b2"), 2)
    eq(c.cmd("TTL", "bd"), -1)
    expect_err(lambda: c.cmd("BITOP", "NOT", "bd", "b1", "b2"), "single source")
    expect_err(lambda: c.cmd("BITOP", "BAD", "bd", "b1"), "syntax")
    eq(c.cmd("LPUSH", "blist", "x"), 1)
    expect_err(lambda: c.cmd("BITOP", "OR", "bd", "blist"), "WRONGTYPE")

    eq(c.cmd("SET", "bits2", b"\x00\xff"), "OK")
    eq(c.cmd("BITPOS", "bits2", "1"), 8)
    eq(c.cmd("BITPOS", "bits2", "0"), 0)
    eq(c.cmd("BITPOS", "bits2", "1", "1"), 8)
    eq(c.cmd("BITPOS", "bits2", "0", "1"), 16)
    eq(c.cmd("BITPOS", "bits2", "1", "0", "0"), -1)
    eq(c.cmd("BITPOS", "bits2", "1", "8", "15", "BIT"), 8)
    eq(c.cmd("BITPOS", "bits2", "0", "0", "7", "BIT"), 0)
    eq(c.cmd("BITPOS", "bits:missing", "0"), 0)
    eq(c.cmd("BITPOS", "bits:missing", "1"), -1)
    expect_err(lambda: c.cmd("BITPOS", "bits2", "2"), "bit argument")
    expect_err(lambda: c.cmd("BITPOS", "blist", "1"), "WRONGTYPE")

    eq(c.cmd("BITFIELD", "bf", "SET", "u8", "0", "255"), [0])
    eq(c.cmd("BITFIELD", "bf", "GET", "u8", "0"), [255])
    eq(c.cmd("BITFIELD", "bf", "INCRBY", "u8", "0", "10"), [9])
    eq(c.cmd("BITFIELD", "bf", "OVERFLOW", "SAT", "INCRBY", "u8", "0", "250"), [255])
    eq(c.cmd("BITFIELD", "bf", "OVERFLOW", "FAIL", "INCRBY", "u8", "0", "1"), [None])
    eq(c.cmd("BITFIELD_RO", "bf", "GET", "u8", "0"), [255])
    eq(c.cmd("BITFIELD", "bf", "SET", "u8", "#1", "7", "GET", "u8", "8"), [0, 7])
    eq(c.cmd("BITFIELD", "bf", "GET", "i8", "0"), [-1])
    eq(c.cmd("SET", "bf:ttl", "abc", "EX", "100"), "OK")
    eq(c.cmd("BITFIELD", "bf:ttl", "SET", "u8", "0", "65"), [97])
    assert 90 <= c.cmd("TTL", "bf:ttl") <= 100
    eq(c.cmd("BITFIELD", "bf:missing", "GET", "u8", "0"), [0])
    eq(c.cmd("EXISTS", "bf:missing"), 0)
    expect_err(lambda: c.cmd("BITFIELD_RO", "bf", "SET", "u8", "0", "1"), "only supports the GET")
    expect_err(lambda: c.cmd("BITFIELD", "bf", "GET", "u64", "0"), "Invalid bitfield type")
    expect_err(lambda: c.cmd("BITFIELD", "blist", "GET", "u8", "0"), "WRONGTYPE")

    # ---- HyperLogLog ----
    eq(c.cmd("PFADD", "hll:a", "a", "b", "c"), 1)
    eq(c.cmd("PFADD", "hll:a", "a"), 0)
    eq(c.cmd("TYPE", "hll:a"), "string")
    assert c.cmd("GET", "hll:a").startswith(b"HYLL")
    cnt = c.cmd("PFCOUNT", "hll:a")
    assert 2 <= cnt <= 4, cnt
    eq(c.cmd("PFCOUNT", "hll:missing"), 0)
    for i in range(1000):
        c.cmd("PFADD", "hll:big", "item-%d" % i)
    big = c.cmd("PFCOUNT", "hll:big")
    assert 900 <= big <= 1100, big
    eq(c.cmd("PFADD", "hll:b", "x", "y", "z"), 1)
    eq(c.cmd("PFMERGE", "hll:u", "hll:a", "hll:b"), "OK")
    u = c.cmd("PFCOUNT", "hll:u")
    assert 4 <= u <= 8, u
    eq(c.cmd("PFADD", "hll:merge_ttl", "m1"), 1)
    eq(c.cmd("EXPIRE", "hll:merge_ttl", "100"), 1)
    eq(c.cmd("PFMERGE", "hll:merge_ttl", "hll:a"), "OK")
    assert 90 <= c.cmd("TTL", "hll:merge_ttl") <= 100
    eq(c.cmd("PFADD", "hll:ttl", "x"), 1)
    eq(c.cmd("EXPIRE", "hll:ttl", "100"), 1)
    eq(c.cmd("PFADD", "hll:ttl", "y"), 1)
    assert 90 <= c.cmd("TTL", "hll:ttl") <= 100
    eq(c.cmd("SET", "hll:bad", "not-hll"), "OK")
    expect_err(lambda: c.cmd("PFADD", "hll:bad", "a"), "not a valid HyperLogLog")
    expect_err(lambda: c.cmd("PFCOUNT", "hll:bad"), "not a valid HyperLogLog")
    expect_err(lambda: c.cmd("PFADD", "blist", "a"), "WRONGTYPE")
    expect_err(lambda: c.cmd("PFMERGE", "hll:u", "blist"), "WRONGTYPE")
    expect_err(lambda: c.cmd("PFMERGE", "hll:bad", "hll:a"), "not a valid HyperLogLog")
    expect_err(lambda: c.cmd("PFMERGE", "blist", "hll:a"), "WRONGTYPE")

    # ---- GEO ----
    eq(c.cmd("GEOADD", "geo:sicily", "13.361389", "38.115556", "Palermo"), 1)
    eq(c.cmd("GEOADD", "geo:sicily", "15.087269", "37.502669", "Catania"), 1)
    eq(c.cmd("GEOADD", "geo:sicily", "NX", "13.361389", "38.115556", "Palermo"), 0)
    eq(c.cmd("GEOADD", "geo:sicily", "XX", "CH", "13.361389", "38.115556", "Palermo"), 0)
    eq(c.cmd("TYPE", "geo:sicily"), "zset")
    eq(c.cmd("ZCARD", "geo:sicily"), 2)
    dist = float(c.cmd("GEODIST", "geo:sicily", "Palermo", "Catania"))
    assert 165000 <= dist <= 168000, dist
    dist_km = float(c.cmd("GEODIST", "geo:sicily", "Palermo", "Catania", "km"))
    assert 165 <= dist_km <= 168, dist_km
    eq(c.cmd("GEODIST", "geo:sicily", "Palermo", "Missing"), None)
    pos = c.cmd("GEOPOS", "geo:sicily", "Palermo")
    assert isinstance(pos, list) and len(pos) == 1
    assert pos[0] is not None and len(pos[0]) == 2
    assert abs(float(pos[0][0]) - 13.361389) < 0.01
    assert abs(float(pos[0][1]) - 38.115556) < 0.01
    eq(c.cmd("GEOPOS", "geo:sicily", "Missing"), [None])
    gh = c.cmd("GEOHASH", "geo:sicily", "Palermo", "Missing")
    assert isinstance(gh[0], bytes) and len(gh[0]) == 11
    assert all(chr(ch) in "0123456789bcdefghjkmnpqrstuvwxyz" for ch in gh[0])
    eq(gh[1], None)
    res = c.cmd("GEOSEARCH", "geo:sicily", "FROMMEMBER", "Palermo", "BYRADIUS", "200", "km", "ASC")
    eq(res, [b"Palermo", b"Catania"])
    res = c.cmd("GEOSEARCH", "geo:sicily", "FROMLONLAT", "15", "37", "BYBOX", "400", "400", "km", "ASC", "WITHCOORD", "WITHDIST", "WITHHASH")
    eq([r[0] for r in res], [b"Catania", b"Palermo"])
    assert len(res[0]) == 4 and isinstance(res[0][3], list) and len(res[0][3]) == 2
    n = c.cmd("GEOSEARCHSTORE", "geo:dst", "geo:sicily", "FROMLONLAT", "15", "37", "BYRADIUS", "200", "km", "ASC", "COUNT", "1")
    eq(n, 1)
    eq(c.cmd("ZCARD", "geo:dst"), 1)
    assert c.cmd("ZSCORE", "geo:dst", "Catania") is not None
    n = c.cmd("GEOSEARCHSTORE", "geo:dstd", "geo:sicily", "FROMMEMBER", "Palermo", "BYRADIUS", "10", "km", "STOREDIST")
    eq(n, 1)
    d = float(c.cmd("ZSCORE", "geo:dstd", "Palermo"))
    assert d < 1.0, d
    res = c.cmd("GEORADIUS", "geo:sicily", "15", "37", "200", "km", "ASC")
    eq(res, [b"Catania", b"Palermo"])
    eq(c.cmd("GEORADIUS_RO", "geo:sicily", "15", "37", "200", "km", "ASC"), [b"Catania", b"Palermo"])
    eq(c.cmd("GEORADIUS", "geo:sicily", "15", "37", "200", "km", "STORE", "geo:rstore"), 2)
    eq(c.cmd("ZCARD", "geo:rstore"), 2)
    res = c.cmd("GEORADIUSBYMEMBER", "geo:sicily", "Palermo", "200", "km", "ASC")
    eq(res, [b"Palermo", b"Catania"])
    eq(c.cmd("GEORADIUSBYMEMBER_RO", "geo:sicily", "Palermo", "200", "km", "ASC"), [b"Palermo", b"Catania"])
    # GEOADD preserves the key TTL through GarnetApi incremental writes.
    eq(c.cmd("GEOADD", "geo:ttl", "13", "38", "t1"), 1)
    eq(c.cmd("EXPIRE", "geo:ttl", "100"), 1)
    eq(c.cmd("GEOADD", "geo:ttl", "14", "39", "t2"), 1)
    assert 90 <= c.cmd("TTL", "geo:ttl") <= 100
    # GEOADD keeps non-GEO zset members and their scores intact.
    eq(c.cmd("ZADD", "geo:mixed", "42", "plain"), 1)
    eq(c.cmd("GEOADD", "geo:mixed", "13", "38", "m"), 1)
    eq(c.cmd("ZSCORE", "geo:mixed", "plain"), b"42")
    eq(c.cmd("ZCARD", "geo:mixed"), 2)
    # GEOADD NX/XX decisions and duplicate triples count like ZADD.
    eq(c.cmd("GEOADD", "geo:sicily", "NX", "10", "40", "NXNew"), 1)
    eq(c.cmd("GEOADD", "geo:sicily", "XX", "10", "40", "XXNew"), 0)
    eq(c.cmd("ZSCORE", "geo:sicily", "XXNew"), None)
    eq(c.cmd("GEOADD", "geo:sicily", "NX", "1", "1", "NXNew"), 0)
    eq(c.cmd("ZREM", "geo:sicily", "NXNew"), 1)
    eq(c.cmd("GEOADD", "geo:dup", "13", "38", "a", "13", "38", "a"), 1)
    eq(c.cmd("ZCARD", "geo:dup"), 1)
    eq(c.cmd("GEOADD", "geo:dup", "CH", "14", "39", "a"), 1)
    eq(c.cmd("GEOADD", "geo:dup", "CH", "14", "39", "a"), 0)
    # No-op GEOADD leaves WATCH untouched; a real update aborts the transaction.
    eq(c.cmd("GEOADD", "geo:watch", "13", "38", "w1"), 1)
    eq(c.cmd("WATCH", "geo:watch"), "OK")
    eq(c.cmd("GEOADD", "geo:watch", "13", "38", "w1"), 0)
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "geo:watch:tx", "1"), "QUEUED")
    eq(c.cmd("EXEC"), ["OK"])
    eq(c.cmd("GET", "geo:watch:tx"), b"1")
    eq(c.cmd("WATCH", "geo:watch"), "OK")
    eq(c.cmd("GEOADD", "geo:watch", "14", "39", "w2"), 1)
    eq(c.cmd("MULTI"), "OK")
    eq(c.cmd("SET", "geo:watch:tx2", "1"), "QUEUED")
    eq(c.cmd("EXEC"), None)
    eq(c.cmd("GET", "geo:watch:tx2"), None)
    # GEOSEARCHSTORE with dest == source is safe through incremental writeback,
    # clears the destination TTL, and deletes itself on an empty result.
    eq(c.cmd("GEOSEARCHSTORE", "geo:copy", "geo:sicily", "FROMMEMBER", "Palermo", "BYRADIUS", "200", "km", "ASC"), 2)
    eq(c.cmd("EXPIRE", "geo:copy", "100"), 1)
    eq(c.cmd("GEOSEARCHSTORE", "geo:copy", "geo:copy", "FROMLONLAT", "15", "37", "BYRADIUS", "200", "km", "ASC", "COUNT", "1"), 1)
    eq(c.cmd("ZCARD", "geo:copy"), 1)
    assert c.cmd("ZSCORE", "geo:copy", "Catania") is not None
    eq(c.cmd("ZSCORE", "geo:copy", "Palermo"), None)
    eq(c.cmd("TTL", "geo:copy"), -1)
    eq(c.cmd("GEOSEARCHSTORE", "geo:copy", "geo:copy", "FROMLONLAT", "0", "0", "BYRADIUS", "1", "m"), 0)
    eq(c.cmd("EXISTS", "geo:copy"), 0)
    # STORE overwrites any destination type and clears its TTL.
    eq(c.cmd("SET", "geo:over", "x", "EX", "100"), "OK")
    eq(c.cmd("GEOSEARCHSTORE", "geo:over", "geo:sicily", "FROMMEMBER", "Palermo", "BYRADIUS", "200", "km", "ASC"), 2)
    eq(c.cmd("TYPE", "geo:over"), "zset")
    eq(c.cmd("TTL", "geo:over"), -1)
    # Empty results delete an existing destination of any type.
    eq(c.cmd("SET", "geo:del", "v"), "OK")
    eq(c.cmd("GEOSEARCHSTORE", "geo:del", "geo:sicily", "FROMLONLAT", "0", "0", "BYRADIUS", "1", "m"), 0)
    eq(c.cmd("EXISTS", "geo:del"), 0)
    eq(c.cmd("GEORADIUS", "geo:missing", "15", "37", "10", "km", "STORE", "geo:over"), 0)
    eq(c.cmd("EXISTS", "geo:over"), 0)
    expect_err(lambda: c.cmd("GEOADD", "geo:sicily", "200", "0", "far"), "invalid longitude")
    expect_err(lambda: c.cmd("GEODIST", "geo:sicily", "Palermo", "Catania", "yard"), "unsupported unit")
    expect_err(lambda: c.cmd("GEOADD", "blist", "13", "38", "m"), "WRONGTYPE")
    c.close()


def test_observability(port):
    c = Client(port)
    eq(c.cmd("CONFIG", "GET", "slowlog-log-slower-than"), [b"slowlog-log-slower-than", b"10000"])
    eq(c.cmd("CONFIG", "GET", "slowlog-max-len"), [b"slowlog-max-len", b"128"])
    eq(c.cmd("CONFIG", "GET", "latency-monitor-threshold"), [b"latency-monitor-threshold", b"0"])
    multi = c.cmd("CONFIG", "GET", "slowlog-max-len", "latency-monitor-threshold")
    assert b"slowlog-max-len" in multi and b"latency-monitor-threshold" in multi
    # SLOWLOG records slow commands with id/timestamp/duration/args/addr/name.
    eq(c.cmd("CONFIG", "SET", "slowlog-log-slower-than", "0"), "OK")
    eq(c.cmd("CONFIG", "SET", "slowlog-max-len", "2"), "OK")
    eq(c.cmd("SLOWLOG", "RESET"), "OK")
    eq(c.cmd("ECHO", "slowlog-probe"), b"slowlog-probe")
    entries = c.cmd("SLOWLOG", "GET", "10")
    assert isinstance(entries, list) and len(entries) >= 1
    e0 = entries[0]
    eq(len(e0), 6)
    eq(e0[3], [b"ECHO", b"slowlog-probe"])
    eq(e0[4], b"127.0.0.1:0")
    eq(e0[5], b"")
    assert isinstance(e0[0], int) and isinstance(e0[1], int) and isinstance(e0[2], int)
    eq(len(c.cmd("SLOWLOG", "GET", "0")), 0)
    assert c.cmd("SLOWLOG", "LEN") >= 1
    eq(len(c.cmd("SLOWLOG", "HELP")), 4)
    expect_err(lambda: c.cmd("SLOWLOG", "NOPE"), "Unknown SLOWLOG")
    c.cmd("PING")
    c.cmd("PING")
    assert c.cmd("SLOWLOG", "LEN") <= 2
    eq(c.cmd("SLOWLOG", "RESET"), "OK")
    eq(c.cmd("CONFIG", "SET", "slowlog-log-slower-than", "10000"), "OK")
    eq(c.cmd("CONFIG", "SET", "slowlog-max-len", "128"), "OK")
    expect_err(lambda: c.cmd("CONFIG", "SET", "slowlog-max-len", "-1"), "Invalid argument")
    # LATENCY
    eq(c.cmd("LATENCY", "LATEST"), [])
    eq(c.cmd("LATENCY", "HISTORY", "command"), [])
    eq(c.cmd("LATENCY", "RESET"), 0)
    eq(len(c.cmd("LATENCY", "HELP")), 5)
    expect_err(lambda: c.cmd("LATENCY", "NOPE"), "Unknown LATENCY")
    # latency-tracking defaults on and rejects malformed values.
    eq(c.cmd("CONFIG", "GET", "latency-tracking"), [b"latency-tracking", b"yes"])
    expect_err(lambda: c.cmd("CONFIG", "SET", "latency-tracking", "maybe"), "Invalid argument")
    # Latency histogram: cumulative buckets per command, filterable, reset by
    # CONFIG RESETSTAT and paused while latency-tracking is off.
    eq(c.cmd("CONFIG", "RESETSTAT"), "OK")
    for _ in range(3):
        eq(c.cmd("ECHO", "hist-probe"), b"hist-probe")
    hist = c.cmd("LATENCY", "HISTOGRAM", "echo")
    eq(len(hist), 2)
    eq(hist[0], b"echo")
    hinfo = hist[1]
    eq(hinfo[0], b"calls")
    calls = hinfo[1]
    assert isinstance(calls, int) and calls >= 3, hinfo
    eq(hinfo[2], b"histogram_usec")
    buckets = hinfo[3]
    assert len(buckets) >= 2 and len(buckets) % 2 == 0, buckets
    last_cum = 0
    for i in range(0, len(buckets), 2):
        upper, cum = buckets[i], buckets[i + 1]
        assert isinstance(upper, int) and isinstance(cum, int)
        assert cum >= last_cum
        last_cum = cum
    eq(last_cum, calls)
    eq(c.cmd("LATENCY", "HISTOGRAM", "nosuchcmd"), [])
    eq(len(c.cmd("LATENCY", "HISTOGRAM", "ECHO", "echo")), 2)
    eq(c.cmd("CONFIG", "RESETSTAT"), "OK")
    eq(c.cmd("LATENCY", "HISTOGRAM", "echo"), [])
    eq(c.cmd("CONFIG", "SET", "latency-tracking", "no"), "OK")
    eq(c.cmd("CONFIG", "GET", "latency-tracking"), [b"latency-tracking", b"no"])
    c.cmd("ECHO", "untracked")
    eq(c.cmd("LATENCY", "HISTOGRAM", "echo"), [])
    eq(c.cmd("CONFIG", "SET", "latency-tracking", "yes"), "OK")
    c.cmd("ECHO", "tracked-again")
    assert len(c.cmd("LATENCY", "HISTOGRAM", "echo")) == 2
    # Latency events: disable slowlog so long commands classify as "command".
    eq(c.cmd("CONFIG", "SET", "slowlog-log-slower-than", "-1"), "OK")
    eq(c.cmd("CONFIG", "SET", "latency-monitor-threshold", "1"), "OK")
    payload = "x" * 32000000
    latest = []
    for _ in range(3):
        c.cmd("SET", "lat:big", payload)
        latest = c.cmd("LATENCY", "LATEST")
        if latest:
            break
    assert latest, "expected a latency event above 1ms"
    ev = latest[0]
    eq(len(ev), 4)
    eq(ev[0], b"command")
    assert isinstance(ev[1], int) and ev[2] >= 1 and ev[3] >= ev[2]
    hist = c.cmd("LATENCY", "HISTORY", "command")
    assert len(hist) >= 1 and len(hist[0]) == 2
    assert c.cmd("LATENCY", "RESET") >= 1
    eq(c.cmd("CONFIG", "SET", "latency-monitor-threshold", "0"), "OK")
    # RESET itself exceeded the 1ms threshold and was recorded after replying;
    # clear once more with monitoring off so LATEST is deterministically empty.
    c.cmd("LATENCY", "RESET")
    eq(c.cmd("LATENCY", "LATEST"), [])
    eq(c.cmd("CONFIG", "SET", "slowlog-log-slower-than", "10000"), "OK")
    # COMMAND GETKEYS
    eq(c.cmd("COMMAND", "GETKEYS", "GET", "gk"), [b"gk"])
    eq(c.cmd("COMMAND", "GETKEYS", "MSET", "a", "1", "b", "2"), [b"a", b"b"])
    eq(c.cmd("COMMAND", "GETKEYS", "ZUNIONSTORE", "dst", "2", "k1", "k2", "WEIGHTS", "1", "2"), [b"dst", b"k1", b"k2"])
    eq(c.cmd("COMMAND", "GETKEYS", "sintercard", "2", "x", "y", "LIMIT", "5"), [b"x", b"y"])
    expect_err(lambda: c.cmd("COMMAND", "GETKEYS", "PING"), "no key arguments")
    expect_err(lambda: c.cmd("COMMAND", "GETKEYS", "NO_SUCH", "a"), "Invalid command specified")
    expect_err(lambda: c.cmd("COMMAND", "GETKEYS", "GET"), "Invalid number of arguments")
    c.close()


def test_observability_persistence():
    d = tempfile.mkdtemp(prefix="zarnet-obs-")
    srv = ServerProc(d, [])
    try:
        c = Client(srv.port)
        eq(c.cmd("CONFIG", "SET", "slowlog-log-slower-than", "0"), "OK")
        c.cmd("SLOWLOG", "RESET")
        eq(c.cmd("ECHO", "slow-entry-1"), b"slow-entry-1")
        eq(c.cmd("ECHO", "slow-entry-2"), b"slow-entry-2")
        entries = c.cmd("SLOWLOG", "GET", "10")
        assert any(e[3] == [b"ECHO", b"slow-entry-1"] for e in entries), entries
        assert any(e[3] == [b"ECHO", b"slow-entry-2"] for e in entries), entries
        # Drive a latency event above 1ms.
        eq(c.cmd("CONFIG", "SET", "latency-monitor-threshold", "1"), "OK")
        payload = "x" * 32000000
        latest = []
        for _ in range(3):
            c.cmd("SET", "lat:big", payload)
            latest = c.cmd("LATENCY", "LATEST")
            if latest:
                break
        assert latest, "expected a latency event above 1ms"
        ev_name = latest[0][0]
        hist_before = c.cmd("LATENCY", "HISTORY", ev_name)
        assert len(hist_before) >= 1, hist_before
        c.close()
        srv.proc.kill()
        srv.proc.wait()
    finally:
        srv.stop()
    assert os.path.exists(os.path.join(d, "slowlog.state"))
    assert os.path.exists(os.path.join(d, "latency.state"))
    # Restart with the same dir: thresholds return to defaults while persisted
    # SLOWLOG entries and LATENCY events remain visible.
    srv2 = ServerProc(d, [])
    try:
        c = Client(srv2.port)
        eq(c.cmd("CONFIG", "GET", "slowlog-log-slower-than"), [b"slowlog-log-slower-than", b"10000"])
        eq(c.cmd("CONFIG", "GET", "latency-monitor-threshold"), [b"latency-monitor-threshold", b"0"])
        entries = c.cmd("SLOWLOG", "GET", "10")
        assert any(e[3] == [b"ECHO", b"slow-entry-1"] for e in entries), entries
        assert any(e[3] == [b"ECHO", b"slow-entry-2"] for e in entries), entries
        latest2 = c.cmd("LATENCY", "LATEST")
        assert any(e[0] == ev_name for e in latest2), latest2
        hist_after = c.cmd("LATENCY", "HISTORY", ev_name)
        eq(len(hist_after), len(hist_before))
        # Resets rewrite the sidecars so cleared data does not resurrect.
        eq(c.cmd("SLOWLOG", "RESET"), "OK")
        eq(c.cmd("LATENCY", "RESET"), len(latest2))
        eq(c.cmd("SLOWLOG", "LEN"), 0)
        eq(c.cmd("LATENCY", "LATEST"), [])
        c.close()
    finally:
        srv2.stop()
    srv3 = ServerProc(d, [])
    try:
        c = Client(srv3.port)
        eq(c.cmd("SLOWLOG", "LEN"), 0)
        eq(c.cmd("LATENCY", "LATEST"), [])
        c.close()
    finally:
        srv3.stop()
        shutil.rmtree(d, ignore_errors=True)


def main():
    if not os.path.exists(BIN):
        print("binary not found:", BIN)
        sys.exit(2)
    workdir = tempfile.mkdtemp(prefix="zarnet-test-")
    srv = ServerProc(workdir, [])
    try:
        port = srv.port
        run_test("basic connection / RESP / inline / pipeline", lambda: test_basic_connection(port))
        run_test("protocol framing / growth / errors", lambda: test_protocol_framing(port))
        run_test("strings", lambda: test_strings(port))
        run_test("expiry", lambda: test_expiry(port))
        run_test("key commands", lambda: test_key_commands(port))
        run_test("lists", lambda: test_lists(port))
        run_test("hashes", lambda: test_hashes(port))
        run_test("sets", lambda: test_sets(port))
        run_test("sorted sets", lambda: test_zsets(port))
        run_test("bitmap / hyperloglog / geo", lambda: test_bitmap_hll_geo(port))
        run_test("pub/sub", lambda: test_pubsub(port))
        run_test("transactions / WATCH", lambda: test_transactions(port))
        run_test("server commands", lambda: test_server_commands(port))
        run_test("observability / slowlog / latency / getkeys", lambda: test_observability(port))
        run_test("concurrency", lambda: test_concurrency(port))
        run_test("sharded locking", lambda: test_sharded_locking(port))
    finally:
        srv.stop()
        shutil.rmtree(workdir, ignore_errors=True)
    run_test("authentication", test_auth)
    run_test("AOF persistence across restart", test_aof_persistence)
    run_test("AOF truncated trailing record recovery", test_aof_partial_record)
    run_test("observability persistence across restart", test_observability_persistence)
    run_test("async sender / slow client policy", test_sender)
    run_test("SHUTDOWN", lambda: test_shutdown(0))
    print()
    print("%d passed, %d failed" % (PASSED, len(FAILURES)))
    if FAILURES:
        for name, e in FAILURES:
            print("  FAILED:", name, "->", repr(e))
        sys.exit(1)


if __name__ == "__main__":
    main()
