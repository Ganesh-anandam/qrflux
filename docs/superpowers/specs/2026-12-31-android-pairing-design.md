# Android QR pairing

The sender must authenticate the current QR session before exposing selected files or reporting a connected receiver. Keep the existing v1 payload, automatic login and offline transfers. Use a trusted LAN because FTP remains unencrypted.

## Approaches

Validate the existing generated username and password per connection. This approved approach preserves Android and Desktop compatibility. Checking just the password leaves the username and pre-login file commands unchecked. Replacing the transport requires coordinated client releases and is outside this fix.

## Acceptance

Reject invalid credentials without revealing which field failed or logging credentials. Reset authentication on a new login attempt. Keep the sender waiting after a failed login. Show “Pairing failed. Scan the QR code again.” on Android receiver login failure. Verify valid Android and Desktop clients with disposable files. Keep tests in the included cloud allowance and use small commits.
