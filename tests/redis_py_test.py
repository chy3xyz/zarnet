#!/usr/bin/env python3
"""Optional compatibility check using the official-ish redis-py client.

Requires: python3 -m pip install redis
Usage: python3 tests/redis_py_test.py [port]
"""
import os
import sys
import time

import redis

port = int(sys.argv[1]) if len(sys.argv) > 1 else 6379

for protocol in (2, 3):
    r = redis.Redis(host="127.0.0.1", port=port, protocol=protocol, decode_responses=False)
    assert r.ping() is True
    assert r.flushall() is True
    assert r.set(b"k", b"v") is True
    assert r.get(b"k") == b"v"
    assert r.get(b"missing") is None
    assert r.set(b"k", b"v2", nx=True) is None
    assert r.set(b"k", b"v3", get=True) == b"v"
    assert r.get(b"k") == b"v3"
    assert r.incrby(b"counter", 10) == 10
    assert r.incrbyfloat(b"f", 1.5) == 1.5
    assert r.set(b"tmp", b"x", ex=60) is True
    assert 50 < r.ttl(b"tmp") <= 60
    assert r.append(b"a", b"hello ") == 6
    assert r.append(b"a", b"world") == 11
    assert r.getrange(b"a", 0, 4) == b"hello"

    # Lists
    assert r.rpush(b"list", b"a", b"b", b"c") == 3
    assert r.lpush(b"list", b"z") == 4
    assert r.lrange(b"list", 0, -1) == [b"z", b"a", b"b", b"c"]
    assert r.lpop(b"list") == b"z"
    assert r.rpop(b"list", 2) == [b"c", b"b"]

    # Hashes
    assert r.hset(b"h", mapping={b"a": b"1", b"b": b"2"}) == 2
    assert r.hget(b"h", b"a") == b"1"
    got = r.hgetall(b"h")
    assert got == {b"a": b"1", b"b": b"2"}, got
    assert r.hincrby(b"h", b"a", 4) == 5

    # Sets
    assert r.sadd(b"s", b"x", b"y", b"z") == 3
    assert r.scard(b"s") == 3
    assert set(r.smembers(b"s")) == {b"x", b"y", b"z"}

    # Sorted sets
    assert r.zadd(b"z", {b"alice": 10, b"bob": 20, b"carol": 30}) == 3
    assert r.zscore(b"z", b"bob") == 20.0
    assert r.zrange(b"z", 0, -1) == [b"alice", b"bob", b"carol"]
    assert [tuple(x) for x in r.zrange(b"z", 0, -1, withscores=True)] == [(b"alice", 10.0), (b"bob", 20.0), (b"carol", 30.0)]
    assert r.zrevrange(b"z", 0, 1) == [b"carol", b"bob"]
    assert r.zincrby(b"z", 5, b"alice") == 15.0
    assert r.zrangebyscore(b"z", 15, 30) == [b"alice", b"bob", b"carol"]

    # Keys / scan
    assert r.exists(b"k", b"counter") == 2
    assert r.type(b"list") == b"list"
    r.flushdb()
    for i in range(60):
        r.set("scan:%d" % i, i)
    found = list(r.scan_iter(match="scan:*", count=7))
    assert len(found) == 60, len(found)
    assert r.dbsize() == 60

    # Pipelines (non-transactional)
    p = r.pipeline(transaction=False)
    for i in range(50):
        p.set("pipe:%d" % i, i)
    p.get(b"missing")
    res = p.execute()
    assert res[-1] is None and res[0] is True

    # Transaction pipeline
    p = r.pipeline(transaction=True)
    p.set(b"tx", b"1")
    p.incr(b"tx")
    p.get(b"tx")
    assert p.execute() == [True, 2, b"2"]

    # WATCH abort
    with r.pipeline() as p:
        p.watch(b"tx")
        r.set(b"tx", b"other")
        p.multi()
        p.set(b"tx", b"mine")
        try:
            p.execute()
            raise AssertionError("transaction should have been aborted")
        except redis.WatchError:
            pass
    assert r.get(b"tx") == b"other"

    # Pub/Sub
    ps = r.pubsub()
    ps.subscribe(b"chan")
    msg = ps.get_message(timeout=2)
    assert msg["type"] == "subscribe", msg
    r.publish(b"chan", b"hello")
    msg = ps.get_message(timeout=2)
    assert msg["type"] == "message" and msg["data"] == b"hello", msg
    ps.close()

    # Errors
    r.set(b"notnum", b"abc")
    try:
        r.incr(b"notnum")
        raise AssertionError("expected ResponseError")
    except redis.ResponseError:
        pass
    try:
        r.lpush(b"notnum", b"x")
        raise AssertionError("expected WRONGTYPE")
    except redis.ResponseError as e:
        assert "WRONGTYPE" in str(e), str(e)

    # Info
    info = r.info()
    assert "redis_version" in info
    assert info.get("role") == "master", info.get("role")
    print("redis-py protocol=%d: OK" % protocol)

print("ALL REDIS-PY CHECKS PASSED")
