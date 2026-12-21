[English](SECURITY.md) | [简体中文](SECURITY.zh-CN.md)

# Security Policy

## Supported versions

Zarnet is pre-1.0 software. Security fixes target the latest `main` branch; there is no long-term support or backport guarantee for older commits.

## Reporting a vulnerability

**Do not open a public GitHub issue for security vulnerabilities.**

Please report privately through GitHub: open the repository Security tab on [chy3xyz/zarnet](https://github.com/chy3xyz/zarnet/security) and use **Report a vulnerability** if private vulnerability reporting is available. If that option is not shown, contact the maintainer [@chy3xyz](https://github.com/chy3xyz) through GitHub to establish a private channel before sharing exploit details.

Please include:

- affected version/commit and build mode (Debug / ReleaseFast / ReleaseSafe);
- operating system and architecture;
- reproduction steps or proof-of-concept;
- impact assessment (auth bypass, memory safety, DoS, data loss, etc.);
- suggested fix if you have one;
- whether you plan to disclose publicly and any deadline.

## Scope

In scope (examples):

- protocol parsing bugs, out-of-bounds access, arithmetic overflow, memory leaks or use-after-free;
- authentication bypasses or `requirepass` handling issues;
- denial-of-service via slow clients, oversized frames, pathological commands, or lock starvation;
- AOF replay/path handling issues that escape the configured `--dir` or corrupt data;
- sidecar persistence parsing vulnerabilities.

Out of scope (examples):

- missing features that are explicitly documented as not implemented (TLS, ACL, cluster, replication, Lua, Streams, RDB snapshots, AOF rewrite);
- running without authentication on a publicly exposed interface — configure `--bind 127.0.0.1` (default) or `--requirepass`;
- issues in third-party Redis clients;
- social engineering or physical access attacks.

## What to expect

- We aim to acknowledge reports within a few days, but this is a community project maintained on a best-effort basis.
- Please allow time for a fix and coordinated disclosure before publishing details.
- We will credit reporters in the fix or release notes unless you ask to remain anonymous.

## Hardening notes

- Zarnet listens on `127.0.0.1:6379` by default. Binding to a public interface without `--requirepass` exposes an unauthenticated data store.
- Slow-client limits are configurable with `--client-output-buffer-limit-hard`, `--client-output-buffer-limit-soft`, and `--client-output-buffer-limit-soft-seconds`.
- `CONFIG SET requirepass` rotates the password at runtime; it is not persisted to disk by default.
