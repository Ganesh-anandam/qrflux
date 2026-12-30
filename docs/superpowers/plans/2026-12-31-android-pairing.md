# Android QR authentication implementation plan

> **For agentic workers:** Use superpowers:executing-plans or superpowers:subagent-driven-development to implement each task.

**Goal:** Only valid QR sessions can download selected files.

**Architecture:** Keep login state per control connection. Notify the existing sender screen after authentication and map login failures in the receiver.

**Tech Stack:** Dart, Flutter, ftpconnect 3.0.0, Rust interoperability tests.

**Spec:** [Android QR pairing](../specs/2026-12-31-android-pairing-design.md)

## Global Constraints

Preserve offline v1 QR and existing desktop login. No paid runners or physical device claims. Use synthetic files and temporary credentials only.

## Review Focus

Missing or incorrect credentials, pre-login metadata and data access, stale authentication after another USER, accidental credential logging, and incorrect connected state.

## 1. Sender access
- [ ] Add test/ftp_auth_test.dart with loopback cases for missing, wrong and correct credentials, failed re-login, pre-login SIZE, LIST, PASV, EPSV and RETR. Verify no sensitive argument reaches logs.
- [ ] Run flutter test test/ftp_auth_test.dart against the old server and confirm failures.
- [ ] In lib/services/ftp/stream_ftp_server.dart require matching USER then PASS before file operations. Reset state and passive sockets on re-login. Return 331 then 230 on success and 530 for denial. Log commands without arguments.
- [ ] Rerun tests and commit the server fix and regression coverage.

## 2. Pairing feedback
- [ ] Test that rejected clients do not increment activeClients and authenticated clients are removed on disconnect. Verify a rejected receiver gets the recovery message and unrelated errors remain distinct.
- [ ] Change connection notifications in the server and map login rejection in lib/services/ftp/ftp_client_service.dart to “Pairing failed. Scan the QR code again.”
- [ ] Run targeted tests and commit feedback changes separately.

## 3. Compatibility
- [ ] Exercise Android ftpconnect against the updated server with synthetic files and compare bytes. Commit the round-trip test.
- [ ] Run bash interop/test.sh with the patched Android checkout in QRFlux Desktop. Require byte equality both ways.
- [ ] Run flutter analyze --no-fatal-infos and flutter test. Verify the GitHub branch and stop cloud compute.
