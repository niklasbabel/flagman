# Security Policy

## Supported Versions

The latest `0.x` release on `main` is actively supported.

## Reporting a Vulnerability

Please report security issues privately via GitHub Security Advisories on this repository rather than opening a public issue.

Flagman is a development/test-time CI utility with zero runtime dependencies. Security-relevant areas include command/argument handling (`Process.spawn`), symlink safety when writing gate result files, and git ref validation in `flagman integrity`.
